import Darwin
import Foundation
import Testing
@testable import SysDataMenu

/// Verifies `FastWalker` (`getattrlistbulk`) and disk-validated `ScanCache`
/// correctness using isolated temporary caches so tests never read or write
/// the user's real cache file.
@Suite struct FastScanTests {
    private static func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func allocatedSize(of url: URL) throws -> Int64 {
        Int64(try #require(url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize))
    }

    @Test func fastWalkerRespectsCutoffAndSymlinks() throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-fastwalker")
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
        let external = try Self.makeTempDir("sysdata-ext")
        defer { try? fm.removeItem(at: external) }
        try Data(count: 512_000).write(to: external.appending(path: "big.bin"))
        try fm.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: external)

        let oldSize = try Self.allocatedSize(of: oldFile)
        let newSize = try Self.allocatedSize(of: newFile)

        let full = FastWalker.measure(at: root)
        #expect(full.bytes == oldSize + newSize)
        #expect(full.lastModified != nil)

        let cutoff = Date().addingTimeInterval(-3 * 86_400)
        let pruned = FastWalker.measure(at: root, olderThan: cutoff)
        #expect(pruned.bytes == oldSize)
    }

    @Test func scanCacheServesHitsAndInvalidatesOnMutation() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-cache")
        let cacheDir = try Self.makeTempDir("sysdata-cache-db")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: cacheDir)
        }
        let cache = ScanCache(storageURL: cacheDir.appending(path: "scan-cache.bin"))

        let fileA = root.appending(path: "a.bin")
        try Data(count: 100_000).write(to: fileA)

        let first = await cache.withActiveScan {
            await DiskSize.measure(at: root, cache: cache)
        }
        #expect(first.bytes >= 100_000)

        let fileB = root.appending(path: "b.bin")
        try Data(count: 200_000).write(to: fileB)
        cache.invalidate(url: root)

        let second = await cache.withActiveScan {
            await DiskSize.measure(at: root, cache: cache)
        }
        #expect(second.bytes >= first.bytes + 180_000)
    }

    @Test func libprocUVProcessCountSucceeds() async {
        let count = await PackageProbe.runningUVProcesses()
        #expect(count >= 0)
    }

    @Test func selfContainedHardLinkSubtreeIsCachedWithoutDoubleCounting() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-hl-internal")
        let cacheDir = try Self.makeTempDir("sysdata-hl-internal-db")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: cacheDir)
        }
        let cache = ScanCache(storageURL: cacheDir.appending(path: "scan-cache.bin"))

        let subA = root.appending(path: "subA")
        let subB = root.appending(path: "subB")
        try fm.createDirectory(at: subA, withIntermediateDirectories: true)
        try fm.createDirectory(at: subB, withIntermediateDirectories: true)

        // > 2 MB file hard-linked 4 times strictly inside subA (self-contained).
        let baseFile = subA.appending(path: "blob.bin")
        try Data(repeating: 0xAB, count: 2_200_000).write(to: baseFile)
        for i in 1...3 {
            try fm.linkItem(at: baseFile, to: subA.appending(path: "blob-link-\(i).bin"))
        }
        let siblingFile = subB.appending(path: "other.bin")
        try Data(repeating: 0xCD, count: 100_000).write(to: siblingFile)

        let baseSize = try Self.allocatedSize(of: baseFile)
        let siblingSize = try Self.allocatedSize(of: siblingFile)
        let realSubA = DiskSize.realPath(subA.path)

        let (measured, cachedSubA) = await cache.withActiveScan {
            let m = await DiskSize.measure(at: root, cache: cache)
            let subAHit = cache.lookupMeasurement(forRealPath: realSubA)
            return (m, subAHit)
        }

        #expect(measured.bytes == baseSize + siblingSize)
        #expect(cachedSubA?.bytes == baseSize)
        #expect(cachedSubA?.lastModified != nil)
    }

    @Test func crossSubtreeHardLinksAreNotIndividuallyCachedOrDoubleCounted() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-hl-cross")
        let cacheDir = try Self.makeTempDir("sysdata-hl-cross-db")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: cacheDir)
        }
        let cache = ScanCache(storageURL: cacheDir.appending(path: "scan-cache.bin"))

        let subA = root.appending(path: "subA")
        let subB = root.appending(path: "subB")
        try fm.createDirectory(at: subA, withIntermediateDirectories: true)
        try fm.createDirectory(at: subB, withIntermediateDirectories: true)

        let fileA = subA.appending(path: "shared.bin")
        let fileB = subB.appending(path: "shared.bin")
        try Data(repeating: 0x55, count: 2_200_000).write(to: fileA)
        try fm.linkItem(at: fileA, to: fileB)

        let sharedSize = try Self.allocatedSize(of: fileA)
        let realSubA = DiskSize.realPath(subA.path)
        let realSubB = DiskSize.realPath(subB.path)

        let (first, subACached, subBCached) = await cache.withActiveScan {
            let m = await DiskSize.measure(at: root, cache: cache)
            return (
                m,
                cache.lookupMeasurement(forRealPath: realSubA),
                cache.lookupMeasurement(forRealPath: realSubB)
            )
        }

        #expect(first.bytes == sharedSize)
        #expect(subACached == nil)
        #expect(subBCached == nil)

        let extra = subB.appending(path: "extra.bin")
        try Data(repeating: 0x11, count: 64_000).write(to: extra)
        let extraSize = try Self.allocatedSize(of: extra)
        cache.invalidate(url: subB)

        let second = await cache.withActiveScan {
            await DiskSize.measure(at: root, cache: cache)
        }
        #expect(second.bytes == sharedSize + extraSize)
    }

    /// Measuring one folder and then the folder holding it counts a file
    /// hard-linked between it and a sibling once (#31).
    @Test func childTotalWithOutsideLinkIsNotReusedByItsParent() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-hl-parent")
        let cacheDir = try Self.makeTempDir("sysdata-hl-parent-db")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: cacheDir)
        }
        let cache = ScanCache(storageURL: cacheDir.appending(path: "scan-cache.bin"))

        let first = root.appending(path: "R")
        let second = root.appending(path: "T")
        try fm.createDirectory(at: first, withIntermediateDirectories: true)
        try fm.createDirectory(at: second, withIntermediateDirectories: true)
        let original = first.appending(path: "shared.bin")
        try Data(repeating: 0x42, count: 2_200_000).write(to: original)
        try fm.linkItem(at: original, to: second.appending(path: "shared.bin"))
        let sharedSize = try Self.allocatedSize(of: original)
        let realFirst = DiskSize.realPath(first.path)

        let (standaloneHit, subtreeHit, parent) = await cache.withActiveScan {
            _ = await DiskSize.measure(at: first, cache: cache)
            let direct = cache.lookupMeasurement(forRealPath: realFirst)
            let asChild = cache.lookupMeasurement(forRealPath: realFirst, requireSelfContained: true)
            let total = await DiskSize.measure(at: root, cache: cache)
            return (direct, asChild, total)
        }
        #expect(standaloneHit?.bytes == sharedSize)
        #expect(subtreeHit == nil)
        #expect(parent.bytes == sharedSize)
    }

    /// Adding a hard link from an already-cached subtree into a sibling (e.g.
    /// a local `git clone`) must not double-count the file on the next scan.
    @Test func postCacheCrossSubtreeHardLinkDoesNotDoubleCount() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-hl-post")
        let cacheDir = try Self.makeTempDir("sysdata-hl-post-db")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: cacheDir)
        }
        let cacheFile = cacheDir.appending(path: "scan-cache.bin")
        let cache1 = ScanCache(storageURL: cacheFile)

        let subA = root.appending(path: "subA")
        let subB = root.appending(path: "subB")
        try fm.createDirectory(at: subA, withIntermediateDirectories: true)
        try fm.createDirectory(at: subB, withIntermediateDirectories: true)

        let blob = subA.appending(path: "blob.bin")
        let other = subB.appending(path: "other.bin")
        try Data(repeating: 0x33, count: 2_200_000).write(to: blob)
        try Data(repeating: 0x44, count: 100_000).write(to: other)

        let blobSize = try Self.allocatedSize(of: blob)
        let otherSize = try Self.allocatedSize(of: other)
        let realSubA = DiskSize.realPath(subA.path)

        // Scan 1 caches subA (>2 MB, single-link at the time) and persists to disk.
        let (first, cachedSubA) = await cache1.withActiveScan {
            let m = await DiskSize.measure(at: root, cache: cache1)
            return (m, cache1.lookupMeasurement(forRealPath: realSubA, requireSelfContained: true))
        }
        await cache1.flushPendingSave()
        #expect(first.bytes == blobSize + otherSize)
        #expect(cachedSubA?.bytes == blobSize)

        // Now create a hard link from subA/blob.bin into subB/blob-linked.bin.
        try fm.linkItem(at: blob, to: subB.appending(path: "blob-linked.bin"))

        // Reload cache from disk and invalidate subB (leaving subA cached if its
        // own directory mtime wasn't touched). Even if subA hits cache, subB's
        // unresolved linkCount=2 triggers the uncached fallback walk.
        let cache2 = ScanCache(storageURL: cacheFile)
        cache2.invalidate(url: subB)
        let second = await cache2.withActiveScan {
            await DiskSize.measure(at: root, cache: cache2)
        }
        #expect(second.bytes == blobSize + otherSize)
    }

    /// Files growing through an open file handle (never closed, so FSEvents
    /// emits nothing) must still report their exact new size across scans —
    /// both in small folders and buried inside large multi-file trees.
    @Test func openHandleFileGrowthInvalidatesAcrossScans() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-open-handle")
        let cacheDir = try Self.makeTempDir("sysdata-open-handle-db")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: cacheDir)
        }
        let cacheFile = cacheDir.appending(path: "scan-cache.bin")

        // Populate 25 files so `buried/deep/live.log` is neither the largest
        // nor the newest file at Scan 1 — specifically exercising the libproc
        // open-writable FD sweep + volatile persistence exclusion.
        let deep = root.appending(path: "buried/deep")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        let liveLog = deep.appending(path: "live.log")
        let fd = open(liveLog.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
        #expect(fd >= 0)
        var closed = false
        defer { if !closed && fd >= 0 { close(fd) } }

        let initialChunk = [UInt8](repeating: 0xAA, count: 4_096)
        _ = write(fd, initialChunk, initialChunk.count)
        let oldDate = Date().addingTimeInterval(-30 * 86_400)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: liveLog.path)

        for i in 0..<25 {
            let filler = root.appending(path: "filler-\(i).bin")
            try Data(repeating: UInt8(i), count: i < 8 ? 300_000 : 32_000).write(to: filler)
        }

        // Scan 1 while `live.log` is open.
        let cache1 = ScanCache(storageURL: cacheFile)
        let first = await cache1.withActiveScan {
            await DiskSize.measure(at: root, cache: cache1)
        }
        await cache1.flushPendingSave()

        // Grow `live.log` by 4 MB through the STILL-OPEN handle (no close!).
        let bigChunk = [UInt8](repeating: 0xBB, count: 4_000_000)
        _ = write(fd, bigChunk, bigChunk.count)

        let cache2 = ScanCache(storageURL: cacheFile)
        let second = await cache2.withActiveScan {
            await DiskSize.measure(at: root, cache: cache2)
        }
        await cache2.flushPendingSave()
        #expect(second.bytes >= first.bytes + 3_900_000)

        // Grow another 4 MB and close right before Scan 3 (0 ms sleep):
        // because Scan 2 saw the open writer and refused to persist `root`,
        // Scan 3 must still measure the full updated size immediately.
        _ = write(fd, bigChunk, bigChunk.count)
        close(fd)
        closed = true

        let cache3 = ScanCache(storageURL: cacheFile)
        let third = await cache3.withActiveScan {
            await DiskSize.measure(at: root, cache: cache3)
        }
        #expect(third.bytes >= second.bytes + 3_900_000)
    }

    /// A folder replaced by rename ("move old aside, move new in") must never
    /// keep the old folder's cached size, even with zero delay before rescan.
    @Test func folderReplacedByRenameInvalidatesAcrossScans() async throws {
        let fm = FileManager.default
        let parent = try Self.makeTempDir("sysdata-rename")
        let cacheDir = try Self.makeTempDir("sysdata-rename-db")
        defer {
            try? fm.removeItem(at: parent)
            try? fm.removeItem(at: cacheDir)
        }
        let cacheFile = cacheDir.appending(path: "scan-cache.bin")

        let target = parent.appending(path: "target")
        let replacement = parent.appending(path: "replacement")
        let aside = parent.appending(path: "aside")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createDirectory(at: replacement, withIntermediateDirectories: true)

        let bigFile = target.appending(path: "big.bin")
        let smallFile = replacement.appending(path: "small.bin")
        try Data(repeating: 0x11, count: 4_000_000).write(to: bigFile)
        try Data(repeating: 0x22, count: 100_000).write(to: smallFile)
        let smallSize = try Self.allocatedSize(of: smallFile)

        let cache1 = ScanCache(storageURL: cacheFile)
        let first = await cache1.withActiveScan {
            await DiskSize.measure(at: target, cache: cache1)
        }
        await cache1.flushPendingSave()
        #expect(first.bytes >= 4_000_000)

        // Replace `target` in place via rename.
        try fm.moveItem(at: target, to: aside)
        try fm.moveItem(at: replacement, to: target)

        // Reload fresh cache and rescan immediately (0 ms delay).
        let cache2 = ScanCache(storageURL: cacheFile)
        let second = await cache2.withActiveScan {
            await DiskSize.measure(at: target, cache: cache2)
        }
        #expect(second.bytes == smallSize)
    }

    /// Cached single-file items must invalidate immediately on in-place growth
    /// (both while open and after close).
    @Test func cachedSingleFileInvalidatesOnInPlaceGrowth() async throws {
        let fm = FileManager.default
        let dir = try Self.makeTempDir("sysdata-single-file")
        let cacheDir = try Self.makeTempDir("sysdata-single-file-db")
        defer {
            try? fm.removeItem(at: dir)
            try? fm.removeItem(at: cacheDir)
        }
        let cacheFile = cacheDir.appending(path: "scan-cache.bin")

        let file = dir.appending(path: "image.bin")
        try Data(repeating: 0xAA, count: 1_000_000).write(to: file)

        let cache1 = ScanCache(storageURL: cacheFile)
        let first = await cache1.withActiveScan {
            await DiskSize.measure(at: file, cache: cache1)
        }
        await cache1.flushPendingSave()
        #expect(first.bytes >= 1_000_000)

        // Grow in place via open handle without closing.
        let fd = open(file.path, O_WRONLY | O_APPEND)
        #expect(fd >= 0)
        defer { if fd >= 0 { close(fd) } }
        let extra = [UInt8](repeating: 0xBB, count: 5_000_000)
        _ = write(fd, extra, extra.count)

        let cache2 = ScanCache(storageURL: cacheFile)
        let second = await cache2.withActiveScan {
            await DiskSize.measure(at: file, cache: cache2)
        }
        #expect(second.bytes >= 5_900_000)
    }

    @Test func directorySizesPreservesLastModifiedInSharedCache() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-dirsizes-mod")
        let cacheDir = try Self.makeTempDir("sysdata-dirsizes-mod-db")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: cacheDir)
        }
        let cache = ScanCache(storageURL: cacheDir.appending(path: "scan-cache.bin"))

        let leaf = root.appending(path: "level1/level2")
        try fm.createDirectory(at: leaf, withIntermediateDirectories: true)
        let payload = leaf.appending(path: "big.bin")
        try Data(repeating: 0x77, count: 2_200_000).write(to: payload)

        let realLeaf = DiskSize.realPath(leaf.path)
        let (sizes, cachedLeaf) = await cache.withActiveScan {
            let s = DiskSize.directorySizes(under: root, maxDepth: 2, cache: cache)
            let hit = cache.lookupMeasurement(forRealPath: realLeaf)
            return (s, hit)
        }

        #expect((sizes[realLeaf] ?? 0) >= 1_200_000)
        #expect(cachedLeaf != nil)
        #expect(cachedLeaf?.bytes == sizes[realLeaf])
        #expect(cachedLeaf?.lastModified != nil)
    }

    @Test func latestModificationDateSkipsPackagesAndRespectsCache() async throws {
        let fm = FileManager.default
        let project = try Self.makeTempDir("sysdata-proj-act")
        let cacheDir = try Self.makeTempDir("sysdata-proj-act-db")
        defer {
            try? fm.removeItem(at: project)
            try? fm.removeItem(at: cacheDir)
        }
        let cache = ScanCache(storageURL: cacheDir.appending(path: "scan-cache.bin"))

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

        let initial = await cache.withActiveScan {
            ProjectProbe.lastActivity(in: project, cache: cache)
        }
        let days = initial.flatMap { Calendar.current.dateComponents([.day], from: $0, to: .now).day }
        #expect(days == 45)

        // Modify an existing source file in place (even without explicit invalidation):
        // watchedFiles stamp validation catches it immediately.
        try write("src/main.swift", daysAgo: 2)

        let updated = await cache.withActiveScan {
            ProjectProbe.lastActivity(in: project, cache: cache)
        }
        let updatedDays = updated.flatMap { Calendar.current.dateComponents([.day], from: $0, to: .now).day }
        #expect(updatedDays == 2)
    }

    /// An ephemeral cache (`storageURL == nil`) clears all entries at the end of
    /// each scan so nothing outlives the scan.
    @Test func ephemeralCacheDoesNotOutliveTheScan() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-ephemeral")
        defer { try? fm.removeItem(at: root) }
        let real = DiskSize.realPath(root.path)

        let cache = ScanCache()
        let stored = await cache.withActiveScan {
            cache.storeMeasurement(DiskSize.Measurement(bytes: 100, lastModified: nil), forRealPath: real)
            cache.storeActivityDate(.now, forRealPath: real)
            return cache.lookupActivityDate(forRealPath: real) != nil
        }
        #expect(stored)
        let leftover = await cache.withActiveScan { cache.lookupActivityDate(forRealPath: real) }
        #expect(leftover == nil)
    }

    @Test func crossScanPersistenceReloadsFromDiskAndClearAllRemovesFile() async throws {
        let fm = FileManager.default
        let root = try Self.makeTempDir("sysdata-persist")
        let cacheDir = try Self.makeTempDir("sysdata-persist-db")
        defer {
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: cacheDir)
        }
        let cacheFile = cacheDir.appending(path: "scan-cache.bin")
        let file = root.appending(path: "payload.bin")
        try Data(repeating: 0x5A, count: 1_200_000).write(to: file)
        let expected = try Self.allocatedSize(of: file)
        let realRoot = DiskSize.realPath(root.path)
        // Let fseventsd commit the setup file creation before Scan 1 captures its watermark.
        try await Task.sleep(for: .milliseconds(200))

        let cache1 = ScanCache(storageURL: cacheFile)
        let first = await cache1.withActiveScan {
            await DiskSize.measure(at: root, cache: cache1)
        }
        await cache1.flushPendingSave()
        #expect(first.bytes == expected)
        #expect(fm.fileExists(atPath: cacheFile.path))

        // Reload in a fresh instance and verify the entry is served from disk.
        let cache2 = ScanCache(storageURL: cacheFile)
        let hit = await cache2.withActiveScan {
            cache2.lookupMeasurement(forRealPath: realRoot)
        }
        #expect(hit?.bytes == expected)

        cache2.clearAll()
        #expect(!fm.fileExists(atPath: cacheFile.path))
        let afterClear = await cache2.withActiveScan {
            cache2.lookupMeasurement(forRealPath: realRoot)
        }
        #expect(afterClear == nil)
    }

    @Test func binaryCodecRoundTripsAndRejectsCorruptInput() {
        let dirStamp = ScanCache.EntryStamp(
            dev: 16_777_234, ino: 123_456_789, mode: UInt16(S_IFDIR),
            mtimeSec: 1_700_000_000, mtimeNsec: 123_456_789,
            ctimeSec: 1_700_000_001, ctimeNsec: 987_654_321,
            size: 0, blocks: 0, nlink: 0
        )
        let fileStamp = ScanCache.EntryStamp(
            dev: 16_777_234, ino: 987_654_321, mode: UInt16(S_IFREG),
            mtimeSec: 1_700_000_100, mtimeNsec: 500,
            ctimeSec: 1_700_000_100, ctimeNsec: 500,
            size: 4_096, blocks: 8, nlink: 1
        )
        let watched = [ScanCache.WatchedFile(relativePath: "sub/data.bin", stamp: fileStamp)]

        let payload = ScanCache.DiskPayload(
            version: ScanCache.schemaVersion,
            volumeUUID: "11111111-2222-3333-4444-555555555555",
            eventID: 987_654_321,
            measurements: [
                "/Users/test/a": .init(
                    bytes: 12_345_678,
                    lastModified: Date(timeIntervalSince1970: 1_700_000_000.25),
                    isSelfContained: true,
                    stamp: dirStamp,
                    watchedFiles: watched
                ),
                "/Users/test/file": .init(
                    bytes: 4_096,
                    lastModified: nil,
                    isSelfContained: false,
                    stamp: fileStamp,
                    watchedFiles: []
                ),
            ],
            directorySizes: [
                "/Users/test/lib": .init(
                    skippingFingerprint: 0xDEAD_BEEF_CAFE_BABE,
                    maxDepth: 3,
                    stamp: dirStamp,
                    skippedUnderRoot: ["/Users/test/lib/Caches"],
                    watchedFiles: watched,
                    sizes: ["/Users/test/lib": 500_000_000, "/Users/test/lib/sub": 400_000_000]
                ),
            ],
            projectActivities: [
                "/Users/test/dev/app": .init(
                    date: Date(timeIntervalSince1970: 1_710_000_000.5),
                    stamp: dirStamp,
                    gitIndexStamp: fileStamp,
                    watchedFiles: watched
                ),
                "/Users/test/dev/empty": .init(
                    date: nil,
                    stamp: dirStamp,
                    gitIndexStamp: nil,
                    watchedFiles: []
                ),
            ]
        )

        let encoded = ScanCache.encodeBinary(payload)
        let decoded = ScanCache.decodeBinary(encoded)
        #expect(decoded == payload)

        var badMagic = encoded
        badMagic[0] ^= 0xFF
        #expect(ScanCache.decodeBinary(badMagic) == nil)
        #expect(ScanCache.decodeBinary(encoded.prefix(encoded.count / 2)) == nil)
        #expect(ScanCache.decodeBinary(encoded + Data([0x00])) == nil)
    }

    @Test func directorySizesIgnoresDirtyEventsInsideSkippedSubtrees() {
        let root = "/Users/test/Library"
        let dirStamp = ScanCache.EntryStamp(
            dev: 1, ino: 2, mode: UInt16(S_IFDIR),
            mtimeSec: 100, mtimeNsec: 0, ctimeSec: 100, ctimeNsec: 0,
            size: 0, blocks: 0, nlink: 0
        )
        let entry = ScanCache.CachedDirectorySizes(
            skippingFingerprint: 42,
            maxDepth: 3,
            stamp: dirStamp,
            skippedUnderRoot: [
                "/Users/test/Library/Application Support/Browser",
                "/Users/test/Library/Caches",
            ],
            watchedFiles: [],
            sizes: [root: 1_000_000_000]
        )

        let skippedDirty: Set<String> = [
            "/Users/test/Library/Application Support/Browser/Default/WebStorage",
            "/Users/test/Library/Caches/com.example.app/fsCachedData",
        ]
        let skippedAncestors: Set<String> = [
            root, "/Users/test/Library/Application Support",
            "/Users/test/Library/Application Support/Browser",
            "/Users/test/Library/Caches",
        ]
        #expect(!ScanCache.shouldInvalidateDirectorySizes(
            root, entry: entry, dirtyAncestors: skippedAncestors,
            dirtyPaths: skippedDirty, recursiveDirtyPaths: []
        ))

        let unskippedDirty: Set<String> = ["/Users/test/Library/Application Support/UnknownApp/data"]
        #expect(ScanCache.shouldInvalidateDirectorySizes(
            root, entry: entry, dirtyAncestors: [root, "/Users/test/Library/Application Support"],
            dirtyPaths: unskippedDirty, recursiveDirtyPaths: []
        ))

        #expect(ScanCache.shouldInvalidateDirectorySizes(
            root, entry: entry, dirtyAncestors: skippedAncestors,
            dirtyPaths: skippedDirty, recursiveDirtyPaths: ["/Users/test/Library/Caches"]
        ))
    }
}
