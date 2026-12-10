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
    /// through a handle that stays open, must not reach the next scan. Uses
    /// its own cache: other suites' scans keep the shared one open.
    @Test func measurementsDoNotOutliveTheScan() async {
        let cache = ScanCache()
        let path = "/private/tmp/sysdata-outlive-\(UUID().uuidString)"
        let stored = await cache.withActiveScan {
            cache.storeMeasurement(DiskSize.Measurement(bytes: 100, lastModified: nil), forRealPath: path)
            cache.storeActivityDate(.now, forRealPath: path)
            return cache.lookupActivityDate(forRealPath: path) != nil
        }
        #expect(stored)
        // The activity lookup does not check the disk, so only clearing at
        // the end of the scan can make it miss.
        let leftover = await cache.withActiveScan { cache.lookupActivityDate(forRealPath: path) }
        #expect(leftover == nil)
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

    /// `ATTR_FILE_ALLOCSIZE` already covers every fork of a file, so adding
    /// the resource fork's allocation on top counted it twice.
    @Test func resourceForkIsCountedOnce() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-rsrc-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "forked.bin")
        try Data(repeating: 0x2A, count: 1_000).write(to: file)
        let fork = [UInt8](repeating: 0x5A, count: 100_000)
        let rc = fork.withUnsafeBytes { raw in
            setxattr(file.path, "com.apple.ResourceFork", raw.baseAddress, raw.count, 0, 0)
        }
        try #require(rc == 0)

        var st = stat()
        try #require(lstat(file.path, &st) == 0)
        let onDisk = Int64(st.st_blocks) * 512
        #expect(onDisk > 100_000, "the fork is allocated to the file")

        #expect(FastWalker.measure(at: file).bytes == onDisk)
        #expect(FastWalker.measure(at: root).bytes == onDisk)
        let sizes = FastWalker.directorySizes(under: root, maxDepth: 1)
        #expect(sizes[DiskSize.realPath(root.path)] == onDisk)
    }

    /// A mount point reports the device of the directory it covers, so the
    /// walk took a volume mounted inside the measured folder as part of it.
    @Test(.timeLimit(.minutes(2))) func walkersDoNotEnterAVolumeMountedInside() throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appending(path: "sysdata-mount-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: work) }
        let root = work.appending(path: "root")
        let mountPoint = root.appending(path: "mnt")
        try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let image = work.appending(path: "volume.dmg")

        guard Self.hdiutil(["create", "-size", "10m", "-fs", "APFS", "-volname", "SysDataTest", image.path]),
              Self.hdiutil(["attach", "-nobrowse", "-mountpoint", mountPoint.path, image.path])
        else { try Test.cancel("hdiutil could not create or attach a disk image") }
        defer { _ = Self.hdiutil(["detach", "-force", mountPoint.path]) }

        let local = root.appending(path: "local.bin")
        try Data(repeating: 0x01, count: 10_000).write(to: local)
        let oldDate = Date().addingTimeInterval(-20 * 86_400)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: local.path)
        try Data(repeating: 0x02, count: 2_000_000).write(to: mountPoint.appending(path: "mounted.bin"))
        let localSize = Int64(try #require(local.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize))

        #expect(FastWalker.measure(at: root).bytes == localSize)
        let sizes = FastWalker.directorySizes(under: root, maxDepth: 2)
        #expect(sizes[DiskSize.realPath(root.path)] == localSize)
        #expect(sizes[DiskSize.realPath(mountPoint.path)] == nil)
        let latest = try #require(FastWalker.latestModificationDate(in: root, skippingNames: []))
        #expect(abs(latest.timeIntervalSince(oldDate)) < 1, "the newer file on the mounted volume is not activity here")
    }

    /// Deleting a symlinked location removes only the link, so the target's
    /// bytes and dates must not be offered as space to get back.
    @Test func symlinkedRootMeasuresAsNothing() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-symroot-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let target = root.appending(path: "target")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let file = target.appending(path: "payload.bin")
        try Data(repeating: 0x33, count: 500_000).write(to: file)

        let dirLink = root.appending(path: "dir-link")
        let fileLink = root.appending(path: "file-link")
        try fm.createSymbolicLink(at: dirLink, withDestinationURL: target)
        try fm.createSymbolicLink(at: fileLink, withDestinationURL: file)

        for link in [dirLink, fileLink] {
            let measured = FastWalker.measure(at: link)
            #expect(measured.bytes == 0, "\(link.lastPathComponent)")
            #expect(measured.lastModified == nil, "\(link.lastPathComponent)")
        }
        #expect(FastWalker.measure(at: target).bytes >= 500_000)
    }

    /// open(2) refuses a path longer than `PATH_MAX`, and the walkers open
    /// every directory by its full path, so a deeply nested folder counted
    /// as empty.
    @Test func filesBeyondPathMaxAreMeasured() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "sysdata-deep-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { Self.removeDeepTree(root) }

        // mkdirat from each new directory, since the full path soon exceeds
        // what mkdir(2) accepts.
        let component = String(repeating: "d", count: 200)
        var fd = open(root.path, O_RDONLY | O_DIRECTORY)
        try #require(fd >= 0)
        var depthPath = root.path
        for _ in 0..<8 {
            try #require(mkdirat(fd, component, 0o755) == 0)
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY)
            close(fd)
            try #require(next >= 0)
            fd = next
            depthPath += "/" + component
        }
        #expect(depthPath.utf8.count > Int(PATH_MAX))
        let fileFD = openat(fd, "deep.bin", O_WRONLY | O_CREAT, 0o644)
        close(fd)
        try #require(fileFD >= 0)
        let payload = [UInt8](repeating: 0x44, count: 300_000)
        let written = payload.withUnsafeBytes { write(fileFD, $0.baseAddress, $0.count) }
        var st = stat()
        fstat(fileFD, &st)
        close(fileFD)
        try #require(written == payload.count)
        let onDisk = Int64(st.st_blocks) * 512

        #expect(FastWalker.measure(at: root).bytes == onDisk)
        let sizes = FastWalker.directorySizes(under: root, maxDepth: 1)
        #expect(sizes[DiskSize.realPath(root.path)] == onDisk)
        let latest = FastWalker.latestModificationDate(in: root, skippingNames: [])
        #expect(latest != nil)
    }

    private static func removeDeepTree(_ url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/rm")
        process.arguments = ["-rf", url.path]
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }

    private static func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
