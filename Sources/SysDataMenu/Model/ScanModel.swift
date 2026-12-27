import Foundation
import WidgetKit
import WidgetSnapshot
import Observation
import RootHelperKit
import ServiceManagement

@MainActor
@Observable
final class ScanModel {
    /// Per-row observable selection and busy flags so ticking one checkbox or
    /// reclaiming one row only invalidates that row instead of the entire list.
    @MainActor
    @Observable
    final class RowState {
        var isSelected: Bool
        var isBusy: Bool

        init(isSelected: Bool, isBusy: Bool) {
            self.isSelected = isSelected
            self.isBusy = isBusy
        }
    }

    /// Per-category observable fold and header-selection flags so toggling one
    /// category never invalidates sibling category cards.
    @MainActor
    @Observable
    final class CategoryState {
        var isCollapsed: Bool
        var isSelected: Bool

        init(isCollapsed: Bool, isSelected: Bool) {
            self.isCollapsed = isCollapsed
            self.isSelected = isSelected
        }
    }

    private(set) var items: [StorageItem] = [] {
        didSet {
            visibleRevision += 1
            listRevision += 1
            syncCategorySelectionStates()
        }
    }
    private(set) var isScanning = false {
        didSet {
            if isScanning != oldValue { listRevision += 1 }
        }
    }
    private(set) var hasScanned = false
    private(set) var freeBytes: Int64 = DiskSize.freeSpace()
    private(set) var capacityBytes: Int64 = DiskSize.capacity()
    private(set) var reclaimedBytes: Int64 = 0
    /// Items being deleted or shrunk right now.
    private(set) var busyItemIDs: Set<String> = [] {
        didSet {
            guard busyItemIDs != oldValue else { return }
            syncRowBusyStates(previously: oldValue.union(_queuedItemIDs))
        }
    }
    /// Items in a delete still waiting for the one before it. Shown as busy,
    /// so a queued delete does not look like nothing happened, but kept apart
    /// from `busyItemIDs`, which a batch reads as "another delete has it".
    private(set) var queuedItemIDs: Set<String> = [] {
        didSet {
            guard queuedItemIDs != oldValue else { return }
            syncRowBusyStates(previously: _busyItemIDs.union(oldValue))
        }
    }
    /// How many queued batches hold each item, so one finishing does not
    /// clear an item another batch still waits to delete.
    @ObservationIgnored private var queuedCounts: [String: Int] = [:]

    /// Everything a row or button should show as in progress.
    var pendingItemIDs: Set<String> { busyItemIDs.union(queuedItemIDs) }

    // Closing a window must not interrupt a pending authorization or install,
    // even when that operation started in the other presentation.
    let updates = UpdateCheck()
    var isAuthenticating = false
    var hasPendingWorkOnClose: Bool {
        isAuthenticating || updates.isInstalling || !pendingItemIDs.isEmpty
    }

