import Foundation
import RootHelperKit

/// Thrown instead of asking for a password in a run nobody is watching.
struct NeedsAdministrator: LocalizedError {
    var errorDescription: String? {
        L("It needs an administrator password, so it was left for you to delete from the list.")
    }
}

/// Thrown instead of running `uv cache clean` while uv is running. Tools
/// started with uvx hold uv's cache lock for as long as they run, so the
/// clean would wait for them (uv gives up after five minutes) and, given the
/// lock, remove the environments they run from.
struct UVCacheInUse: LocalizedError {
    var errorDescription: String? {
        L("Programs started with uvx are running and using this cache, so it was left alone. Quit them, then try again.")
    }
}

/// Thrown instead of emptying Gradle's caches under a running daemon, whose
/// next build would then fail on the jars it had open.
struct GradleCacheInUse: LocalizedError {
    var errorDescription: String? {
        L("Gradle daemons are running and using this cache, so it was left alone. Stop them with gradle --stop, then try again.")
    }
}

/// Executes a `ReclaimAction`. Every filesystem mutation in the app goes
/// through here.
enum Reclaimer {
    /// Deletes run one batch after another, so a CoreSimulator that never
    /// answers would hold every later delete — the weekly clean included —
    /// behind it. An erase of a large device takes well under this.
    static let simulatorTimeout: Duration = .seconds(180)

    /// `preferTrash` moves user-owned paths to the Trash instead of deleting
    /// them, so a Review item can be recovered for 30 days.
    ///
    /// Returns true when anything was moved to the Trash rather than deleted,
    /// because that frees no disk space until the Trash is emptied.
    ///
    /// `allowsAdministrator` is false for the runs nobody is watching — the
    /// weekly clean, the low-space button, the Shortcut. A path the user
    /// cannot delete is then reported instead of handed to `rm` as root,
    /// because a password dialog out of nowhere is not something those runs
    /// may cause.
    ///
    /// `throughHelper` runs the scripts in the background service instead of
    /// behind the password prompt. Only for a batch the person has just
    /// approved with Touch ID. Root-owned paths go the same way when
    /// `RootDeletionPolicy` allows them, and ask for the password otherwise.
    static let uvCache = URL.home(".cache/uv")
    static let gradleCache = URL.home(".gradle/caches")

    /// What a command stopped by its timeout reports, in place of the
    /// nothing it printed.
    static func stopped(after limit: Duration) -> CommandResult {
        CommandResult(
            status: SIGTERM,
            output: L("It was still running after %lld minutes, so it was stopped. Another program may be holding it; try again once that one has finished.",
                      max(Int(limit.components.seconds / 60), 1))
        )
    }

    /// Whether `action` cleans uv's cache, by `uv cache clean` or, when uv is
    /// not on the search path, by emptying the folder itself.
    static func touchesUVCache(_ action: ReclaimAction) -> Bool {
        touches(uvCache, action) { executable, arguments in
            URL(fileURLWithPath: executable).lastPathComponent == "uv" && arguments.first == "cache"
        }
    }

    static func touchesGradleCache(_ action: ReclaimAction) -> Bool {
        touches(gradleCache, action) { _, _ in false }
    }

    private static func touches(
        _ cache: URL, _ action: ReclaimAction, command: (String, [String]) -> Bool
    ) -> Bool {
        let cachePath = cache.standardizedFileURL.path
        switch action {
        case .command(let executable, let arguments):
            return command(executable, arguments)
        case .emptyDirectories(let urls), .removePaths(let urls):
            return urls.contains { url in
                let path = url.standardizedFileURL.path
                return path == cachePath || path.hasPrefix(cachePath + "/")
            }
        case .steps(let actions):
            return actions.contains { touches(cache, $0, command: command) }
        default:
            return false
        }
    }

