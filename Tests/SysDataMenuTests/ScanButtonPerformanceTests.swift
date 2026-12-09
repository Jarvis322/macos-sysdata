import AppKit
import Darwin
import SwiftUI
import Testing
@testable import SysDataMenu

/// `ScanButton` used to drive its spinning icon with `TimelineView(.animation)`,
/// which invalidated SwiftUI's view graph on every frame — and spun at ~100%
/// main-thread CPU whenever the window had no display link (offscreen, occluded
/// or closed). Core Animation rotates the layer on the render server instead.
@MainActor
@Suite struct ScanButtonPerformanceTests {
    @Test func scanningButtonDoesNotSpinTheMainThread() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let host = NSHostingView(
            rootView: ScanButton(isScanning: true, progress: 0.5, action: {})
                .frame(width: 120, height: 120)
        )
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 120, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)

        // Let the initial layout and animation setup settle.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))

        let cpuBefore = Self.currentThreadCPUTime()
        let wallBefore = Date()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
        let cpuElapsed = Self.currentThreadCPUTime() - cpuBefore
        let wallElapsed = max(Date().timeIntervalSince(wallBefore), 0.001)

        window.close()
        window.contentView = nil

        // TimelineView(.animation) burned >90% here; Core Animation stays near 0%.
        #expect(cpuElapsed / wallElapsed < 0.2)
    }

    private static func currentThreadCPUTime() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                thread_info(mach_thread_self(), thread_flavor_t(THREAD_BASIC_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1e6
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1e6
    }
}