    /// Short description of what the scan is doing right now.
    private(set) var phase = ""
    /// How far through the probes the scan is. The window shows the count
    /// because the first scan on a full disk takes long enough that silence
    /// reads as a hang.
    private(set) var probesFinished = 0
    private(set) var probesTotal = 0
    private(set) var hasFullDiskAccess = ScanModel.checkFullDiskAccess()
    private(set) var launchesAtLogin = SMAppService.mainApp.status == .enabled
    /// The optional service that deletes root-owned items after Touch ID.
    private(set) var rootHelper = RootHelper.state
    var shutsDownSimulatorsAtPowerOff = PowerOffGuard.isEnabled {
        didSet { PowerOffGuard.isEnabled = shutsDownSimulatorsAtPowerOff }
    }
    private(set) var purgeableBytes: Int64 = DiskSize.purgeableSpace()
    private(set) var lastScan: Date?
    /// Items the user chose not to see again. Persisted; ids are path-based.
    private(set) var hiddenIDs: Set<String> {
        didSet {
            visibleRevision += 1
            listRevision += 1
            syncCategorySelectionStates()
        }
    }
    /// Answers about a row that need the disk: whether its folder can be
    /// expanded, whether it can be shrunk, and its precomputed age in days.
    /// Precomputed off the main thread during scans so SwiftUI body passes
    /// never issue filesystem syscalls or Calendar math while scrolling.
    @ObservationIgnored private var rowFacts: [String: RowFacts] = [:]
    @ObservationIgnored private var rowStates: [String: RowState] = [:]
    @ObservationIgnored private var categoryStates: [StorageCategory: CategoryState] = [:]
    @ObservationIgnored private var visibleRevision = 0
    @ObservationIgnored private var listRevision = 0
    @ObservationIgnored private var visibleCache: (
        revision: Int, items: [StorageItem],
        safe: Int64, review: Int64, manual: Int64, measured: Int64
    )?
    @ObservationIgnored private var listedCache: (
        revision: Int, items: [StorageItem],
        categories: [(category: StorageCategory, items: [StorageItem], total: Int64)],
        selectableByCategory: [StorageCategory: [String]],
        listedSafeIDs: Set<String>
    )?
    var selectedIDs: Set<String> = [] {
        // A plan ends the moment the selection stops being it. Checking only
        // at read time kept an empty plan ("nothing here can be freed") alive
        // whenever nothing was ticked, so its Clear button did nothing.
        didSet {
            guard selectedIDs != oldValue else { return }
            if let plan = spacePlan, selectedIDs != Set(plan.items.map(\.id)) { spacePlan = nil }
            syncRowSelectionStates(oldValue: oldValue)
            syncCategorySelectionStates()
        }
    }
    /// Narrows the list to matching items. The selection survives it: ticking
    /// "Select safe" and then typing a filter to untick two of them is the
    /// obvious way to use the two together, and dropping the selection on the
    /// first keystroke made that impossible.
    ///
    /// What the selection must never do is act on rows nobody can see, so the
    /// footer says how many of them the filter is hiding instead
    /// (`selectedHiddenByFilterCount`). The shift-click anchor is dropped,
    /// because the row it measures from may no longer be listed.
    var filterText = "" {
        didSet {
            guard filterText != oldValue else { return }
            selectionAnchorID = nil
            listRevision += 1
            syncCategorySelectionStates()
        }
    }
    /// Categories folded shut. It lives here rather than in the view because
    /// it decides the same thing the filter does — what is on screen — and the
    /// selection rules are written in terms of that.
    var collapsedCategories: Set<StorageCategory> = [] {
        didSet {
            guard collapsedCategories != oldValue else { return }
            selectionAnchorID = nil
            syncCategoryCollapsedStates(oldValue: oldValue)
        }
    }
    /// Narrows the list to the items Shrink is offered for. Shrink lives on
    /// the rows, and the rows start folded inside their categories, so
    /// without this the one way to keep files and still get space back was
    /// out of sight. Turning it on opens the categories that hold them.
    ///
    /// Rows ticked here are ticked to be shrunk, so the selection starts
    /// empty on the way in and on the way out: carried out, it would sit
    /// under a Delete button.
    var showsOnlyShrinkable = false {
        didSet {
            guard showsOnlyShrinkable != oldValue else { return }
            selectedIDs = []
            selectionAnchorID = nil
            listRevision += 1
            syncCategorySelectionStates()
            if showsOnlyShrinkable {
                collapsedCategories.subtract(shrinkableItems.map(\.category))
            }
        }
    }
    /// Where a shift-click measures its range from.
    private var selectionAnchorID: String?
    /// What previous scans and deletions recorded. Read once per scan rather
    /// than per row, because the list redraws far more often than it changes.
    private(set) var history = ScanHistory.load()
    /// Bumped whenever `history` is replaced, so the answers derived from it
    /// can be kept instead of walking the log again for every redraw.
    @ObservationIgnored private(set) var historyRevision = 0
    /// Bumped whenever the row facts are forgotten or replaced. Tracked, and
    /// read by every question answered from them: a Shrink that finds its
    /// folder already compressed changes nothing else a view observes, and
    /// its row and the "can be stored compressed" card stayed as they were.
    private(set) var rowFactsRevision = 0
    @ObservationIgnored private var growthCache: (revision: Int, value: [StorageCategory: Int64])?
    @ObservationIgnored private var weeklyChangeCache: (revision: Int, value: Int64?)?
    @ObservationIgnored private var itemChangeCache: (revision: Int, value: [String: Int64])?
    @ObservationIgnored private var itemSeriesCache: (revision: Int, value: [String: [Int64]])?
    /// Whether scans and deletions are written down at all. On by default:
    /// the app already knows everything the log holds, and without it the
    /// list cannot say anything about change. Turning it off deletes the file.
    var keepsHistory: Bool = UserDefaults.standard.object(forKey: ScanModel.historyKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(keepsHistory, forKey: Self.historyKey)
            if !keepsHistory {
                ScanHistory.forget()
                setHistory(ScanHistory.Log())
            }
        }
    }
    /// What the rows inside a category are ordered by. Size answers "what is
    /// big"; age answers "what is dead". Sorting by age and shift-clicking a
    /// range is how the untouched things get selected, which is safer than a
    /// button that ticks them all on the person's behalf.
    var sortOrder: SortOrder = SortOrder(rawValue: UserDefaults.standard.string(forKey: ScanModel.sortKey) ?? "") ?? .size {
        didSet {
            UserDefaults.standard.set(sortOrder.rawValue, forKey: Self.sortKey)
            if sortOrder != oldValue { listRevision += 1 }
        }
    }
    /// Whether the app puts an icon in the menu bar at all. With it off the
    /// app lives in its window, and the Dock is what reopens it.
    var showsMenuBarIcon: Bool = UserDefaults.standard.object(forKey: ScanModel.menuBarIconKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(showsMenuBarIcon, forKey: Self.menuBarIconKey) }
    }
    /// What the menu bar shows at rest.
    var menuBarContent: MenuBarContent = MenuBarContent(rawValue: UserDefaults.standard.string(forKey: ScanModel.menuBarKey) ?? "") ?? .systemData {
        didSet { UserDefaults.standard.set(menuBarContent.rawValue, forKey: Self.menuBarKey) }
    }
    /// Send Safe items to the Trash instead of deleting them outright, so a
    /// delete can be undone until the Trash is emptied. Off by default: Safe
    /// items regenerate, and trashing them frees no space until the Trash goes.
    var movesSafeToTrash: Bool = UserDefaults.standard.bool(forKey: ScanModel.safeToTrashKey) {
        didSet { UserDefaults.standard.set(movesSafeToTrash, forKey: Self.safeToTrashKey) }
    }
    /// Ask for Touch ID, an Apple Watch or the Mac's password before a delete
    /// confirmed in the window runs. Off by default.
    var requiresAuthenticationToDelete: Bool = UserDefaults.standard.bool(forKey: ScanModel.authenticationKey) {
        didSet { UserDefaults.standard.set(requiresAuthenticationToDelete, forKey: Self.authenticationKey) }
    }
    /// The category a growth notification was about, set when it is opened.
    /// The history view reads it to say which items made that category grow.
    var growthFocus: StorageCategory?
    /// Whether items marked Review are deleted outright instead of going to
    /// the Trash first. Chosen in the confirmation, where it is shown next to
    /// what it does, and remembered. Off by default: the Trash is the undo.
    var deletesReviewItemsImmediately: Bool = UserDefaults.standard.bool(forKey: ScanModel.reviewImmediatelyKey) {
        didSet { UserDefaults.standard.set(deletesReviewItemsImmediately, forKey: Self.reviewImmediatelyKey) }
    }
    /// Also look for projects on plugged-in drives. Off by default.
    var scansExternalDrives: Bool = UserDefaults.standard.bool(forKey: ExternalVolumes.preferenceKey) {
        didSet { UserDefaults.standard.set(scansExternalDrives, forKey: ExternalVolumes.preferenceKey) }
    }
    var errorMessage: String?
    /// Set when a delete gave back less than it removed and local snapshots
    /// are why. The notice explains it; this puts the way out next to it
    /// instead of leaving the person to find the row.
    var offersSnapshotCleanup = false
    /// Failures collected during one batch, shown together when it ends.
    @ObservationIgnored private var failures: [String] = []
    /// Whether anything in this batch was trashed rather than deleted. The
    /// Trash frees nothing until it is emptied, which the notice already says.
    @ObservationIgnored private var anythingWentToTheTrash = false
    /// Items deleted while a scan was still running, kept out of its results.
    @ObservationIgnored private var deletedDuringScan: Set<String> = []
    /// Sizes of items shrunk while a scan was still running. The scan may
    /// have measured them before, and its results would put the old size
    /// back on the list and into the history.
    @ObservationIgnored private var shrunkDuringScan: [String: Int64] = [:]
    /// Non-error feedback, such as "moved to the Trash".
    var notice: String?
    /// When each item was last shrunk, so the button does not come back
    /// until the folder has been written to since.
    private var shrunkDates: [String: Date] =
        (UserDefaults.standard.dictionary(forKey: ScanModel.shrunkKey) as? [String: Date]) ?? [:]

    /// False for the headless modes and the Shortcuts actions, which run a
    /// model of their own and must not overwrite what the widget shows.
    @ObservationIgnored private let scansAutomatically: Bool

    /// Where a scan's findings come from. Only tests replace it, so a scan can
    /// be driven with fixed results at chosen moments instead of walking the
    /// disk of whichever machine they run on.
    struct ScanSources: Sendable {
        var probes: [any StorageProbe]
        var catchAll: @Sendable (_ claimed: [URL]) -> any StorageProbe

        static let machine = ScanSources(probes: ProbeRegistry.all) { LargeFolderProbe(claimed: $0) }
    }

    @ObservationIgnored var scanSources = ScanSources.machine

    private static let hiddenKey = "hiddenItemIDs"
    private static let shrunkKey = "shrunkItemDates"
    private static let sortKey = "sortOrder"
    private static let historyKey = ScanHistory.enabledKey
    private static let menuBarKey = "menuBarContent"
    /// Read by the app scene too, which needs `@AppStorage` to notice the
    /// change: an app scene does not track this model the way a view does.
    static let menuBarIconKey = "showsMenuBarIcon"
    private static let safeToTrashKey = "movesSafeToTrash"
    private static let authenticationKey = "requiresAuthenticationToDelete"
    private static let reviewImmediatelyKey = "deletesReviewItemsImmediately"
    private static let rescanInterval: Duration = .seconds(24 * 60 * 60)

    /// `scansAutomatically` is off for the headless modes, which drive the
    /// scan themselves. `items` starts the model on a known list instead of
    /// whichever machine the tests happen to run on.
    init(scansAutomatically: Bool = true, items: [StorageItem] = []) {
        self.scansAutomatically = scansAutomatically
        self.items = items
        if !scansAutomatically, !items.isEmpty {
            hasScanned = true
        }
        hiddenIDs = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenKey) ?? [])
        if scansAutomatically {
            Task { await renewRootHelper() }
            // Before the first scan measures them as part of their folders.
            Task.detached(priority: .utility) { FolderCompression.removeLeftovers() }
            Task { await runBackgroundScans() }
        }
    }

    /// Scans on launch and once a day after that, so the menu bar total is
    /// meaningful without opening the window.
    private func runBackgroundScans() async {
        while !Task.isCancelled {
            await scan(quietly: true)
            // A scan the person started was already running, so this pass
            // found a list still being built. The clean waits for tomorrow
            // rather than act on part of the picture.
            if isScanning {
                try? await Task.sleep(for: Self.rescanInterval)
                continue
            }
            // These run only on the unattended scans, never on a Rescan the
            // person is watching: the weekly note, then the optional automatic
            // clean of the safe subset. Both are no-ops unless switched on.
            await WeeklyDigest.check(log: history)
            await GrowthAlert.check(log: history)
            // Not awaited: it waits in the delete queue behind whatever the
            // person started, and the next day's scan should not wait too.
            Task { await autoCleanIfDue() }
            try? await Task.sleep(for: Self.rescanInterval)
        }
    }

    /// Runs the opt-in weekly clean of the safe subset and says what it freed.
    /// Only Safe, password-free items — the same set the one-tap button uses —
    /// so nothing that needs review or a password is ever touched unattended.
    private func autoCleanIfDue() async {
        guard AutoClean.isDue() else { return }
        let items = safeAutoItems
        let before = DiskSize.freeSpace()
        AutoClean.markRun()
        guard !items.isEmpty else { return }
        await reclaim(items, unattended: true)
        let freed = max(DiskSize.freeSpace() - before, 0)
        await AutoClean.announce(freed: freed, count: items.count)
    }

    private func ensureVisibleSnapshot() -> (
        items: [StorageItem], safe: Int64, review: Int64, manual: Int64, measured: Int64
    ) {
        // Touch tracked properties so SwiftUI @Observable registers dependencies.
        let currentItems = items
        _ = hiddenIDs
        if let cache = visibleCache, cache.revision == visibleRevision {
            return (cache.items, cache.safe, cache.review, cache.manual, cache.measured)
        }
        var visible: [StorageItem] = []
        visible.reserveCapacity(currentItems.count)
        var safe: Int64 = 0
        var review: Int64 = 0
        var manual: Int64 = 0
        for item in currentItems where !isHidden(item) {
            visible.append(item)
            let bytes = item.sizeBytes ?? 0
            switch item.safety {
            case .safe: safe += bytes
            case .review: review += bytes
            case .manual: manual += bytes
            }
        }
        let measured = safe + review + manual
        visibleCache = (visibleRevision, visible, safe, review, manual, measured)
        return (visible, safe, review, manual, measured)
    }

    private func ensureListedSnapshot() -> (
        items: [StorageItem],
        categories: [(category: StorageCategory, items: [StorageItem], total: Int64)],
        selectableByCategory: [StorageCategory: [String]],
        listedSafeIDs: Set<String>
    ) {
        // Touch tracked inputs so SwiftUI @Observable tracks every dependency.
        let visible = ensureVisibleSnapshot().items
        let query = filterText
        let shrinkOnly = showsOnlyShrinkable
        let order = sortOrder
        let scanning = isScanning
        _ = order
        if let cache = listedCache, cache.revision == listRevision {
            return (cache.items, cache.categories, cache.selectableByCategory, cache.listedSafeIDs)
        }
        let listed: [StorageItem]
        if query.isEmpty && !shrinkOnly {
            listed = visible
        } else {
            listed = visible.filter {
                $0.matches(filter: query) && (!shrinkOnly || canShrink($0))
            }
        }
        var buckets: [StorageCategory: [StorageItem]] = [:]
        var selectableByCategory: [StorageCategory: [String]] = [:]
        var listedSafeIDs: Set<String> = []
        for item in listed {
            buckets[item.category, default: []].append(item)
            if !item.action.isManual {
                selectableByCategory[item.category, default: []].append(item.id)
                if item.safety == .safe {
                    listedSafeIDs.insert(item.id)
                }
            }
        }
        var groups: [(category: StorageCategory, items: [StorageItem], total: Int64)] = []
        groups.reserveCapacity(buckets.count)
        for category in StorageCategory.allCases {
            guard let members = buckets[category], !members.isEmpty else { continue }
            let total = members.reduce(Int64(0)) { $0 + ($1.sizeBytes ?? 0) }
            groups.append((category, sorted(members), total))
        }
        if !scanning {
            groups = groups.enumerated()
                .sorted { $0.element.total != $1.element.total ? $0.element.total > $1.element.total : $0.offset < $1.offset }
                .map(\.element)
        }
        listedCache = (listRevision, listed, groups, selectableByCategory, listedSafeIDs)
        return (listed, groups, selectableByCategory, listedSafeIDs)
    }

    func rowState(for id: String) -> RowState {
        if let existing = rowStates[id] { return existing }
        let state = RowState(
            isSelected: _selectedIDs.contains(id),
            isBusy: _busyItemIDs.contains(id) || _queuedItemIDs.contains(id)
        )
        rowStates[id] = state
        return state
    }

    func categoryState(for category: StorageCategory) -> CategoryState {
        if let existing = categoryStates[category] { return existing }
        let ids = untrackedSelectableByCategory()[category] ?? []
        let state = CategoryState(
            isCollapsed: _collapsedCategories.contains(category),
            isSelected: !ids.isEmpty && ids.allSatisfy(_selectedIDs.contains)
        )
        categoryStates[category] = state
        return state
    }

    private func syncRowSelectionStates(oldValue: Set<String>) {
        guard !rowStates.isEmpty else { return }
        for id in _selectedIDs where !oldValue.contains(id) {
            if let state = rowStates[id], !state.isSelected { state.isSelected = true }
        }
        for id in oldValue where !_selectedIDs.contains(id) {
            if let state = rowStates[id], state.isSelected { state.isSelected = false }
        }
    }

    private func syncRowBusyStates(previously oldValue: Set<String>) {
        guard !rowStates.isEmpty else { return }
        let now = _busyItemIDs.union(_queuedItemIDs)
        for id in now where !oldValue.contains(id) {
            if let state = rowStates[id], !state.isBusy { state.isBusy = true }
        }
        for id in oldValue where !now.contains(id) {
            if let state = rowStates[id], state.isBusy { state.isBusy = false }
        }
    }

    private func syncCategoryCollapsedStates(oldValue: Set<StorageCategory>) {
        guard !categoryStates.isEmpty else { return }
        for cat in _collapsedCategories where !oldValue.contains(cat) {
            if let state = categoryStates[cat], !state.isCollapsed { state.isCollapsed = true }
        }
        for cat in oldValue where !_collapsedCategories.contains(cat) {
            if let state = categoryStates[cat], state.isCollapsed { state.isCollapsed = false }
        }
    }

    private func syncCategorySelectionStates() {
        guard !categoryStates.isEmpty else { return }
        let selectable = untrackedSelectableByCategory()
        for (category, state) in categoryStates {
            let ids = selectable[category] ?? []
            let selected = !ids.isEmpty && ids.allSatisfy(_selectedIDs.contains)
            if state.isSelected != selected { state.isSelected = selected }
        }
    }

    /// Computes selectable item IDs per category without touching tracked
    /// `@Observable` properties so callers inside `categoryState(for:)` or
    /// `didSet` do not subscribe views to whole-model mutations.
    private func untrackedSelectableByCategory() -> [StorageCategory: [String]] {
        if let cache = listedCache, cache.revision == listRevision {
            return cache.selectableByCategory
        }
        let query = _filterText
        let shrinkOnly = _showsOnlyShrinkable
        var map: [StorageCategory: [String]] = [:]
        for item in _items {
            if _hiddenIDs.contains(item.id) || item.hiddenWith.map(_hiddenIDs.contains) == true {
                continue
            }
            if !query.isEmpty, !item.matches(filter: query) { continue }
            if shrinkOnly, !facts(for: item).canShrink { continue }
            if !item.action.isManual {
                map[item.category, default: []].append(item.id)
            }
        }
        return map
    }

    var visibleItems: [StorageItem] {
        ensureVisibleSnapshot().items
    }

    private func isHidden(_ item: StorageItem) -> Bool {
        hiddenIDs.contains(item.id) || item.hiddenWith.map(hiddenIDs.contains) == true
    }

    var hiddenCount: Int {
        items.count - visibleItems.count
    }

    /// What the list shows: visible items narrowed by the filter. The totals
    /// in the header and the menu bar stay on `visibleItems`, because they
    /// answer "how much System Data is there", not "what am I looking at".
    var listedItems: [StorageItem] {
        ensureListedSnapshot().items
    }

    /// The visible items Shrink is offered for, largest first.
    var shrinkableItems: [StorageItem] {
        visibleItems.filter(canShrink).sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }

    /// What the person can actually see: listed, and not inside a category
    /// they have folded shut. Every selection rule is written against this,
    /// because a fold and a filter do the same thing to a row.
    var onScreenItems: [StorageItem] {
        listedItems.filter { !collapsedCategories.contains($0.category) }
    }

    func hide(_ item: StorageItem) {
        hiddenIDs.insert(item.id)
        // Rows hidden along with it (a model store's models) leave the
        // selection too, or they come back ticked and join the next batch.
        let nowHidden = Set(items.filter(isHidden).map(\.id))
        selectedIDs.subtract(nowHidden)
        if let anchor = selectionAnchorID, nowHidden.contains(anchor) { selectionAnchorID = nil }
        UserDefaults.standard.set(Array(hiddenIDs).sorted(), forKey: Self.hiddenKey)
        publishToWidget()
    }

    func unhideAll() {
        hiddenIDs = []
        UserDefaults.standard.removeObject(forKey: Self.hiddenKey)
        publishToWidget()
    }

    /// Registers or removes the app as a login item. macOS quits the app when
    /// Full Disk Access is granted, so coming back on login is worth having.
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = L("Launch at login: %@", error.localizedDescription)
        }
        launchesAtLogin = SMAppService.mainApp.status == .enabled
    }

    /// Turns the background service on or off. On still needs an
    /// administrator to allow it in System Settings, which opens for that.
    func setRootHelper(_ enabled: Bool) async {
        do {
            if enabled {
                try RootHelper.register()
            } else {
                try await RootHelper.unregister()
            }
        } catch {
            errorMessage = L("Touch ID for protected items: %@", error.localizedDescription)
        }
        refreshRootHelper()
        if enabled, rootHelper == .needsApproval {
            notice = L("Allow System Data Unpacked under Login Items & Extensions in System Settings. Until then, macOS asks for your password.")
            RootHelper.openApproval()
        }
    }

    /// The approval is given and taken back in System Settings, so the state
    /// is read again whenever it is about to be shown or used.
    func refreshRootHelper() {
        let state = RootHelper.state
        if rootHelper != state { rootHelper = state }
    }

    private func renewRootHelper() async {
        do {
            try await RootHelper.renewAfterUpdate()
        } catch {
            errorMessage = L("Touch ID for protected items: %@", error.localizedDescription)
        }
        refreshRootHelper()
    }

    /// Whether deleting these will bring up macOS's password prompt.
    func asksForPassword(_ items: [StorageItem]) -> Bool {
        Self.asksForPassword(items, helperIsOn: requiresAuthenticationToDelete && rootHelper == .on)
    }

    nonisolated static func asksForPassword(_ items: [StorageItem], helperIsOn: Bool) -> Bool {
        let policy = RootDeletionPolicy(user: getuid())
        return items.contains {
            helperIsOn ? $0.action.asksForPasswordDespiteHelper(policy) : $0.action.needsAdministrator
        }
    }

    /// Whether a batch can go through the service: Touch ID is on and
    /// possible, and the service answers. Not limited to batches known to
    /// need root, because a root-owned file deep in a folder is only found
    /// while deleting it.
    func canUseRootHelper() async -> Bool {
        guard requiresAuthenticationToDelete, DeleteAuthentication.isAvailable else { return false }
        refreshRootHelper()
        return await RootHelper.isReady()
    }

    var measuredBytes: Int64 {
        ensureVisibleSnapshot().measured
    }

    /// What can be freed right now without losing anything.
    var safeBytes: Int64 {
        ensureVisibleSnapshot().safe
    }

    /// The listed items' total for one safety level, for the overview bar.
    func bytes(_ safety: Safety) -> Int64 {
        let snap = ensureVisibleSnapshot()
        switch safety {
        case .safe: return snap.safe
        case .review: return snap.review
        case .manual: return snap.manual
        }
    }

    var selectedItems: [StorageItem] {
        visibleItems.filter { selectedIDs.contains($0.id) }
    }

    /// The ticked rows Shrink is offered for: what the Shrink button acts on
    /// while the list shows only those.
    var selectedShrinkableItems: [StorageItem] {
        selectedItems.filter(canShrink)
    }

    var selectedBytes: Int64 {
        selectedItems.reduce(0) { $0 + ($1.sizeBytes ?? 0) }
    }

    /// The items that are safe to free without a question: regenerated
    /// automatically, and deletable without an administrator password. This is
    /// the only set the app ever acts on for the person — the one-tap "free
    /// safe items" button and the optional weekly auto-clean — because it is
    /// the set where a mistake costs nothing but a rebuild.
    ///
    /// The Trash is left out even though emptying it is marked Safe: it holds
    /// what this app moved there so a delete could be undone. So is anything
    /// that shuts simulators down, which would stop a run or a UI test.
    var safeAutoItems: [StorageItem] {
        visibleItems.filter {
            $0.safety == .safe && $0.category != .trash
                && !$0.action.isManual && !$0.action.needsAdministrator && !$0.action.shutsDownSimulators
        }
    }

    var safeAutoBytes: Int64 {
        safeAutoItems.reduce(0) { $0 + ($1.sizeBytes ?? 0) }
    }

    /// Whether free space is under the warning threshold, so the window can
    /// offer to act rather than leaving the person to hunt for what to delete.
    var isLowOnSpace: Bool {
        LowSpaceAlert.isEnabled && freeBytes < LowSpaceAlert.threshold
    }

    /// This item's size across the recent scans that knew it, oldest to newest,
    /// for the row's sparkline. Fewer than two points is not a trend.
    func series(for item: StorageItem) -> [Int64] {
        _ = history
        if let cache = itemSeriesCache, cache.revision == historyRevision {
            return cache.value[item.id] ?? []
        }
        var map: [String: [Int64]] = [:]
        for scan in history.scans.suffix(12) {
            for (id, bytes) in scan.sizes {
                map[id, default: []].append(bytes)
            }
        }
        itemSeriesCache = (historyRevision, map)
        return map[item.id] ?? []
    }

    /// Full Disk Access is the one grant that covers every folder the scan
    /// touches. ~/Library/Safari is TCC-protected, so listing it only works
    /// once the grant exists.
    static func checkFullDiskAccess() -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: URL.home("Library/Safari").path)) != nil
    }

    func refreshAccess() {
        hasFullDiskAccess = Self.checkFullDiskAccess()
    }

    func setSelection(
        _ item: StorageItem,
        selected: Bool,
        extendingRange: Bool,
        selectableItems: [StorageItem]
    ) {
        guard !item.action.isManual else { return }

        if extendingRange,
           let anchorID = selectionAnchorID,
           let anchorIndex = selectableItems.firstIndex(where: { $0.id == anchorID }),
           let itemIndex = selectableItems.firstIndex(where: { $0.id == item.id }) {
            let bounds = min(anchorIndex, itemIndex)...max(anchorIndex, itemIndex)
            let rangeIDs = Set(selectableItems[bounds].map(\.id))
            if selected {
                selectedIDs.formUnion(rangeIDs)
            } else {
                selectedIDs.subtract(rangeIDs)
            }
            return
        }

        if selected { selectedIDs.insert(item.id) }
        else { selectedIDs.remove(item.id) }
        selectionAnchorID = item.id
    }

    /// The header checkbox reads and writes the rows under that header, which
    /// is `listedItems` and not `visibleItems`: a filtered-out row is not
    /// under the header, and ticking it would put it in the next batch delete
    /// unseen.
    func isCategorySelected(_ category: StorageCategory) -> Bool {
        let selectableIDs = ensureListedSnapshot().selectableByCategory[category] ?? []
        return !selectableIDs.isEmpty && selectableIDs.allSatisfy(selectedIDs.contains)
    }

    func categoryHasSelectableItems(_ category: StorageCategory) -> Bool {
        !(ensureListedSnapshot().selectableByCategory[category] ?? []).isEmpty
    }

    func setSelection(_ category: StorageCategory, selected: Bool) {
        let ids = Set(ensureListedSnapshot().selectableByCategory[category] ?? [])
        if selected { selectedIDs.formUnion(ids) }
        else { selectedIDs.subtract(ids) }
        selectionAnchorID = nil
    }

    /// Ticks every listed Safe row, revealing the categories that contain
    /// them. A person should never have to hunt through folded sections for a
    /// selection the app just made. A second press undoes that selection.
    ///
    /// It only ever adds to or removes from what is listed: rows the filter is
    /// hiding are neither ticked behind the person's back nor dropped from a
    /// selection they made before they started typing.
    /// How long a project has to sit untouched before its build folders are
    /// offered as a group.
    static let idleProjectDays = 60

    /// Build folders of projects nobody has changed in two months. Dated by
    /// the project's own files, so a codebase edited daily whose
    /// node_modules is old does not qualify.
    /// The listed items that belong to a project, grouped by project, for
    /// the Projects view. The filter narrows it by project name.
    var projectFootprints: [ProjectFootprint] {
        let all = ProjectFootprint.group(
            visibleItems,
            changes: ScanHistory.itemChanges(overPastDays: 7, in: history)
        )
        let query = filterText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    /// Aged by the row facts, the same answer the header's count and the
    /// rows' badges give. The live age moves on in a window left open for
    /// days, and the button then ticked rows its own count left out.
    var idleProjectItems: [StorageItem] {
        listedItems.filter { $0.category == .projects && (idleDays(for: $0) ?? 0) >= Self.idleProjectDays }
    }

    /// Ticks the idle projects' build folders, or unticks them when they
    /// already all are — the same toggle Select safe is.
    func selectIdleProjects() {
        let ids = Set(idleProjectItems.map(\.id))
        guard !ids.isEmpty else { return }
        if ids.isSubset(of: selectedIDs) {
            selectedIDs.subtract(ids)
        } else {
            selectedIDs.formUnion(ids)
            collapsedCategories.remove(.projects)
        }
        selectionAnchorID = nil
    }

    func selectAllSafe() {
        let listedSafeItems = listedItems.filter { $0.safety == .safe && !$0.action.isManual }
        let listedSafeIDs = Set(listedSafeItems.map(\.id))
        guard !listedSafeIDs.isEmpty else { return }
        if listedSafeIDs.isSubset(of: selectedIDs) {
            selectedIDs.subtract(listedSafeIDs)
        } else {
            selectedIDs.formUnion(listedSafeIDs)
            collapsedCategories.subtract(Set(listedSafeItems.map(\.category)))
        }
        selectionAnchorID = nil
    }

    /// True when another press of "Select safe" would untick rather than tick.
    var everyListedSafeItemIsSelected: Bool {
        let listedSafeIDs = ensureListedSnapshot().listedSafeIDs
        return !listedSafeIDs.isEmpty && listedSafeIDs.isSubset(of: selectedIDs)
    }

    /// Folds every category, including categories that a scan has not yielded
    /// yet. That keeps the default folded state intact while results stream in.
    func collapseAllCategories() {
        collapsedCategories = Set(StorageCategory.allCases)
    }

    func expandAllCategories() {
        collapsedCategories = []
    }

    var areAllListedCategoriesCollapsed: Bool {
        // Asked on every redraw, from the header. Grouping and sorting every
        // category to answer a question about the items alone was work the
        // header did not need.
        let listed = listedItems
        return !listed.isEmpty && listed.allSatisfy { collapsedCategories.contains($0.category) }
    }

    /// Selected rows that are not on screen, whether a filter or a folded
    /// category took them off it. They are still in the batch, so the footer
    /// has to say so: a delete that reaches further than the window is the one
    /// thing neither control may make possible quietly.
    var selectedOffScreenCount: Int {
        let onScreenIDs = Set(onScreenItems.map(\.id))
        return selectedItems.filter { !onScreenIDs.contains($0.id) }.count
    }

    func clearSelection() {
        spacePlan = nil
        selectedIDs = []
        selectionAnchorID = nil
    }

    /// The last plan "Free up…" built.
    private var spacePlan: SpacePlan?

    /// The plan, for as long as the selection is still exactly it. Ticking a
    /// row, unticking one, or deleting the batch ends it without anything
    /// having to remember to.
    var activeSpacePlan: SpacePlan? {
        guard let plan = spacePlan, selectedIDs == Set(plan.items.map(\.id)) else { return nil }
        return plan
    }

    /// Selects the least worrying items that add up to `target`, unfolding
    /// the groups they are in so the choice can be read. Deleting them still
    /// goes through the usual confirmation, with every command shown.
    func planSpace(freeing target: Int64) {
        let plan = SpacePlan.build(freeing: target, from: visibleItems.filter { !busyItemIDs.contains($0.id) })
        spacePlan = plan
        selectedIDs = Set(plan.items.map(\.id))
        collapsedCategories.subtract(plan.items.map(\.category))
        selectionAnchorID = nil
    }

    /// Categories, largest first once the scan has finished. While results are
    /// still arriving they keep their fixed order, so headers do not jump
    /// around under the pointer as totals change.
    var categories: [(category: StorageCategory, items: [StorageItem], total: Int64)] {
        ensureListedSnapshot().categories
    }

    /// Categories that have grown well past their recent size, and by how much.
    /// The same test the growth notification uses, so the list and the
    /// notification never disagree about what is unusual.
    var unusualGrowth: [StorageCategory: Int64] {
        _ = history
        if let growthCache, growthCache.revision == historyRevision { return growthCache.value }
        let value = Dictionary(uniqueKeysWithValues: ScanHistory.unusualCategoryGrowth(in: history).map {
            ($0.category, $0.growthBytes)
        })
        growthCache = (historyRevision, value)
        return value
    }

    /// How much System Data changed since a scan about a week old, or nil when
    /// the history does not reach back that far.
    var weeklyChange: Int64? {
        _ = history
        if let weeklyChangeCache, weeklyChangeCache.revision == historyRevision {
            return weeklyChangeCache.value
        }
        let value = ScanHistory.totalChange(overPastDays: 7, in: history)?.delta
        weeklyChangeCache = (historyRevision, value)
        return value
    }

    /// Replaces the log and drops the answers derived from the old one in the
    /// same step, so a view can never read the new log with the old growth.
    private func setHistory(_ log: ScanHistory.Log) {
        history = log
        historyRevision += 1
    }

    private func sorted(_ items: [StorageItem]) -> [StorageItem] {
        switch sortOrder {
        case .size:
            items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
        case .age:
            // Items with no date are not "new": they are things this app did
            // not measure a folder for, such as a Docker estimate. They sort
            // last rather than claiming an age they do not have.
            items.sorted {
                switch ($0.lastModified, $1.lastModified) {
                case let (left?, right?): left < right
                case (nil, _?): false
                case (_?, nil): true
                case (nil, nil): ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0)
                }
            }
        }
    }

    /// `quietly` is for the daily scan nobody asked for. Once there is a list,
    /// it keeps showing it — with the person's selection and filter — and
    /// swaps in the new one when the scan is done. Emptying the window and
    /// filling it again row by row, with the filter cleared, looked like the
    /// app had quit and started over.
    func scan(quietly: Bool = false) async {
        guard !isScanning else { return }
        let keepsList = quietly && hasScanned
        isScanning = true
        if !keepsList {
            // The previous scan's sizes and folders are about to be replaced.
            // A list kept on screen keeps them: its rows still show the old
            // items until `show` swaps in the new ones with their own facts.
            forgetRowFacts()
            errorMessage = nil
            selectedIDs = []
            filterText = ""
            showsOnlyShrinkable = false
            selectionAnchorID = nil
        }
        // Folded on the first scan only. Folding on every scan would close
        // whatever the person had opened each time the daily background scan
        // ran with the window up.
        if !hasScanned { collapseAllCategories() }
        refreshAccess()
        phase = L("Measuring known locations…")
        defer {
            isScanning = false
            hasScanned = true
            phase = ""
        }

        let probes = scanSources.probes
        probesFinished = 0
        probesTotal = probes.count
        if !keepsList { items = [] }
        deletedDuringScan = []
        shrunkDuringScan = [:]

        await ScanCache.shared.withActiveScan {
            // Each probe's findings land as they arrive rather than all at the
            // end. The scan takes a while on a full disk, and a window that stays
            // empty until every probe has finished cannot be told apart from one
            // that has hung.
            var results: [StorageItem] = []
            // Results still arrive as they are measured, but the list is rebuilt
            // at most four times a second. One rebuild per probe, twenty-three of
            // them close together, was enough to make scrolling during the first
            // scan stutter even on an idle machine.
            var lastListPublish = Date.distantPast
            await withTaskGroup(of: [StorageItem].self) { group in
                for probe in probes {
                    group.addTask { await probe.probe() }
                }
                for await batch in group {
                    results += batch
                    if !keepsList {
                        let now = Date()
                        if now.timeIntervalSince(lastListPublish) >= 0.3 {
                            await show(results, replacingFacts: false)
                            lastListPublish = now
                        }
                    }
                    probesFinished += 1
                    phase = L("Measuring… %lld of %lld places", probesFinished, probesTotal)
                }
            }
            // Whatever arrived after the last publish, before the catch-all runs.
            if !keepsList {
                await show(results, replacingFacts: false)
            }

            freeBytes = DiskSize.freeSpace()
            capacityBytes = DiskSize.capacity()
            purgeableBytes = DiskSize.purgeableSpace()

            // The catch-all pass needs to know what is already explained, so it
            // runs after everything else and streams in as a second update.
            phase = L("Looking for anything else over 500 MB…")
            results = ProbeRegistry.withoutOverlaps(results)
            let claimed = results.flatMap(\.claimedURLs)
            await show(results + (await scanSources.catchAll(claimed).probe()), replacingFacts: true)
            let activeIDs = Set(items.map(\.id))
            rowStates = rowStates.filter { activeIDs.contains($0.key) }
            if keepsList {
                // Only what still exists stays selected.
                selectedIDs.formIntersection(activeIDs)
                if let anchor = selectionAnchorID, !selectedIDs.contains(anchor) { selectionAnchorID = nil }
            }
        }
        lastScan = .now

        if keepsHistory {
            // Written and reloaded off the main thread so decoding a large
            // history.json never stalls scrolling at the end of a scan.
            let measured = items
            let free = freeBytes
            let updatedLog = await Task.detached(priority: .utility) {
                ScanHistory.record(measured, freeBytes: free)
                return ScanHistory.load()
            }.value
            // Switched off while the record was being written: keep it empty.
            if keepsHistory { setHistory(updatedLog) }
        }
        await LowSpaceAlert.check(freeBytes: freeBytes, reclaimable: safeBytes)
        publishToWidget()
    }

    /// Hands the widget the latest figures. It runs sandboxed in its own
    /// process and cannot scan, so this file is all it knows. Skipped by the
    /// headless modes, which do not own the user's widget.
    func publishToWidget() {
        guard scansAutomatically else { return }
        let snapshot = WidgetSnapshot(
            systemDataBytes: measuredBytes, freeBytes: freeBytes, safeBytes: safeBytes,
            capacityBytes: capacityBytes, scannedAt: lastScan ?? .now
        )
        try? snapshot.save()
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshot.widgetKind)
    }

    /// How much this item grew or shrank since the previous scan, or nil when
    /// there is nothing to compare it against. Nil is not zero and must not be
    /// drawn as "no change".
    func change(since previousScan: StorageItem) -> Int64? {
        _ = history
        if let cache = itemChangeCache, cache.revision == historyRevision {
            return cache.value[previousScan.id]
        }
        var map: [String: Int64] = [:]
        if history.scans.count >= 2 {
            let current = history.scans[history.scans.count - 1]
            let previous = history.scans[history.scans.count - 2]
            for (id, now) in current.sizes {
                if let before = previous.sizes[id] {
                    map[id] = now - before
                }
            }
        }
        itemChangeCache = (historyRevision, map)
        return map[previousScan.id]
    }

    /// `throughHelper` only after Touch ID has just approved this delete.
    func reclaim(_ item: StorageItem, throughHelper: Bool = false) async {
        await reclaim([item], throughHelper: throughHelper)
    }

    /// Frees the safe subset in one press, for the low-space banner. No
    /// confirmation because there is nothing to weigh: every item is
    /// regenerated on demand and none needs a password.
    func reclaimSafeNow() async {
        await reclaim(safeAutoItems, unattended: true)
    }

    /// Deletes the selection. Everything that needs root is folded into one
    /// script so the administrator password is asked for once per batch.
    func reclaimSelected(throughHelper: Bool = false) async {
        let chosen = selectedItems
        selectedIDs = []
        selectionAnchorID = nil
        await reclaim(chosen, throughHelper: throughHelper)
    }

    /// Runs one batch after another, never two at once. The weekly clean and
    /// a batch the person started could otherwise overlap: each cleared the
    /// other's failures, and an item in both was deleted and counted twice.
    func reclaim(_ batch: [StorageItem], unattended: Bool = false, throughHelper: Bool = false) async {
        // Busy from the moment it is queued, not only once its turn comes: a
        // delete waiting behind another one otherwise looked like nothing
        // happened, and could be pressed again.
        let queued = Set(batch.map(\.id))
        for id in queued { queuedCounts[id, default: 0] += 1 }
        queuedItemIDs = Set(queuedCounts.keys)
        defer {
            for id in queued {
                let left = (queuedCounts[id] ?? 1) - 1
                queuedCounts[id] = left > 0 ? left : nil
            }
            queuedItemIDs = Set(queuedCounts.keys)
        }
        let previous = reclaimQueue
        let run = Task { @MainActor in
            await previous?.value
            await self.runBatch(batch, unattended: unattended, throughHelper: throughHelper)
        }
        reclaimQueue = run
        await run.value
    }

    @ObservationIgnored private var reclaimQueue: Task<Void, Never>?

    private func runBatch(_ batch: [StorageItem], unattended: Bool, throughHelper: Bool) async {
        // Only what is still listed: an earlier batch in the queue may have
        // deleted part of this one already.
        let listed = Set(items.map(\.id))
        let runnable = batch.filter {
            listed.contains($0.id) && !busyItemIDs.contains($0.id) && !$0.action.isManual
        }
        errorMessage = nil
        notice = nil
        noticeOffersEmptyingTheTrash = false
        failures = []
        // What the disk says before any of it runs, to compare with what the
        // batch removed. They are not the same number as often as one would
        // hope, and the difference is the thing worth saying out loud.
        let freeBeforeBatch = DiskSize.freeSpace()
        // An item whose folders are already gone (its tool cleared them since
        // the scan) frees nothing, and counting it made the shortfall notice
        // blame local snapshots for space that was never there.
        let askedToFree = runnable.reduce(Int64(0)) { total, item in
            let paths = item.action.paths
            let vanished = !paths.isEmpty && paths.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }
            return total + (vanished ? 0 : (item.sizeBytes ?? 0))
        }
        anythingWentToTheTrash = false
        offersSnapshotCleanup = false
        // Every failure in the batch, one per line, once it is over.
        defer { if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") } }

        var privileged: [(item: StorageItem, operation: RootOperation)] = []
        var direct: [StorageItem] = []
        for item in runnable {
            if case .privilegedScript(let operation) = item.action {
                privileged.append((item, operation))
            } else {
                direct.append(item)
            }
        }

        if unattended {
            // Kept out of the prompt entirely rather than asked for: the set
            // these runs use holds no scripts, and a password dialog nobody
            // expects is exactly what they promise not to show.
            direct = privileged.map(\.item) + direct
        } else if throughHelper {
            // No prompt to share, so each runs and reports on its own.
            direct = privileged.map(\.item) + direct
        } else if privileged.count == 1 {
            direct.insert(privileged[0].item, at: 0)
        } else if privileged.count > 1 {
            let items = privileged.map(\.item)
            guard await performPrivilegedBatch(privileged) else {
                // Dismissing the password dialog is the last chance anyone has
                // to stop a batch. It stops the whole batch, not just the part
                // that needed the password.
                stopped(after: 0, remaining: items + direct)
                return
            }
        }

        // The password scripts have run by now when there were several, and
        // what they removed is off the list. Counting from zero said "Nothing
        // was deleted" when the person stopped at the next prompt.
        let stillListed = Set(items.map(\.id))
        var deleted = unattended || throughHelper || privileged.count < 2
            ? 0
            : privileged.filter { !stillListed.contains($0.item.id) }.count
        for (index, item) in direct.enumerated() {
            guard await perform(item.action, for: [item], allowsAdministrator: !unattended, throughHelper: throughHelper) else {
                stopped(after: deleted, remaining: Array(direct[index...]))
                return
            }
            deleted += 1
        }

        await explainAnyShortfall(freeBefore: freeBeforeBatch, askedToFree: askedToFree)
    }

    /// Says so when the disk did not give back what was deleted.
    ///
    /// Deleting a file does not always free its space: while a local Time
    /// Machine snapshot still refers to it, it moves from the file to the
    /// snapshot, and macOS books it as purgeable — space it will hand back
    /// when something needs it, not space that is free now. Caches the system
    /// rebuilds immediately take their share too. Without this, the app
    /// reported having freed gigabytes while the disk showed less room than
    /// before, which is the one thing a tool like this must never do.
    private func explainAnyShortfall(freeBefore: Int64, askedToFree: Int64) async {
        // `errorMessage` is only filled in when the batch returns, so it is
        // always empty here; the failures are what say whether it all went.
        guard askedToFree > 0, failures.isEmpty, !anythingWentToTheTrash else { return }
        // Half of it, and at least half a gigabyte short: normal background
        // writing is not worth a notice.
        let gained = DiskSize.freeSpace() - freeBefore
        guard gained < askedToFree / 2, askedToFree - gained > 512 * ProbeSupport.megabyte else { return }

        let snapshotsHoldIt = await hasLocalSnapshots()
        notice = Self.shortfallNotice(
            askedToFree: askedToFree, gained: gained, hasLocalSnapshots: snapshotsHoldIt
        )
        offersSnapshotCleanup = snapshotsHoldIt && notice != nil && snapshotItem != nil
    }

    /// The local snapshots row, when the last scan found any.
    var snapshotItem: StorageItem? { items.first { $0.id == "snapshots" } }

    /// Set with the "moved to the Trash" notice, so the notice can offer the
    /// one thing that finishes the job instead of only describing it.
    private(set) var noticeOffersEmptyingTheTrash = false
    /// The Trash row, when the scan found something in it.
    var trashItem: StorageItem? { items.first { $0.category == .trash } }

    /// The wording, kept apart from the disk and the clock so it can be read
    /// back in a test.
    nonisolated static func shortfallNotice(askedToFree: Int64, gained: Int64, hasLocalSnapshots: Bool) -> String? {
        guard askedToFree > 0,
              gained < askedToFree / 2,
              askedToFree - gained > 512 * ProbeSupport.megabyte else { return nil }
        let deleted = askedToFree.byteString
        let free = max(gained, 0).byteString
        return hasLocalSnapshots
            ? L("Deleted %@, but the disk has only %@ more free: local snapshots still hold the rest. Delete the Time Machine local snapshots to get it back now.", deleted, free)
            : L("Deleted %@, but the disk has only %@ more free. macOS is holding the rest as purgeable space and gives it back when something needs the room.", deleted, free)
    }

    private func hasLocalSnapshots() async -> Bool {
        guard let result = try? await Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], timeout: Shell.probeTimeout) else { return false }
        return result.output.contains("com.apple.TimeMachine")
    }

    /// Puts the untouched items back in the selection and says plainly how far
    /// the batch got, because "cancelled" next to a rising reclaimed total is
    /// what makes people think the app ignored them.
    private func stopped(after deleted: Int, remaining: [StorageItem]) {
        selectedIDs = Set(remaining.map(\.id))
        errorMessage = nil
        notice = deleted == 0
            ? L("Cancelled. Nothing was deleted.")
            : L("Cancelled. %d already deleted, the rest left alone.", deleted)
    }

    // MARK: Shrink

    nonisolated static let shrinkMinimumBytes: Int64 = 50 * 1_048_576

    /// How long a row's folder must have gone unwritten before Shrink is
    /// offered, or nil when it never is.
    ///
    /// Compression lasts until a file is rewritten. An SDK, an archive or an
    /// old IDE version is installed once and only read, so its age does not
    /// matter. A dependency tree changes only on install. Build output is
    /// rewritten by every build, so only an abandoned project's is worth it.
    /// Emulator disks are written in place, caches by every run of their
    /// tool, and model weights and unrecognised folders are either dense
    /// already or unknown: none of them is offered.
    nonisolated static func shrinkIdleDays(for item: StorageItem) -> Int? {
        let id = item.id
        switch item.category {
        case .android:
            return id.hasPrefix("android-avd-") || id.hasPrefix("android-studio-cache-") ? nil : 0
        case .xcode:
            if id.hasPrefix("xcode-deriveddata-") || id == "xcode-DerivedData" { return 30 }
            return id == "xcode-Archives" || id.hasSuffix("DeviceSupport") || id.hasPrefix("xcode-app-") ? 0 : nil
        case .tools:
            return id.hasPrefix("jetbrains-old-") || shrinkableToolInstalls.contains(id) ? 0 : nil
        case .projects:
            return ["node_modules", "Pods"].contains(item.revealURL?.lastPathComponent ?? "") ? 7 : 30
        default:
            return nil
        }
    }

    /// Toolchains a version manager installs once and only reads.
    private nonisolated static let shrinkableToolInstalls: Set<String> = [
        "tool-.nvm/versions", "tool-.rustup/toolchains", "tool-.pyenv/versions", "tool-.rbenv/versions",
        "tool-.sdkman/candidates", "tool-.gradle/wrapper/dists",
    ]

    /// The folders a Shrink would compress: the item's own, when this user
    /// can replace them.
    nonisolated static func shrinkTargets(of item: StorageItem) -> [URL] {
        switch item.action {
        case .removePaths(let urls), .emptyDirectories(let urls):
            urls.filter { $0.isDirectory && FileManager.default.isDeletableFile(atPath: $0.path) }
        default:
            []
        }
    }

    /// What the row needs to know about the item on disk, precomputed off the
    /// main thread during scans so SwiftUI body passes never hit the disk or
    /// repeat Calendar day-count math on every redraw.
    struct RowFacts: Sendable {
        let canExpand: Bool
        let canShrink: Bool
        let idleDays: Int?
    }

    func canShrink(_ item: StorageItem) -> Bool {
        _ = rowFactsRevision
        return facts(for: item).canShrink
    }

    /// Whether tapping the row's title opens its breakdown. A folder that is
    /// not there opens nothing, so the chevron is not offered for it.
    func canExpand(_ item: StorageItem) -> Bool {
        _ = rowFactsRevision
        return facts(for: item).canExpand
    }

    func idleDays(for item: StorageItem) -> Int? {
        _ = rowFactsRevision
        return facts(for: item).idleDays
    }

    private func facts(for item: StorageItem) -> RowFacts {
        if let known = rowFacts[item.id] { return known }
        let facts = Self.computeFacts(for: item, shrunkDates: _shrunkDates, now: .now)
        rowFacts[item.id] = facts
        return facts
    }

    /// Puts a scan's results on the list with their facts worked out first.
    ///
    /// While results stream in, only rows new to the list need facts. The
    /// final swap replaces them all: a quiet scan keeps the old list on
    /// screen, its rows keep asking about the old items, and a row that grew
    /// from 10 MB to 500 MB went on saying it could not be shrunk.
    private func show(_ results: [StorageItem], replacingFacts: Bool) async {
        let candidates = replacingFacts ? results : results.filter { rowFacts[$0.id] == nil }
        let revision = rowFactsRevision
        let computed = await Self.computeRowFacts(for: candidates, shrunkDates: _shrunkDates)
        if replacingFacts {
            // Worked out before a Shrink that finished meanwhile: the rows
            // ask again instead.
            rowFacts = revision == rowFactsRevision ? computed : [:]
            rowFactsRevision += 1
        } else {
            mergeRowFacts(computed, computedAt: revision)
        }
        // Read after the wait: a delete or a shrink may have finished during it.
        items = results.compactMap { item in
            guard !deletedDuringScan.contains(item.id) else { return nil }
            return shrunkDuringScan[item.id].map(item.resized) ?? item
        }
    }

    /// Adds facts worked out off the main thread from `revision`'s state.
    ///
    /// A Shrink that finished while they were worked out has forgotten the
    /// facts and bumped the revision; these were worked out from the shrink
    /// dates before it, and installing them offered Shrink again on the row
    /// just shrunk. Facts already present were worked out later and win.
    func mergeRowFacts(_ computed: [String: RowFacts], computedAt revision: Int) {
        guard revision == rowFactsRevision else { return }
        rowFacts.merge(computed) { existing, _ in existing }
    }

    nonisolated static func computeRowFacts(
        for items: [StorageItem], shrunkDates: [String: Date]
    ) async -> [String: RowFacts] {
        guard !items.isEmpty else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            let now = Date.now
            var result: [String: RowFacts] = [:]
            result.reserveCapacity(items.count)
            for item in items {
                result[item.id] = computeFacts(for: item, shrunkDates: shrunkDates, now: now)
            }
            return result
        }.value
    }

    /// The disk changes between scans, and a scan replaces `items`; this is
    /// called at those points so a newly measured size is not answered with
    /// the old verdict.
    private func forgetRowFacts() {
        rowFacts.removeAll(keepingCapacity: true)
        rowFactsRevision += 1
        listRevision += 1
        if _showsOnlyShrinkable { syncCategorySelectionStates() }
    }

    private nonisolated static func computeFacts(
        for item: StorageItem, shrunkDates: [String: Date], now: Date
    ) -> RowFacts {
        RowFacts(
            canExpand: item.revealURL?.isDirectory ?? false,
            canShrink: isShrinkable(item, shrunkDates: shrunkDates, now: now),
            idleDays: item.idleDays(relativeTo: now)
        )
    }

    private nonisolated static func isShrinkable(
        _ item: StorageItem, shrunkDates: [String: Date], now: Date
    ) -> Bool {
        guard let idleDays = Self.shrinkIdleDays(for: item),
              (item.sizeBytes ?? 0) >= Self.shrinkMinimumBytes,
              !item.action.isManual
        else { return false }
        if idleDays > 0 {
            // A project's dependencies age from the last install, its build
            // output from the last change to the project itself.
            let since = item.category == .projects && idleDays < 30 ? item.builtAt : item.lastModified
            let days = since.map { Calendar.current.dateComponents([.day], from: $0, to: now).day ?? 0 } ?? 0
            guard days >= idleDays else { return false }
        }
        // Shrunk already, and nothing written since.
        if let shrunk = shrunkDates[item.id], (item.builtAt ?? item.lastModified ?? .distantPast) <= shrunk {
            return false
        }
        return !Self.shrinkTargets(of: item).isEmpty
    }

    /// Compresses the item's folders in place. Nothing is deleted: the space
    /// comes from storing the same files compressed.
    func shrink(_ item: StorageItem) async {
        errorMessage = nil
        notice = nil
        let (before, saved, refusal) = await compress(item)
        if saved > 0, let before {
            notice = L("%1$@ now takes %2$@ instead of %3$@. Nothing was deleted.",
                       item.name, max(before - saved, 0).byteString, before.byteString)
        }
        if let refusal {
            errorMessage = refusal.localizedDescription
        }
    }

    /// Shrinks the ticked rows one after another, unticking each as it is
    /// done, and says once what they saved together.
    func shrinkSelected() async {
        let chosen = selectedShrinkableItems
        guard !chosen.isEmpty else { return }
        errorMessage = nil
        notice = nil
        var total: Int64 = 0
        var shrunk = 0
        var refusals: [String] = []
        for item in chosen {
            let (_, saved, refusal) = await compress(item)
            selectedIDs.remove(item.id)
            if saved > 0 {
                total += saved
                shrunk += 1
            }
            if let refusal {
                refusals.append("\(item.name): \(refusal.localizedDescription)")
            }
        }
        if shrunk > 0 {
            notice = L("%1$lld items now take %2$@ less. Nothing was deleted.", shrunk, total.byteString)
        }
        if !refusals.isEmpty {
            errorMessage = refusals.joined(separator: "\n")
        }
    }

    /// The work behind both kinds of Shrink: the item's size before, what
    /// compressing it saved, and why a folder was left alone, if one was.
    private func compress(_ item: StorageItem) async -> (before: Int64?, saved: Int64, refusal: Error?) {
        let targets = Self.shrinkTargets(of: item)
        guard !targets.isEmpty, !busyItemIDs.contains(item.id) else { return (item.sizeBytes, 0, nil) }
        busyItemIDs.insert(item.id)
        defer { busyItemIDs.remove(item.id) }

        var saved: Int64 = 0
        var refusal: Error?
        for folder in targets {
            do {
                saved += try await FolderCompression.shrink(folder).saved
                ScanCache.shared.invalidate(url: folder)
            } catch {
                refusal = error
            }
        }

        // Already compressed is an answer too: the button has nothing left
        // to offer until the folder changes.
        var alreadyCompressed = false
        if case .alreadyCompressed = refusal as? FolderCompression.Refusal { alreadyCompressed = true }
        if saved > 0 || alreadyCompressed {
            shrunkDates[item.id] = .now
            UserDefaults.standard.set(shrunkDates, forKey: Self.shrunkKey)
            // The row no longer offers Shrink, and its size may have changed.
            forgetRowFacts()
            // A list narrowed to what can be shrunk would now be empty.
            if showsOnlyShrinkable, shrinkableItems.isEmpty { showsOnlyShrinkable = false }
        }
        if saved > 0, let before = item.sizeBytes {
            let after = max(before - saved, 0)
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index] = item.resized(to: after)
            }
            if isScanning { shrunkDuringScan[item.id] = after }
            reclaimedBytes += saved
            freeBytes = DiskSize.freeSpace()
            purgeableBytes = DiskSize.purgeableSpace()
            publishToWidget()
        }
        return (item.sizeBytes, saved, refusal)
    }

    /// Whether macOS's own administrator prompt will come before anything in
    /// this batch is deleted, so that dismissing it stops all of it.
    ///
    /// `runBatch` runs privileged scripts first, and a dismissed password
    /// stops the whole batch. The Touch ID check before it would then ask the
    /// same question twice in a row, and macOS's prompt cannot take Touch ID.
    /// A root-owned path deleted through `rm` does not count: its password is
    /// asked in the middle of the batch, after other items are already gone.
    nonisolated static func passwordGuardsWholeBatch(_ items: [StorageItem]) -> Bool {
        items.contains {
            if case .privilegedScript = $0.action { return true }
            return false
        }
    }

    /// Whether a batch is moved to the Trash rather than deleted.
    ///
    /// Never for the Trash itself: moving an item that is already in the
    /// Trash to the Trash succeeds and leaves it where it was, so emptying it
    /// would free nothing and then ask for the Trash to be emptied again.
    nonisolated static func goesToTrash(
        _ affected: [StorageItem], deletesReviewItemsImmediately: Bool, movesSafeToTrash: Bool
    ) -> Bool {
        guard !affected.contains(where: { $0.category == .trash }) else { return false }
        return (!deletesReviewItemsImmediately && affected.allSatisfy { $0.safety == .review })
            || (movesSafeToTrash && affected.allSatisfy { $0.safety == .safe })
    }

    /// Returns false when the person dismissed the authorization dialog, so
    /// the caller can stop instead of carrying on down the list.
    @discardableResult
    private func perform(_ action: ReclaimAction, for affected: [StorageItem], allowsAdministrator: Bool = true, throughHelper: Bool = false) async -> Bool {
        let ids = Set(affected.map(\.id))
        busyItemIDs.formUnion(ids)
        defer { busyItemIDs.subtract(ids) }

        // Review items go to the Trash so a wrong click can be undone; Safe
        // items regenerate anyway and are deleted outright — unless the person
        // has asked for the extra safety net, in which case they go to the
        // Trash too and free nothing until it is emptied.
        let toTrash = Self.goesToTrash(
            affected, deletesReviewItemsImmediately: deletesReviewItemsImmediately,
            movesSafeToTrash: movesSafeToTrash
        )
        // Gone since the scan — a drive unplugged, a tool that cleaned up
        // after itself. Nothing is deleted, so nothing is credited or written
        // into the history as deleted; the row just leaves the list.
        let paths = action.paths
        if !paths.isEmpty, !paths.contains(where: \.exists) {
            for item in affected {
                for url in item.claimedURLs { ScanCache.shared.invalidate(url: url) }
            }
            removeFromList(ids)
            return true
        }
        let before = DiskSize.freeSpace()
        do {
            // A run nobody watches — no password allowed — gives a stuck
            // command two minutes, not ten: the daily scan and any delete
            // the person starts wait behind it.
            let movedToTrash = try await Reclaimer.perform(
                action, preferTrash: toTrash, allowsAdministrator: allowsAdministrator,
                throughHelper: throughHelper,
                commandTimeout: allowsAdministrator ? .seconds(600) : .seconds(120)
            )
            recordReclaimed(affected, freeBefore: before, movedToTrash: movedToTrash)
        } catch {
            if let command = error as? CommandError, command.wasCancelled { return false }
            let names = affected.map(\.name).joined(separator: ", ")
            // Collected rather than assigned: a batch used to show only its
            // last failure, so an erase that failed early looked like it worked.
            if let command = error as? CommandError,
               command.command.contains("simctl erase"), command.result.output.contains("Booted") {
                failures.append(L("%@: the simulator is still running. Quit Simulator and Xcode, then try again.", names))
            } else {
                failures.append("\(names): \(error.localizedDescription)")
            }
        }
        return true
    }

    /// Everything a successful delete changes: the history, the list, the
    /// running total and the free-space figures.
    private func recordReclaimed(_ affected: [StorageItem], freeBefore before: Int64, movedToTrash: Bool) {
        guard !affected.isEmpty else { return }
        for item in affected {
            for url in item.claimedURLs { ScanCache.shared.invalidate(url: url) }
        }
        let ids = Set(affected.map(\.id))
        if keepsHistory {
            // Written before the size is forgotten, and before the free
            // space is re-read, so it records what was asked for even if
            // the disk disagrees about what it got.
            ScanHistory.record(deleted: affected.map { ($0, $0.sizeBytes ?? 0) })
            setHistory(ScanHistory.load())
        }
        removeFromList(ids)
        let after = DiskSize.freeSpace()
        let expected = affected.reduce(0) { $0 + ($1.sizeBytes ?? 0) }
        // A trashed item is renamed onto the same volume, so the drive has
        // no more room than before. Falling back to the item's size there
        // would credit the header with space the disk does not have, right
        // next to a notice saying the Trash still has to be emptied.
        reclaimedBytes += movedToTrash ? max(after - before, 0) : max(after - before, expected)
        freeBytes = after
        purgeableBytes = DiskSize.purgeableSpace()
        publishToWidget()
        if movedToTrash {
            anythingWentToTheTrash = true
            noticeOffersEmptyingTheTrash = true
            notice = L("Moved to the Trash. Empty the Trash to free the space.")
        }
    }

    /// Takes deleted rows off the list and out of the selection. Left
    /// selected, a row a rescan found regenerated came back ticked and
    /// joined the next batch, and a plan went on listing what it no longer
    /// had.
    private func removeFromList(_ ids: Set<String>) {
        items.removeAll { ids.contains($0.id) }
        selectedIDs.subtract(ids)
        if let anchor = selectionAnchorID, ids.contains(anchor) { selectionAnchorID = nil }
        // A scan still running holds its own copy of what it found and would
        // put these back as it finishes, ready to be deleted and counted again.
        if isScanning { deletedDuringScan.formUnion(ids) }
    }

    /// Runs every script that needs root under one password prompt, and
    /// works out afterwards which of them failed.
    ///
    /// They used to be joined with ` ; `, and a shell reports only the last
    /// command's status. A failure anywhere but at the end went unreported —
    /// its item left the list and entered the history as deleted — and a
    /// failure at the end was blamed on every item in the batch, which is how
    /// a cache folder macOS protects came to be reported against the log
    /// store, the crash reports and the ASL logs as well.
    ///
    /// Returns false when the person dismissed the password dialog.
    private func performPrivilegedBatch(_ privileged: [(item: StorageItem, operation: RootOperation)]) async -> Bool {
        let affected = privileged.map(\.item)
        let ids = Set(affected.map(\.id))
        busyItemIDs.formUnion(ids)
        defer { busyItemIDs.subtract(ids) }

        let before = DiskSize.freeSpace()
        let script = Self.combinedPrivilegedScript(privileged.map(\.operation.script))
        do {
            let result = try await Shell.runPrivileged(script)
            guard result.succeeded else {
                throw CommandError(command: script, result: result.timedOut ? Reclaimer.stopped(after: Shell.privilegedTimeout) : result)
            }
            recordReclaimed(affected, freeBefore: before, movedToTrash: false)
        } catch {
            if let command = error as? CommandError, command.wasCancelled { return false }
            let output = (error as? CommandError)?.result.output ?? ""
            // No marker means the batch never reached the end, so nothing in
            // it can be counted as done.
            let failedIndices = Self.failedIndices(in: output) ?? Set(affected.indices)
            let succeeded = affected.enumerated().filter { !failedIndices.contains($0.offset) }.map(\.element)
            let failed = affected.enumerated().filter { failedIndices.contains($0.offset) }.map(\.element)
            recordReclaimed(succeeded, freeBefore: before, movedToTrash: false)
            let names = failed.map(\.name).joined(separator: ", ")
            // A step that failed without a word on stderr leaves nothing but
            // the marker; its command is then the most useful thing to show.
            let reason = Self.withoutFailureMarker(error.localizedDescription)
            let shown = reason.isEmpty
                ? privileged.enumerated().filter { failedIndices.contains($0.offset) }.map(\.element.operation.script).joined(separator: "; ")
                : reason
            failures.append("\(names): \(shown)")
        }
        return true
    }

    nonisolated private static let failureMarker = "SYSDATA_FAILED:"

    /// Each script in its own subshell, its failure noted by position, and one
    /// line at the end naming the positions that failed.
    nonisolated static func combinedPrivilegedScript(_ scripts: [String]) -> String {
        let steps = scripts.enumerated().map { index, script in
            "( \(script) ) || failed=\"$failed \(index)\""
        }
        return (["failed=''"] + steps + [
            "[ -z \"$failed\" ] || { echo \"\(failureMarker)$failed\" >&2; exit 1; }",
        ]).joined(separator: " ; ")
    }

    /// The positions the combined script reported as failed, or nil when it
    /// never got as far as reporting.
    nonisolated static func failedIndices(in output: String) -> Set<Int>? {
        guard let range = output.range(of: failureMarker) else { return nil }
        // osascript separates lines with \r and appends " (1)", the exit
        // status; neither is a position.
        let line = output[range.upperBound...].prefix { !$0.isNewline && $0 != "\"" }
        return Set(line.split(separator: " ").compactMap { Int($0) })
    }

    nonisolated static func withoutFailureMarker(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .filter { !$0.contains(failureMarker) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

}