    @discardableResult
    static func perform(
        _ action: ReclaimAction, preferTrash: Bool = false, allowsAdministrator: Bool = true,
        throughHelper: Bool = false, commandTimeout: Duration = .seconds(600)
    ) async throws -> Bool {
        // The scan checks for running uv processes too, but a uvx tool
        // started since then would make the clean wait for its lock, or have
        // its environment emptied from under it.
        if touchesUVCache(action), await PackageProbe.runningUVProcesses() > 0 {
            throw UVCacheInUse()
        }
        if touchesGradleCache(action), await PackageProbe.runningGradleDaemons() > 0 {
            throw GradleCacheInUse()
        }
        switch action {
        case .removePaths(let urls):
            return try await remove(
                urls, toTrash: preferTrash, allowsAdministrator: allowsAdministrator, throughHelper: throughHelper
            )

        case .emptyDirectories(let directories):
            // The Trash preference applies here too: a Review item emptied in
            // place — Xcode archives, a game library — was deleted for good
            // while its badge promised the Trash.
            var trashed = false
            for directory in directories where directory.exists {
                trashed = try await remove(
                    directory.children(includeHidden: true), toTrash: preferTrash,
                    allowsAdministrator: allowsAdministrator, throughHelper: throughHelper
                ) || trashed
            }
            return trashed

        case .pruneOlderThan(let directory, let days):
            await Task.detached(priority: .utility) {
                prune(directory, olderThanDays: days)
            }.value
            return false

        case .command(let executable, let arguments):
            // A package manager waits for its lock as long as another copy of
            // it holds one, and a spinner that never stops is worse than a
            // clear failure. Ten minutes is far past any real clean.
            let command = ([executable] + arguments).joined(separator: " ")
            let result = try await Shell.run(executable, arguments, timeout: commandTimeout)
            if result.timedOut {
                throw CommandError(command: command, result: Self.stopped(after: commandTimeout))
            }
            guard result.succeeded else {
                throw CommandError(command: command, result: result)
            }
            return false

        case .privilegedScript(let operation):
            guard allowsAdministrator else { throw NeedsAdministrator() }
            let result = throughHelper
                ? try await RootHelper.run(operation)
                : try await Shell.runPrivileged(operation.script)
            guard result.succeeded else {
                throw CommandError(command: operation.script, result: result.timedOut ? Self.stopped(after: Shell.privilegedTimeout) : result)
            }
            return false

        case .shutdownSimulators:
            _ = try? await Shell.run("/usr/bin/xcrun", ["simctl", "shutdown", "all"], timeout: simulatorTimeout)
            return false

        case .eraseSimulator(let udid):
            // A booted simulator refuses to erase. Shutting it down is allowed
            // to fail — an already shut-down one refuses that too — and a
            // refusal is retried once after shutting everything down, for when
            // something booted it again in between.
            let xcrun = "/usr/bin/xcrun"
            _ = try? await Shell.run(xcrun, ["simctl", "shutdown", udid], timeout: simulatorTimeout)
            var result = try await Shell.run(xcrun, ["simctl", "erase", udid], timeout: simulatorTimeout)
            if !result.succeeded && !result.timedOut {
                _ = try? await Shell.run(xcrun, ["simctl", "shutdown", "all"], timeout: simulatorTimeout)
                result = try await Shell.run(xcrun, ["simctl", "erase", udid], timeout: simulatorTimeout)
            }
            guard result.succeeded else {
                throw CommandError(command: "\(xcrun) simctl erase \(udid)", result: result)
            }
            return false

        case .steps(let actions):
            var trashed = false
            for action in actions {
                trashed = try await perform(
                    action, preferTrash: preferTrash, allowsAdministrator: allowsAdministrator,
                    throughHelper: throughHelper, commandTimeout: commandTimeout
                ) || trashed
            }
            return trashed

        case .manual:
            return false
        }
    }

