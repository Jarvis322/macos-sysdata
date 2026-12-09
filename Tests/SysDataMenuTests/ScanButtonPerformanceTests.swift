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

    /// The spinning arrow sits in the middle of the progress ring. Rotating
    /// AppKit's own layer about its centre drew it half its size down and to
    /// the left, outside the ring.
    @Test func spinningArrowIsCentredInTheRing() throws {
        let host = NSHostingView(rootView: ScanButton(isScanning: true, progress: 0.5, action: {}))
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 28, height: 28)
        let window = NSWindow(
            contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.contentView = nil }

        let spinner = try #require(Self.firstSubview(of: SpinningSymbolView.self, in: host))
        spinner.layoutSubtreeIfNeeded()
        let symbol = spinner.symbolLayer
        #expect(symbol.bounds.width > 0)
        #expect(symbol.animationKeys()?.isEmpty == false)
        let centre = host.convert(
            NSPoint(x: symbol.frame.midX, y: symbol.frame.midY), from: spinner
        )
        #expect(abs(centre.x - host.bounds.midX) < 1)
        #expect(abs(centre.y - host.bounds.midY) < 1)
    }

    private static func firstSubview<V: NSView>(of type: V.Type, in view: NSView) -> V? {
        for subview in view.subviews {
            if let match = subview as? V ?? firstSubview(of: type, in: subview) { return match }
        }
        return nil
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
