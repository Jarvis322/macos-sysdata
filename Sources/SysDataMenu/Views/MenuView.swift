import AppKit
import SwiftUI

struct MenuView: View {
    /// Where this panel is drawn. The menu bar popover has to be told its
    /// size; the window is resizable and keeps whatever size it is given.
    enum Presentation {
        case menuBar
        case window
    }

    var presentation: Presentation = .menuBar

    @Environment(ScanModel.self) private var model
    private var updates: UpdateCheck { model.updates }
    @FocusState private var filterIsFocused: Bool
    @State private var pendingDeletion: StorageItem?
    @State private var confirmsBatch = false
    @AppStorage(WindowClosePolicy.preferenceKey) private var quitOnClose = false
    /// What the last delete gave back, kept on screen for a few seconds.
    @State private var freedFlash: Int64?
    @State private var showsHistory = false
    @State private var warnsAboutLowSpace = LowSpaceAlert.isEnabled
    @State private var lowSpaceThreshold = LowSpaceAlert.threshold
    @State private var showsWeeklySummary = WeeklyDigest.isEnabled
    @State private var warnsAboutUnusualGrowth = GrowthAlert.isEnabled
    @State private var autoCleansSafeItems = AutoClean.isEnabled
    @State private var notificationsRefused = false
    @State private var showsPlan = false
    @State private var copiedPlan = false
    /// Whether the list is grouped by project rather than by category.
    @AppStorage("listsByProject") private var listsByProject = false
    /// The project an archive is being confirmed for; nil for any other batch.
    @State private var archivingProject: String?
    /// What was ticked before Archive replaced it with the project's items,
    /// so cancelling the archive gives the person their own batch back.
    @State private var selectionBeforeArchive: Set<String>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Whether the list's viewport is narrow enough to drop the safety chip's
    /// word. Stored as a boolean rather than raw width so resizing the window
    /// only rebuilds `MenuView` when crossing the 620pt threshold.
    @State private var isNarrowList = false

    /// The 460pt panel needs the compact chip even on a wide screen; a window
    /// needs it only when it is narrow enough to cut a long name. One decision
    /// for the list, rather than a second layout pass in every row.
    private var usesCompactBadges: Bool {
        presentation == .menuBar || isNarrowList
    }

    /// What the pending delete will actually do, whether it is one row or a
    /// whole selection.
    private var pendingItems: [StorageItem] {
        pendingDeletion.map { [$0] } ?? model.selectedItems
    }

    private var plannedOperations: [String] {
        pendingItems.flatMap(\.action.plan)
    }

