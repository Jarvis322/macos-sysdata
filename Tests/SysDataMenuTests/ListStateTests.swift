import Foundation
import Observation
import os
import Testing
@testable import SysDataMenu

/// What a row says about its item, and what the selection holds, must follow
/// the items through rescans, shrinks and deletes rather than outlive them.
@MainActor
@Suite(.serialized) struct ListStateTests {
    private static let megabyte: Int64 = 1_048_576

    /// A folder Shrink can compress, so it is offered and actually saves.
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "sysdata-list-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let text = String(repeating: "module.exports = function compressible() { return 42 }\n", count: 40_000)
        try Data(text.utf8).write(to: url.appending(path: "a.js"))
        return url
    }

    /// Offered for Shrink however recently it changed, and with a unique id
    /// so the dates earlier shrinks recorded do not hide its button.
    private func shrinkable(
        _ folder: URL, id: String = "xcode-app-\(UUID().uuidString)", bytes: Int64
    ) -> StorageItem {
        StorageItem(
            id: id, category: .xcode, name: "Old Xcode", detail: "detail",
            sizeBytes: bytes, safety: .review, action: .removePaths([folder]), revealURL: folder
        )
    }

    @Test func aQuietRescanAnswersForTheNewSizes() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let isolation = DefaultsIsolation()
        defer { isolation.restore() }
        let small = shrinkable(folder, bytes: 10 * Self.megabyte)
        let grown = shrinkable(folder, id: small.id, bytes: 500 * Self.megabyte)
        let model = ScanModel(scansAutomatically: false, items: [small])
        let gate = ScanGate()
        model.scanSources = .init(probes: [FixedProbe(items: [grown])]) { _ in gate.probe() }
        #expect(!model.canShrink(small))

        let scan = Task { await model.scan(quietly: true) }
        await gate.waitUntilReached()
        // The list still shows the old row, which keeps asking about it.
        #expect(!model.canShrink(small))
        gate.release()
        await scan.value

        #expect(model.items.map(\.sizeBytes) == [500 * Self.megabyte])
        #expect(model.canShrink(grown))
    }

    /// Facts are worked out off the main thread, and a Shrink can finish
    /// while they are. Installed afterwards, they offered Shrink again on the
    /// row just shrunk.
    @Test func factsWorkedOutBeforeAShrinkDoNotOfferItAgain() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let isolation = DefaultsIsolation()
        defer { isolation.restore() }
        let item = shrinkable(folder, bytes: 200 * Self.megabyte)
        let model = ScanModel(scansAutomatically: false, items: [item])
        let revision = model.rowFactsRevision
        let worked = await ScanModel.computeRowFacts(for: [item], shrunkDates: [:])
        #expect(worked[item.id]?.canShrink == true)

        await model.shrink(item)
        try #require(model.errorMessage == nil)
        model.mergeRowFacts(worked, computedAt: revision)

        #expect(!model.canShrink(item))
    }

    /// Already compressed is an answer too, but nothing a view observed
    /// changed with it, so the row kept offering Shrink.
    @Test func aShrinkThatFindsTheFolderDoneRedrawsWhatOfferedIt() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let isolation = DefaultsIsolation()
        defer { isolation.restore() }
        _ = try await FolderCompression.shrink(folder)
        let item = shrinkable(folder, bytes: 200 * Self.megabyte)
        let model = ScanModel(scansAutomatically: false, items: [item])
        #expect(model.canShrink(item))
        let redrawn = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = model.canShrink(item)
            _ = model.shrinkableItems
        } onChange: {
            redrawn.withLock { $0 = true }
        }

        await model.shrink(item)

        #expect(redrawn.withLock { $0 })
        #expect(!model.canShrink(item))
        #expect(model.shrinkableItems.isEmpty)
    }

    private func cache(_ id: String, at url: URL) -> StorageItem {
        StorageItem(
            id: id, category: .tools, name: id, detail: "detail",
            sizeBytes: 10, safety: .safe, action: .removePaths([url])
        )
    }

    /// Left selected, the row came back ticked once a rescan found its
    /// folder regenerated, and joined the next batch.
    @Test func deletingOneRowTakesItOutOfTheSelection() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let isolation = DefaultsIsolation()
        defer { isolation.restore() }
        let deleted = cache("deleted", at: folder)
        let kept = cache("kept", at: URL(fileURLWithPath: "/tmp/sysdata-kept"))
        let model = ScanModel(scansAutomatically: false, items: [deleted, kept])
        model.movesSafeToTrash = false
        model.setSelection(deleted, selected: true, extendingRange: false, selectableItems: model.items)
        model.setSelection(kept, selected: true, extendingRange: false, selectableItems: model.items)

        await model.reclaim(deleted)

        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(model.items.map(\.id) == ["kept"])
        #expect(model.selectedIDs == ["kept"])
    }

    /// A delete waiting behind another one shows as busy from the moment it
    /// is queued, so it can be seen and is not pressed again.
    @Test func aQueuedDeleteIsBusyBeforeItsTurn() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let isolation = DefaultsIsolation()
        defer { isolation.restore() }
        let slow = StorageItem(
            id: "slow", category: .tools, name: "slow", detail: "detail", sizeBytes: 10, safety: .safe,
            action: .command(executable: "/bin/sleep", arguments: ["1"])
        )
        let waiting = cache("waiting", at: folder)
        let model = ScanModel(scansAutomatically: false, items: [slow, waiting])
        model.movesSafeToTrash = false

        let first = Task { await model.reclaim([slow]) }
        while !model.busyItemIDs.contains("slow") { await Task.yield() }
        let second = Task { await model.reclaim([waiting]) }
        while !model.queuedItemIDs.contains("waiting") { await Task.yield() }
        #expect(model.rowState(for: "waiting").isBusy)
        #expect(model.hasPendingWorkOnClose)
        #expect(model.items.contains { $0.id == "slow" }, "the first delete is still running")

        await first.value
        await second.value
        #expect(model.pendingItemIDs.isEmpty)
        #expect(!model.hasPendingWorkOnClose)
        #expect(model.items.isEmpty)
    }

    /// Rows ticked in the Shrink list are ticked to be shrunk. Carried out
    /// of it they would sit under Delete, so the list starts and ends empty.
    @Test func theShrinkListKeepsItsOwnSelection() throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let isolation = DefaultsIsolation()
        defer { isolation.restore() }
        let item = shrinkable(folder, bytes: 500 * Self.megabyte)
        let other = cache("other", at: URL(fileURLWithPath: "/tmp/sysdata-other"))
        let model = ScanModel(scansAutomatically: false, items: [item, other])
        model.setSelection(other, selected: true, extendingRange: false, selectableItems: model.items)

        model.showsOnlyShrinkable = true
        #expect(model.selectedIDs.isEmpty)
        model.setSelection(item, selected: true, extendingRange: false, selectableItems: model.items)
        #expect(model.selectedShrinkableItems.map(\.id) == [item.id])

        model.showsOnlyShrinkable = false
        #expect(model.selectedIDs.isEmpty)
    }

    /// The Shrink button under the list compresses what is ticked, unticks
    /// it, and deletes nothing.
    @Test func shrinkingTheSelectionKeepsTheFiles() async throws {
        let first = try folder()
        let second = try folder()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let isolation = DefaultsIsolation()
        defer { isolation.restore() }
        let one = shrinkable(first, bytes: 500 * Self.megabyte)
        let two = shrinkable(second, bytes: 500 * Self.megabyte)
        let model = ScanModel(scansAutomatically: false, items: [one, two])
        model.showsOnlyShrinkable = true
        for item in [one, two] {
            model.setSelection(item, selected: true, extendingRange: false, selectableItems: model.items)
        }

        await model.shrinkSelected()

        #expect(model.errorMessage == nil)
        #expect(model.selectedIDs.isEmpty)
        #expect(FileManager.default.fileExists(atPath: first.appending(path: "a.js").path))
        #expect(FileManager.default.fileExists(atPath: second.appending(path: "a.js").path))
        #expect(!model.canShrink(one) && !model.canShrink(two))
        #expect(model.notice != nil)
    }

    /// A row whose folder was already gone leaves the list the same way.
    @Test func aRowAlreadyGoneLeavesTheSelectionToo() async {
        let missing = URL(fileURLWithPath: "/tmp/sysdata-gone-\(UUID().uuidString)")
        let gone = cache("gone", at: missing)
        let model = ScanModel(scansAutomatically: false, items: [gone])
        model.selectedIDs = ["gone"]

        await model.reclaim(gone)

        #expect(model.items.isEmpty)
        #expect(model.selectedIDs.isEmpty)
    }

    private func row(_ item: StorageItem) -> ItemRow {
        ItemRow(
            item: item, idleDays: nil, canExpand: false, compactBadge: false, change: nil,
            isBusy: false, isSelected: false, onToggle: { _ in }, onDelete: {}, onHide: {},
            canShrink: false
        )
    }

    /// A row compared equal is not rebuilt, and its buttons keep running
    /// closures that captured the old item: Delete, Reveal and Shrink then
    /// acted on the old paths.
    @Test func aRowIsRebuiltWhenWhatItsButtonsActOnChanges() {
        let old = URL(fileURLWithPath: "/tmp/sysdata-old")
        let new = URL(fileURLWithPath: "/tmp/sysdata-new")
        func item(action: URL = old, reveal: URL = old, builtAt: Date? = nil, hiddenWith: String? = nil) -> StorageItem {
            StorageItem(
                id: "row", category: .projects, name: "row", detail: "detail", sizeBytes: 10,
                safety: .safe, action: .removePaths([action]), revealURL: reveal,
                builtAt: builtAt, hiddenWith: hiddenWith
            )
        }
        let base = item()

        #expect(row(base) == row(item()))
        #expect(row(base) != row(item(action: new)))
        #expect(row(base) != row(item(reveal: new)))
        #expect(row(base) != row(item(builtAt: .now)))
        #expect(row(base) != row(item(hiddenWith: "parent")))
    }

    /// The scan measured the folder before the Shrink, and its results used
    /// to replace the list as it finished, putting the old size back and
    /// writing it into the history.
    @Test func aShrinkDuringAScanKeepsItsSize() async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let isolation = DefaultsIsolation()
        defer { isolation.restore() }
        let measured = shrinkable(folder, bytes: 200 * Self.megabyte)
        let model = ScanModel(scansAutomatically: false)
        let gate = ScanGate()
        model.scanSources = .init(probes: [FixedProbe(items: [measured])]) { _ in gate.probe() }

        let scan = Task { await model.scan() }
        await gate.waitUntilReached()
        try #require(model.items.map(\.id) == [measured.id])
        await model.shrink(measured)
        let shrunk = try #require(model.items.first?.sizeBytes)
        try #require(shrunk < 200 * Self.megabyte)
        gate.release()
        await scan.value

        #expect(model.items.map(\.sizeBytes) == [shrunk])
    }

    /// The header counts idle projects by the row facts, worked out at the
    /// last scan; the button ticked them by their live age. In a window left
    /// open for days the two drifted apart, and it ticked rows it had not
    /// counted.
    @Test func idleProjectsAreTickedByTheAgeTheHeaderCounts() {
        func build(_ id: String, idleFor days: Double) -> StorageItem {
            StorageItem(
                id: id, category: .projects, name: id, detail: "detail", sizeBytes: 10,
                safety: .safe, action: .removePaths([URL(fileURLWithPath: "/tmp/\(id)")]),
                lastModified: Date.now.addingTimeInterval(-days * 86_400)
            )
        }
        let crossedSinceTheScan = build("crossed", idleFor: 90)
        let idle = build("idle", idleFor: 90)
        let model = ScanModel(scansAutomatically: false, items: [crossedSinceTheScan, idle])
        model.selectedIDs = []
        // Its facts as the last scan worked them out, when it was younger.
        _ = model.idleDays(for: build("crossed", idleFor: 50))
        let counted = model.listedItems.filter {
            (model.idleDays(for: $0) ?? 0) >= ScanModel.idleProjectDays
        }

        model.selectIdleProjects()

        #expect(counted.map(\.id) == ["idle"])
        #expect(model.selectedIDs == ["idle"])
    }
}