    /// Whether deleting the tree needs more than the current user may do: a
    /// directory below it that is not writable, so its entries cannot be
    /// unlinked. Symlinks are not followed; removing one only needs its parent.
    static func containsEntryNeedingRoot(_ root: URL) -> Bool {
        guard root.isDirectory, !Self.isSymlink(root) else { return false }
        let fileManager = FileManager.default
        guard let walk = fileManager.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        ) else { return true }
        if !fileManager.isWritableFile(atPath: root.path) { return true }
        for case let url as URL in walk {
            // A locked file (Finder's Locked, `chflags uchg`) sits in a
            // writable folder yet stops `removeItem` halfway through the tree.
            if isLocked(url) { return true }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
            if !fileManager.isWritableFile(atPath: url.path) { return true }
        }
        return false
    }

    private static func isLocked(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
        return info.st_flags & locks != 0
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    /// Removes each path directly when the current user owns it and falls
    /// back to the background service or a single privileged `rm` for the rest. Returns true when at
    /// least one path was trashed instead of deleted.
    private static func remove(
        _ urls: [URL], toTrash: Bool, allowsAdministrator: Bool, throughHelper: Bool
    ) async throws -> Bool {
        var needsRoot: [URL] = []
        var trashed = false
        let fileManager = FileManager.default

        for url in urls where url.exists {
            // `removeItem` stops at the first entry it cannot delete and leaves
            // the rest of the tree half gone. With an administrator to finish
            // the job that is fine; without one (the weekly clean, the
            // low-space button, Shortcuts) the folder would end up partly
            // deleted, still listed at its old size, and reported as left
            // alone. So those runs look first and leave such a folder whole.
            guard fileManager.isDeletableFile(atPath: url.path),
                  allowsAdministrator || !containsEntryNeedingRoot(url) else {
                needsRoot.append(url)
                continue
            }
            // Trashing is a rename on the same volume; it fails for system
            // volumes and some containers, in which case a real delete follows.
            if toTrash, (try? fileManager.trashItem(at: url, resultingItemURL: nil)) != nil {
                trashed = true
                continue
            }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                needsRoot.append(url)
            }
        }

        guard !needsRoot.isEmpty else { return trashed }
        guard allowsAdministrator else { throw NeedsAdministrator() }
        if throughHelper {
            let policy = RootDeletionPolicy(user: getuid())
            var accepted: [String] = []
            needsRoot.removeAll { url in
                guard let path = RootDeletion.canonicalPath(url), policy.accepts(path) else { return false }
                accepted.append(path)
                return true
            }
            if !accepted.isEmpty {
                try await perform(.privilegedScript(.paths(accepted)), throughHelper: true)
            }
            guard !needsRoot.isEmpty else { return trashed }
        }
        let script = "rm -rf " + needsRoot.map { Shell.shellQuote($0.path) }.joined(separator: " ")
        let result = try await Shell.runPrivileged(script)
        guard result.succeeded else {
            throw CommandError(command: script, result: result.timedOut ? stopped(after: Shell.privilegedTimeout) : result)
        }
        return trashed
    }

    /// Deletes regular files not modified in the last `days` days, then the
    /// directories that doing so left empty. Nothing else.
    ///
    /// This runs on the user's temporary and cache folders, where running
    /// apps keep their live sockets, pipes, links and lock directories. It
    /// used to treat anything that was not a regular file as a directory and
    /// delete it once empty — which a socket always is — so a pass here took
    /// every open socket in $TMPDIR with it, VS Code's git sockets among them,
    /// whatever its age, along with every empty directory an app had just
    /// made. Now a directory goes only when this pass emptied it, and links,
    /// sockets and pipes are never touched: they hold no data to free.
    /// Individual failures (files in use) are skipped.
    private static func prune(_ directory: URL, olderThanDays days: Int) {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .volumeIdentifierKey]
        guard let enumerator = fileManager.enumerator(
            at: directory, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true }
        ) else { return }
        // A disk image an installer mounted inside $TMPDIR is someone's data
        // on another volume, not this folder's old files.
        let volume = (try? directory.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier

        var emptied: Set<URL> = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keys) else { continue }
            if let volume, let other = values.volumeIdentifier, !other.isEqual(volume) {
                enumerator.skipDescendants()
                continue
            }
            guard values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified < cutoff
            else { continue }
            if (try? fileManager.removeItem(at: url)) != nil {
                emptied.insert(url.deletingLastPathComponent().standardizedFileURL)
            }
        }

        // Deepest first, so a parent that held nothing but an emptied folder
        // goes too. The folder being pruned is never removed itself.
        let root = directory.standardizedFileURL.path
        var candidates = emptied
        while let deepest = candidates.max(by: { $0.path.count < $1.path.count }) {
            candidates.remove(deepest)
            guard deepest.path.hasPrefix(root + "/"),
                  (try? fileManager.contentsOfDirectory(atPath: deepest.path))?.isEmpty == true,
                  (try? fileManager.removeItem(at: deepest)) != nil
            else { continue }
            candidates.insert(deepest.deletingLastPathComponent().standardizedFileURL)
        }
    }
}
