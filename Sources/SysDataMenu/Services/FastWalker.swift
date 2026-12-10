import Darwin
import Foundation
import os

/// High-throughput macOS directory walker built on `getattrlistbulk(2)`.
///
/// Key optimizations:
/// - Fetches `ATTR_CMN_OBJTYPE`, `ATTR_CMN_DEVID`, `ATTR_CMN_MODTIME`,
///   `ATTR_CMN_FILEID`, `ATTR_FILE_LINKCOUNT` and `ATTR_FILE_ALLOCSIZE` in
///   64 KB bulk kernel batches with zero Foundation/ObjC allocations per file.
///   `ATTR_FILE_ALLOCSIZE` already covers every fork, so the resource fork is
///   never added on top of it.
/// - Stays on the starting volume, preventing walks from descending into
///   mounted DMGs, FSKit volumes or cryptex images (such as
///   `/private/var/run/com.apple.security.cryptexd/mnt/*`). A mount point
///   reports the device of the directory it covers, so children flagged by
///   `ATTR_DIR_MOUNTSTATUS` are never opened, and every opened directory is
///   checked with `fstat` against the starting device.
/// - Fans subdirectories across a globally bounded helper pool with reusable
///   bulk buffers and releases helper slots before waiting on nested groups so
///   large trees saturate Apple Silicon cores without starving the pool.
/// - Participates in `ScanCache` hierarchical subtree caching (depths 1–6)
///   with exact self-contained hard-link accounting (`seen == linkCount`), so
///   editing one file inside a large multi-hundred-thousand-file folder only
///   re-walks the modified leaf directory — even when sibling folders contain
///   internal hard links (e.g., cloned `.git/objects`).
enum FastWalker {
    /// Bounded helper budget sized to saturate Apple Silicon SSD IOPS while
    /// avoiding VFS lock oversubscription alongside concurrent probes.
    private static let maxHelpers = max(ProcessInfo.processInfo.activeProcessorCount / 2, 4)
    private static let helperPool = DispatchQueue(
        label: "local.sysdata.fastwalker",
        qos: .userInitiated,
        attributes: .concurrent
    )
    static let helpers = HelperBudget(capacity: maxHelpers)

    /// The process-wide count of helper threads walks may run on. Slots are
    /// recorded against the walk that took them, so when the watchdog gives
    /// up on a walk stuck in the kernel its slots return to the budget at
    /// once instead of leaving every later scan single-threaded.
    final class HelperBudget: Sendable {
        let capacity: Int
        private let active = OSAllocatedUnfairLock(initialState: 0)

        init(capacity: Int) {
            self.capacity = capacity
        }

        func tryAcquire(for walk: DiskSize.WalkProgress?) -> Bool {
            guard let walk else { return take() }
            return walk.recordHelper { self.take() }
        }

        func release(for walk: DiskSize.WalkProgress?) {
            // An abandoned walk's slots were already handed back.
            if let walk, !walk.forgetHelper() { return }
            active.withLock { $0 -= 1 }
        }

        /// Stops `walk` from taking more slots and hands back the ones it holds.
        func abandon(_ walk: DiskSize.WalkProgress) {
            let held = walk.markAbandoned()
            if held > 0 {
                active.withLock { $0 -= held }
            }
        }

        private func take() -> Bool {
            active.withLock { active in
                guard active < capacity else { return false }
                active += 1
                return true
            }
        }
    }

    /// Tracks ownership of one helper-pool slot so a helper can release its
    /// slot right before blocking on a nested `DispatchGroup.wait()` without
    /// ever double-releasing in `defer`.
    private struct HelperSlot {
        var held: Bool
        let walk: DiskSize.WalkProgress?

        mutating func releaseIfHeld() {
            if held {
                held = false
                FastWalker.helpers.release(for: walk)
            }
        }
    }

    /// Reusable 64 KB bulk buffers so helper tasks don't zero-allocate 64 KB
    /// on every subdirectory spawn.
    private static let bulkBufferSize = 64 * 1024
    private static let bufferPool = OSAllocatedUnfairLock<[[UInt8]]>(initialState: [])

    private static func borrowBuffer() -> [UInt8] {
        if let existing = bufferPool.withLock({ $0.popLast() }) {
            return existing
        }
        return [UInt8](repeating: 0, count: bulkBufferSize)
    }

    private static func returnBuffer(_ buf: [UInt8]) {
        bufferPool.withLock { pool in
            if pool.count < maxHelpers * 2 {
                pool.append(buf)
            }
        }
    }

    // MARK: - Hard-link deduplication

    struct InodeKey: Hashable, Sendable {
        let device: dev_t
        let fileID: UInt64
    }

    /// Tracks how many links of a multi-link inode have been observed inside a
    /// subtree. Once `seen >= linkCount`, every link to that inode lives inside
    /// the subtree, so the entry cancels out and the subtree is self-contained
    /// and safe to cache independently of sibling subtrees.
    private struct MultiLinkCount: Sendable {
        var seen: UInt32
        let linkCount: UInt32
    }

    /// Thread-safe hard-link tracker. Only locked when `linkCount > 1`, so
    /// ordinary single-link files (>99% of a typical disk) acquire zero locks.
    final class HardLinkSet: Sendable {
        private let seen = OSAllocatedUnfairLock<Set<InodeKey>>(initialState: [])

        func isFirstSighting(device: dev_t, fileID: UInt64) -> Bool {
            let key = InodeKey(device: device, fileID: fileID)
            return seen.withLock { $0.insert(key).inserted }
        }
    }

    // MARK: - Bulk attribute request

