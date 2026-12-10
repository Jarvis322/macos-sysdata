import Foundation
import os
import Testing
@testable import SysDataMenu

/// A directory read on a file system that stopped answering never returns.
/// The scan must give up on that one location and finish (#27), and must
/// never give up on a walk that is merely long.
@Suite struct StalledWalkTests {
    @Test(.timeLimit(.minutes(1))) func aWalkThatStopsReadingIsGivenUpOn() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }

        let result = await DiskSize.watched(stallLimit: .milliseconds(600), checkEvery: .milliseconds(100)) { progress in
            progress.advance()
            // Blocked, the way a read on a dead network share is.
            release.wait()
            return 42
        }

        #expect(result == nil)
    }

    /// The watchdog marks the walk it gives up on, so the walk stops taking
    /// helper threads and storing totals that miss the unanswered folder.
    @Test(.timeLimit(.minutes(1))) func aWalkGivenUpOnIsMarkedAbandoned() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let seen = OSAllocatedUnfairLock<DiskSize.WalkProgress?>(initialState: nil)

        let result = await DiskSize.watched(stallLimit: .milliseconds(600), checkEvery: .milliseconds(100)) { progress in
            seen.withLock { $0 = progress }
            release.wait()
            return 42
        }

        #expect(result == nil)
        #expect(seen.withLock { $0 }?.isAbandoned == true)
    }

    /// Slots held by a walk stuck in the kernel go back to the budget when it
    /// is abandoned, and its late releases do not hand them back twice.
    @Test func abandoningAWalkReturnsItsHelperSlotsOnce() {
        let budget = FastWalker.HelperBudget(capacity: 2)
        let stuck = DiskSize.WalkProgress()
        let next = DiskSize.WalkProgress()

        #expect(budget.tryAcquire(for: stuck))
        #expect(budget.tryAcquire(for: stuck))
        #expect(!budget.tryAcquire(for: next), "the stuck walk holds every slot")

        budget.abandon(stuck)
        #expect(!budget.tryAcquire(for: stuck), "an abandoned walk takes no more helpers")
        #expect(budget.tryAcquire(for: next))
        #expect(budget.tryAcquire(for: next))

        // The stuck reads return at last and their helpers release.
        budget.release(for: stuck)
        budget.release(for: stuck)
        #expect(!budget.tryAcquire(for: nil), "the stuck walk's slots were not returned twice")
        budget.release(for: next)
        #expect(budget.tryAcquire(for: nil))
    }

    /// A walk that finishes after it was given up on returns nothing and
    /// leaves no totals in the scan cache for the next walk to reuse.
    @Test func anAbandonedWalkStoresNothingInTheScanCache() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-abandoned-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let sub = root.appending(path: "sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 0x10, count: 2_000_000).write(to: sub.appending(path: "payload.bin"))
        let realRoot = DiskSize.realPath(root.path)
        let realSub = DiskSize.realPath(sub.path)

        let progress = DiskSize.WalkProgress()
        FastWalker.HelperBudget(capacity: 1).abandon(progress)

        let (measured, sizes, cachedRoot, cachedSub) = await ScanCache.shared.withActiveScan {
            let measured = FastWalker.measure(at: root, progress: progress)
            let sizes = FastWalker.directorySizes(under: root, maxDepth: 1, progress: progress)
            return (
                measured, sizes,
                ScanCache.shared.lookupMeasurement(forRealPath: realRoot),
                ScanCache.shared.lookupMeasurement(forRealPath: realSub)
            )
        }

        #expect(measured.bytes == 0)
        #expect(sizes.isEmpty)
        #expect(cachedRoot == nil)
        #expect(cachedSub == nil)
    }

    /// Slow is not stalled: a walk that keeps reading entries is waited for
    /// however long it takes.
    @Test(.timeLimit(.minutes(1))) func aSlowWalkThatKeepsReadingIsWaitedFor() async {
        let result = await DiskSize.watched(stallLimit: .milliseconds(600), checkEvery: .milliseconds(100)) { progress in
            for _ in 0..<12 {
                progress.advance()
                Thread.sleep(forTimeInterval: 0.2)
            }
            return 42
        }

        #expect(result == 42, "2.4 s of steady reading outlasts the 0.6 s limit and still finishes")
    }

    @Test func anUnansweredLocationIsListedWithoutASizeOrADelete() {
        let url = URL(fileURLWithPath: "/Volumes/share/stuck")
        let item = ProbeSupport.unansweredItem(id: "x", category: .apps, name: "stuck", url: url)

        #expect(item.sizeBytes == nil)
        #expect(item.action.isManual, "a folder nobody could measure is not offered for deletion")
        #expect(item.claimedURLs.contains(url), "the catch-all must not walk into it again")
    }
}
