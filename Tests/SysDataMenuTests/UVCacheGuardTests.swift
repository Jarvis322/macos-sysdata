import Foundation
import Testing
@testable import SysDataMenu

/// A uvx tool started after the scan held uv's cache lock, and the
/// low-space button then waited five minutes on `uv cache clean` before uv
/// gave up. The clean is now refused up front while uv is running.
@Suite struct UVCacheGuardTests {
    @Test func onlyUVsCacheIsGuarded() {
        #expect(Reclaimer.touchesUVCache(.command(executable: "/opt/homebrew/bin/uv", arguments: ["cache", "clean"])))
        #expect(!Reclaimer.touchesUVCache(.command(executable: "/opt/homebrew/bin/uv", arguments: ["tool", "list"])))
        #expect(!Reclaimer.touchesUVCache(.command(executable: "/opt/homebrew/bin/pnpm", arguments: ["cache", "clean"])))
        // uv off the search path: the probe empties the folder instead.
        #expect(Reclaimer.touchesUVCache(.emptyDirectories([Reclaimer.uvCache])))
        #expect(!Reclaimer.touchesUVCache(.emptyDirectories([URL.home(".cache/pip")])))
    }

    @Test func cleanIsRefusedWhileUVRuns() async throws {
        // A process the kernel names "uv": a copy of sleep under that name.
        let folder = FileManager.default.temporaryDirectory.appending(path: "sysdata-uv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fakeUV = folder.appending(path: "uv")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: fakeUV)

        let running = Process()
        running.executableURL = fakeUV
        running.arguments = ["30"]
        try running.run()
        defer { running.terminate() }

        let started = ContinuousClock.now
        await #expect(throws: UVCacheInUse.self) {
            try await Reclaimer.perform(.command(executable: fakeUV.path, arguments: ["cache", "clean"]))
        }
        // Refused before running anything, not after waiting for a lock.
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    /// A Gradle daemon reads its jars from the caches for hours after a
    /// build; emptied under it, the next build fails. Only the detection and
    /// the path match are exercised: calling the delete would aim it at the
    /// real ~/.gradle/caches.
    @Test func runningGradleDaemonsAreSeen() async throws {
        #expect(Reclaimer.touchesGradleCache(.emptyDirectories([Reclaimer.gradleCache])))
        #expect(!Reclaimer.touchesGradleCache(.emptyDirectories([URL.home(".gradle/wrapper/dists")])))

        let folder = FileManager.default.temporaryDirectory.appending(path: "sysdata-gradle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A process the kernel names "java" whose command line carries the
        // daemon's main class, as a real Gradle daemon's does.
        let fakeJava = folder.appending(path: "java")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sh"), to: fakeJava)
        let before = await PackageProbe.runningGradleDaemons()
        let daemon = Process()
        daemon.executableURL = fakeJava
        daemon.arguments = ["-c", "sleep 30; :", "org.gradle.launcher.daemon.bootstrap.GradleDaemon"]
        try daemon.run()
        defer { daemon.terminate() }

        // Polled briefly: `run()` returns before the command line is set.
        var seen = before
        for _ in 0..<50 where seen == before {
            seen = await PackageProbe.runningGradleDaemons()
            if seen == before { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(seen == before + 1)
    }
}
