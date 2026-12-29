import AppKit
import SwiftUI

struct ItemRow: View, Equatable {
    let item: StorageItem
    /// Precomputed age in whole days so body redraws skip Calendar math.
    let idleDays: Int?
    /// Whether the folder can be opened here. Worked out once by the model:
    /// asking the disk while the row is built made every redraw a filesystem
    /// call.
    let canExpand: Bool
    /// Whether the safety chip drops its word. Decided once from the list's
    /// width, not per row: a second layout pass in every row was one of the
    /// costs of scrolling, but the name still has to win in a narrow panel.
    let compactBadge: Bool
    /// Growth since the previous scan, when there is one to compare against.
    let change: Int64?
    /// This item's size over the recent scans, for the sparkline. Fewer than
    /// three points is not a trend and draws nothing.
    var trend: [Int64] = []
    let isBusy: Bool
    let isSelected: Bool
    let onToggle: (Bool) -> Void
    let onDelete: () -> Void
    let onHide: () -> Void
    let canShrink: Bool
    /// Set when the row can be shrunk instead of deleted.
    var onShrink: (() -> Void)?
    /// Set in the list of what can be shrunk, where Shrink is the row's only
    /// action: spelled out even where the row is short of room, and with no
    /// trash can beside it to read as one more way to delete.
    var labelsShrink = false

    nonisolated static func == (lhs: ItemRow, rhs: ItemRow) -> Bool {
        // The whole item: the action closures capture it, so a row kept
        // for an item with new paths would act on the old ones.
        lhs.item == rhs.item
            && lhs.idleDays == rhs.idleDays
            && lhs.canExpand == rhs.canExpand
            && lhs.canShrink == rhs.canShrink
            && lhs.compactBadge == rhs.compactBadge
            && lhs.labelsShrink == rhs.labelsShrink
            && lhs.change == rhs.change
            && lhs.trend == rhs.trend
            && lhs.isBusy == rhs.isBusy
            && lhs.isSelected == rhs.isSelected
    }

    @State private var showsInstructions = false
    @State private var isExpanded = false
    @State private var isHovered = false
    /// Waits for the pointer to settle before revealing the secondary
    /// actions. Scrolling moves a new row under a still pointer many times a
    /// second; without the wait, each one re-rendered its row just to hide
    /// the buttons again.
    @State private var hoverTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breakdown: [(url: URL, bytes: Int64)]?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                checkbox
                // Everything between the checkbox and the buttons opens the
                // breakdown, which is most of the row — aiming at a 13pt label
                // was work the pointer should not have had. The checkbox and
                // the action buttons stay outside it.
                HStack(alignment: .top, spacing: 10) {
                    details(idleDays: idleDays)
                    Spacer(minLength: 8)
                    sizeColumn
                }
                .contentShape(Rectangle())
                .onTapGesture { toggleExpanded() }

