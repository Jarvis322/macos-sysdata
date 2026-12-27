import Darwin
import Foundation

/// Deletes a tree as root without ever following a symbolic link.
///
/// Not `rm -rf`: much of what gets deleted sits in folders an ordinary
/// program can write to. One that swapped a folder for a link to /etc between
/// the check and the delete would have `rm` empty /etc for it. Here every
/// folder is opened once, checked, and emptied through that open handle, so
/// what was checked is what is deleted.
public enum RootDeletion {
    public struct Report: Sendable, Equatable {
        public var failures: [String] = []
        public var timedOut = false
        public var succeeded: Bool { failures.isEmpty && !timedOut }
    }

    /// The path with every link in its parent resolved, which is the only
    /// form the helper accepts. The last component stays as it is: a link is
    /// deleted, not what it points to.
    public static func canonicalPath(_ url: URL) -> String? {
        guard let parent = realpath(url.deletingLastPathComponent().path, nil) else { return nil }
        defer { free(parent) }
        let folder = String(cString: parent)
        return (folder == "/" ? "" : folder) + "/" + url.lastPathComponent
    }

    /// `accepts` is asked again about where each path really is once it is
    /// open. A path that is already gone counts as deleted.
    public static func delete(
        _ paths: [String], until deadline: Date = .distantFuture, accepts: (String) -> Bool
    ) -> Report {
        var walk = Walk(deadline: deadline)
        for path in paths where !walk.report.timedOut {
            guard accepts(path) else {
                walk.report.failures.append("\(path): not something the helper deletes")
                continue
            }
            walk.delete(path, accepts: accepts)
        }
        return walk.report
    }

    private struct Walk {
        let deadline: Date
        var report = Report()

        mutating func delete(_ path: String, accepts: (String) -> Bool) {
            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard parent >= 0 else {
                if errno != ENOENT { fail(path) }
                return
            }
            defer { close(parent) }
            guard let folder = Self.location(of: parent), accepts(folder + "/" + name) else {
                report.failures.append("\(path): not something the helper deletes")
                return
            }
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { fail(path) }
                return
            }
            remove(name, info, from: parent, device: info.st_dev, path: path)
        }

        /// `info` is what `name` was when it was looked at. If it has become
        /// something else since, the open or the unlink fails.
        private mutating func remove(_ name: String, _ info: stat, from parent: Int32, device: dev_t, path: String) {
            guard Date() < deadline else {
                report.timedOut = true
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                unlock(name, info, in: parent)
                if unlinkat(parent, name, 0) != 0, errno != ENOENT { fail(path) }
                return
            }
            let folder = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else {
                if errno != ENOENT { fail(path) }
                return
            }
            var opened = stat()
            guard fstat(folder, &opened) == 0, opened.st_dev == device else {
                close(folder)
                report.failures.append("\(path): another volume is mounted here")
                return
            }
            if opened.st_flags & Self.userLocks != 0 { fchflags(folder, opened.st_flags & ~Self.userLocks) }
            guard let entries = Self.names(in: folder) else {
                fail(path)
                close(folder)
                return
            }
            let failuresBefore = report.failures.count
            for entry in entries {
                var child = stat()
                guard fstatat(folder, entry, &child, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno != ENOENT { fail(path + "/" + entry) }
                    continue
                }
                remove(entry, child, from: folder, device: device, path: path + "/" + entry)
                if report.timedOut { break }
            }
            close(folder)
            // What is still inside has been reported already.
            guard !report.timedOut, report.failures.count == failuresBefore else { return }
            if unlinkat(parent, name, AT_REMOVEDIR) != 0, errno != ENOENT { fail(path) }
        }

        private static let userLocks = UInt32(UF_IMMUTABLE | UF_APPEND)

        /// Finder's Locked box stops root too, until it is cleared; `rm` run
        /// as root clears it as well.
        private func unlock(_ name: String, _ info: stat, in parent: Int32) {
            guard info.st_flags & Self.userLocks != 0 else { return }
            let file = openat(parent, name, O_RDONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { return }
            fchflags(file, info.st_flags & ~Self.userLocks)
            close(file)
        }

        private mutating func fail(_ path: String) {
            report.failures.append("\(path): \(String(cString: strerror(errno)))")
        }

        private static func location(of descriptor: Int32) -> String? {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
            return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }

        /// Read in full before anything is deleted: removing entries while
        /// reading a folder makes it skip some.
        private static func names(in descriptor: Int32) -> [String]? {
            let copy = dup(descriptor)
            guard copy >= 0 else { return nil }
            guard let stream = fdopendir(copy) else {
                close(copy)
                return nil
            }
            defer { closedir(stream) }
            var names: [String] = []
            while let entry = readdir(stream) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
                }
                if name != ".", name != ".." { names.append(name) }
            }
            return names
        }
    }
}
