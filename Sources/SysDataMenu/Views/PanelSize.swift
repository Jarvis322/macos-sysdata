import AppKit
import SwiftUI

/// How tall the menu bar panel may be.
enum PanelHeight {
    static let standard: CGFloat = 640
    /// The header, the folded card and a few rows still fit.
    static let minimum: CGFloat = 480
    /// Left free under a panel dragged all the way down, so the handle stays
    /// clear of the screen's edge.
    private static let bottomGap: CGFloat = 12

    /// `available` is the height of the screen without the menu bar and Dock.
    /// A height kept from a larger display is cut to the one in use, and the
    /// kept value is left alone so it is back on the next visit there.
    static func clamped(_ height: CGFloat, available: CGFloat) -> CGFloat {
        min(max(height, minimum), max(available - bottomGap, minimum))
    }
}

/// A height the person can drag for the popover, a floor for the window.
struct PanelSize: ViewModifier {
    let presentation: MenuView.Presentation

    func body(content: Content) -> some View {
        switch presentation {
        case .menuBar: content.modifier(ResizablePanel())
        case .window:
            // The header sits under the transparent title bar on its own
            // padding. Whether the title bar also counts as safe area depends
            // on the macOS and SDK the app meets, and on macOS 27 the two
            // added up to an empty band above the title.
            content
                .frame(minWidth: 460, minHeight: 520)
                .ignoresSafeArea(.container, edges: .top)
        }
    }
}

/// The panel `MenuBarExtra` makes takes its size from its content and has no
/// edge to drag, so the content brings its own handle.
private struct ResizablePanel: ViewModifier {
    @AppStorage("panelHeight") private var kept = Double(PanelHeight.standard)
    /// The height while a drag is under way; written to the preferences once,
    /// at the end.
    @State private var dragged: CGFloat?
    /// Where the drag began: the height then, and the pointer on the screen.
    /// The pointer rather than the gesture's translation, because the handle
    /// moves along with the edge it is dragging.
    @State private var start: (height: CGFloat, pointer: CGFloat)?
    @State private var available = Self.availableHeight()

    private var height: CGFloat {
        PanelHeight.clamped(dragged ?? CGFloat(kept), available: available)
    }

    func body(content: Content) -> some View {
        content
            .frame(width: 460, height: height)
            .overlay(alignment: .bottom) { handle }
            // The panel can open on another display than last time.
            .onAppear { available = Self.availableHeight() }
    }

    private var handle: some View {
        Capsule()
            .fill(.secondary.opacity(start == nil ? 0.45 : 0.9))
            .frame(width: 36, height: 4)
            .frame(maxWidth: .infinity)
            // Only as tall as the footer's own padding, so it never lies over
            // a button.
            .frame(height: 10)
            .contentShape(Rectangle())
            .modifier(VerticalResizePointer())
            .gesture(drag)
            .simultaneousGesture(TapGesture(count: 2).onEnded { kept = Double(PanelHeight.standard) })
            .help(L("Drag to make the panel taller or shorter. Double-click to reset it."))
            .accessibilityElement()
            .accessibilityLabel(L("Panel height"))
            .accessibilityValue(Text(verbatim: "\(Int(height))"))
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 80 : -80
                kept = Double(PanelHeight.clamped(height + step, available: available))
            }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { _ in
                let pointer = NSEvent.mouseLocation.y
                let from = start ?? (height, pointer)
                if start == nil { start = from }
                // Screen coordinates grow upwards.
                dragged = PanelHeight.clamped(from.height + from.pointer - pointer, available: available)
            }
            .onEnded { _ in
                if let dragged { kept = Double(dragged) }
                dragged = nil
                start = nil
            }
    }

    /// The display the menu bar was clicked on.
    private static func availableHeight() -> CGFloat {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return screen?.visibleFrame.height ?? PanelHeight.standard
    }
}

private struct VerticalResizePointer: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.pointerStyle(.frameResize(position: .bottom))
        } else {
            content
        }
    }
}
