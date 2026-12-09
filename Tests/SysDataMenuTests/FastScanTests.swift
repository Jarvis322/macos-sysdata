import Foundation
import Testing
@testable import SysDataMenu

/// Verifies `FastWalker` (`getattrlistbulk`) and `ScanCache` correctness:
/// allocated sizes, modification cutoff filtering, symlink safety, and
/// immediate invalidation after mutations. Serialized because the scan cache
/// is shared: one test's scan would keep another's answers alive.
@Suite(.serialized) struct FastScanTests {
    @Test func fastWalkerRespectsCutoffAndSymlinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-fastwalker-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let sub = root.appending(path: "sub")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)

        let oldFile = sub.appending(path: "old.bin")
        let newFile = sub.appending(path: "new.bin")
        try Data(count: 64_000).write(to: oldFile)
        try Data(count: 128_000).write(to: newFile)

        let oldDate = Date().addingTimeInterval(-10 * 86_400)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldFile.path)

        // Symlink pointing outside must never be traversed or counted.
        let external = fm.temporaryDirectory.appending(path: "sysdata-ext-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: external) }
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        try Data(count: 512_000).write(to: external.appending(path: "big.bin"))
        try fm.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: external)

        let oldSize = Int64(try #require(oldFile.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize))
        let newSize = Int64(try #require(newFile.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize))

        let full = FastWalker.measure(at: root)
        #expect(full.bytes == oldSize + newSize)
        #expect(full.lastModified != nil)

        let cutoff = Date().addingTimeInterval(-3 * 86_400)
        let pruned = FastWalker.measure(at: root, olderThan: cutoff)
        #expect(pruned.bytes == oldSize)
    }

    @Test func scanCacheServesHitsAndInvalidatesOnMutation() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-cache-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let fileA = root.appending(path: "a.bin")
        try Data(count: 100_000).write(to: fileA)

        let first = await ScanCache.shared.withActiveScan {
            await DiskSize.measure(at: root)
        }
        #expect(first.bytes >= 100_000)

        // Mutate the directory and invalidate explicitly (the way reclaim/shrink does).
        let fileB = root.appending(path: "b.bin")
        try Data(count: 200_000).write(to: fileB)
        ScanCache.shared.invalidate(url: root)

        let second = await ScanCache.shared.withActiveScan {
            await DiskSize.measure(at: root)
        }
        #expect(second.bytes >= first.bytes + 180_000)
    }

    @Test func libprocUVProcessCountSucceeds() async {
        let count = await PackageProbe.runningUVProcesses()
        #expect(count >= 0)
    }

    @Test func selfContainedHardLinkSubtreeIsCachedWithoutDoubleCounting() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-hl-internal-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let subA = root.appending(path: "subA")
        let subB = root.appending(path: "subB")
        try fm.createDirectory(at: subA, withIntermediateDirectories: true)
        try fm.createDirectory(at: subB, withIntermediateDirectories: true)

        // > 1 MB file hard-linked 4 times strictly inside subA (self-contained).
        let baseFile = subA.appending(path: "blob.bin")
        try Data(repeating: 0xAB, count: 1_200_000).write(to: baseFile)
        for i in 1...3 {
            try fm.linkItem(at: baseFile, to: subA.appending(path: "blob-link-\(i).bin"))
        }
        let siblingFile = subB.appending(path: "other.bin")
        try Data(repeating: 0xCD, count: 100_000).write(to: siblingFile)

        let baseSize = Int64(try #require(baseFile.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize))
        let siblingSize = Int64(try #require(siblingFile.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize))
        let realSubA = DiskSize.realPath(subA.path)

        let (measured, cachedSubA) = await ScanCache.shared.withActiveScan {
            let m = await DiskSize.measure(at: root)
            let subAHit = ScanCache.shared.lookupMeasurement(forRealPath: realSubA)
            return (m, subAHit)
        }

        // Exact deduplicated byte count AND subA cached because all 4 links live inside subA.
        #expect(measured.bytes == baseSize + siblingSize)
        #expect(cachedSubA?.bytes == baseSize)
        #expect(cachedSubA?.lastModified != nil)
    }

    @Test func crossSubtreeHardLinksAreNotIndividuallyCachedOrDoubleCounted() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-hl-cross-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let subA = root.appending(path: "subA")
        let subB = root.appending(path: "subB")
        try fm.createDirectory(at: subA, withIntermediateDirectories: true)
        try fm.createDirectory(at: subB, withIntermediateDirectories: true)

        // > 1 MB file hard-linked *across* subA and subB.
        let fileA = subA.appending(path: "shared.bin")
        let fileB = subB.appending(path: "shared.bin")
        try Data(repeating: 0x55, count: 1_200_000).write(to: fileA)
        try fm.linkItem(at: fileA, to: fileB)

        let sharedSize = Int64(try #require(fileA.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize))
        let realSubA = DiskSize.realPath(subA.path)
        let realSubB = DiskSize.realPath(subB.path)

        let (first, subACached, subBCached) = await ScanCache.shared.withActiveScan {
            let m = await DiskSize.measure(at: root)
            return (
                m,
                ScanCache.shared.lookupMeasurement(forRealPath: realSubA),
                ScanCache.shared.lookupMeasurement(forRealPath: realSubB)
            )
        }

        #expect(first.bytes == sharedSize)
        // Neither child is self-contained, so neither may be individually cached.
        #expect(subACached == nil)
        #expect(subBCached == nil)

        // Mutate subB and invalidate subB (which also invalidates root), leaving subA untouched.
        let extra = subB.appending(path: "extra.bin")
        try Data(repeating: 0x11, count: 64_000).write(to: extra)
        let extraSize = Int64(try #require(extra.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize))
        ScanCache.shared.invalidate(url: subB)

        let second = await ScanCache.shared.withActiveScan {
            await DiskSize.measure(at: root)
        }
        // Must count the cross-linked file exactly ONCE, never twice.
        #expect(second.bytes == sharedSize + extraSize)
    }

    @Test func directorySizesPreservesLastModifiedInSharedCache() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-dirsizes-mod-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        let leaf = root.appending(path: "level1/level2")
        try fm.createDirectory(at: leaf, withIntermediateDirectories: true)
        let payload = leaf.appending(path: "big.bin")
        try Data(repeating: 0x77, count: 1_200_000).write(to: payload)

        let realLeaf = DiskSize.realPath(leaf.path)
        let (sizes, cachedLeaf) = await ScanCache.shared.withActiveScan {
            let s = DiskSize.directorySizes(under: root, maxDepth: 2)
            let hit = ScanCache.shared.lookupMeasurement(forRealPath: realLeaf)
            return (s, hit)
        }

        #expect((sizes[realLeaf] ?? 0) >= 1_200_000)
        #expect(cachedLeaf != nil)
        #expect(cachedLeaf?.bytes == sizes[realLeaf])
        #expect(cachedLeaf?.lastModified != nil)
    }

    @Test func latestModificationDateSkipsPackagesAndRespectsCache() async throws {
        let fm = FileManager.default
        let project = fm.temporaryDirectory.appending(path: "sysdata-proj-act-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: project) }

        func write(_ rel: String, daysAgo: Double) throws {
            let url = project.appending(path: rel)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("hello".utf8).write(to: url)
            try fm.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-daysAgo * 86_400)],
                ofItemAtPath: url.path
            )
        }

        try write("src/main.swift", daysAgo: 45)
        try write("node_modules/pkg/index.js", daysAgo: 0)
        try write("Demo.xcodeproj/project.pbxproj", daysAgo: 0)

        let initial = await ScanCache.shared.withActiveScan {
            ProjectProbe.lastActivity(in: project)
        }
        let days = initial.flatMap { Calendar.current.dateComponents([.day], from: $0, to: .now).day }
        #expect(days == 45)

        // Edit a source file, invalidate cache, and confirm updated activity date is returned.
        try write("src/feature/New.swift", daysAgo: 2)
        ScanCache.shared.invalidate(url: project)

        let updated = await ScanCache.shared.withActiveScan {
            ProjectProbe.lastActivity(in: project)
        }
        let updatedDays = updated.flatMap { Calendar.current.dateComponents([.day], from: $0, to: .now).day }
        #expect(updatedDays == 2)
    }

    /// A total that FSEvents would never invalidate, such as a log growing
    /// through a handle that stays open, must not reach the next scan.
    @Test func measurementsDoNotOutliveTheScan() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-outlive-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.appending(path: "app.log")
        try Data(count: 100_000).write(to: log)

        let first = await ScanCache.shared.withActiveScan { await DiskSize.measure(at: root) }

        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x6C, count: 2_000_000))
        // Flushed so the blocks are allocated, but still open, as a log is.
        try handle.synchronize()
        defer { try? handle.close() }

        let second = await ScanCache.shared.withActiveScan { await DiskSize.measure(at: root) }
        #expect(second.bytes >= first.bytes + 1_900_000)
    }

    /// Measuring one folder and then the folder holding it, in the same scan,
    /// counts a file hard-linked between it and a sibling once (#31).
    @Test func childTotalWithOutsideLinkIsNotReusedByItsParent() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-hl-parent-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let first = root.appending(path: "R")
        let second = root.appending(path: "T")
        try fm.createDirectory(at: first, withIntermediateDirectories: true)
        try fm.createDirectory(at: second, withIntermediateDirectories: true)
        let original = first.appending(path: "shared.bin")
        try Data(repeating: 0x42, count: 2_000_000).write(to: original)
        try fm.linkItem(at: original, to: second.appending(path: "shared.bin"))
        let sharedSize = Int64(try #require(
            original.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize
        ))

        let parent = await ScanCache.shared.withActiveScan {
            _ = await DiskSize.measure(at: first)
            return await DiskSize.measure(at: root)
        }
        #expect(parent.bytes == sharedSize)
    }
}