                actions
            }
            if isExpanded {
                breakdownView
                    .padding(.leading, 28)
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 4)
        .background(rowBackground)
        .onHover { inside in
            hoverTask?.cancel()
            hoverTask = nil
            guard inside, !CardHover.isScrolling else {
                if isHovered {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                        isHovered = false
                    }
                }
                return
            }
            guard !isHovered else { return }
            hoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled, !CardHover.isScrolling else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) {
                    isHovered = true
                }
            }
        }
        .onDisappear { hoverTask?.cancel() }
        // Hover is a pointer idea. The same controls have to be reachable
        // without one — by right-click, and by the keyboard through the
        // context menu — or hiding them takes them away from the people
        // least able to spare them.
        .contextMenu { rowMenu }
        // The hover-only buttons are not in the tree at rest any more, so the
        // same actions are exposed here. VoiceOver gets them without the
        // layers, and without opening the context menu first.
        .modifier(RowAccessibilityAction(
            name: Text(L("Show largest entries")),
            action: canExpand ? { toggleExpanded() } : nil
        ))
        .modifier(RowAccessibilityAction(
            name: Text(L("Reveal in Finder")),
            action: revealAction
        ))
        .modifier(RowAccessibilityAction(
            name: Text(L("Don't show this item again")),
            action: onHide
        ))
        .opacity(isBusy ? 0.5 : 1)
    }

    private var revealAction: (() -> Void)? {
        guard let url = item.revealURL else { return nil }
        return { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    /// Drawn rather than a `Toggle`: a native checkbox is an AppKit view, and
    /// a list of rows each carrying one put hundreds of them inside the
    /// scroll view. Pure vector shapes avoid both AppKit controls and per-row
    /// `Canvas` surfaces.
    private var checkbox: some View {
        CheckBoxGlyph(isChecked: isSelected)
            .contentShape(Rectangle())
            .opacity(item.action.isManual ? 0 : 1)
            .allowsHitTesting(!item.action.isManual && !isBusy)
            .onTapGesture { onToggle(!isSelected) }
            .padding(.top, 2)
            .accessibilityElement()
            .accessibilityLabel(L("Select %@", item.name))
            .accessibilityValue(isSelected ? L("Selected") : L("Not selected"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onToggle(!isSelected) }
    }

    private func details(idleDays: Int?) -> some View {
        let isIdleProject = item.category == .projects && (idleDays ?? 0) >= ScanModel.idleProjectDays
        let idle = idleDays.flatMap(StorageItem.idlePhrase)
        return VStack(alignment: .leading, spacing: 3) {
            // The name comes first. In a narrow list the chip gives up its
            // word and keeps its symbol, the way it did before the title was
            // measured twice per row; a wide list shows both.
            HStack(spacing: 6) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
                safetyBadge(compact: compactBadge)
                if isIdleProject, let idle {
                    idleBadge(idle)
                }
            }
            if !isIdleProject, let idle {
                // Only appears past a fortnight, so it marks the rows
                // where age is the deciding fact rather than repeating
                // "in use" on every line. Composed as a single `Text`
                // rather than an `HStack(alignment: .firstTextBaseline)` so
                // layout never runs explicit-alignment queries across rows.
                Text("\(Text(idle).font(.caption.weight(.medium))) \(Text("·")) \(Text(item.detail))")
                    .font(.caption)
                    .foregroundStyle(.readableSecondary)
                    .lineLimit(2)
            } else {
                Text(item.detail)
                    .font(.caption)
                    .foregroundStyle(.readableSecondary)
                    .lineLimit(2)
            }
        }
    }

    private var sizeColumn: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(item.sizeBytes?.byteString ?? "—")
                .monospacedDigit()
                .foregroundStyle(item.sizeBytes == nil ? .readableSecondary : .primary)
            if let change, change != 0 {
                // Only growth and shrinkage since the previous scan. No
                // comparison at all reads as nothing here rather than as
                // "+0", which would be a claim.
                Text(change > 0 ? "+\(change.byteString)" : "−\(abs(change).byteString)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle((change > 0 ? Color.orange : Color.secondary).readable)
            }
            if trend.count >= 3, trend.min() != trend.max() {
                // Coloured by direction, like the overview's line: growth is
                // the news, so it is the one that is warm.
                Sparkline(values: trend)
                    .foregroundStyle((trend.last ?? 0) > (trend.first ?? 0) ? Color.orange.opacity(0.8) : Color.green.opacity(0.8))
                    .accessibilityLabel(L("Size trend over recent scans"))
            }
        }
        .frame(minWidth: 68, alignment: .trailing)
    }

    @ViewBuilder
    private var rowMenu: some View {
        if canExpand {
            Button(isExpanded ? L("Hide breakdown") : L("Show largest entries"), action: toggleExpanded)
        }
        if let url = item.revealURL {
            Button(L("Reveal in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
        Button(L("Don't show this item again"), action: onHide)
        if let onShrink {
            Divider()
            Button(L("Shrink without deleting"), action: onShrink)
        }
        if !item.action.isManual {
            Divider()
            Button(L("Delete"), role: .destructive, action: onDelete)
        }
    }

    /// Only rows that do something on click light up, so the highlight is a
    /// promise rather than decoration.
    @ViewBuilder
    private var rowBackground: some View {
        if isHovered, canExpand, !isBusy {
            // Bleeds past the row's own width rather than padding the content,
            // which would push every row 6pt off the category headers above it.
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary.opacity(0.5))
                .padding(.horizontal, -6)
        }
    }

    private func toggleExpanded() {
        guard canExpand else { return }
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0)) {
            isExpanded.toggle()
        }
    }

    // MARK: Breakdown

    @ViewBuilder
    private var breakdownView: some View {
        if let breakdown {
            if breakdown.isEmpty {
                Text(L("Empty folder"))
                    .font(.caption)
                    .foregroundStyle(.readableSecondary)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(breakdown, id: \.url) { child in
                        HStack {
                            Image(systemName: child.url.isDirectory ? "folder" : "doc")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Text(child.url.lastPathComponent)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Text(child.bytes.byteString)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.readableSecondary)
                        }
                    }
                }
            }
        } else {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(L("Measuring the largest entries…"))
                    .font(.caption)
                    .foregroundStyle(.readableSecondary)
            }
            .task(id: item.id) {
                guard let url = item.revealURL else { return }
                breakdown = await DiskSize.largestChildren(of: url)
            }
        }
    }

    // MARK: Badge

    /// The safety as a chip with its own symbol, so it reads by shape as well
    /// as by colour: a shield for Safe, an eye for Review, a hand for Manual.
    /// The word is dropped in a narrow list, where it would take the space a
    /// long name needs.
    private func safetyBadge(compact: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: badgeSymbol)
                .font(.system(size: 8, weight: .bold))
            if !compact {
                Text(item.safety.label)
            }
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 6)
        .padding(.vertical, 1.5)
        .background(badgeColor.opacity(0.16), in: Capsule())
        .foregroundStyle(badgeColor.readable)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Safety: %@", item.safety.label))
    }

    private var badgeSymbol: String {
        switch item.safety {
        case .safe: "checkmark.shield.fill"
        case .review: "eye.fill"
        case .manual: "hand.raised.fill"
        }
    }

    /// The link's colour, so the rows and the count visibly belong together.
    private func idleBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Color.accentColor.opacity(0.18), in: Capsule())
            .foregroundStyle(Color.accentColor.readable)
            .fixedSize()
            .help(L("Nobody has changed this project's own files in %lld days.", idleDays ?? 0))
    }

    private var badgeColor: Color {
        switch item.safety {
        case .safe: .green
        case .review: .orange
        case .manual: .secondary
        }
    }

    // MARK: Actions

    /// Reveal, hide and the breakdown chevron are shown on hover. They are the
    /// three least-used controls on a row, and a list of 180 rows was carrying
    /// well over five hundred icons at rest, which made the one control that
    /// matters — delete — no more prominent than the rest.
    ///
    /// They are built only while they are shown, with a placeholder of the
    /// same width holding their place otherwise: at rest every row was still
    /// a handful of image layers inside the scroll view. The row's context
    /// menu carries the same actions for assistive technology.
    private var showsSecondaryActions: Bool {
        isHovered || isExpanded
    }

    /// The three hover-only controls, in points, so the placeholder that
    /// replaces them keeps the row the same width.
    private var secondaryActionsWidth: CGFloat {
        // The chevron, the folder button and Hide, as the actions above.
        let count = (canExpand ? 1 : 0) + 1 + (item.revealURL != nil ? 1 : 0)
        return CGFloat(count) * 18 + CGFloat(max(count - 1, 0)) * 4
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 4) {
            if showsSecondaryActions {
                // One HStack so the three fade in and out as a group; the
                // placeholder below is the same width, so the row does not
                // change size while they cross-fade.
                HStack(spacing: 4) {
                    if canExpand {
                        RowAction(
                            symbol: isExpanded ? "chevron.up" : "chevron.down",
                            label: isExpanded ? L("Hide breakdown") : L("Show largest entries"),
                            help: isExpanded ? L("Hide breakdown") : L("Show largest entries"),
                            action: toggleExpanded
                        )
                    }

                    if let url = item.revealURL {
                        RowAction(
                            symbol: "folder",
                            label: L("Reveal %@ in Finder", item.name),
                            help: L("Reveal in Finder"),
                            action: { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        )
                    }

                    RowAction(
                        symbol: "eye.slash",
                        label: L("Hide %@ from future scans", item.name),
                        help: L("Don't show this item again"),
                        action: onHide
                    )
                }
                .transition(.opacity)
            } else {
                Spacer()
                    .frame(width: secondaryActionsWidth, height: 18)
            }

            if let instructions = item.action.manualInstructions {
                RowAction(
                    symbol: "info.circle",
                    label: L("How to remove %@", item.name),
                    help: L("How to remove this item"),
                    action: { showsInstructions.toggle() }
                )
                .popover(isPresented: $showsInstructions, arrowEdge: .trailing) {
                    instructionsPopover(instructions)
                }
            } else if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 20)
            } else {
                // Shown at rest, unlike the hover controls: it is the one
                // alternative to the delete beside it, and nobody looks for
                // a way to keep files on a row that only offers to delete.
                if let onShrink {
                    ShrinkAction(
                        compact: compactBadge && !labelsShrink,
                        label: L("Shrink %@ without deleting", item.name),
                        help: L("Stores these files compressed, the way macOS stores its own. Nothing is deleted and everything opens as before."),
                        action: onShrink
                    )
                }
                // Not in the list of what can be shrunk: a trash can beside
                // Shrink there made the two read as one action. Deleting is
                // one "Show all" away.
                if !labelsShrink {
                    RowAction(
                        symbol: "trash",
                        label: L("Delete %@", item.name),
                        help: L("Delete"),
                        action: onDelete
                    )
                }
            }
        }
    }

    private func instructionsPopover(_ instructions: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.name)
                .font(.headline)
            Text(item.detail)
                .font(.caption)
                .foregroundStyle(.readableSecondary)
            Text(instructions)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            Button(L("Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(instructions, forType: .string)
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(width: 340)
    }
}

