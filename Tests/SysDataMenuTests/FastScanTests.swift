import Foundation
import Testing
@testable import SysDataMenu

/// Verifies `FastWalker` (`getattrlistbulk`) and `ScanCache` correctness:
/// allocated sizes, modification cutoff filtering, symlink safety, and
/// immediate invalidation after mutations.
@Suite struct FastScanTests {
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

    @Test func scanCacheBinaryCodecRoundTripsAndRejectsCorruptInput() {
        let payload = ScanCache.DiskPayload(
            version: ScanCache.schemaVersion,
            volumeUUID: "11111111-2222-3333-4444-555555555555",
            eventID: 987_654_321,
            measurements: [
                "/Users/test/a": .init(bytes: 12_345_678, lastModified: Date(timeIntervalSince1970: 1_700_000_000.25)),
                "/Users/test/empty": .init(bytes: 0, lastModified: nil),
            ],
            directorySizes: [
                "/Users/test/lib": .init(
                    skippingFingerprint: 0xDEAD_BEEF_CAFE_BABE,
                    maxDepth: 3,
                    skippedUnderRoot: ["/Users/test/lib/Caches"],
                    sizes: ["/Users/test/lib": 500_000_000, "/Users/test/lib/sub": 400_000_000]
                ),
            ],
            commands: [
                "simctl": .init(output: Data("{\"devices\":{}}".utf8), watchedPaths: ["/Users/test/Library/Developer"]),
                "empty-cmd": .init(output: nil, watchedPaths: []),
            ],
            projectActivities: [
                "/Users/test/dev/app": .init(date: Date(timeIntervalSince1970: 1_710_000_000.5)),
                "/Users/test/dev/empty": .init(date: nil),
            ]
        )

        let encoded = ScanCache.encodeBinary(payload)
        let decoded = ScanCache.decodeBinary(encoded)
        #expect(decoded == payload)

        // Corrupt magic, truncated buffer, and trailing garbage must all be rejected cleanly.
        var badMagic = encoded
        badMagic[0] ^= 0xFF
        #expect(ScanCache.decodeBinary(badMagic) == nil)
        #expect(ScanCache.decodeBinary(encoded.prefix(encoded.count / 2)) == nil)
        #expect(ScanCache.decodeBinary(encoded + Data([0x00])) == nil)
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

    @Test func directorySizesIgnoresDirtyEventsInsideSkippedSubtrees() {
        let root = "/Users/test/Library"
        let entry = ScanCache.CachedDirectorySizes(
            skippingFingerprint: 42,
            maxDepth: 3,
            skippedUnderRoot: [
                "/Users/test/Library/Application Support/Google",
                "/Users/test/Library/Caches",
            ],
            sizes: [root: 1_000_000_000]
        )

        // Normal write strictly inside a skipped subtree must NOT invalidate `~/Library`.
        let skippedDirty: Set<String> = [
            "/Users/test/Library/Application Support/Google/Chrome/Default/WebStorage",
            "/Users/test/Library/Caches/com.apple.Safari/fsCachedData",
        ]
        let skippedAncestors: Set<String> = [
            root, "/Users/test/Library/Application Support",
            "/Users/test/Library/Application Support/Google",
            "/Users/test/Library/Caches",
        ]
        #expect(!ScanCache.shouldInvalidateDirectorySizes(
            root, entry: entry, dirtyAncestors: skippedAncestors,
            dirtyPaths: skippedDirty, recursiveDirtyPaths: []
        ))

        // Write outside skipped subtrees MUST invalidate `~/Library`.
        let unskippedDirty: Set<String> = ["/Users/test/Library/Application Support/UnknownApp/data"]
        #expect(ScanCache.shouldInvalidateDirectorySizes(
            root, entry: entry, dirtyAncestors: [root, "/Users/test/Library/Application Support"],
            dirtyPaths: unskippedDirty, recursiveDirtyPaths: []
        ))

        // Dropped/recursive event MUST invalidate conservatively.
        #expect(ScanCache.shouldInvalidateDirectorySizes(
            root, entry: entry, dirtyAncestors: skippedAncestors,
            dirtyPaths: skippedDirty, recursiveDirtyPaths: ["/Users/test/Library/Caches"]
        ))
    }
}