/// Returns its items at once.
private struct FixedProbe: StorageProbe {
    let items: [StorageItem]
    func probe() async -> [StorageItem] { items }
}

/// Holds a scan's catch-all pass until the test lets it go, so the test can
/// act while the scan is still running, at a known point in it.
private final class ScanGate: Sendable {
    private let reached: AsyncStream<Void>
    private let reachedContinuation: AsyncStream<Void>.Continuation
    private let released: AsyncStream<Void>
    private let releaseContinuation: AsyncStream<Void>.Continuation

    init() {
        (reached, reachedContinuation) = AsyncStream.makeStream()
        (released, releaseContinuation) = AsyncStream.makeStream()
    }

    func probe(returning items: [StorageItem] = []) -> any StorageProbe {
        GatedProbe(gate: self, items: items)
    }

    func waitUntilReached() async {
        for await _ in reached { break }
    }

    func release() {
        releaseContinuation.yield()
    }

    fileprivate func arrive() async {
        reachedContinuation.yield()
        for await _ in released { break }
    }

    private struct GatedProbe: StorageProbe {
        let gate: ScanGate
        let items: [StorageItem]

        func probe() async -> [StorageItem] {
            await gate.arrive()
            return items
        }
    }
}

/// Keeps the scans and deletes these tests run out of the history file,
/// which is the app's own, and leaves the defaults they touch as found.
private struct DefaultsIsolation {
    private static let keys = [ScanHistory.enabledKey, "shrunkItemDates", "movesSafeToTrash"]
    private let saved: [String: Any]

    init() {
        let defaults = UserDefaults.standard
        saved = Dictionary(uniqueKeysWithValues: Self.keys.compactMap { key in
            defaults.object(forKey: key).map { (key, $0) }
        })
        // Written directly rather than through the model's setting, which
        // deletes the history file when it is switched off.
        defaults.set(false, forKey: ScanHistory.enabledKey)
    }

    func restore() {
        for key in Self.keys {
            if let value = saved[key] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}