/// One icon in a row's action column.
///
/// A `Button` would be an AppKit button on macOS, hosted inside the scroll
/// view; several per row made scrolling stutter as new rows arrived. This is
/// drawn by SwiftUI and carries the same label and action for assistive
/// technology.
private struct RowAction: View {
    let symbol: String
    let label: String
    let help: String
    var tint: Color = .primary
    let action: () -> Void

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13))
            .foregroundStyle(tint)
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .help(help)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}


/// Shrink, spelled out: an icon alone read as one more of the row's controls,
/// and nobody went looking for a way to keep their files.
private struct ShrinkAction: View {
    /// In a narrow list the word goes, as the safety chip's does, so the
    /// item's name keeps the room. The tinted capsule still marks it.
    let compact: Bool
    let label: String
    let help: String
    let action: () -> Void

    var body: some View {
        Label(L("Shrink"), systemImage: "arrow.down.right.and.arrow.up.left")
            .labelStyle(ShrinkLabelStyle(compact: compact))
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color.accentColor.readable)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
            .fixedSize()
            .contentShape(Capsule())
            .onTapGesture(perform: action)
            .help(help)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

private struct ShrinkLabelStyle: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            if !compact { configuration.title }
        }
    }
}

/// Adds a named accessibility action only when the row can do it, so a row of
/// a file does not announce a breakdown it cannot show.
private struct RowAccessibilityAction: ViewModifier {
    let name: Text
    let action: (() -> Void)?

    func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: name, action)
        } else {
            content
        }
    }
}
