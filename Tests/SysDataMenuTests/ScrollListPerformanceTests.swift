import AppKit
import Darwin
import SwiftUI
import Testing
@testable import SysDataMenu

/// Guards against the macOS 26 UI livelock where `ScrollView { LazyVStack }`
/// combined with native AppKit `Toggle(.checkbox)` controls inside category
/// headers looped forever through `LazyLayoutViewCache.signalPrefetch()` and
/// `AllItemsPhaseMutation` at ~100% main-thread CPU.
@MainActor
@Suite struct ScrollListPerformanceTests {
    private static func makeItems() -> [StorageItem] {
        let categories: [(StorageCategory, Int)] = [
            (.apps, 24), (.tools, 20), (.projects, 18), (.android, 12), (.other, 10),
            (.packages, 6), (.simulators, 5), (.ai, 4), (.logs, 4), (.runtimes, 3),
            (.system, 2), (.xcode, 2), (.temp, 1), (.trash, 1),
        ]
        var items: [StorageItem] = []
        for (cat, count) in categories {
            for i in 0..<count {
                items.append(StorageItem(
                    id: "test-\(cat.rawValue)-\(i)",
                    category: cat,
                    name: "\(cat.title) item \(i)",
                    detail: "~/Library/Caches/com.example.\(cat.rawValue).item\(i)/data",
                    sizeBytes: Int64((count - i) * 120_000_000),
                    safety: i % 3 == 0 ? .safe : (i % 3 == 1 ? .review : .manual),
                    action: i % 3 == 2
                        ? .manual("Remove manually")
                        : .removePaths([URL(fileURLWithPath: "/tmp/nonexistent-\(cat.rawValue)-\(i)")]),
                    revealURL: URL(fileURLWithPath: "/tmp/nonexistent-\(cat.rawValue)-\(i)"),
                    lastModified: Date().addingTimeInterval(-Double((i + 1) * 86_400 * 10))
                ))
            }
        }
        return items
    }

    private static func findScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView { return scrollView }
        for subview in view.subviews {
            if let found = findScrollView(in: subview) { return found }
        }
        return nil
    }

    private static func collectButtons(in view: NSView) -> [NSButton] {
        var result: [NSButton] = []
        if let button = view as? NSButton {
            result.append(button)
        }
        for subview in view.subviews {
            result.append(contentsOf: collectButtons(in: subview))
        }
        return result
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

    private static func collectLayerClassNames(in layer: CALayer?) -> [String] {
        guard let layer else { return [] }
        var names = [String(describing: type(of: layer))]
        for sublayer in layer.sublayers ?? [] {
            names.append(contentsOf: collectLayerClassNames(in: sublayer))
        }
        return names
    }

    @Test func categoryListHostsNoAppKitButtonsOrCanvasSurfacesAndStaysIdle() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let model = ScanModel(scansAutomatically: false, items: Self.makeItems())
        model.expandAllCategories()

        let host = NSHostingView(rootView: MenuView(presentation: .window).environment(model))
        host.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 760, height: 960),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))

        let scrollView = Self.findScrollView(in: host)
        #expect(scrollView != nil)
        if let documentView = scrollView?.documentView {
            // Every category header and row must be pure SwiftUI so scrolling
            // never drives AppKit PlatformViewChild environment updates.
            #expect(Self.collectButtons(in: documentView).isEmpty)
            // No Canvas / RenderBox image-queue layers inside the scroll list:
            // per-row or per-card Metal IOSurfaces stall scrolling in
            // RB::SurfacePool::wait_image_queue.
            let layerNames = Self.collectLayerClassNames(in: documentView.layer)
            #expect(!layerNames.contains("RBDrawingLayer"))
            #expect(!layerNames.contains("RBSurfaceContentsLayer"))
            #expect(!layerNames.contains("RBImageQueueLayer"))
        }

        // Scroll through the list, toggle collapse, and resize across the 620pt
        // compact-badge threshold.
        if let scrollView {
            for y in [300.0, 1200.0, 2600.0, 600.0] {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
        }
        window.setContentSize(NSSize(width: 540, height: 840))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        window.setContentSize(NSSize(width: 760, height: 960))
        // Let the resize layout settle before measuring idle main-thread CPU.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))

        // The quietest of three windows: the livelock this guards against
        // keeps every window busy, while other suites running in parallel
        // can load any single one.
        var quietest = Double.infinity
        for _ in 0..<3 where quietest >= 0.2 {
            let cpuBefore = Self.currentThreadCPUTime()
            let wallBefore = Date()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.6))
            let cpuElapsed = Self.currentThreadCPUTime() - cpuBefore
            let wallElapsed = max(Date().timeIntervalSince(wallBefore), 0.001)
            quietest = min(quietest, cpuElapsed / wallElapsed)
        }

        window.close()
        window.contentView = nil

        #expect(quietest < 0.2)
    }

    @Test func isolatedRowAndCategoryStatesStaySynchronized() {
        let items = Self.makeItems()
        let model = ScanModel(scansAutomatically: false, items: items)
        model.expandAllCategories()

        let appsState = model.categoryState(for: .apps)
        let toolsState = model.categoryState(for: .tools)
        let firstApp = items.first { $0.category == .apps && !$0.action.isManual }!
        let rowState = model.rowState(for: firstApp.id)

        #expect(!appsState.isCollapsed)
        #expect(!appsState.isSelected)
        #expect(!rowState.isSelected)

        // Collapse one category: only that category's state flips.
        model.collapsedCategories.insert(.apps)
        #expect(appsState.isCollapsed)
        #expect(!toolsState.isCollapsed)

        model.collapseAllCategories()
        #expect(appsState.isCollapsed)
        #expect(toolsState.isCollapsed)

        model.expandAllCategories()
        #expect(!appsState.isCollapsed)
        #expect(!toolsState.isCollapsed)

        // Select one row: its rowState updates, whole category not yet selected.
        model.setSelection(firstApp, selected: true, extendingRange: false, selectableItems: items)
        #expect(rowState.isSelected)
        #expect(!appsState.isSelected)

        // Select whole category: categoryState becomes selected.
        model.setSelection(.apps, selected: true)
        #expect(appsState.isSelected)
        #expect(!toolsState.isSelected)

        // Filter down to firstApp only while firstApp is selected: still selected.
        model.filterText = firstApp.name
        #expect(appsState.isSelected)

        // Clear selection: both row and category clear.
        model.clearSelection()
        #expect(!rowState.isSelected)
        #expect(!appsState.isSelected)

        // Select safe: safe row becomes selected.
        model.filterText = ""
        model.selectAllSafe()
        #expect(rowState.isSelected)
        model.clearSelection()
        #expect(!rowState.isSelected)
    }
}