    private static func makeAttrList() -> attrlist {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_MODTIME)
            | attrgroup_t(ATTR_CMN_FILEID)
        list.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        list.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT)
            | attrgroup_t(ATTR_FILE_ALLOCSIZE)
        return list
    }

    private static func makeActivityAttrList() -> attrlist {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
            | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_MODTIME)
        list.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        return list
    }

    /// Whether a directory entry is a mount point or an automount trigger.
    /// Its `ATTR_CMN_DEVID` is that of the directory it covers, so a device
    /// comparison alone lets a walk into the mounted volume, and opening a
    /// trigger mounts a network share.
    @inline(__always)
    private static func isMountBoundary(returned: attribute_set_t, field: UnsafeRawPointer) -> Bool {
        guard (returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS)) != 0 else { return false }
        let status = field.loadUnaligned(as: UInt32.self)
        return (status & UInt32(DIR_MNTSTATUS_MNTPOINT | DIR_MNTSTATUS_TRIGGER)) != 0
    }

    /// Whether an opened directory lies on `rootDev`. Backstop for mount
    /// points the listing did not flag, on file systems that do not report a
    /// mount status.
    @inline(__always)
    private static func isOnDevice(_ fd: Int32, _ rootDev: dev_t) -> Bool {
        var st = stat()
        return fstat(fd, &st) != 0 || st.st_dev == rootDev
    }

    /// Opens a directory the walk reached, by its full path. A path longer
    /// than `PATH_MAX`, which open(2) refuses, is opened in pieces with
    /// openat(2), each short enough, so a deeply nested folder is measured
    /// instead of silently counting as empty.
    private static func openDirectory(_ path: UnsafePointer<CChar>) -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = open(path, flags)
        guard fd < 0, errno == ENAMETOOLONG else { return fd }

        let length = strlen(path)
        let limit = Int(PATH_MAX) - 1
        var dirFD = AT_FDCWD
        var start = 0
        while start < length {
            var end = length
            if end - start > limit {
                // Cut at the last slash that keeps the piece under the limit.
                end = start + limit
                while end > start && path[end] != CChar(UInt8(ascii: "/")) { end -= 1 }
            }
            guard end > start else {
                if dirFD != AT_FDCWD { close(dirFD) }
                return -1
            }
            var piece = Array(UnsafeBufferPointer(start: path + start, count: end - start))
            piece.append(0)
            let next = openat(dirFD, piece, flags)
            if dirFD != AT_FDCWD { close(dirFD) }
            guard next >= 0 else { return -1 }
            dirFD = next
            start = end + 1
        }
        return dirFD
    }

    /// Reads the next batch of entries. A read a signal interrupted is
    /// retried, and so is one `EAGAIN` per batch; either used to end the
    /// directory as if it were empty. Other failures return `count == -1`
    /// with the error.
    private static func readBulk(
        fd: Int32, attrList: inout attrlist, bulkBuf: inout [UInt8]
    ) -> (count: Int32, error: Int32) {
        var retriedAgain = false
        while true {
            let count = bulkBuf.withUnsafeMutableBytes { raw -> Int32 in
                getattrlistbulk(fd, &attrList, raw.baseAddress, raw.count, 0)
            }
            if count >= 0 { return (count, 0) }
            let err = errno
            if err == EINTR { continue }
            if err == EAGAIN && !retriedAgain {
                retriedAgain = true
                continue
            }
            return (count, err)
        }
    }

    /// Compact storage for child directory names collected from one directory
    /// batch without allocating a Swift `String` per entry.
    private struct ChildNames {
        var bytes: [UInt8] = []
        var offsets: [Int] = []

        mutating func append(_ ptr: UnsafePointer<UInt8>, length: Int) {
            guard length > 0 else { return }
            offsets.append(bytes.count)
            bytes.append(contentsOf: UnsafeBufferPointer(start: ptr, count: length))
            bytes.append(0)
        }

        var count: Int { offsets.count }
    }

    // MARK: - Single-file measurement

    private static func measureSingleFile(path: String, st: stat, cutoffSec: Int?, cutoffNsec: Int?) -> DiskSize.Measurement {
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return DiskSize.Measurement(bytes: 0, lastModified: nil)
        }
        let sec = st.st_mtimespec.tv_sec
        let nsec = st.st_mtimespec.tv_nsec
        if let cSec = cutoffSec, let cNsec = cutoffNsec {
            if sec > cSec || (sec == cSec && nsec > cNsec) {
                return DiskSize.Measurement(bytes: 0, lastModified: nil)
            }
        }
        let bytes = allocatedBytesForSingleFile(path: path, fallbackStat: st)
        let modDate = Date(timeIntervalSince1970: Double(sec) + Double(nsec) / 1e9)
        return DiskSize.Measurement(bytes: bytes, lastModified: modDate)
    }

    private static func allocatedBytesForSingleFile(path: String, fallbackStat st: stat) -> Int64 {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        list.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE)
        var buf = [UInt8](repeating: 0, count: 64)
        let rc = path.withCString { cPath in
            buf.withUnsafeMutableBytes { raw in
                getattrlist(cPath, &list, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW))
            }
        }
        guard rc == 0 else {
            return Int64(st.st_blocks) * 512
        }
        return buf.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return Int64(st.st_blocks) * 512 }
            var cursor = base.advanced(by: MemoryLayout<UInt32>.size)
            let returned = cursor.loadUnaligned(as: attribute_set_t.self)
            cursor = cursor.advanced(by: MemoryLayout<attribute_set_t>.size)
            guard (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 else {
                return Int64(st.st_blocks) * 512
            }
            return cursor.loadUnaligned(as: off_t.self)
        }
    }

    // MARK: - Subtree caching thresholds

    /// Subtrees down to this depth are checked against / stored into `ScanCache`
    /// when a scan is active and `cutoff == nil`, so editing one file inside a
    /// deeply nested tool or cache directory only re-walks the modified branch.
    private static let subtreeCacheMaxDepth = 6
    private static let subtreeCacheMinEntries = 32
    private static let subtreeCacheMinBytes: Int64 = 1 * 1024 * 1024
    private static let deepSubtreeCacheMinEntries = 256
    private static let deepSubtreeCacheMinBytes: Int64 = 10 * 1024 * 1024

    private static func shouldCacheSubtree(depth: Int, entries: Int, bytes: Int64) -> Bool {
        if depth <= 4 {
            return entries >= subtreeCacheMinEntries || bytes >= subtreeCacheMinBytes
        }
        return entries >= deepSubtreeCacheMinEntries || bytes >= deepSubtreeCacheMinBytes
    }

    // MARK: - Public: measure

    static func measure(
        at url: URL, olderThan cutoff: Date? = nil, progress: DiskSize.WalkProgress? = nil
    ) -> DiskSize.Measurement {
        let rawPath = url.path
        var st = stat()
        guard lstat(rawPath, &st) == 0 else {
            return DiskSize.Measurement(bytes: 0, lastModified: nil)
        }

        let cutoffSec: Int?
        let cutoffNsec: Int?
        if let cutoff {
            let interval = cutoff.timeIntervalSince1970
            let sec = Int(floor(interval))
            let nsec = Int((interval - Double(sec)) * 1e9)
            cutoffSec = sec
            cutoffNsec = nsec
        } else {
            cutoffSec = nil
            cutoffNsec = nil
        }

        let rootDev = st.st_dev
        let fileType = st.st_mode & S_IFMT
        // A symlink is measured as nothing, its target's bytes and dates
        // included: deleting the location removes only the link, so its
        // target's size is space the user would not get back.
        if fileType == S_IFLNK {
            return DiskSize.Measurement(bytes: 0, lastModified: nil)
        }
        if fileType != S_IFDIR {
            return measureSingleFile(path: rawPath, st: st, cutoffSec: cutoffSec, cutoffNsec: cutoffNsec)
        }

        let realRoot = DiskSize.realPath(rawPath)
        let cacheSubtrees = cutoff == nil && ScanCache.shared.isActive && DiskSize.isOnBootVolume(url)
        let hardLinks = HardLinkSet()

        let result = walkMeasureTree(
            rootPath: realRoot,
            rootDev: rootDev,
            cutoffSec: cutoffSec,
            cutoffNsec: cutoffNsec,
            cacheSubtrees: cacheSubtrees,
            hardLinks: hardLinks,
            progress: progress
        )
        // Only a total whose hard links all stay inside the folder can stand
        // in for walking it again: a parent walked later would otherwise count
        // a link that leads outside once here and once where it leads (#31).
        if cacheSubtrees, result.isSelfContainedForCache, progress?.isAbandoned != true {
            ScanCache.shared.storeMeasurement(result.measurement, forRealPath: realRoot)
        }
        return result.measurement
    }

    private struct MeasureAccum: Sendable {
        var bytes: Int64 = 0
        var entries: Int = 0
        /// Multi-link inodes observed inside this subtree whose total seen
        /// links have not yet reached `linkCount`. `nil` means every hard link
        /// inside this subtree is self-contained (zero links escape to sibling
        /// subtrees), so the subtree is safe to cache independently.
        var externalLinks: [InodeKey: MultiLinkCount]?
        var hasModTime = false
        var maxSec: Int = Int.min
        var maxNsec: Int = 0

        var isSelfContainedForCache: Bool {
            externalLinks == nil
        }

        var hasAnyContribution: Bool {
            bytes > 0 || entries > 0 || hasModTime || externalLinks != nil
        }

        mutating func recordModTime(sec: Int, nsec: Int) {
            if !hasModTime || sec > maxSec || (sec == maxSec && nsec > maxNsec) {
                hasModTime = true
                maxSec = sec
                maxNsec = nsec
            }
        }

        mutating func recordMultiLink(device: dev_t, fileID: UInt64, linkCount: UInt32) {
            guard linkCount > 1 else { return }
            let key = InodeKey(device: device, fileID: fileID)
            if var map = externalLinks {
                if var existing = map[key] {
                    existing.seen &+= 1
                    if existing.seen >= existing.linkCount {
                        map.removeValue(forKey: key)
                    } else {
                        map[key] = existing
                    }
                } else {
                    map[key] = MultiLinkCount(seen: 1, linkCount: linkCount)
                }
                externalLinks = map.isEmpty ? nil : map
            } else {
                externalLinks = [key: MultiLinkCount(seen: 1, linkCount: linkCount)]
            }
        }

        mutating func merge(_ other: MeasureAccum) {
            bytes += other.bytes
            entries += other.entries
            if let otherLinks = other.externalLinks, !otherLinks.isEmpty {
                var merged = externalLinks ?? [:]
                for (key, incoming) in otherLinks {
                    if var existing = merged[key] {
                        existing.seen &+= incoming.seen
                        if existing.seen >= existing.linkCount {
                            merged.removeValue(forKey: key)
                        } else {
                            merged[key] = existing
                        }
                    } else if incoming.seen < incoming.linkCount {
                        merged[key] = incoming
                    }
                }
                externalLinks = merged.isEmpty ? nil : merged
            }
            if other.hasModTime {
                recordModTime(sec: other.maxSec, nsec: other.maxNsec)
            }
        }

        var measurement: DiskSize.Measurement {
            let modDate: Date? = hasModTime
                ? Date(timeIntervalSince1970: Double(maxSec) + Double(maxNsec) / 1e9)
                : nil
            return DiskSize.Measurement(bytes: bytes, lastModified: modDate)
        }
    }

    private static func walkMeasureTree(
        rootPath: String,
        rootDev: dev_t,
        cutoffSec: Int?,
        cutoffNsec: Int?,
        cacheSubtrees: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?
    ) -> MeasureAccum {
        var pathBuf = Array(rootPath.utf8)
        while pathBuf.count > 1 && pathBuf.last == UInt8(ascii: "/") {
            pathBuf.removeLast()
        }
        pathBuf.append(0)

        var bulkBuf = borrowBuffer()
        defer { returnBuffer(bulkBuf) }
        var noSlot = HelperSlot(held: false, walk: progress)

        return measureSubtree(
            pathBuf: &pathBuf,
            depth: 0,
            rootDev: rootDev,
            bulkBuf: &bulkBuf,
            cutoffSec: cutoffSec,
            cutoffNsec: cutoffNsec,
            cacheSubtrees: cacheSubtrees,
            hardLinks: hardLinks,
            progress: progress,
            helperSlot: &noSlot
        )
    }

    /// Measures one directory subtree, using hierarchical `ScanCache` for
    /// `depth <= subtreeCacheMaxDepth` and falling back to a flat fast DFS for
    /// deeper subtrees.
    private static func measureSubtree(
        pathBuf: inout [UInt8],
        depth: Int,
        rootDev: dev_t,
        bulkBuf: inout [UInt8],
        cutoffSec: Int?,
        cutoffNsec: Int?,
        cacheSubtrees: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        helperSlot: inout HelperSlot
    ) -> MeasureAccum {
        // A walk the watchdog gave up on is incomplete; finish it quickly.
        if progress?.isAbandoned == true { return MeasureAccum() }

        // For shallow subtrees (depths 1..subtreeCacheMaxDepth), check ScanCache first.
        var cachedPathKey: String?
        if cacheSubtrees && depth >= 1 && depth <= subtreeCacheMaxDepth {
            let key = String(decoding: pathBuf.dropLast(), as: UTF8.self)
            if let hit = ScanCache.shared.lookupMeasurement(forRealPath: key) {
                var accum = MeasureAccum(bytes: hit.bytes, entries: 1)
                if let date = hit.lastModified {
                    let interval = date.timeIntervalSince1970
                    let sec = Int(floor(interval))
                    let nsec = Int((interval - Double(sec)) * 1e9)
                    accum.recordModTime(sec: sec, nsec: nsec)
                }
                progress?.advance()
                return accum
            }
            cachedPathKey = key
        }

        let fd = pathBuf.withUnsafeBufferPointer { buf -> Int32 in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) { cStr in
                openDirectory(cStr)
            }
        }
        guard fd >= 0 else { return MeasureAccum() }
        guard isOnDevice(fd, rootDev) else {
            close(fd)
            return MeasureAccum()
        }

        var local = MeasureAccum()
        var children = ChildNames()
        let bulkOK = readDirectoryBulkForMeasure(
            fd: fd,
            rootDev: rootDev,
            bulkBuf: &bulkBuf,
            cutoffSec: cutoffSec,
            cutoffNsec: cutoffNsec,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            children: &children
        )
        if !bulkOK {
            readDirectoryFallbackForMeasure(
                fd: fd,
                rootDev: rootDev,
                cutoffSec: cutoffSec,
                cutoffNsec: cutoffNsec,
                hardLinks: hardLinks,
                progress: progress,
                local: &local,
                children: &children
            )
        }
        close(fd)

        if children.count > 0 {
            let baseLen = pathBuf.count - 1
            let needsSlash = baseLen > 0 && pathBuf[baseLen - 1] != UInt8(ascii: "/")
            let nextDepth = depth + 1

            let group = DispatchGroup()
            let sharedAccum = OSAllocatedUnfairLock(initialState: MeasureAccum())
            var spawnedHelpers = false

            for idx in 0..<children.count {
                let start = children.offsets[idx]
                var end = start
                while children.bytes[end] != 0 { end += 1 }
                let nameLen = end - start

                if children.count - idx > 1 && helpers.tryAcquire(for: progress) {
                    spawnedHelpers = true
                    var childPath = [UInt8]()
                    childPath.reserveCapacity(baseLen + (needsSlash ? 1 : 0) + nameLen + 1)
                    childPath.append(contentsOf: pathBuf[0..<baseLen])
                    if needsSlash { childPath.append(UInt8(ascii: "/")) }
                    childPath.append(contentsOf: children.bytes[start..<end])
                    childPath.append(0)
                    let frozenPath = childPath

                    group.enter()
                    helperPool.async {
                        var childSlot = HelperSlot(held: true, walk: progress)
                        defer {
                            childSlot.releaseIfHeld()
                            group.leave()
                        }
                        var hp = frozenPath
                        var hb = borrowBuffer()
                        defer { returnBuffer(hb) }
                        let sub: MeasureAccum
                        if cacheSubtrees && nextDepth <= subtreeCacheMaxDepth {
                            sub = measureSubtree(
                                pathBuf: &hp,
                                depth: nextDepth,
                                rootDev: rootDev,
                                bulkBuf: &hb,
                                cutoffSec: cutoffSec,
                                cutoffNsec: cutoffNsec,
                                cacheSubtrees: cacheSubtrees,
                                hardLinks: hardLinks,
                                progress: progress,
                                helperSlot: &childSlot
                            )
                        } else {
                            var deep = MeasureAccum()
                            let deepGroup = DispatchGroup()
                            let deepShared = OSAllocatedUnfairLock(initialState: MeasureAccum())
                            var deepSpawned = false
                            measureDeepRecursive(
                                pathBuf: &hp,
                                rootDev: rootDev,
                                bulkBuf: &hb,
                                cutoffSec: cutoffSec,
                                cutoffNsec: cutoffNsec,
                                hardLinks: hardLinks,
                                progress: progress,
                                local: &deep,
                                group: deepGroup,
                                sharedAccum: deepShared,
                                spawnedHelpers: &deepSpawned
                            )
                            if deepSpawned {
                                childSlot.releaseIfHeld()
                                deepGroup.wait()
                                deep.merge(deepShared.withLock { $0 })
                            }
                            sub = deep
                        }
                        if sub.hasAnyContribution {
                            sharedAccum.withLock { $0.merge(sub) }
                        }
                    }
                } else {
                    pathBuf.removeLast()
                    if needsSlash { pathBuf.append(UInt8(ascii: "/")) }
                    pathBuf.append(contentsOf: children.bytes[start..<end])
                    pathBuf.append(0)

                    if cacheSubtrees && nextDepth <= subtreeCacheMaxDepth {
                        let sub = measureSubtree(
                            pathBuf: &pathBuf,
                            depth: nextDepth,
                            rootDev: rootDev,
                            bulkBuf: &bulkBuf,
                            cutoffSec: cutoffSec,
                            cutoffNsec: cutoffNsec,
                            cacheSubtrees: cacheSubtrees,
                            hardLinks: hardLinks,
                            progress: progress,
                            helperSlot: &helperSlot
                        )
                        local.merge(sub)
                    } else {
                        measureDeepRecursive(
                            pathBuf: &pathBuf,
                            rootDev: rootDev,
                            bulkBuf: &bulkBuf,
                            cutoffSec: cutoffSec,
                            cutoffNsec: cutoffNsec,
                            hardLinks: hardLinks,
                            progress: progress,
                            local: &local,
                            group: group,
                            sharedAccum: sharedAccum,
                            spawnedHelpers: &spawnedHelpers
                        )
                    }

                    pathBuf.removeSubrange(baseLen..<pathBuf.count)
                    pathBuf.append(0)
                }
            }

            if spawnedHelpers {
                helperSlot.releaseIfHeld()
                group.wait()
                local.merge(sharedAccum.withLock { $0 })
            }
        }

        // Persist heavy self-contained subtrees into ScanCache so future scans
        // skip them even if a sibling subtree changes.
        if let key = cachedPathKey,
           local.isSelfContainedForCache,
           progress?.isAbandoned != true,
           shouldCacheSubtree(depth: depth, entries: local.entries, bytes: local.bytes) {
            ScanCache.shared.storeMeasurement(local.measurement, forRealPath: key)
        }

        return local
    }

    private static func measureDeepRecursive(
        pathBuf: inout [UInt8],
        rootDev: dev_t,
        bulkBuf: inout [UInt8],
        cutoffSec: Int?,
        cutoffNsec: Int?,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        group: DispatchGroup,
        sharedAccum: OSAllocatedUnfairLock<MeasureAccum>,
        spawnedHelpers: inout Bool
    ) {
        if progress?.isAbandoned == true { return }
        let fd = pathBuf.withUnsafeBufferPointer { buf -> Int32 in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) { cStr in
                openDirectory(cStr)
            }
        }
        guard fd >= 0 else { return }
        guard isOnDevice(fd, rootDev) else {
            close(fd)
            return
        }

        var children = ChildNames()
        let bulkOK = readDirectoryBulkForMeasure(
            fd: fd,
            rootDev: rootDev,
            bulkBuf: &bulkBuf,
            cutoffSec: cutoffSec,
            cutoffNsec: cutoffNsec,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            children: &children
        )
        if !bulkOK {
            readDirectoryFallbackForMeasure(
                fd: fd,
                rootDev: rootDev,
                cutoffSec: cutoffSec,
                cutoffNsec: cutoffNsec,
                hardLinks: hardLinks,
                progress: progress,
                local: &local,
                children: &children
            )
        }
        close(fd)

        guard children.count > 0 else { return }

        let baseLen = pathBuf.count - 1
        let needsSlash = baseLen > 0 && pathBuf[baseLen - 1] != UInt8(ascii: "/")

        for idx in 0..<children.count {
            let start = children.offsets[idx]
            var end = start
            while children.bytes[end] != 0 { end += 1 }
            let nameLen = end - start

            if children.count - idx > 1 && helpers.tryAcquire(for: progress) {
                spawnedHelpers = true
                var childPath = [UInt8]()
                childPath.reserveCapacity(baseLen + (needsSlash ? 1 : 0) + nameLen + 1)
                childPath.append(contentsOf: pathBuf[0..<baseLen])
                if needsSlash { childPath.append(UInt8(ascii: "/")) }
                childPath.append(contentsOf: children.bytes[start..<end])
                childPath.append(0)
                let frozenPath = childPath

                group.enter()
                helperPool.async {
                    defer {
                        helpers.release(for: progress)
                        group.leave()
                    }
                    var hp = frozenPath
                    var hb = borrowBuffer()
                    defer { returnBuffer(hb) }
                    var hl = MeasureAccum()
                    var ignored = false
                    measureDeepRecursive(
                        pathBuf: &hp,
                        rootDev: rootDev,
                        bulkBuf: &hb,
                        cutoffSec: cutoffSec,
                        cutoffNsec: cutoffNsec,
                        hardLinks: hardLinks,
                        progress: progress,
                        local: &hl,
                        group: group,
                        sharedAccum: sharedAccum,
                        spawnedHelpers: &ignored
                    )
                    let final = hl
                    if final.hasAnyContribution {
                        sharedAccum.withLock { $0.merge(final) }
                    }
                }
            } else {
                pathBuf.removeLast()
                if needsSlash { pathBuf.append(UInt8(ascii: "/")) }
                pathBuf.append(contentsOf: children.bytes[start..<end])
                pathBuf.append(0)

                measureDeepRecursive(
                    pathBuf: &pathBuf,
                    rootDev: rootDev,
                    bulkBuf: &bulkBuf,
                    cutoffSec: cutoffSec,
                    cutoffNsec: cutoffNsec,
                    hardLinks: hardLinks,
                    progress: progress,
                    local: &local,
                    group: group,
                    sharedAccum: sharedAccum,
                    spawnedHelpers: &spawnedHelpers
                )

                pathBuf.removeSubrange(baseLen..<pathBuf.count)
                pathBuf.append(0)
            }
        }
    }

    private static func readDirectoryBulkForMeasure(
        fd: Int32,
        rootDev: dev_t,
        bulkBuf: inout [UInt8],
        cutoffSec: Int?,
        cutoffNsec: Int?,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        children: inout ChildNames
    ) -> Bool {
        var attrList = makeAttrList()
        while true {
            let (count, err) = readBulk(fd: fd, attrList: &attrList, bulkBuf: &bulkBuf)
            if count == 0 {
                return true
            }
            if count < 0 {
                if err == ENOTSUP || err == EINVAL || err == ENOSYS {
                    return false
                }
                return true
            }
            let batchCount = Int(count)
            local.entries += batchCount
            progress?.advance(by: batchCount)

            bulkBuf.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var entryPtr = base
                let bufEnd = base.advanced(by: raw.count)
                for _ in 0..<count {
                    guard entryPtr.advanced(by: MemoryLayout<UInt32>.size) <= bufEnd else { break }
                    let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                    guard entryLen > 0, entryPtr.advanced(by: entryLen) <= bufEnd else { break }
                    let nextEntry = entryPtr.advanced(by: entryLen)
                    var field = entryPtr.advanced(by: MemoryLayout<UInt32>.size)

                    let returned = field.loadUnaligned(as: attribute_set_t.self)
                    field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                    if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                        let entryErr = field.loadUnaligned(as: UInt32.self)
                        field = field.advanced(by: MemoryLayout<UInt32>.size)
                        if entryErr != 0 {
                            entryPtr = nextEntry
                            continue
                        }
                    }

                    var namePtr: UnsafePointer<UInt8>?
                    var nameLen = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                        let nameRef = field.loadUnaligned(as: attrreference_t.self)
                        let strStart = field.advanced(by: Int(nameRef.attr_dataoffset))
                        let rawLen = Int(nameRef.attr_length)
                        if rawLen > 0 && strStart.advanced(by: rawLen) <= nextEntry {
                            let bytesPtr = strStart.assumingMemoryBound(to: UInt8.self)
                            var len = rawLen
                            while len > 0 && bytesPtr[len - 1] == 0 { len -= 1 }
                            namePtr = bytesPtr
                            nameLen = len
                        }
                        field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                    }

                    var dev: dev_t = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
                        dev = field.loadUnaligned(as: dev_t.self)
                        field = field.advanced(by: MemoryLayout<dev_t>.size)
                    }

                    var objType: fsobj_type_t = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                        objType = field.loadUnaligned(as: fsobj_type_t.self)
                        field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                    }

                    var modSec = 0
                    var modNsec = 0
                    var hasMod = false
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                        let ts = field.loadUnaligned(as: timespec.self)
                        modSec = ts.tv_sec
                        modNsec = ts.tv_nsec
                        hasMod = true
                        field = field.advanced(by: MemoryLayout<timespec>.size)
                    }

                    var fileID: UInt64 = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0 {
                        fileID = field.loadUnaligned(as: UInt64.self)
                        field = field.advanced(by: MemoryLayout<UInt64>.size)
                    }

                    if objType == UInt32(VDIR.rawValue) {
                        // Do not cross mount boundaries into mounted DMGs,
                        // cryptex runtime images, or external volumes.
                        if let namePtr, nameLen > 0, !isDotOrDotDot(namePtr, length: nameLen),
                           (dev == 0 || dev == rootDev),
                           !isMountBoundary(returned: returned, field: field) {
                            children.append(namePtr, length: nameLen)
                        }
                    } else if objType == UInt32(VREG.rawValue) {
                        var linkCount: UInt32 = 1
                        if (returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT)) != 0 {
                            linkCount = field.loadUnaligned(as: UInt32.self)
                            field = field.advanced(by: MemoryLayout<UInt32>.size)
                        }
                        var allocBytes: Int64 = 0
                        var gotAlloc = false
                        if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 {
                            allocBytes = field.loadUnaligned(as: off_t.self)
                            gotAlloc = true
                        }

                        var excludedByCutoff = false
                        if hasMod, let cSec = cutoffSec, let cNsec = cutoffNsec {
                            if modSec > cSec || (modSec == cSec && modNsec > cNsec) {
                                excludedByCutoff = true
                            }
                        }

                        if !excludedByCutoff {
                            if !gotAlloc, let namePtr {
                                var st = stat()
                                let ok = namePtr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) {
                                    fstatat(fd, $0, &st, AT_SYMLINK_NOFOLLOW) == 0
                                }
                                if ok {
                                    allocBytes = Int64(st.st_blocks) * 512
                                    linkCount = UInt32(st.st_nlink)
                                    dev = st.st_dev
                                    fileID = st.st_ino
                                }
                            }
                            if linkCount > 1 {
                                local.recordMultiLink(device: dev, fileID: fileID, linkCount: linkCount)
                            }
                            let isFirst = linkCount <= 1 || hardLinks.isFirstSighting(device: dev, fileID: fileID)
                            if isFirst {
                                local.bytes += allocBytes
                                if hasMod {
                                    local.recordModTime(sec: modSec, nsec: modNsec)
                                }
                            }
                        }
                    }

                    entryPtr = nextEntry
                }
            }
        }
    }

    private static func readDirectoryFallbackForMeasure(
        fd: Int32,
        rootDev: dev_t,
        cutoffSec: Int?,
        cutoffNsec: Int?,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        children: inout ChildNames
    ) {
        let dupFD = dup(fd)
        guard dupFD >= 0, let dir = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return
        }
        defer { closedir(dir) }

        var batchCount = 0
        while let entry = readdir(dir) {
            batchCount += 1
            if batchCount >= 256 {
                local.entries += batchCount
                progress?.advance(by: batchCount)
                batchCount = 0
            }
            let nameLen = Int(entry.pointee.d_namlen)
            withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen + 1) { u8 in
                    guard nameLen > 0, !isDotOrDotDot(u8, length: nameLen) else { return }
                    let dtype = Int32(entry.pointee.d_type)
                    if dtype == DT_LNK { return }

                    var st = stat()
                    let ok = u8.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) {
                        fstatat(fd, $0, &st, AT_SYMLINK_NOFOLLOW) == 0
                    }
                    guard ok else { return }
                    let mode = st.st_mode & S_IFMT
                    if mode == S_IFDIR {
                        if st.st_dev == rootDev {
                            children.append(u8, length: nameLen)
                        }
                    } else if mode == S_IFREG {
                        let sec = st.st_mtimespec.tv_sec
                        let nsec = st.st_mtimespec.tv_nsec
                        if let cSec = cutoffSec, let cNsec = cutoffNsec {
                            if sec > cSec || (sec == cSec && nsec > cNsec) { return }
                        }
                        if st.st_nlink > 1 {
                            local.recordMultiLink(device: st.st_dev, fileID: st.st_ino, linkCount: UInt32(st.st_nlink))
                        }
                        let isFirst = st.st_nlink <= 1
                            || hardLinks.isFirstSighting(device: st.st_dev, fileID: st.st_ino)
                        if isFirst {
                            local.bytes += Int64(st.st_blocks) * 512
                            local.recordModTime(sec: sec, nsec: nsec)
                        }
                    }
                }
            }
        }
        if batchCount > 0 {
            local.entries += batchCount
            progress?.advance(by: batchCount)
        }
    }

    // MARK: - Public: directorySizes

    private struct VolumeToken: @unchecked Sendable {
        let value: NSObject
    }

    private static func volumeToken(forPath path: String) -> VolumeToken? {
        guard let id = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject else {
            return nil
        }
        return VolumeToken(value: id)
    }

    /// Parallel, `getattrlistbulk`-powered replacement for `DiskSize.directorySizes`.
    /// Reuses cached self-contained subtrees from `ScanCache` when active.
    static func directorySizes(
        under root: URL, maxDepth: Int, skipping: Set<String> = [], progress: DiskSize.WalkProgress? = nil
    ) -> [String: Int64] {
        let rootPath = DiskSize.realPath(root.path)
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return [:]
        }
        let rootDev = rootStat.st_dev
        let rootVolumeID = volumeToken(forPath: rootPath)
        let cacheSubtrees = ScanCache.shared.isActive && DiskSize.isOnBootVolume(root)

        let skipped = Set(skipping.map(DiskSize.realPath))
        var skipAncestors = Set<String>()
        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
        for path in skipped where path.hasPrefix(rootPrefix) {
            var current = path
            while let slash = current.lastIndex(of: "/") {
                let parent = slash == current.startIndex ? "/" : String(current[..<slash])
                skipAncestors.insert(parent)
                if parent == rootPath || parent.count < rootPath.count { break }
                current = parent
            }
        }

        let hardLinks = HardLinkSet()
        let results = OSAllocatedUnfairLock<[String: Int64]>(initialState: [:])
        var noSlot = HelperSlot(held: false, walk: progress)

        let rootTotal = walkDirectorySizes(
            dirPath: rootPath,
            depth: 0,
            maxDepth: maxDepth,
            rootDev: rootDev,
            rootVolumeID: rootVolumeID,
            skipped: skipped,
            skipAncestors: skipAncestors,
            cacheSubtrees: cacheSubtrees,
            hardLinks: hardLinks,
            progress: progress,
            results: results,
            helperSlot: &noSlot
        )

        var dict = results.withLock { $0 }
        if rootTotal > 0 {
            dict[rootPath, default: 0] += rootTotal
        }
        return dict
    }

    private static func walkDirectorySizes(
        dirPath: String,
        depth: Int,
        maxDepth: Int,
        rootDev: dev_t,
        rootVolumeID: VolumeToken?,
        skipped: Set<String>,
        skipAncestors: Set<String>,
        cacheSubtrees: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        results: OSAllocatedUnfairLock<[String: Int64]>,
        helperSlot: inout HelperSlot
    ) -> Int64 {
        if progress?.isAbandoned == true { return 0 }
        let fd = dirPath.withCString { openDirectory($0) }
        guard fd >= 0 else { return 0 }
        if !isOnDevice(fd, rootDev) && !isSameVolume(dirPath, rootVolumeID: rootVolumeID) {
            close(fd)
            return 0
        }

        var bulkBuf = borrowBuffer()
        var directFileBytes: Int64 = 0
        var childDirs: [(name: String, dev: dev_t)] = []

        let bulkOK = readDirectoryBulkForSizes(
            fd: fd,
            bulkBuf: &bulkBuf,
            hardLinks: hardLinks,
            progress: progress,
            fileBytes: &directFileBytes,
            childDirs: &childDirs
        )
        if !bulkOK {
            readDirectoryFallbackForSizes(
                fd: fd,
                hardLinks: hardLinks,
                progress: progress,
                fileBytes: &directFileBytes,
                childDirs: &childDirs
            )
        }
        returnBuffer(bulkBuf)
        close(fd)

        let checkSkips = skipAncestors.contains(dirPath)
        let childBase = dirPath == "/" ? "/" : dirPath + "/"

        var validChildren: [String] = []
        validChildren.reserveCapacity(childDirs.count)
        for child in childDirs {
            let childPath = childBase + child.name
            if child.dev != 0 && child.dev != rootDev {
                if !isSameVolume(childPath, rootVolumeID: rootVolumeID) { continue }
            }
            if checkSkips && skipped.contains(childPath) { continue }
            validChildren.append(childPath)
        }

        guard !validChildren.isEmpty else { return directFileBytes }

        let childrenSum = OSAllocatedUnfairLock<Int64>(initialState: 0)
        let localGroup = DispatchGroup()
        var spawnedHelpers = false
        var localSubtreeTotal: Int64 = 0

        for idx in 0..<validChildren.count {
            let childPath = validChildren[idx]
            let nextDepth = depth + 1
            let hasSkippedInside = skipAncestors.contains(childPath)
            // At `nextDepth >= maxDepth` with no skipped descendants, we only
            // need this subtree's aggregate size (and at `nextDepth == maxDepth`,
            // record it into `results`). Checking `ScanCache` here avoids opening
            // and enumerating every depth-`maxDepth` directory on warm scans.
            let isLeafPureSubtree = nextDepth >= maxDepth && !hasSkippedInside

            let measureChild: @Sendable (inout HelperSlot) -> Int64 = { slot in
                if isLeafPureSubtree {
                    if cacheSubtrees, let hit = ScanCache.shared.lookupMeasurement(forRealPath: childPath) {
                        progress?.advance()
                        if nextDepth == maxDepth && hit.bytes > 0 {
                            results.withLock { $0[childPath, default: 0] += hit.bytes }
                        }
                        return hit.bytes
                    }
                    let accum = Self.fastSumSameVolumeTree(
                        rootPath: childPath,
                        rootDev: rootDev,
                        rootVolumeID: rootVolumeID,
                        hardLinks: hardLinks,
                        progress: progress,
                        helperSlot: &slot
                    )
                    if cacheSubtrees && accum.isSelfContainedForCache && progress?.isAbandoned != true
                        && shouldCacheSubtree(depth: nextDepth, entries: accum.entries, bytes: accum.bytes) {
                        ScanCache.shared.storeMeasurement(accum.measurement, forRealPath: childPath)
                    }
                    if nextDepth == maxDepth && accum.bytes > 0 {
                        results.withLock { $0[childPath, default: 0] += accum.bytes }
                    }
                    return accum.bytes
                } else {
                    let subTotal = Self.walkDirectorySizes(
                        dirPath: childPath,
                        depth: nextDepth,
                        maxDepth: maxDepth,
                        rootDev: rootDev,
                        rootVolumeID: rootVolumeID,
                        skipped: skipped,
                        skipAncestors: skipAncestors,
                        cacheSubtrees: cacheSubtrees,
                        hardLinks: hardLinks,
                        progress: progress,
                        results: results,
                        helperSlot: &slot
                    )
                    if nextDepth <= maxDepth && subTotal > 0 {
                        results.withLock { $0[childPath, default: 0] += subTotal }
                    }
                    return subTotal
                }
            }

            if validChildren.count - idx > 1 && helpers.tryAcquire(for: progress) {
                spawnedHelpers = true
                localGroup.enter()
                helperPool.async {
                    var childSlot = HelperSlot(held: true, walk: progress)
                    defer {
                        childSlot.releaseIfHeld()
                        localGroup.leave()
                    }
                    let sub = measureChild(&childSlot)
                    if sub > 0 {
                        childrenSum.withLock { $0 += sub }
                    }
                }
            } else {
                localSubtreeTotal += measureChild(&helperSlot)
            }
        }

        if spawnedHelpers {
            helperSlot.releaseIfHeld()
            localGroup.wait()
            return directFileBytes + localSubtreeTotal + childrenSum.withLock { $0 }
        }
        return directFileBytes + localSubtreeTotal
    }

    private static func fastSumSameVolumeTree(
        rootPath: String,
        rootDev: dev_t,
        rootVolumeID: VolumeToken?,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        helperSlot: inout HelperSlot
    ) -> MeasureAccum {
        let group = DispatchGroup()
        let sharedSum = OSAllocatedUnfairLock(initialState: MeasureAccum())
        var spawnedHelpers = false

        var pathBuf = Array(rootPath.utf8)
        while pathBuf.count > 1 && pathBuf.last == UInt8(ascii: "/") {
            pathBuf.removeLast()
        }
        pathBuf.append(0)
        var bulkBuf = borrowBuffer()
        defer { returnBuffer(bulkBuf) }
        var local = MeasureAccum()

        sumSameVolumeRecursive(
            pathBuf: &pathBuf,
            bulkBuf: &bulkBuf,
            rootDev: rootDev,
            rootVolumeID: rootVolumeID,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            group: group,
            sharedSum: sharedSum,
            spawnedHelpers: &spawnedHelpers
        )

        if spawnedHelpers {
            helperSlot.releaseIfHeld()
            group.wait()
            local.merge(sharedSum.withLock { $0 })
        }
        return local
    }

    private static func sumSameVolumeRecursive(
        pathBuf: inout [UInt8],
        bulkBuf: inout [UInt8],
        rootDev: dev_t,
        rootVolumeID: VolumeToken?,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        group: DispatchGroup,
        sharedSum: OSAllocatedUnfairLock<MeasureAccum>,
        spawnedHelpers: inout Bool
    ) {
        if progress?.isAbandoned == true { return }
        let fd = pathBuf.withUnsafeBufferPointer { buf -> Int32 in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) {
                openDirectory($0)
            }
        }
        guard fd >= 0 else { return }
        guard isOnDevice(fd, rootDev) else {
            close(fd)
            return
        }

        var children = ChildNames()
        let bulkOK = readDirectoryBulkForMeasure(
            fd: fd,
            rootDev: rootDev,
            bulkBuf: &bulkBuf,
            cutoffSec: nil,
            cutoffNsec: nil,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            children: &children
        )
        if !bulkOK {
            readDirectoryFallbackForMeasure(
                fd: fd,
                rootDev: rootDev,
                cutoffSec: nil,
                cutoffNsec: nil,
                hardLinks: hardLinks,
                progress: progress,
                local: &local,
                children: &children
            )
        }
        close(fd)

        guard children.count > 0 else { return }

        let baseLen = pathBuf.count - 1
        let needsSlash = baseLen > 0 && pathBuf[baseLen - 1] != UInt8(ascii: "/")

        for idx in 0..<children.count {
            let start = children.offsets[idx]
            var end = start
            while children.bytes[end] != 0 { end += 1 }

            if children.count - idx > 1 && helpers.tryAcquire(for: progress) {
                spawnedHelpers = true
                var childPath = [UInt8]()
                childPath.reserveCapacity(baseLen + (needsSlash ? 1 : 0) + (end - start) + 1)
                childPath.append(contentsOf: pathBuf[0..<baseLen])
                if needsSlash { childPath.append(UInt8(ascii: "/")) }
                childPath.append(contentsOf: children.bytes[start..<end])
                childPath.append(0)
                let frozenPath = childPath

                group.enter()
                helperPool.async {
                    defer {
                        helpers.release(for: progress)
                        group.leave()
                    }
                    var hp = frozenPath
                    var hb = borrowBuffer()
                    defer { returnBuffer(hb) }
                    var hl = MeasureAccum()
                    var ignored = false
                    sumSameVolumeRecursive(
                        pathBuf: &hp, bulkBuf: &hb, rootDev: rootDev, rootVolumeID: rootVolumeID,
                        hardLinks: hardLinks, progress: progress, local: &hl,
                        group: group, sharedSum: sharedSum, spawnedHelpers: &ignored
                    )
                    let final = hl
                    if final.hasAnyContribution {
                        sharedSum.withLock { $0.merge(final) }
                    }
                }
            } else {
                pathBuf.removeLast()
                if needsSlash { pathBuf.append(UInt8(ascii: "/")) }
                pathBuf.append(contentsOf: children.bytes[start..<end])
                pathBuf.append(0)

                sumSameVolumeRecursive(
                    pathBuf: &pathBuf, bulkBuf: &bulkBuf, rootDev: rootDev, rootVolumeID: rootVolumeID,
                    hardLinks: hardLinks, progress: progress, local: &local,
                    group: group, sharedSum: sharedSum, spawnedHelpers: &spawnedHelpers
                )

                pathBuf.removeSubrange(baseLen..<pathBuf.count)
                pathBuf.append(0)
            }
        }
    }

    private static func readDirectoryBulkForSizes(
        fd: Int32,
        bulkBuf: inout [UInt8],
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        fileBytes: inout Int64,
        childDirs: inout [(name: String, dev: dev_t)]
    ) -> Bool {
        var attrList = makeAttrList()
        while true {
            let (count, err) = readBulk(fd: fd, attrList: &attrList, bulkBuf: &bulkBuf)
            if count == 0 { return true }
            if count < 0 {
                if err == ENOTSUP || err == EINVAL || err == ENOSYS { return false }
                return true
            }
            progress?.advance(by: Int(count))

            bulkBuf.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var entryPtr = base
                let bufEnd = base.advanced(by: raw.count)
                for _ in 0..<count {
                    guard entryPtr.advanced(by: MemoryLayout<UInt32>.size) <= bufEnd else { break }
                    let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                    guard entryLen > 0, entryPtr.advanced(by: entryLen) <= bufEnd else { break }
                    let nextEntry = entryPtr.advanced(by: entryLen)
                    var field = entryPtr.advanced(by: MemoryLayout<UInt32>.size)

                    let returned = field.loadUnaligned(as: attribute_set_t.self)
                    field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                    if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                        let entryErr = field.loadUnaligned(as: UInt32.self)
                        field = field.advanced(by: MemoryLayout<UInt32>.size)
                        if entryErr != 0 { entryPtr = nextEntry; continue }
                    }

                    var namePtr: UnsafePointer<UInt8>?
                    var nameLen = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                        let nameRef = field.loadUnaligned(as: attrreference_t.self)
                        let strStart = field.advanced(by: Int(nameRef.attr_dataoffset))
                        let rawLen = Int(nameRef.attr_length)
                        if rawLen > 0 && strStart.advanced(by: rawLen) <= nextEntry {
                            let bytesPtr = strStart.assumingMemoryBound(to: UInt8.self)
                            var len = rawLen
                            while len > 0 && bytesPtr[len - 1] == 0 { len -= 1 }
                            namePtr = bytesPtr
                            nameLen = len
                        }
                        field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                    }

                    var dev: dev_t = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_DEVID)) != 0 {
                        dev = field.loadUnaligned(as: dev_t.self)
                        field = field.advanced(by: MemoryLayout<dev_t>.size)
                    }

                    var objType: fsobj_type_t = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                        objType = field.loadUnaligned(as: fsobj_type_t.self)
                        field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                    }

                    if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                        field = field.advanced(by: MemoryLayout<timespec>.size)
                    }

                    var fileID: UInt64 = 0
                    if (returned.commonattr & attrgroup_t(ATTR_CMN_FILEID)) != 0 {
                        fileID = field.loadUnaligned(as: UInt64.self)
                        field = field.advanced(by: MemoryLayout<UInt64>.size)
                    }

                    if objType == UInt32(VDIR.rawValue) {
                        if let namePtr, nameLen > 0, !isDotOrDotDot(namePtr, length: nameLen),
                           !isMountBoundary(returned: returned, field: field) {
                            let name = String(decoding: UnsafeBufferPointer(start: namePtr, count: nameLen), as: UTF8.self)
                            childDirs.append((name, dev))
                        }
                    } else if objType == UInt32(VREG.rawValue) {
                        var linkCount: UInt32 = 1
                        if (returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT)) != 0 {
                            linkCount = field.loadUnaligned(as: UInt32.self)
                            field = field.advanced(by: MemoryLayout<UInt32>.size)
                        }
                        var allocBytes: Int64 = 0
                        if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 {
                            allocBytes = field.loadUnaligned(as: off_t.self)
                        } else if let namePtr {
                            // Some file systems leave the allocation out of a
                            // bulk listing; the file still takes up space.
                            var st = stat()
                            let ok = namePtr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) {
                                fstatat(fd, $0, &st, AT_SYMLINK_NOFOLLOW) == 0
                            }
                            if ok {
                                allocBytes = Int64(st.st_blocks) * 512
                                linkCount = UInt32(st.st_nlink)
                                dev = st.st_dev
                                fileID = st.st_ino
                            }
                        }
                        if allocBytes > 0 {
                            if linkCount <= 1 || hardLinks.isFirstSighting(device: dev, fileID: fileID) {
                                fileBytes += allocBytes
                            }
                        }
                    }

                    entryPtr = nextEntry
                }
            }
        }
    }

    private static func readDirectoryFallbackForSizes(
        fd: Int32,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        fileBytes: inout Int64,
        childDirs: inout [(name: String, dev: dev_t)]
    ) {
        let dupFD = dup(fd)
        guard dupFD >= 0, let dir = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return
        }
        defer { closedir(dir) }

        var batchCount = 0
        while let entry = readdir(dir) {
            batchCount += 1
            if batchCount >= 256 {
                progress?.advance(by: batchCount)
                batchCount = 0
            }
            let nameLen = Int(entry.pointee.d_namlen)
            withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen + 1) { u8 in
                    guard nameLen > 0, !isDotOrDotDot(u8, length: nameLen) else { return }
                    var st = stat()
                    let ok = u8.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) {
                        fstatat(fd, $0, &st, AT_SYMLINK_NOFOLLOW) == 0
                    }
                    guard ok else { return }
                    let mode = st.st_mode & S_IFMT
                    if mode == S_IFDIR {
                        let name = String(decoding: UnsafeBufferPointer(start: u8, count: nameLen), as: UTF8.self)
                        childDirs.append((name, st.st_dev))
                    } else if mode == S_IFREG {
                        let bytes = Int64(st.st_blocks) * 512
                        if bytes > 0 {
                            if st.st_nlink <= 1 || hardLinks.isFirstSighting(device: st.st_dev, fileID: st.st_ino) {
                                fileBytes += bytes
                            }
                        }
                    }
                }
            }
        }
        if batchCount > 0 { progress?.advance(by: batchCount) }
    }

    // MARK: - Public: latestModificationDate

    private static let packageExtensions: Set<String> = [
        "app", "framework", "bundle", "xcodeproj", "xcworkspace", "xcassets",
        "playground", "kext", "plugin", "appex", "dsym", "rtfd", "pages",
        "numbers", "key", "photoslibrary", "pkg", "xctrace",
    ]

    private static func isPackageDirectoryName(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = name[name.index(after: dot)...].lowercased()
        return packageExtensions.contains(ext)
    }

    /// High-speed `getattrlistbulk(2)` replacement for `ProjectProbe.lastActivity`:
    /// finds the newest non-directory file modification date under `root` while
    /// skipping build/VCS directories in `skippingNames` and macOS package
    /// bundles, stopping after `limit` entries.
    static func latestModificationDate(
        in root: URL, skippingNames: Set<String>, limit: Int = 20_000
    ) -> Date? {
        let rootPath = DiskSize.realPath(root.path)
        var bulkBuf = borrowBuffer()
        defer { returnBuffer(bulkBuf) }

        var rootStat = stat()
        guard stat(rootPath, &rootStat) == 0 else { return nil }
        let rootDev = rootStat.st_dev

        var queue: [String] = [rootPath]
        var qIdx = 0
        var seen = 0
        var hasBest = false
        var bestSec = Int.min
        var bestNsec = 0

        @inline(__always)
        func record(_ sec: Int, _ nsec: Int) {
            if !hasBest || sec > bestSec || (sec == bestSec && nsec > bestNsec) {
                hasBest = true
                bestSec = sec
                bestNsec = nsec
            }
        }

        while qIdx < queue.count && seen < limit {
            let dirPath = queue[qIdx]
            qIdx += 1

            let fd = dirPath.withCString { openDirectory($0) }
            guard fd >= 0 else { continue }
            guard isOnDevice(fd, rootDev) else {
                close(fd)
                continue
            }

            var attrList = makeActivityAttrList()
            var bulkSupported = true
            let prefix = dirPath == "/" ? "/" : dirPath + "/"

            bulkLoop: while seen < limit {
                let (count, err) = readBulk(fd: fd, attrList: &attrList, bulkBuf: &bulkBuf)
                if count == 0 { break }
                if count < 0 {
                    if err == ENOTSUP || err == EINVAL || err == ENOSYS {
                        bulkSupported = false
                    }
                    break
                }

                bulkBuf.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var entryPtr = base
                    let bufEnd = base.advanced(by: raw.count)
                    for _ in 0..<count {
                        guard entryPtr.advanced(by: MemoryLayout<UInt32>.size) <= bufEnd else { break }
                        let entryLen = Int(entryPtr.loadUnaligned(as: UInt32.self))
                        guard entryLen > 0, entryPtr.advanced(by: entryLen) <= bufEnd else { break }
                        let nextEntry = entryPtr.advanced(by: entryLen)
                        var field = entryPtr.advanced(by: MemoryLayout<UInt32>.size)

                        let returned = field.loadUnaligned(as: attribute_set_t.self)
                        field = field.advanced(by: MemoryLayout<attribute_set_t>.size)

                        if (returned.commonattr & attrgroup_t(ATTR_CMN_ERROR)) != 0 {
                            let entryErr = field.loadUnaligned(as: UInt32.self)
                            field = field.advanced(by: MemoryLayout<UInt32>.size)
                            if entryErr != 0 { entryPtr = nextEntry; continue }
                        }

                        var namePtr: UnsafePointer<UInt8>?
                        var nameLen = 0
                        if (returned.commonattr & attrgroup_t(ATTR_CMN_NAME)) != 0 {
                            let nameRef = field.loadUnaligned(as: attrreference_t.self)
                            let strStart = field.advanced(by: Int(nameRef.attr_dataoffset))
                            let rawLen = Int(nameRef.attr_length)
                            if rawLen > 0 && strStart.advanced(by: rawLen) <= nextEntry {
                                let bytesPtr = strStart.assumingMemoryBound(to: UInt8.self)
                                var len = rawLen
                                while len > 0 && bytesPtr[len - 1] == 0 { len -= 1 }
                                namePtr = bytesPtr
                                nameLen = len
                            }
                            field = field.advanced(by: MemoryLayout<attrreference_t>.size)
                        }

                        var objType: fsobj_type_t = 0
                        if (returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE)) != 0 {
                            objType = field.loadUnaligned(as: fsobj_type_t.self)
                            field = field.advanced(by: MemoryLayout<fsobj_type_t>.size)
                        }

                        var modSec = 0
                        var modNsec = 0
                        var hasMod = false
                        if (returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME)) != 0 {
                            let ts = field.loadUnaligned(as: timespec.self)
                            modSec = ts.tv_sec
                            modNsec = ts.tv_nsec
                            hasMod = true
                            field = field.advanced(by: MemoryLayout<timespec>.size)
                        }

                        if let namePtr, nameLen > 0, !isDotOrDotDot(namePtr, length: nameLen) {
                            seen += 1
                            if seen > limit { break }
                            if objType == UInt32(VDIR.rawValue) {
                                let name = String(decoding: UnsafeBufferPointer(start: namePtr, count: nameLen), as: UTF8.self)
                                if !skippingNames.contains(name) && !isPackageDirectoryName(name)
                                    && !isMountBoundary(returned: returned, field: field) {
                                    queue.append(prefix + name)
                                }
                            } else if objType == UInt32(VREG.rawValue), hasMod {
                                record(modSec, modNsec)
                            }
                        }

                        entryPtr = nextEntry
                    }
                }
            }

            if !bulkSupported && seen < limit {
                let dupFD = dup(fd)
                if dupFD >= 0, let dir = fdopendir(dupFD) {
                    defer { closedir(dir) }
                    while seen < limit, let entry = readdir(dir) {
                        let nameLen = Int(entry.pointee.d_namlen)
                        withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                            ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen + 1) { u8 in
                                guard nameLen > 0, !isDotOrDotDot(u8, length: nameLen) else { return }
                                seen += 1
                                guard seen <= limit else { return }
                                var st = stat()
                                let ok = u8.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) {
                                    fstatat(fd, $0, &st, AT_SYMLINK_NOFOLLOW) == 0
                                }
                                guard ok else { return }
                                let mode = st.st_mode & S_IFMT
                                if mode == S_IFDIR, st.st_dev == rootDev {
                                    let name = String(decoding: UnsafeBufferPointer(start: u8, count: nameLen), as: UTF8.self)
                                    if !skippingNames.contains(name) && !isPackageDirectoryName(name) {
                                        queue.append(prefix + name)
                                    }
                                } else if mode == S_IFREG {
                                    record(st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec)
                                }
                            }
                        }
                    }
                } else if dupFD >= 0 {
                    close(dupFD)
                }
            }

            close(fd)
        }

        return hasBest ? Date(timeIntervalSince1970: Double(bestSec) + Double(bestNsec) / 1e9) : nil
    }

    private static func isSameVolume(_ path: String, rootVolumeID: VolumeToken?) -> Bool {
        guard let rootVolume = rootVolumeID?.value,
              let childVolume = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        else { return true }
        return childVolume.isEqual(rootVolume)
    }

    @inline(__always)
    private static func isDotOrDotDot(_ ptr: UnsafePointer<UInt8>, length: Int) -> Bool {
        if length == 1 && ptr[0] == UInt8(ascii: ".") { return true }
        if length == 2 && ptr[0] == UInt8(ascii: ".") && ptr[1] == UInt8(ascii: ".") { return true }
        return false
    }
}
