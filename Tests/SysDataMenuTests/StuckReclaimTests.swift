import Darwin
import Foundation
import Testing
@testable import SysDataMenu

/// Deletes that could hang or end halfway without saying so.
@Suite struct StuckReclaimTests {
    /// A timeout stops what the program started too. A shim that ran the real
    /// tool as a child left it running, holding the lock the retry then
    /// waited for.
    @Test func aTimeoutStopsTheProgramsChildren() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sysdata-group-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appending(path: "child.pid")

        let result = try await Shell.run(
            "/bin/bash", ["-c", "sleep 60 & echo $! > '\(pidFile.path)'; wait"],
            // Long enough for bash to start on a busy Mac; the child sleeps
            // far longer either way.
            timeout: .seconds(5)
        )
        #expect(result.timedOut)

        let child = try #require(pid_t(String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        // Reaped by launchd once orphaned; give the signal a moment to land.
        var alive = true
        for _ in 0..<50 where alive {
            alive = kill(child, 0) == 0
            if alive { try await Task.sleep(for: .milliseconds(100)) }
        }
        if alive { kill(child, SIGKILL) }
        #expect(!alive, "the child the program started outlived the timeout")
    }

    /// An unattended delete must not stop halfway at a locked file and leave
    /// the folder partly gone, still listed at its old size.
    @Test func aLockedFileKeepsTheFolderWholeWithoutAnAdministrator() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sysdata-locked-\(UUID().uuidString)")
        let locked = folder.appending(path: "b/locked.txt")
        try FileManager.default.createDirectory(at: locked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: folder.appending(path: "a.txt"))
        try Data("keep".utf8).write(to: locked)
        #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer {
            chflags(locked.path, 0)
            try? FileManager.default.removeItem(at: folder)
        }

        #expect(Reclaimer.containsEntryNeedingRoot(folder))
    }
}