    /// Puts the whole plan on the pasteboard, one operation per line, and says
    /// so for a moment: a copy that looks like nothing happened gets pressed
    /// twice.
    private func copyPlan() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(plannedOperations.joined(separator: "\n"), forType: .string)
        copiedPlan = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copiedPlan = false
        }
    }

    private var needsAdministrator: Bool {
        pendingItems.contains { $0.action.needsAdministrator }
    }

    private var asksForPassword: Bool { model.asksForPassword(pendingItems) }

    private static let fullDiskAccessPane = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    )!

    /// Asking LocalAuthentication opens a connection to its agent, which is
    /// not something to do while a row is being built. The answer cannot
    /// change without the Mac gaining or losing its owner authentication.
    private static let authenticationAvailable = DeleteAuthentication.isAvailable

    var body: some View {
        VStack(spacing: 0) {
            header
            // The filter narrows the list; there is no list to narrow while
            // the history is showing.
            if !showsHistory {
                filterField
            }
            Divider()
            // Cards rather than strips, inset like the overview under them,
            // so a notice reads as part of the window.
            if !model.hasFullDiskAccess {
                accessBanner
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            if let version = updates.newVersion {
                updateBanner(version)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            if model.isLowOnSpace, model.safeAutoBytes > 0, !model.isScanning {
                lowSpaceBanner
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
            if notificationsRefused {
                feedbackRow(
                    L("macOS is not allowing notifications from this app. Turn them on in System Settings > Notifications."),
                    symbol: "bell.slash", tint: .orange
                ) { notificationsRefused = false }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            if let failure = updates.installError {
                feedbackRow(failure, symbol: "exclamationmark.triangle.fill", tint: .orange) {
                    updates.installError = nil
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            if showsHistory {
                HistoryPanel(log: model.history, focus: model.growthFocus) {
                    model.keepsHistory = false
                    showsHistory = false
                }
            } else {
                content
            }
            Divider()
            FooterSection(
                model: model,
                presentation: presentation,
                listsByProject: listsByProject,
                isConfirming: isConfirming,
                onConfirmBatch: { confirmsBatch = true },
                onPendingDeletion: { pendingDeletion = $0 }
            )
        }
        .overlay { confirmationOverlay }
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: isConfirming)
        .modifier(PanelSize(presentation: presentation))
        .onChange(of: model.reclaimedBytes) { old, new in
            if new > old { freedFlash = new - old }
        }
        .task(id: freedFlash) {
            guard freedFlash != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            freedFlash = nil
        }
        .onChange(of: isConfirming) { _, shown in
            // The card says whether a password is coming; that depends on a
            // switch in System Settings.
            if shown { model.refreshRootHelper() }
        }
        .onChange(of: model.growthFocus) { _, focus in
            if focus != nil { showsHistory = true }
        }
        // However History is left — the menu, Forget everything, turning the
        // record off — the notification's question is answered. Left set, it
        // would head the next ordinary visit, and a second notification for
        // the same category would not change anything to open it again.
        .onChange(of: showsHistory) { _, shown in
            if !shown { model.growthFocus = nil }
        }
        .task {
            if !model.hasScanned, !model.isScanning { await model.scan() }
            await updates.checkIfDue()
        }
        // The panel and the window each hold their own copy of these, read
        // once. Re-reading on every showing keeps a switch flipped in one from
        // reading the old way in the other.
        .onAppear {
            model.refreshRootHelper()
            warnsAboutLowSpace = LowSpaceAlert.isEnabled
            lowSpaceThreshold = LowSpaceAlert.threshold
            showsWeeklySummary = WeeklyDigest.isEnabled
            warnsAboutUnusualGrowth = GrowthAlert.isEnabled
            autoCleansSafeItems = AutoClean.isEnabled
        }
    }

    /// Shown where the Full Disk Access banner goes: the one place in this
    /// window that is already understood as "something needs your attention".
    private func updateBanner(_ version: String) -> some View {
        NoticeCard(symbol: "arrow.down", tint: .accentColor, title: L("Version %@ is available.", version)) {
            if updates.isInstalling {
                ProgressView().controlSize(.small)
            } else if updates.newVersionImage != nil {
                Button(L("Update")) { Task { await updates.install() } }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                // No image on the release: nothing to install, so the release
                // page is the only honest offer.
                Button(L("Download")) { NSWorkspace.shared.open(updates.downloadURL) }
                    .controlSize(.small)
            }
        }
    }

    /// Shown when free space is under the warning threshold. The one place the
    /// app offers to act without a confirmation, because the set it frees is
    /// the safe subset — caches that regenerate, nothing that needs a password
    /// or a second thought.
    private var lowSpaceBanner: some View {
        NoticeCard(
            symbol: "externaldrive.fill.badge.exclamationmark", tint: .orange,
            title: L("Low on disk space"),
            message: L("%@ free · %@ of safe items can go now",
                       model.freeBytes.byteString, model.safeAutoBytes.byteString)
        ) {
            if model.pendingItemIDs.isEmpty {
                Button(L("Free %@", model.safeAutoBytes.byteString)) {
                    Task { await model.reclaimSafeNow() }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    // MARK: Confirmation

    private var isConfirming: Bool {
        pendingDeletion != nil || confirmsBatch
    }

    private var hasReviewItems: Bool {
        pendingItems.contains { $0.safety == .review && !$0.action.isManual }
    }

    static func deleteTitle(count: Int) -> String {
        count == 1 ? L("Delete 1 item") : L("Delete %lld items", count)
    }

    static func shrinkTitle(count: Int) -> String {
        count == 1 ? L("Shrink 1 item") : L("Shrink %lld items", count)
    }

    private var confirmationTitle: String {
        if let item = pendingDeletion { return L("Delete %@?", item.name) }
        if let project = archivingProject { return L("Archive %@?", project) }
        let count = model.selectedItems.count
        return count == 1 ? L("Delete 1 item?") : L("Delete %lld items?", count)
    }

    /// Runs what the card is asking about, after the Mac's own check when the
    /// person has asked for one. A cancelled check leaves the card open, so
    /// nothing is lost by trying again or pressing Cancel.
    private func confirmDeletion() {
        guard !model.isAuthenticating else { return }
        model.isAuthenticating = true
        // Read before the check, not after: whatever happens to the view while
        // the Mac's dialog is up, the delete is the one the card showed.
        let item = pendingDeletion
        let batch = pendingItems
        Task {
            let throughHelper = await model.canUseRootHelper()
            let authorized = await DeleteAuthentication.authorize(
                isRequired: model.requiresAuthenticationToDelete
                    && (throughHelper || !ScanModel.passwordGuardsWholeBatch(batch)),
                reason: L("Confirm the delete.")
            )
            model.isAuthenticating = false
            guard authorized else { return }
            selectionBeforeArchive = nil
            dismissConfirmation()
            if let item {
                await model.reclaim(item, throughHelper: throughHelper)
            } else {
                await model.reclaimSelected(throughHelper: throughHelper)
            }
        }
    }

    private func dismissConfirmation() {
        if let selection = selectionBeforeArchive {
            model.selectedIDs = selection
            selectionBeforeArchive = nil
        }
        pendingDeletion = nil
        confirmsBatch = false
        archivingProject = nil
        showsPlan = false
        copiedPlan = false
    }

    /// The list behind the card is dimmed and inert while the question is
    /// open; clicking it is the same as Cancel.
    @ViewBuilder
    private var confirmationOverlay: some View {
        if isConfirming {
            ZStack(alignment: .bottom) {
                Rectangle()
                    .fill(.black.opacity(0.4))
                    .ignoresSafeArea()
                    .onTapGesture { if !model.isAuthenticating { dismissConfirmation() } }
                    .accessibilityHidden(true)
                    .transition(.opacity)
                DeleteConfirmation(
                    title: confirmationTitle,
                    items: pendingItems,
                    message: pendingDeletion.flatMap { $0.safety == .review ? nil : confirmationMessage(for: $0) },
                    confirmTitle: pendingDeletion != nil ? L("Delete")
                        : archivingProject != nil ? L("Archive")
                        : Self.deleteTitle(count: model.selectedItems.count),
                    needsAdministrator: needsAdministrator,
                    asksForPassword: asksForPassword,
                    offersDestination: hasReviewItems,
                    deletesImmediately: Binding(
                        get: { model.deletesReviewItemsImmediately },
                        set: { model.deletesReviewItemsImmediately = $0 }
                    ),
                    showsPlan: $showsPlan,
                    plan: plannedOperations,
                    copiedPlan: copiedPlan,
                    isAuthenticating: model.isAuthenticating,
                    onCopyPlan: copyPlan,
                    onCancel: dismissConfirmation,
                    onConfirm: confirmDeletion
                )
                .padding(12)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    // MARK: Header

    /// The title and controls on one row, and the figures on a full-width
    /// line under them. The figures used to share the row with the controls;
    /// with the taller, wider buttons of the current macOS design they were
    /// squeezed onto three lines.
    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            headerTitleRow
            // Once there is a list, the overview under the filter carries
            // these figures; repeating them here was the noise that made the
            // header read as a spreadsheet row. Kept in its own view: it
            // reads the scan's live phase, and reading that here rebuilt the
            // whole list every time a probe finished.
            HeaderStatus(model: model)
        }
        .padding(.horizontal, presentation == .window ? 18 : 14)
        .padding(.vertical, presentation == .window ? 14 : 10)
        // In the window the title bar is transparent and empty, so the header
        // is the title: it needs the traffic lights' row above it.
        .padding(.top, presentation == .window ? 20 : 0)
    }

    private var headerTitleRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(L("System Data"))
                    .font(titleFont)
                if !model.visibleItems.isEmpty {
                    Text(model.measuredBytes.byteString)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(model.measuredBytes)))
                }
            }
            Spacer()
            HStack(spacing: 2) {
                if !model.isScanning, !model.visibleItems.isEmpty {
                    // Icon-only: spelling out "Size"/"Idle longest" here cost
                    // enough width to push the title onto two lines.
                    Menu {
                        Picker(L("Sort by"), selection: Binding(
                            get: { model.sortOrder },
                            set: { model.sortOrder = $0 }
                        )) {
                            ForEach(SortOrder.allCases) { order in
                                Text(order.title).tag(order)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: {
                        Label(L("Sort by"), systemImage: "arrow.up.arrow.down")
                            .labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .frame(width: 28, height: 28)
                    .help(L("Order rows by size, or by how long they have sat untouched"))

                    HeaderCollapseButton(model: model)
                }
                // Determinate while the probes run: the first scan on a full
                // disk is slow enough that a spinner alone cannot be told
                // apart from a hang. The ring around the button is that count,
                // read in the button's own body so a probe finishing does not
                // rebuild the list behind it.
                HeaderScanButton(model: model)
                settingsMenu
            }
        }
    }

    /// The window has room the popover does not, and a header that is also
    /// the title bar should read as one.
    private var titleFont: Font {
        presentation == .window ? .title3.weight(.semibold) : .headline
    }

    /// Shown once the list is long enough that finding a row by eye is work.
    @ViewBuilder
    private var filterField: some View {
        @Bindable var model = model
        if model.visibleItems.count >= 12 || !model.filterText.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(L("Filter"), text: $model.filterText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($filterIsFocused)
                    .onSubmit { filterIsFocused = false }
                if !model.filterText.isEmpty {
                    Button {
                        model.filterText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("Clear"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.4), in: Capsule())
            .overlay {
                Capsule().strokeBorder(Color.accentColor.opacity(filterIsFocused ? 0.6 : 0), lineWidth: 1.5)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: filterIsFocused)
            .padding(.horizontal, presentation == .window ? 18 : 14)
            .padding(.bottom, 8)
        }
    }

    // MARK: Full Disk Access

    private var accessBanner: some View {
        NoticeCard(
            symbol: "lock.shield.fill", tint: .orange,
            title: L("Grant Full Disk Access once"),
            message: L("One grant covers everything. Until then this scan leaves the protected places alone — app containers, Desktop, Documents, Music, Photos — rather than asking about them one app at a time, so what you see below is incomplete. Add System Data Unpacked in the settings pane, then reopen the app.")
        ) {
            Button(L("Open Settings")) {
                NSWorkspace.shared.open(Self.fullDiskAccessPane)
            }
            .controlSize(.small)
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if model.listedItems.isEmpty, !model.filterText.isEmpty || model.showsOnlyShrinkable {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(L("No item matches"))
                    .foregroundStyle(.secondary)
                Button(L("Clear")) {
                    model.filterText = ""
                    model.showsOnlyShrinkable = false
                }
                .controlSize(.small)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if model.visibleItems.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                if model.isScanning {
                    ProgressView()
                    Text(L("Measuring…"))
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "checkmark.circle")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(L("Nothing to reclaim"))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            VStack(spacing: 6) {
                OverviewCardSection(model: model, freedFlash: freedFlash)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                SpacePlanSection(model: model)
                if !model.isScanning, !listsByProject {
                    shrinkCard
                        .padding(.horizontal, 16)
                }
                ModeSwitch(byProject: $listsByProject)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                if listsByProject {
                    projectList
                } else {
                    list
                }
            }
        }
    }

    /// Points at Shrink, the alternative to deleting: it is offered on rows
    /// that start folded away, and a delete-only list does not invite anyone
    /// to look for a way to keep their files.
    @ViewBuilder
    private var shrinkCard: some View {
        let shrinkable = model.shrinkableItems
        if model.showsOnlyShrinkable {
            NoticeCard(
                symbol: "arrow.down.right.and.arrow.up.left", tint: .accentColor,
                title: L("Shrink without deleting"),
                message: L("Only what can be shrunk is listed. Tick rows and press Shrink below, or Shrink on one row. Nothing is deleted.")
            ) {
                Button(L("Show all")) { model.showsOnlyShrinkable = false }
                    .controlSize(.small)
            }
        } else if !shrinkable.isEmpty {
            let bytes = shrinkable.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) }
            NoticeCard(
                symbol: "arrow.down.right.and.arrow.up.left", tint: .accentColor,
                title: L("Shrink without deleting"),
                message: L("%@ here can be stored compressed, often at about half the size. Nothing is deleted.", bytes.byteString)
            ) {
                Button(L("Show")) { model.showsOnlyShrinkable = true }
                    .controlSize(.small)
            }
        }
    }

    /// A scroll view of stacked rows, not a `List`.
    ///
    /// On macOS a `List` is an NSTableView whose rows size themselves, and a
    /// row here can change height inside the table's own constraint pass — its
    /// detail wraps to the panel's width, and during a scan rows keep arriving
    /// while the person scrolls. On macOS 26.5 that sent the window into
    /// constraint pass after constraint pass until AppKit threw
    /// NSGenericException and the app quit (the report and stack are in #18).
    /// A stack has no table to fall into that loop.
    private var list: some View {
        // Read once per redraw rather than once per header: both walk the
        // history or every item.
        let growth = model.unusualGrowth
        let groups = model.categories
        let scale = groups.map(\.total).max() ?? 0
        return ScrollView {
            // Eager `VStack`, not `LazyVStack`: on macOS 26, a `LazyVStack` of
            // variable-height category cards (65pt collapsed vs ~2000pt open)
            // can enter a runaway `LazyLayoutViewCache.signalPrefetch()` /
            // `AllItemsPhaseMutation` RunLoop livelock at 100% main-thread CPU.
            // Every card header and row is pure SwiftUI with no AppKit
            // controls, and each card + row is isolated and `Equatable` so
            // scrolling, folding, and selection stay fast.
            VStack(alignment: .leading, spacing: 8) {
                ForEach(groups, id: \.category) { group in
                    CategoryCardView(
                        category: group.category,
                        items: group.items,
                        total: group.total,
                        scale: scale,
                        growth: growth[group.category],
                        idleProjectCount: group.category == .projects
                            ? group.items.count(where: { (model.idleDays(for: $0) ?? 0) >= ScanModel.idleProjectDays })
                            : 0,
                        usesCompactBadges: usesCompactBadges,
                        labelsShrink: model.showsOnlyShrinkable,
                        historyRevision: model.historyRevision,
                        rowFactsRevision: model.rowFactsRevision,
                        state: model.categoryState(for: group.category),
                        model: model,
                        onDelete: { pendingDeletion = $0 }
                    )
                    .equatable()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        let narrow = proxy.size.width > 0 && proxy.size.width < 620
                        if isNarrowList != narrow { isNarrowList = narrow }
                    }
                    .onChange(of: proxy.size.width) { _, width in
                        let narrow = width > 0 && width < 620
                        if isNarrowList != narrow { isNarrowList = narrow }
                    }
            }
        }
        .modifier(ClearHoverOnScroll())
    }

    /// Every project the scan found build output for, largest first. Each row
    /// is what one project costs across the disk; archiving one selects its
    /// items and goes through the same confirmation as any batch, commands
    /// shown.
    @ViewBuilder
    private var projectList: some View {
        let projects = model.projectFootprints
        if projects.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "folder")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text(model.isScanning ? L("Measuring…") : L("No project build output found"))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                // Eager `VStack` avoids macOS 26's `LazyLayoutViewCache`
                // prefetch livelock on variable-height cards inside a
                // scroll view.
                VStack(alignment: .leading, spacing: 8) {
                    projectSummary(projects)
                        .padding(.top, 6)
                        .padding(.bottom, 2)
                    ForEach(projects) { project in
                        ProjectRow(
                            project: project,
                            isBusy: project.items.contains { model.pendingItemIDs.contains($0.id) }
                        ) { archive(project) }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .listCard()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
        }
    }

    /// "31 projects · 18.2 GB · 9 idle 60+ days: 6.1 GB"
    private func projectSummary(_ projects: [ProjectFootprint]) -> some View {
        let total = projects.reduce(0) { $0 + $1.totalBytes }
        let idle = projects.filter { !$0.exists || ($0.idleDays ?? 0) >= ScanModel.idleProjectDays }
        let idleBytes = idle.reduce(0) { $0 + $1.totalBytes }
        var parts = [projects.count == 1
            ? L("1 project · %@", total.byteString)
            : L("%lld projects · %@", projects.count, total.byteString)]
        if !idle.isEmpty {
            parts.append(L("%lld idle %lld+ days: %@", idle.count, ScanModel.idleProjectDays, idleBytes.byteString))
        }
        return HStack(alignment: .firstTextBaseline) {
            Text(parts.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 8)
            Button {
                copyShareCard(projects)
            } label: {
                Label(L("Copy card"), systemImage: "square.and.arrow.up")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help(L("Copy an image of these totals to paste into a post. It names no project."))
        }
    }

    /// Puts the share card on the pasteboard, where every place people post
    /// takes an image from, and says so.
    private func copyShareCard(_ projects: [ProjectFootprint]) {
        guard let image = ProjectShareCard.image(for: projects) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        model.errorMessage = nil
        model.notice = L("Card copied. Paste it into a post.")
    }

    private func archive(_ project: ProjectFootprint) {
        pendingDeletion = nil
        selectionBeforeArchive = model.selectedIDs
        model.selectedIDs = Set(project.archivableItems.map(\.id))
        archivingProject = project.name
        confirmsBatch = true
    }

    /// Turns a notification-backed preference on only if macOS grants
    /// permission, so a switch never sits on above a notification that can
    /// never arrive. The switch reflects what was allowed, not what was asked.
    private func toggleWithNotification(_ wanted: Bool, enable: @escaping (Bool) -> Void) {
        guard wanted else { enable(false); return }
        Task {
            let granted = await LowSpaceAlert.requestPermission()
            enable(granted)
            if !granted { notificationsRefused = true }
        }
    }

    /// The preferences and history view.
    ///
    /// They used to be a row of switches along the bottom. A fourth did not
    /// fit: at this panel width the labels wrapped mid-word and pushed the
    /// title onto two lines. A menu holds them without competing with the
    /// list, which is what the panel is actually for.
    private var settingsMenu: some View {
        Menu {
            if model.keepsHistory {
                Button(showsHistory ? L("Back to the list") : L("History")) {
                    showsHistory.toggle()
                    if !showsHistory { model.growthFocus = nil }
                }
                .help(L("What grew, and what came back"))
            }
            if presentation == .menuBar {
                Button(L("Open in a window")) { MainWindow.shared.show() }
                    .help(L("The same panel, as a window you can resize and leave open"))
            }
            Divider()
            Toggle(L("Remember what changed"), isOn: Binding(
                get: { model.keepsHistory },
                set: { model.keepsHistory = $0; if !$0 { showsHistory = false } }
            ))
            .help(L("Keep a local record of each scan and deletion, so the list can show what changed"))
            Toggle(L("Move safe items to the Trash"), isOn: Binding(
                get: { model.movesSafeToTrash },
                set: { model.movesSafeToTrash = $0 }
            ))
            .help(L("Safe items are deleted outright because they regenerate. Turn this on to send them to the Trash instead, so a delete can be undone — until you empty it, it frees no space."))
            Toggle(L("Look for projects on external drives"), isOn: Binding(
                get: { model.scansExternalDrives },
                set: { wanted in
                    model.scansExternalDrives = wanted
                    Task { await model.scan() }
                }
            ))
            .help(L("Searches the Developer, Projects, Projeler, Code and dev folders of drives that are plugged in. Time Machine disks and network shares are never searched."))
            if Self.authenticationAvailable {
                Toggle(L("Ask for Touch ID before deleting"), isOn: Binding(
                    get: { model.requiresAuthenticationToDelete },
                    set: { wanted in
                        model.requiresAuthenticationToDelete = wanted
                        // The service is only ever used behind this check.
                        if !wanted { Task { await model.setRootHelper(false) } }
                    }
                ))
                .help(L("Asks for Touch ID, your Apple Watch or your Mac password before a delete you confirm here. The automatic weekly clean and Shortcuts run unattended and never ask."))
                if model.requiresAuthenticationToDelete {
                    Toggle(L("Use Touch ID instead of the administrator password"), isOn: Binding(
                        get: { model.rootHelper != .off },
                        set: { wanted in Task { await model.setRootHelper(wanted) } }
                    ))
                    .help(L("macOS's own password prompt does not take Touch ID. This adds a small background service that deletes items that need root after you approve with Touch ID. Folders macOS itself depends on are left out and still ask for the password. An administrator has to allow it once in System Settings."))
                    if model.rootHelper == .needsApproval {
                        Button(L("Allow it in System Settings…")) { RootHelper.openApproval() }
                    }
                }
            }
            Toggle(L("Warn when free space runs low"), isOn: Binding(
                get: { warnsAboutLowSpace },
                set: { wanted in
                    guard wanted else { LowSpaceAlert.isEnabled = false; warnsAboutLowSpace = false; return }
                    Task {
                        // The switch reflects what macOS allowed, not what was
                        // asked for: left on after a refusal it would promise
                        // a notification that can never arrive.
                        let granted = await LowSpaceAlert.requestPermission()
                        LowSpaceAlert.isEnabled = granted
                        warnsAboutLowSpace = granted
                        if !granted { notificationsRefused = true }
                    }
                }
            ))
            if warnsAboutLowSpace {
                Picker(L("Warn below"), selection: Binding(
                    get: { lowSpaceThreshold },
                    set: { lowSpaceThreshold = $0; LowSpaceAlert.threshold = $0 }
                )) {
                    ForEach(LowSpaceAlert.choices, id: \.self) { bytes in
                        Text(bytes.byteString).tag(bytes)
                    }
                }
            }
            Toggle(L("Weekly summary"), isOn: Binding(
                get: { showsWeeklySummary },
                set: { wanted in
                    toggleWithNotification(wanted) { granted in
                        WeeklyDigest.isEnabled = granted
                        showsWeeklySummary = granted
                    }
                }
            ))
            .help(L("Once a week, if System Data has grown, a notification says by how much and what grew most. Nothing leaves your Mac."))
            Toggle(L("Notify about unusual growth"), isOn: Binding(
                get: { warnsAboutUnusualGrowth },
                set: { wanted in
                    toggleWithNotification(wanted) { granted in
                        GrowthAlert.isEnabled = granted
                        warnsAboutUnusualGrowth = granted
                    }
                }
            ))
            .help(L("Once a day, alert you when a storage category has grown far beyond its recent size. Nothing leaves your Mac."))
            Toggle(L("Automatically free safe items"), isOn: Binding(
                get: { autoCleansSafeItems },
                set: { wanted in
                    toggleWithNotification(wanted) { granted in
                        AutoClean.isEnabled = granted
                        autoCleansSafeItems = granted
                    }
                }
            ))
            .help(L("Once a week, delete the items marked Safe — the caches that regenerate — and notify you what was freed. Never anything that needs review or a password."))
            Toggle(L("Shut down simulators at power off"), isOn: Binding(
                get: { model.shutsDownSimulatorsAtPowerOff },
                set: { model.shutsDownSimulatorsAtPowerOff = $0 }
            ))
            .help(L("Booted simulators ignore the quit request and hold the shutdown for 33 seconds. This shuts them down first."))
            Toggle(L("Check for updates"), isOn: Binding(
                get: { updates.isEnabled },
                set: { wanted in
                    updates.isEnabled = wanted
                    if wanted { Task { await updates.check() } }
                }
            ))
            .help(L("Asks GitHub once a day whether a newer version exists. It is the only request this app makes; leave it off and nothing leaves your Mac."))
            Toggle(L("Launch at login"), isOn: Binding(
                get: { model.launchesAtLogin },
                set: { model.setLaunchAtLogin($0) }
            ))
            Divider()
            Toggle(L("Show in menu bar"), isOn: Binding(
                get: { model.showsMenuBarIcon },
                set: { wanted in
                    guard wanted else {
                        // From the panel, the window opens first: the icon is
                        // the panel's anchor, and the switch waits for the
                        // panel to close. From the window there is nothing to
                        // wait for.
                        if presentation == .menuBar {
                            MainWindow.shared.openWindowLeavingTheMenuBar()
                            return
                        }
                        model.showsMenuBarIcon = false
                        MainWindow.shared.menuBarPreferenceChanged()
                        return
                    }
                    model.showsMenuBarIcon = true
                    MainWindow.shared.menuBarPreferenceChanged()
                }
            ))
            .help(L("With this off the app lives in its window, and opens from Applications or the Dock."))
            if model.showsMenuBarIcon {
                Picker(L("Menu bar shows"), selection: Binding(
                    get: { model.menuBarContent },
                    set: { model.menuBarContent = $0 }
                )) {
                    ForEach(MenuBarContent.allCases) { content in
                        Text(content.title).tag(content)
                    }
                }
            } else if presentation == .window {
                Toggle(L("Quit when closing the window"), isOn: $quitOnClose)
            }
        } label: {
            Label(L("Settings"), systemImage: "gearshape")
                .labelStyle(.iconOnly)
        }
        // On a disc, the one filled icon in the header: everything the app
        // can be told to do is behind it.
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 28, height: 28)
        .background(Circle().fill(.quaternary.opacity(0.45)))
        .help(L("History and settings"))
    }

    /// A notice after an action: what happened, and a way to dismiss it.
    ///
    /// Only as tall as its text. It used to sit in a scroll view capped at
    /// 96 points, and on macOS a scroll view takes all the height it is
    /// allowed, so a one-line "Moved to the Trash" held a box three times its
    /// size. The scroll view is kept for what needs it: a batch's failures,
    /// one per line, can run long.
    private func feedbackRow(_ message: String, symbol: String, tint: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            if message.count > 280 || message.split(whereSeparator: \.isNewline).count > 4 {
                ScrollView { feedbackText(message) }
                    .frame(height: 96)
            } else {
                feedbackText(message)
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel(L("Dismiss"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func feedbackText(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Confirmation copy

    private func confirmationMessage(for item: StorageItem) -> String {
        let size = item.sizeBytes.map { L("Frees about %@. ", $0.byteString) } ?? ""
        switch item.safety {
        case .safe:
            return size + L("This is regenerated automatically when needed.")
        case .review:
            return size + item.detail + " " + L("It goes to the Trash first.")
        case .manual:
            return item.detail
        }
    }

    private var batchMessage: String {
        let selected = model.selectedItems
        let review = selected.filter { $0.safety == .review }
        // Everything that will ask, not only the items whose action is a
        // privileged script: a plain delete of a root-owned path asks too,
        // because the reclaimer falls back to `rm -rf` as root rather than
        // failing.
        let privileged = selected.filter(\.action.needsAdministrator)
        // The scripts are folded into one prompt. A root-owned path is not.
        let asksMoreThanOnce = selected.contains { $0.action.asksForThePasswordSeparately }
        var lines = [L("Frees about %@. ", model.selectedBytes.byteString)]
        if !review.isEmpty {
            let names = review.prefix(4).map(\.name).joined(separator: ", ") + (review.count > 4 ? ", …" : "")
            lines.append(L("%lld marked Review go to the Trash: %@", review.count, names))
        }
        if privileged.count > 1 {
            lines.append(asksMoreThanOnce
                ? L("%lld items need root; the password may be asked more than once.", privileged.count)
                : L("%lld items need root; the password is asked once.", privileged.count))
        } else if privileged.count == 1 {
            lines.append(L("1 item needs root."))
        }
        return lines.joined(separator: "\n")
    }
}

/// The line under the title while a scan runs, or while there is no list.
/// Its own view so the live phase does not invalidate the list.
private struct HeaderStatus: View {
    let model: ScanModel

    var body: some View {
        if model.isScanning || model.visibleItems.isEmpty {
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .help(L("Free space on the startup disk."))
        }
    }

    private var subtitle: String {
        if model.isScanning, !model.phase.isEmpty {
            return model.phase
        }
        if model.visibleItems.isEmpty {
            return L("%@ free on disk", model.freeBytes.byteString)
        }
        return L("%@ safe to free now · %@ free on disk · %@ purgeable",
                 model.safeBytes.byteString, model.freeBytes.byteString, model.purgeableBytes.byteString)
    }
}

/// Rescan, with its progress read here rather than in the list's body.
private struct HeaderScanButton: View {
    let model: ScanModel

    var body: some View {
        ScanButton(
            isScanning: model.isScanning,
            progress: model.probesTotal > 0 && model.probesFinished < model.probesTotal
                ? Double(model.probesFinished) / Double(model.probesTotal) : nil
        ) {
            Task { await model.scan() }
        }
    }
}

/// Expand/collapse-all button in its own view so folding a category does not
/// invalidate `MenuView`'s top-level body.
private struct HeaderCollapseButton: View {
    let model: ScanModel

    var body: some View {
        let allCollapsed = model.areAllListedCategoriesCollapsed
        Button {
            if allCollapsed {
                model.expandAllCategories()
            } else {
                model.collapseAllCategories()
            }
        } label: {
            Label(
                allCollapsed ? L("Expand all") : L("Collapse all"),
                systemImage: allCollapsed
                    ? "rectangle.expand.vertical"
                    : "rectangle.compress.vertical"
            )
            .labelStyle(.iconOnly)
        }
        // Round, like every icon in the header: a row of icons
        // should not look like different kinds of thing.
        .buttonStyle(RoundIconButtonStyle())
        .accessibilityLabel(allCollapsed ? L("Expand all") : L("Collapse all"))
        .help(allCollapsed ? L("Expand all") : L("Collapse all"))
    }
}

/// The overview card in its own view with `.equatable()` on `DiskOverview` so
/// folding categories or ticking unrelated rows never re-evaluates Swift Charts.
private struct OverviewCardSection: View {
    let model: ScanModel
    let freedFlash: Int64?

    private var pulseText: String {
        let size = model.measuredBytes.byteString
        let free = model.freeBytes.byteString
        guard let change = model.weeklyChange else { return L("%@ System Data · %@ free", size, free) }
        let signed = change < 0 ? "−" + abs(change).byteString : "+" + change.byteString
        return L("%@ System Data · %@ free · %@ this week", size, free, signed)
    }

    var body: some View {
        DiskOverview(
            safe: model.bytes(.safe),
            review: model.bytes(.review),
            manual: model.bytes(.manual),
            free: model.freeBytes,
            capacity: model.capacityBytes,
            purgeable: model.purgeableBytes,
            pulse: pulseText,
            showsGrowthArrow: (model.weeklyChange ?? 0) >= WeeklyDigest.floor,
            allSafeSelected: model.everyListedSafeItemIsSelected,
            canSelectSafe: !model.isScanning && model.safeBytes > 0,
            onSelectSafe: { model.selectAllSafe() },
            onPlan: { model.planSpace(freeing: $0) },
            canPlan: !model.isScanning,
            justFreed: freedFlash,
            trend: model.keepsHistory ? model.history.scans.suffix(30).map(\.totalBytes) : [],
            animatesUpdates: !model.isScanning,
            isCompact: !model.areAllListedCategoriesCollapsed
        )
        .equatable()
    }
}

/// Space plan notice isolated from `MenuView.body` so selection changes do not
/// rebuild the whole window.
private struct SpacePlanSection: View {
    let model: ScanModel

    var body: some View {
        if let plan = model.activeSpacePlan {
            let reaches = plan.reachesTarget
            let detail: String = if plan.items.isEmpty {
                L("Nothing here can be freed by this app.")
            } else if !reaches {
                L("That is %@ short of %@.", plan.shortfall.byteString, plan.target.byteString)
                    + " " + L("Only the safe items are selected; the rest is yours to choose.")
            } else if plan.reviewCount == 0 {
                L("All of it is safe: it rebuilds on its own.")
            } else {
                L("%lld of them need a look first, longest untouched first.", plan.reviewCount)
            }
            NoticeCard(
                symbol: "target", tint: reaches ? .green : .orange,
                title: reaches
                    ? L("Plan to free %@", plan.target.byteString)
                    : L("Everything this app can free is %@", plan.available.byteString),
                message: plan.items.isEmpty
                    ? detail
                    : L("%lld items · %@", plan.items.count, plan.totalBytes.byteString) + "\n" + detail
            ) {
                Button(L("Clear")) { model.clearSelection() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 16)
        }
    }
}

/// One category card in its own view observing only its own `CategoryState`,
/// so folding or selecting inside one category never re-evaluates sibling
/// categories or unrelated rows. Conforms to `Equatable` so streaming scan
/// batches skip re-evaluating categories whose items did not change.
private struct CategoryCardView: View, Equatable {
    let category: StorageCategory
    let items: [StorageItem]
    let total: Int64
    let scale: Int64
    let growth: Int64?
    let idleProjectCount: Int
    let usesCompactBadges: Bool
    let labelsShrink: Bool
    let historyRevision: Int
    let rowFactsRevision: Int
    let state: ScanModel.CategoryState
    let model: ScanModel
    let onDelete: (StorageItem) -> Void

    nonisolated static func == (lhs: CategoryCardView, rhs: CategoryCardView) -> Bool {
        guard lhs.category == rhs.category,
              lhs.total == rhs.total,
              lhs.scale == rhs.scale,
              lhs.growth == rhs.growth,
              lhs.idleProjectCount == rhs.idleProjectCount,
              lhs.usesCompactBadges == rhs.usesCompactBadges,
              lhs.labelsShrink == rhs.labelsShrink,
              lhs.historyRevision == rhs.historyRevision,
              lhs.rowFactsRevision == rhs.rowFactsRevision,
              lhs.state === rhs.state
        else { return false }
        // Whole items, for the same reason as `ItemRow`: the rows' closures
        // capture them.
        return lhs.items == rhs.items
    }

    var body: some View {
        let isOpen = !state.isCollapsed
        CategoryCard { hover in
            VStack(alignment: .leading, spacing: 0) {
                CategoryHeaderView(
                    category: category,
                    hasSelectableItems: items.contains { !$0.action.isManual },
                    isUnmeasurable: items.allSatisfy { $0.sizeBytes == nil },
                    total: total,
                    idleProjectCount: idleProjectCount,
                    hover: hover,
                    state: state,
                    model: model
                )
                atlasRow
                    .padding(.top, 5)
                    .padding(.bottom, isOpen ? 8 : 0)
                if isOpen {
                    ForEach(items) { item in
                        Rectangle()
                            .fill(Color.primary.opacity(0.08))
                            .frame(height: 1)
                        ItemRowContainer(
                            item: item,
                            rowState: model.rowState(for: item.id),
                            idleDays: model.idleDays(for: item),
                            canExpand: model.canExpand(item),
                            canShrink: model.canShrink(item),
                            compactBadge: usesCompactBadges,
                            labelsShrink: labelsShrink,
                            change: model.change(since: item),
                            trend: model.series(for: item),
                            model: model,
                            onDelete: { onDelete(item) }
                        )
                        .padding(.vertical, 4)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
    }

    private var atlasRow: some View {
        var safe: Int64 = 0
        var review: Int64 = 0
        var manual: Int64 = 0
        for item in items {
            let b = item.sizeBytes ?? 0
            switch item.safety {
            case .safe: safe += b
            case .review: review += b
            case .manual: manual += b
            }
        }
        return HStack(spacing: 8) {
            AtlasBar(safe: safe, review: review, manual: manual, scale: scale)
                .equatable()
            if let growth {
                Text(verbatim: "+" + growth.byteString)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.orange)
                    .help(L("%@ grew %@ beyond its recent size.", category.title, growth.byteString))
            }
        }
        .padding(.leading, 67)
    }
}

/// Isolated row wrapper observing only this item's `RowState`, so toggling one
/// checkbox or reclaiming one item never re-evaluates sibling rows.
private struct ItemRowContainer: View {
    let item: StorageItem
    let rowState: ScanModel.RowState
    let idleDays: Int?
    let canExpand: Bool
    let canShrink: Bool
    let compactBadge: Bool
    let labelsShrink: Bool
    let change: Int64?
    let trend: [Int64]
    let model: ScanModel
    let onDelete: () -> Void

    var body: some View {
        ItemRow(
            item: item,
            idleDays: idleDays,
            canExpand: canExpand,
            compactBadge: compactBadge,
            change: change,
            trend: trend,
            isBusy: rowState.isBusy,
            isSelected: rowState.isSelected,
            onToggle: { isSelected in
                let rangeItems = model.categories
                    .filter { !model.collapsedCategories.contains($0.category) }
                    .flatMap { $0.items }
                    .filter { !$0.action.isManual }
                model.setSelection(
                    item,
                    selected: isSelected,
                    extendingRange: NSEvent.modifierFlags.contains(.shift),
                    selectableItems: rangeItems
                )
            },
            onDelete: onDelete,
            onHide: { model.hide(item) },
            canShrink: canShrink,
            onShrink: canShrink ? { Task { await model.shrink(item) } } : nil,
            labelsShrink: labelsShrink
        )
        .equatable()
    }
}

/// Isolated category header observing only its own `CategoryState`.
private struct CategoryHeaderView: View {
    let category: StorageCategory
    let hasSelectableItems: Bool
    let isUnmeasurable: Bool
    let total: Int64
    let idleProjectCount: Int
    let hover: CardHover?
    let state: ScanModel.CategoryState
    let model: ScanModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isCollapsed = state.isCollapsed
        let isSelected = state.isSelected
        let toggleCollapse = {
            if model.collapsedCategories.contains(category) {
                model.collapsedCategories.remove(category)
            } else {
                model.collapsedCategories.insert(category)
            }
        }
        HStack {
            // Plain-style buttons rather than `Toggle(.checkbox)` or bordered
            // buttons: those are `NSButton` platform views, whose updates fed
            // back into the hosting view's root graph inside the scroll view
            // on macOS 26 (#34). A plain button is drawn by SwiftUI and still
            // takes keyboard focus and reads as a button to VoiceOver.
            Button(action: toggleCollapse) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .frame(width: 10, height: 18)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isCollapsed)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                isCollapsed
                    ? L("Expand %@", category.title)
                    : L("Collapse %@", category.title)
            )

            Button {
                model.setSelection(category, selected: !isSelected)
            } label: {
                HStack(spacing: 6) {
                    CheckBoxGlyph(isChecked: isSelected, isDisabled: !hasSelectableItems)
                    HStack(spacing: 7) {
                        CategoryIcon(category: category, hover: hover)
                        Text(category.title)
                            .fontWeight(.semibold)
                    }
                    .opacity(hasSelectableItems ? 1 : 0.6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasSelectableItems)
            .accessibilityLabel(category.title)
            .accessibilityValue(isSelected ? L("Selected") : L("Not selected"))

            if category == .projects, idleProjectCount > 0 {
                Button(L("Idle %lld days: %lld", ScanModel.idleProjectDays, idleProjectCount)) {
                    model.selectIdleProjects()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(Color.accentColor)
                .help(L("Select the build folders of projects whose own files nobody has changed in this long. Each is recreated by its build or install command."))
            }
            Spacer()
            Text(isUnmeasurable ? "—" : total.byteString)
                .fontWeight(.semibold)
                .monospacedDigit()
                .foregroundStyle(isUnmeasurable ? .secondary : .primary)
                .contentTransition(.numericText(value: Double(total)))
        }
    }
}

/// Footer isolated from `MenuView.body` so selection counts and notices do not
/// invalidate the scrollable list above it.
private struct FooterSection: View {
    let model: ScanModel
    let presentation: MenuView.Presentation
    let listsByProject: Bool
    let isConfirming: Bool
    let onConfirmBatch: () -> Void
    let onPendingDeletion: (StorageItem) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let selected = model.selectedItems
        VStack(spacing: 6) {
            if let message = model.errorMessage {
                feedbackRow(message, symbol: "exclamationmark.triangle.fill", tint: .yellow) {
                    model.errorMessage = nil
                }
            } else if let message = model.notice {
                feedbackRow(message, symbol: model.offersSnapshotCleanup ? "exclamationmark.circle.fill" : "checkmark.circle.fill",
                            tint: model.offersSnapshotCleanup ? .orange : .green) {
                    model.notice = nil
                    model.offersSnapshotCleanup = false
                }
                if model.noticeOffersEmptyingTheTrash, let trash = model.trashItem {
                    Button(L("Empty the Trash…")) {
                        model.notice = nil
                        onPendingDeletion(trash)
                    }
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.offersSnapshotCleanup, let snapshots = model.snapshotItem {
                    Button(L("Delete local snapshots…")) {
                        model.notice = nil
                        model.offersSnapshotCleanup = false
                        onPendingDeletion(snapshots)
                    }
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !selected.isEmpty, !isConfirming {
                selectionTray(selectedCount: selected.count)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(spacing: 10) {
                if model.reclaimedBytes > 0 {
                    Label(L("Reclaimed this session: %@", model.reclaimedBytes.byteString),
                          systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(model.reclaimedBytes)))
                        .symbolEffect(.bounce, value: model.reclaimedBytes)
                }
                if model.hiddenCount > 0 {
                    Button(L("%lld hidden", model.hiddenCount)) {
                        model.unhideAll()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help(L("Show all"))
                }
                Spacer()
                authorBadge
                if presentation == .menuBar {
                    Button(L("Quit")) {
                        NSApplication.shared.terminate(nil)
                    }
                    .controlSize(.small)
                    .keyboardShortcut("q")
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8), value: selected.isEmpty)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .layoutPriority(1)
    }

    private func selectionTray(selectedCount: Int) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(model.selectedBytes.byteString)
                    .font(.title3.weight(.bold))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(model.selectedBytes)))
                if model.showsOnlyShrinkable {
                    // The size ticked, not the space it frees: compressed it
                    // keeps a part of it.
                    Text(L("selected · often about half after Shrink"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !listsByProject, model.selectedOffScreenCount > 0 {
                    Text(L("%lld not on screen", model.selectedOffScreenCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 8)
            Button(L("Deselect")) {
                model.clearSelection()
            }
            .buttonStyle(PanelButtonStyle(kind: .secondary, compact: true))
            .help(L("Untick the selected items. It deletes nothing."))
            // The list of what can be shrunk is ticked to be shrunk: a Delete
            // button there read as though Shrink deleted, and nobody pressed it.
            if model.showsOnlyShrinkable {
                Button {
                    Task { await model.shrinkSelected() }
                } label: {
                    Label(MenuView.shrinkTitle(count: model.selectedShrinkableItems.count),
                          systemImage: "arrow.down.right.and.arrow.up.left")
                        .monospacedDigit()
                }
                .buttonStyle(PanelButtonStyle(kind: .primary, compact: true))
                .disabled(!model.pendingItemIDs.isEmpty || model.selectedShrinkableItems.isEmpty)
                .help(L("Stores the ticked items compressed. Nothing is deleted."))
            } else {
                Button(role: .destructive) {
                    onConfirmBatch()
                } label: {
                    Label(MenuView.deleteTitle(count: selectedCount), systemImage: "trash.fill")
                        .monospacedDigit()
                }
                .buttonStyle(PanelButtonStyle(kind: .destructive, compact: true))
                .disabled(!model.pendingItemIDs.isEmpty)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background {
            let tint = model.showsOnlyShrinkable ? Color.accentColor : .red
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(tint.opacity(0.08))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(tint.opacity(0.25))
                }
        }
    }

    private func feedbackRow(_ message: String, symbol: String, tint: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            if message.count > 280 || message.split(whereSeparator: \.isNewline).count > 4 {
                ScrollView { feedbackText(message) }
                    .frame(height: 96)
            } else {
                feedbackText(message)
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .accessibilityLabel(L("Dismiss"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func feedbackText(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var authorBadge: some View {
        Link(destination: URL(string: "https://x.com/yigitech")!) {
            HStack(spacing: 4) {
                Text("𝕏")
                    .font(.caption.weight(.bold))
                Text("yigitech")
                    .font(.caption)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary, in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(L("Open x.com/yigitech"))
    }
}

/// Fixed for the popover, floored for the window.
private struct PanelSize: ViewModifier {
    let presentation: MenuView.Presentation

    func body(content: Content) -> some View {
        switch presentation {
        case .menuBar: content.frame(width: 460, height: 640)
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
