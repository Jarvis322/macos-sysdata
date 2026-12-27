import Foundation
import RootHelperKit
import Testing

struct RootDeletionPolicyTests {
    private let policy = RootDeletionPolicy(home: "/Users/someone")

    @Test(arguments: [
        "/Library/Application Support/Adobe", "/Library/Frameworks/Python.framework", "/Library/Example",
        "/Applications/Xcode-old.app", "/opt/homebrew", "/usr/local/Cellar", "/Users/Shared/Game",
        "/private/var/log/old.log", "/Users/someone/project/node_modules",
        "/Users/someone/Library/Caches/thing", "/Library/Keychains-old",
    ])
    func whatAppsInstallMayGo(path: String) { #expect(policy.accepts(path)) }

    @Test(arguments: [
        "", "/", "relative", "/Library", "/Library/", "/Applications", "/Users", "/Users/Shared", "/Users/someone",
        "/System/Library", "/etc/hosts", "/private/etc/sudoers", "/usr/bin/true", "/usr/local", "/bin", "/private/var",
        "/private/var/db/dslocal", "/private/var/root/x", "/Volumes/Disk/x", "/.vol/1/2",
        "/System/Volumes/Data/Library/Example",
        "/Users/other/file", "/Users/someone-else/file",
        "/Library/Keychains", "/Library/Keychains/System.keychain", "/library/KEYCHAINS/System.keychain",
        "/Library/LaunchDaemons/x.plist", "/Library/PrivilegedHelperTools/x", "/Library/Preferences/x.plist",
        "/Library/Application Support", "/Library/Application Support/com.apple.TCC/TCC.db", "/Library/Frameworks",
        "/Users/someone/Library", "/Users/someone/Documents", "/Users/someone/Library/Keychains/login.keychain-db",
        "/Library/Example/../Keychains", "/Library/./Example", "/Library//Example", "/Library/Example/", "/Library/a\0b",
    ])
    func whatTheMacNeedsMayNot(path: String) { #expect(!policy.accepts(path)) }

    /// An account whose home is a system folder must not open that folder up.
    @Test(arguments: ["/", "/var/root", "/private/var/root", "/Users", "/Users/", "/Users/Shared", "/Users/a/b"])
    func anUnusualHomeGrantsNothing(home: String) {
        #expect(!RootDeletionPolicy(home: home).accepts(home + "/x/y") || home == "/Users/Shared")
        #expect(!RootDeletionPolicy(home: home).accepts("/private/var/root/x"))
        #expect(!RootDeletionPolicy(home: home).accepts("/Users/a/x"))
    }
}

/// The deleting itself, on scratch folders and without root.
struct RootDeletionTests {
    private let root: URL
    private let files = FileManager.default

    init() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sysdata-delete-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try #require(RootDeletion.canonicalPath(scratch)))
    }

    private func make(_ path: String) throws -> URL {
        let url = root.appending(path: path)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
        return url
    }

    private func clean() { try? files.removeItem(at: root) }

    @Test func aTreeGoesAndItsNeighbourStays() throws {
        defer { clean() }
        _ = try make("tree/a/b/c.bin")
        _ = try make("tree/.hidden")
        let neighbour = try make("neighbour")
        let report = RootDeletion.delete([root.path + "/tree"]) { _ in true }
        #expect(report.succeeded, "\(report.failures)")
        #expect(!files.fileExists(atPath: root.path + "/tree"))
        #expect(files.fileExists(atPath: neighbour.path))
    }

    @Test func aLinkIsDeletedAndNotWhatItPointsTo() throws {
        defer { clean() }
        let kept = try make("outside/kept.bin")
        _ = try make("tree/file")
        try files.createSymbolicLink(at: root.appending(path: "tree/link"), withDestinationURL: root.appending(path: "outside"))
        try files.createSymbolicLink(at: root.appending(path: "top"), withDestinationURL: root.appending(path: "outside"))
        let report = RootDeletion.delete([root.path + "/tree", root.path + "/top"]) { _ in true }
        #expect(report.succeeded, "\(report.failures)")
        #expect(files.fileExists(atPath: kept.path))
        #expect((try? files.destinationOfSymbolicLink(atPath: root.path + "/top")) == nil)
    }

    /// The swap `rm` would fall for: a parent that has become a link.
    @Test func aPathThatRunsThroughALinkIsRefused() throws {
        defer { clean() }
        let kept = try make("outside/kept.bin")
        try files.createSymbolicLink(at: root.appending(path: "swapped"), withDestinationURL: root.appending(path: "outside"))
        let report = RootDeletion.delete([root.path + "/swapped/kept.bin"]) { _ in true }
        #expect(!report.succeeded)
        #expect(files.fileExists(atPath: kept.path))
    }

    @Test func aRefusedPathIsLeftAlone() throws {
        defer { clean() }
        let kept = try make("kept")
        #expect(!RootDeletion.delete([kept.path]) { _ in false }.succeeded)
        #expect(files.fileExists(atPath: kept.path))
    }

    @Test func aLockedFileAndFolderGoToo() throws {
        defer { clean() }
        let file = try make("tree/locked/file")
        #expect(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        #expect(chflags(file.deletingLastPathComponent().path, UInt32(UF_IMMUTABLE)) == 0)
        let report = RootDeletion.delete([root.path + "/tree"]) { _ in true }
        #expect(report.succeeded, "\(report.failures)")
        #expect(!files.fileExists(atPath: root.path + "/tree"))
    }

    @Test func whatIsAlreadyGoneIsNotAFailure() {
        defer { clean() }
        #expect(RootDeletion.delete([root.path + "/nothing", root.path + "/no/thing"]) { _ in true }.succeeded)
    }

    @Test func aDeadlineStopsItAndSaysSo() throws {
        defer { clean() }
        let kept = try make("tree/file")
        let report = RootDeletion.delete([root.path + "/tree"], until: .distantPast) { _ in true }
        #expect(report.timedOut && !report.succeeded)
        #expect(files.fileExists(atPath: kept.path))
    }
}
