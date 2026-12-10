import Darwin
import Foundation
import os

/// High-throughput macOS directory walker built on `getattrlistbulk(2)`.
///
/// Key optimizations:
/// - Fetches `ATTR_CMN_OBJTYPE`, `ATTR_CMN_DEVID`, `ATTR_CMN_MODTIME`,
///   `ATTR_CMN_FILEID`, `ATTR_FILE_LINKCOUNT`, `ATTR_FILE_ALLOCSIZE`, and
///   `ATTR_FILE_RSRCALLOCSIZE` in 64 KB bulk kernel batches with zero
///   Foundation/ObjC allocations per file.
/// - Stays on the starting volume (`dev == rootDev`), preventing walks from
///   descending into mounted DMGs or cryptex images (such as
///   `/private/var/run/com.apple.security.cryptexd/mnt/*`).
/// - Fans subdirectories across a strictly bounded helper pool (`maxHelpers`)
///   with reusable 64 KB bulk buffers. Helper slots are acquired non-blockingly
///   and held until closure exit, keeping live GCD thread count strictly
///   bounded (`WalkSlots + maxHelpers`) well below libdispatch's 64-thread
///   limit without deadlocking.
/// - Participates in `ScanCache` hierarchical subtree caching (depths 1–6)
///   with exact self-contained hard-link accounting (`seen == linkCount`),
///   pre-walk `EntryStamp` capture, bounded per-subtree `watchedFiles`
///   metadata, and automatic uncached re-walk if a cache hit meets an
///   unresolved cross-subtree hard link.
enum FastWalker {
    /// Bounded helper budget sized to saturate Apple Silicon SSD IOPS while
    /// keeping total threads (`WalkSlots` + `maxHelpers`) well below GCD's
    /// concurrent thread limit.
    private static let maxHelpers = max(ProcessInfo.processInfo.activeProcessorCount / 2, 4)
    private static let helperPool = DispatchQueue(
        label: "local.sysdata.fastwalker",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let activeHelpers = OSAllocatedUnfairLock(initialState: 0)

    private static func tryAcquireHelper() -> Bool {
        activeHelpers.withLock { active in
            guard active < maxHelpers else { return false }
            active += 1
            return true
        }
    }

    private static func releaseHelper() {
        activeHelpers.withLock { $0 -= 1 }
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

    // MARK: - Watched file candidate tracking

    private struct WatchedCandidate: Sendable {
        let path: String
        let bytes: Int64
        let modSec: Int
        let modNsec: Int
    }

    private static let watchedBucketLimit = 6
    private static let watchedTopLevelLimit = 8
    private static let watchedShallowSubtreeLimit = 4
    private static let watchedDeepSubtreeLimit = 2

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
        list.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT)
            | attrgroup_t(ATTR_FILE_ALLOCSIZE)
            | attrgroup_t(ATTR_FILE_RSRCALLOCSIZE)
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
        return list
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

    private static func measureSingleFile(
        path: String,
        st: stat,
        cutoffSec: Int?,
        cutoffNsec: Int?,
        cache: ScanCache?,
        canCache: Bool
    ) -> DiskSize.Measurement {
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
        let stamp = ScanCache.EntryStamp(stat: st)
        let bytes = allocatedBytesForSingleFile(path: path, fallbackStat: st)
        let modDate = Date(timeIntervalSince1970: Double(sec) + Double(nsec) / 1e9)
        let measurement = DiskSize.Measurement(bytes: bytes, lastModified: modDate)
        if canCache, let cache, st.st_nlink <= 1 {
            cache.storeMeasurement(
                measurement,
                forRealPath: DiskSize.realPath(path),
                stamp: stamp,
                watchedFiles: []
            )
        }
        return measurement
    }

    private static func allocatedBytesForSingleFile(path: String, fallbackStat st: stat) -> Int64 {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        list.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE) | attrgroup_t(ATTR_FILE_RSRCALLOCSIZE)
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
            var total: Int64 = 0
            var gotAlloc = false
            if (returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE)) != 0 {
                total += cursor.loadUnaligned(as: off_t.self)
                cursor = cursor.advanced(by: MemoryLayout<off_t>.size)
                gotAlloc = true
            }
            if (returned.fileattr & attrgroup_t(ATTR_FILE_RSRCALLOCSIZE)) != 0 {
                total += cursor.loadUnaligned(as: off_t.self)
            }
            return gotAlloc ? total : Int64(st.st_blocks) * 512
        }
    }

    // MARK: - Subtree caching thresholds

    /// Subtrees down to this depth are checked against / stored into `ScanCache`
    /// when a scan is active and `cutoff == nil`, so editing one file inside a
    /// deeply nested tool or cache directory only re-walks the modified branch.
    private static let subtreeCacheMaxDepth = 6

    private static func shouldCacheSubtree(depth: Int, entries: Int, bytes: Int64) -> Bool {
        switch depth {
        case 1...2:
            return entries >= 64 || bytes >= 2 * 1024 * 1024
        case 3...4:
            return entries >= 256 || bytes >= 10 * 1024 * 1024
        default:
            return entries >= 512 || bytes >= 25 * 1024 * 1024
        }
    }

    private static func watchedLimit(forDepth depth: Int) -> Int {
        switch depth {
        case 0: return watchedTopLevelLimit
        case 1...2: return watchedShallowSubtreeLimit
        default: return watchedDeepSubtreeLimit
        }
    }

    // MARK: - Public: measure

    static func measure(
        at url: URL,
        olderThan cutoff: Date? = nil,
        progress: DiskSize.WalkProgress? = nil,
        cache: ScanCache = .shared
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

        let cacheEligible = cutoff == nil && cache.isActive && DiskSize.isOnBootVolume(url)
        var rootDev = st.st_dev
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            var target = stat()
            guard stat(rawPath, &target) == 0 else {
                return DiskSize.Measurement(bytes: 0, lastModified: nil)
            }
            if (target.st_mode & S_IFMT) != S_IFDIR {
                return measureSingleFile(
                    path: rawPath, st: target, cutoffSec: cutoffSec, cutoffNsec: cutoffNsec,
                    cache: cache, canCache: cacheEligible
                )
            }
            rootDev = target.st_dev
        } else if fileType != S_IFDIR {
            return measureSingleFile(
                path: rawPath, st: st, cutoffSec: cutoffSec, cutoffNsec: cutoffNsec,
                cache: cache, canCache: cacheEligible
            )
        }

        let realRoot = DiskSize.realPath(rawPath)
        let preWalkRootStamp = cacheEligible ? ScanCache.EntryStamp.capture(atRealPath: realRoot) : nil

        var result = walkMeasureTree(
            rootPath: realRoot,
            rootDev: rootDev,
            cutoffSec: cutoffSec,
            cutoffNsec: cutoffNsec,
            cacheSubtrees: cacheEligible,
            cache: cache,
            hardLinks: HardLinkSet(),
            progress: progress
        )

        // Post-cache cross-subtree hard-link guard: if this walk combined at
        // least one cached subtree with a re-walked branch that saw an
        // unresolved multi-link inode (for example, a local `git clone` added a
        // hard link from a cached sibling into a newly walked sibling), fall
        // back to a full uncached walk so shared blocks are counted once (#31).
        if cacheEligible && result.usedCacheHit && !result.isSelfContainedForCache {
            result = walkMeasureTree(
                rootPath: realRoot,
                rootDev: rootDev,
                cutoffSec: cutoffSec,
                cutoffNsec: cutoffNsec,
                cacheSubtrees: false,
                cache: cache,
                hardLinks: HardLinkSet(),
                progress: progress
            )
        }

        // Store top-level result when no read errors occurred. `isSelfContained`
        // tells parent walks whether this entry can safely stand in as a child
        // subtree (#31); top-level standalone calls (`requireSelfContained: false`)
        // may reuse hard-link package stores (e.g. pnpm/uv) directly.
        if cacheEligible,
           !result.hadReadError,
           let rootStamp = preWalkRootStamp,
           let watched = result.materializeWatchedFiles(relativeTo: realRoot, limit: watchedTopLevelLimit) {
            cache.storeMeasurement(
                result.measurement,
                forRealPath: realRoot,
                isSelfContained: result.isSelfContainedForCache,
                stamp: rootStamp,
                watchedFiles: watched
            )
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
        var usedCacheHit = false
        var hadReadError = false
        var largestFiles: [WatchedCandidate] = []
        var newestFiles: [WatchedCandidate] = []

        var isSelfContainedForCache: Bool {
            externalLinks == nil
        }

        var hasAnyContribution: Bool {
            bytes > 0 || entries > 0 || hasModTime || externalLinks != nil || usedCacheHit || hadReadError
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

        /// Considers a regular file for the bounded largest/newest watchlist.
        /// `makePath` is only invoked when the file beats a bucket threshold,
        /// avoiding per-file `String` allocations across 500k+ file walks.
        mutating func considerWatchedFile(
            bytes: Int64,
            modSec: Int,
            modNsec: Int,
            makePath: () -> String
        ) {
            let wantsLargest = largestFiles.count < FastWalker.watchedBucketLimit
                || bytes > largestFiles[0].bytes
            let wantsNewest = newestFiles.count < FastWalker.watchedBucketLimit
                || modSec > newestFiles[0].modSec
                || (modSec == newestFiles[0].modSec && modNsec > newestFiles[0].modNsec)
            guard wantsLargest || wantsNewest else { return }

            let candidate = WatchedCandidate(path: makePath(), bytes: bytes, modSec: modSec, modNsec: modNsec)
            if wantsLargest { insertLargest(candidate) }
            if wantsNewest { insertNewest(candidate) }
        }

        private mutating func insertLargest(_ c: WatchedCandidate) {
            if let existing = largestFiles.firstIndex(where: { $0.path == c.path }) {
                largestFiles.remove(at: existing)
            }
            if largestFiles.count >= FastWalker.watchedBucketLimit {
                guard c.bytes > largestFiles[0].bytes else { return }
                largestFiles[0] = c
            } else {
                largestFiles.append(c)
            }
            // Keep index 0 as the minimum so threshold checks are O(1).
            largestFiles.sort { $0.bytes < $1.bytes }
        }

        private mutating func insertNewest(_ c: WatchedCandidate) {
            if let existing = newestFiles.firstIndex(where: { $0.path == c.path }) {
                newestFiles.remove(at: existing)
            }
            if newestFiles.count >= FastWalker.watchedBucketLimit {
                let minItem = newestFiles[0]
                guard c.modSec > minItem.modSec || (c.modSec == minItem.modSec && c.modNsec > minItem.modNsec) else {
                    return
                }
                newestFiles[0] = c
            } else {
                newestFiles.append(c)
            }
            newestFiles.sort {
                $0.modSec != $1.modSec ? $0.modSec < $1.modSec : $0.modNsec < $1.modNsec
            }
        }

        mutating func merge(_ other: MeasureAccum) {
            bytes += other.bytes
            entries += other.entries
            if other.usedCacheHit { usedCacheHit = true }
            if other.hadReadError { hadReadError = true }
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
            for c in other.largestFiles { insertLargest(c) }
            for c in other.newestFiles { insertNewest(c) }
        }

        /// Captures `lstat` stamps for the top watched files relative to `rootPath`.
        /// Returns `nil` if any selected watched file disappeared during the walk,
        /// signaling that the directory is actively changing and should not be cached.
        func materializeWatchedFiles(relativeTo rootPath: String, limit: Int) -> [ScanCache.WatchedFile]? {
            let prefix = rootPath == "/" ? "/" : rootPath + "/"
            var seen: Set<String> = []
            var selected: [String] = []
            selected.reserveCapacity(limit)

            // Prioritize newest files first (most likely to be actively appended),
            // then largest files (VM/Docker/simulator disk images and databases).
            for c in newestFiles.reversed() {
                guard selected.count < limit else { break }
                if c.path.hasPrefix(prefix), seen.insert(c.path).inserted {
                    selected.append(c.path)
                }
            }
            for c in largestFiles.reversed() {
                guard selected.count < limit else { break }
                if c.path.hasPrefix(prefix), seen.insert(c.path).inserted {
                    selected.append(c.path)
                }
            }

            var result: [ScanCache.WatchedFile] = []
            result.reserveCapacity(selected.count)
            for fullPath in selected {
                guard let stamp = ScanCache.EntryStamp.capture(atRealPath: fullPath) else {
                    return nil
                }
                let rel = String(fullPath.dropFirst(prefix.count))
                guard !rel.isEmpty else { continue }
                result.append(ScanCache.WatchedFile(relativePath: rel, stamp: stamp))
            }
            return result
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
        cache: ScanCache,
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

        return measureSubtree(
            pathBuf: &pathBuf,
            depth: 0,
            rootDev: rootDev,
            bulkBuf: &bulkBuf,
            cutoffSec: cutoffSec,
            cutoffNsec: cutoffNsec,
            cacheSubtrees: cacheSubtrees,
            cache: cache,
            hardLinks: hardLinks,
            progress: progress,
            canSpawnHelpers: true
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
        cache: ScanCache,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        canSpawnHelpers: Bool
    ) -> MeasureAccum {
        // For shallow subtrees (depths 1..subtreeCacheMaxDepth), check ScanCache first.
        // Parent walks strictly require `isSelfContained == true` so external
        // hard links are never double-counted (#31).
        var cachedPathKey: String?
        var preWalkStamp: ScanCache.EntryStamp?
        if cacheSubtrees && depth >= 1 && depth <= subtreeCacheMaxDepth {
            let key = String(decoding: pathBuf.dropLast(), as: UTF8.self)
            if let hit = cache.lookupMeasurement(forRealPath: key, requireSelfContained: true) {
                var accum = MeasureAccum(bytes: hit.bytes, entries: 1, usedCacheHit: true)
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
            preWalkStamp = ScanCache.EntryStamp.capture(atRealPath: key)
        }

        let fd = pathBuf.withUnsafeBufferPointer { buf -> Int32 in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) { cStr in
                open(cStr, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
        }
        guard fd >= 0 else { return MeasureAccum() }

        var local = MeasureAccum()
        var children = ChildNames()
        let bulkOK = readDirectoryBulkForMeasure(
            fd: fd,
            dirPathBuf: pathBuf,
            rootDev: rootDev,
            bulkBuf: &bulkBuf,
            cutoffSec: cutoffSec,
            cutoffNsec: cutoffNsec,
            trackWatched: cacheSubtrees,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            children: &children
        )
        if !bulkOK {
            readDirectoryFallbackForMeasure(
                fd: fd,
                dirPathBuf: pathBuf,
                rootDev: rootDev,
                cutoffSec: cutoffSec,
                cutoffNsec: cutoffNsec,
                trackWatched: cacheSubtrees,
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

                if canSpawnHelpers && children.count - idx > 1 && tryAcquireHelper() {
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
                            releaseHelper()
                            group.leave()
                        }
                        var hp = frozenPath
                        var hb = borrowBuffer()
                        defer { returnBuffer(hb) }
                        let sub: MeasureAccum
                        if cacheSubtrees && nextDepth <= subtreeCacheMaxDepth {
                            // `tryAcquireHelper()` is non-blocking and slots are
                            // only released on closure exit (`defer`), so live
                            // helper threads stay strictly bounded at `<= maxHelpers`
                            // while deep trees still saturate free helper slots.
                            sub = measureSubtree(
                                pathBuf: &hp,
                                depth: nextDepth,
                                rootDev: rootDev,
                                bulkBuf: &hb,
                                cutoffSec: cutoffSec,
                                cutoffNsec: cutoffNsec,
                                cacheSubtrees: cacheSubtrees,
                                cache: cache,
                                hardLinks: hardLinks,
                                progress: progress,
                                canSpawnHelpers: true
                            )
                        } else {
                            var deep = MeasureAccum()
                            var ignored = false
                            measureDeepRecursive(
                                pathBuf: &hp,
                                rootDev: rootDev,
                                bulkBuf: &hb,
                                cutoffSec: cutoffSec,
                                cutoffNsec: cutoffNsec,
                                trackWatched: cacheSubtrees,
                                hardLinks: hardLinks,
                                progress: progress,
                                local: &deep,
                                group: group,
                                sharedAccum: sharedAccum,
                                spawnedHelpers: &ignored
                            )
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
                            cache: cache,
                            hardLinks: hardLinks,
                            progress: progress,
                            canSpawnHelpers: canSpawnHelpers
                        )
                        local.merge(sub)
                    } else {
                        measureDeepRecursive(
                            pathBuf: &pathBuf,
                            rootDev: rootDev,
                            bulkBuf: &bulkBuf,
                            cutoffSec: cutoffSec,
                            cutoffNsec: cutoffNsec,
                            trackWatched: cacheSubtrees,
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
                group.wait()
                local.merge(sharedAccum.withLock { $0 })
            }
        }

        // Persist heavy self-contained subtrees into ScanCache so future scans
        // skip them even if a sibling subtree changes.
        if let key = cachedPathKey,
           local.isSelfContainedForCache,
           !local.hadReadError,
           shouldCacheSubtree(depth: depth, entries: local.entries, bytes: local.bytes),
           let stamp = preWalkStamp,
           let watched = local.materializeWatchedFiles(relativeTo: key, limit: watchedLimit(forDepth: depth)) {
            cache.storeMeasurement(
                local.measurement,
                forRealPath: key,
                isSelfContained: true,
                stamp: stamp,
                watchedFiles: watched
            )
        }

        return local
    }

    private static func measureDeepRecursive(
        pathBuf: inout [UInt8],
        rootDev: dev_t,
        bulkBuf: inout [UInt8],
        cutoffSec: Int?,
        cutoffNsec: Int?,
        trackWatched: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        group: DispatchGroup,
        sharedAccum: OSAllocatedUnfairLock<MeasureAccum>,
        spawnedHelpers: inout Bool
    ) {
        let fd = pathBuf.withUnsafeBufferPointer { buf -> Int32 in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) { cStr in
                open(cStr, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
        }
        guard fd >= 0 else { return }

        var children = ChildNames()
        let bulkOK = readDirectoryBulkForMeasure(
            fd: fd,
            dirPathBuf: pathBuf,
            rootDev: rootDev,
            bulkBuf: &bulkBuf,
            cutoffSec: cutoffSec,
            cutoffNsec: cutoffNsec,
            trackWatched: trackWatched,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            children: &children
        )
        if !bulkOK {
            readDirectoryFallbackForMeasure(
                fd: fd,
                dirPathBuf: pathBuf,
                rootDev: rootDev,
                cutoffSec: cutoffSec,
                cutoffNsec: cutoffNsec,
                trackWatched: trackWatched,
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

            if children.count - idx > 1 && tryAcquireHelper() {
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
                        releaseHelper()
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
                        trackWatched: trackWatched,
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
                    trackWatched: trackWatched,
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

    private static func makeFullChildPath(dirPathBuf: [UInt8], namePtr: UnsafePointer<UInt8>, nameLen: Int) -> String {
        let dirStr = String(decoding: dirPathBuf.dropLast(), as: UTF8.self)
        let nameStr = String(decoding: UnsafeBufferPointer(start: namePtr, count: nameLen), as: UTF8.self)
        return dirStr == "/" ? "/" + nameStr : dirStr + "/" + nameStr
    }

    private static func readDirectoryBulkForMeasure(
        fd: Int32,
        dirPathBuf: [UInt8],
        rootDev: dev_t,
        bulkBuf: inout [UInt8],
        cutoffSec: Int?,
        cutoffNsec: Int?,
        trackWatched: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        children: inout ChildNames
    ) -> Bool {
        var attrList = makeAttrList()
        while true {
            let count = bulkBuf.withUnsafeMutableBytes { raw -> Int32 in
                getattrlistbulk(fd, &attrList, raw.baseAddress, raw.count, 0)
            }
            if count == 0 {
                return true
            }
            if count < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == ENOTSUP || err == EINVAL || err == ENOSYS {
                    return false
                }
                local.hadReadError = true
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
                           (dev == 0 || dev == rootDev) {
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
                            allocBytes += field.loadUnaligned(as: off_t.self)
                            field = field.advanced(by: MemoryLayout<off_t>.size)
                            gotAlloc = true
                        }
                        if (returned.fileattr & attrgroup_t(ATTR_FILE_RSRCALLOCSIZE)) != 0 {
                            allocBytes += field.loadUnaligned(as: off_t.self)
                            field = field.advanced(by: MemoryLayout<off_t>.size)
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
                                if trackWatched, let namePtr, nameLen > 0 {
                                    local.considerWatchedFile(
                                        bytes: allocBytes,
                                        modSec: hasMod ? modSec : Int.min,
                                        modNsec: hasMod ? modNsec : 0
                                    ) {
                                        makeFullChildPath(dirPathBuf: dirPathBuf, namePtr: namePtr, nameLen: nameLen)
                                    }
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
        dirPathBuf: [UInt8],
        rootDev: dev_t,
        cutoffSec: Int?,
        cutoffNsec: Int?,
        trackWatched: Bool,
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
                            let bytes = Int64(st.st_blocks) * 512
                            local.bytes += bytes
                            local.recordModTime(sec: sec, nsec: nsec)
                            if trackWatched {
                                local.considerWatchedFile(bytes: bytes, modSec: sec, modNsec: nsec) {
                                    makeFullChildPath(dirPathBuf: dirPathBuf, namePtr: u8, nameLen: nameLen)
                                }
                            }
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

    struct DirectorySizesResult: Sendable {
        let sizes: [String: Int64]
        let rootStamp: ScanCache.EntryStamp?
        let watchedFiles: [ScanCache.WatchedFile]?
        let hadReadError: Bool
    }

    /// Parallel, `getattrlistbulk`-powered replacement for `DiskSize.directorySizes`.
    /// Reuses cached self-contained subtrees from `ScanCache` when active.
    static func directorySizes(
        under root: URL,
        maxDepth: Int,
        skipping: Set<String> = [],
        progress: DiskSize.WalkProgress? = nil,
        cache: ScanCache = .shared
    ) -> [String: Int64] {
        directorySizesWithMetadata(
            under: root, maxDepth: maxDepth, skipping: skipping, progress: progress, cache: cache
        ).sizes
    }

    static func directorySizesWithMetadata(
        under root: URL,
        maxDepth: Int,
        skipping: Set<String> = [],
        progress: DiskSize.WalkProgress? = nil,
        cache: ScanCache = .shared
    ) -> DirectorySizesResult {
        let rootPath = DiskSize.realPath(root.path)
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return DirectorySizesResult(sizes: [:], rootStamp: nil, watchedFiles: nil, hadReadError: false)
        }
        let rootDev = rootStat.st_dev
        let rootStamp = ScanCache.EntryStamp(stat: rootStat)
        let rootVolumeID = volumeToken(forPath: rootPath)
        let cacheSubtrees = cache.isActive && DiskSize.isOnBootVolume(root)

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

        func runWalk(useCache: Bool) -> (dict: [String: Int64], meta: MeasureAccum) {
            let hardLinks = HardLinkSet()
            let results = OSAllocatedUnfairLock<[String: Int64]>(initialState: [:])
            let meta = walkDirectorySizes(
                dirPath: rootPath,
                depth: 0,
                maxDepth: maxDepth,
                rootDev: rootDev,
                rootVolumeID: rootVolumeID,
                skipped: skipped,
                skipAncestors: skipAncestors,
                cacheSubtrees: useCache,
                cache: cache,
                hardLinks: hardLinks,
                progress: progress,
                results: results,
                canSpawnHelpers: true
            )
            var dict = results.withLock { $0 }
            if meta.bytes > 0 {
                dict[rootPath, default: 0] += meta.bytes
            }
            return (dict, meta)
        }

        var (dict, meta) = runWalk(useCache: cacheSubtrees)
        // Same post-cache hard-link guard as `measure`: if a cached leaf met
        // an unresolved multi-link inode in a sibling, re-walk cleanly.
        if cacheSubtrees && meta.usedCacheHit && !meta.isSelfContainedForCache {
            (dict, meta) = runWalk(useCache: false)
        }

        let watched = (!meta.hadReadError && cacheSubtrees)
            ? meta.materializeWatchedFiles(relativeTo: rootPath, limit: watchedTopLevelLimit)
            : nil
        return DirectorySizesResult(
            sizes: dict,
            rootStamp: rootStamp,
            watchedFiles: watched,
            hadReadError: meta.hadReadError
        )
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
        cache: ScanCache,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        results: OSAllocatedUnfairLock<[String: Int64]>,
        canSpawnHelpers: Bool
    ) -> MeasureAccum {
        let fd = dirPath.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return MeasureAccum() }

        var bulkBuf = borrowBuffer()
        var local = MeasureAccum()
        var childDirs: [(name: String, dev: dev_t)] = []

        let bulkOK = readDirectoryBulkForSizes(
            fd: fd,
            dirPath: dirPath,
            bulkBuf: &bulkBuf,
            trackWatched: cacheSubtrees,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            childDirs: &childDirs
        )
        if !bulkOK {
            readDirectoryFallbackForSizes(
                fd: fd,
                dirPath: dirPath,
                trackWatched: cacheSubtrees,
                hardLinks: hardLinks,
                progress: progress,
                local: &local,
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

        guard !validChildren.isEmpty else { return local }

        let childrenAccum = OSAllocatedUnfairLock(initialState: MeasureAccum())
        let localGroup = DispatchGroup()
        var spawnedHelpers = false

        for idx in 0..<validChildren.count {
            let childPath = validChildren[idx]
            let nextDepth = depth + 1
            let hasSkippedInside = skipAncestors.contains(childPath)
            let isLeafPureSubtree = nextDepth >= maxDepth && !hasSkippedInside

            let measureChild: @Sendable (Bool) -> MeasureAccum = { allowHelpers in
                if isLeafPureSubtree {
                    if cacheSubtrees, let hit = cache.lookupMeasurement(forRealPath: childPath, requireSelfContained: true) {
                        progress?.advance()
                        if nextDepth == maxDepth && hit.bytes > 0 {
                            results.withLock { $0[childPath, default: 0] += hit.bytes }
                        }
                        return MeasureAccum(bytes: hit.bytes, entries: 1, usedCacheHit: true)
                    }
                    let preStamp = cacheSubtrees ? ScanCache.EntryStamp.capture(atRealPath: childPath) : nil
                    let accum = Self.fastSumSameVolumeTree(
                        rootPath: childPath,
                        rootDev: rootDev,
                        rootVolumeID: rootVolumeID,
                        trackWatched: cacheSubtrees,
                        hardLinks: hardLinks,
                        progress: progress,
                        canSpawnHelpers: allowHelpers
                    )
                    if cacheSubtrees,
                       accum.isSelfContainedForCache,
                       !accum.hadReadError,
                       shouldCacheSubtree(depth: nextDepth, entries: accum.entries, bytes: accum.bytes),
                       let preStamp,
                       let watched = accum.materializeWatchedFiles(relativeTo: childPath, limit: watchedLimit(forDepth: nextDepth)) {
                        cache.storeMeasurement(
                            accum.measurement,
                            forRealPath: childPath,
                            isSelfContained: true,
                            stamp: preStamp,
                            watchedFiles: watched
                        )
                    }
                    if nextDepth == maxDepth && accum.bytes > 0 {
                        results.withLock { $0[childPath, default: 0] += accum.bytes }
                    }
                    return accum
                } else {
                    let sub = Self.walkDirectorySizes(
                        dirPath: childPath,
                        depth: nextDepth,
                        maxDepth: maxDepth,
                        rootDev: rootDev,
                        rootVolumeID: rootVolumeID,
                        skipped: skipped,
                        skipAncestors: skipAncestors,
                        cacheSubtrees: cacheSubtrees,
                        cache: cache,
                        hardLinks: hardLinks,
                        progress: progress,
                        results: results,
                        canSpawnHelpers: allowHelpers
                    )
                    if nextDepth <= maxDepth && sub.bytes > 0 {
                        results.withLock { $0[childPath, default: 0] += sub.bytes }
                    }
                    return sub
                }
            }

            if canSpawnHelpers && validChildren.count - idx > 1 && tryAcquireHelper() {
                spawnedHelpers = true
                localGroup.enter()
                helperPool.async {
                    defer {
                        releaseHelper()
                        localGroup.leave()
                    }
                    let sub = measureChild(true)
                    if sub.hasAnyContribution {
                        childrenAccum.withLock { $0.merge(sub) }
                    }
                }
            } else {
                local.merge(measureChild(canSpawnHelpers))
            }
        }

        if spawnedHelpers {
            localGroup.wait()
            local.merge(childrenAccum.withLock { $0 })
        }
        return local
    }

    private static func fastSumSameVolumeTree(
        rootPath: String,
        rootDev: dev_t,
        rootVolumeID: VolumeToken?,
        trackWatched: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        canSpawnHelpers: Bool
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
            trackWatched: trackWatched,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            group: group,
            sharedSum: sharedSum,
            canSpawnHelpers: canSpawnHelpers,
            spawnedHelpers: &spawnedHelpers
        )

        if spawnedHelpers {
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
        trackWatched: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        group: DispatchGroup,
        sharedSum: OSAllocatedUnfairLock<MeasureAccum>,
        canSpawnHelpers: Bool,
        spawnedHelpers: inout Bool
    ) {
        let fd = pathBuf.withUnsafeBufferPointer { buf -> Int32 in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) {
                open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
        }
        guard fd >= 0 else { return }

        var children = ChildNames()
        let bulkOK = readDirectoryBulkForMeasure(
            fd: fd,
            dirPathBuf: pathBuf,
            rootDev: rootDev,
            bulkBuf: &bulkBuf,
            cutoffSec: nil,
            cutoffNsec: nil,
            trackWatched: trackWatched,
            hardLinks: hardLinks,
            progress: progress,
            local: &local,
            children: &children
        )
        if !bulkOK {
            readDirectoryFallbackForMeasure(
                fd: fd,
                dirPathBuf: pathBuf,
                rootDev: rootDev,
                cutoffSec: nil,
                cutoffNsec: nil,
                trackWatched: trackWatched,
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

            if canSpawnHelpers && children.count - idx > 1 && tryAcquireHelper() {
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
                        releaseHelper()
                        group.leave()
                    }
                    var hp = frozenPath
                    var hb = borrowBuffer()
                    defer { returnBuffer(hb) }
                    var hl = MeasureAccum()
                    var ignored = false
                    sumSameVolumeRecursive(
                        pathBuf: &hp, bulkBuf: &hb, rootDev: rootDev, rootVolumeID: rootVolumeID,
                        trackWatched: trackWatched, hardLinks: hardLinks, progress: progress,
                        local: &hl, group: group, sharedSum: sharedSum,
                        canSpawnHelpers: true, spawnedHelpers: &ignored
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
                    trackWatched: trackWatched, hardLinks: hardLinks, progress: progress,
                    local: &local, group: group, sharedSum: sharedSum,
                    canSpawnHelpers: canSpawnHelpers, spawnedHelpers: &spawnedHelpers
                )

                pathBuf.removeSubrange(baseLen..<pathBuf.count)
                pathBuf.append(0)
            }
        }
    }

    private static func readDirectoryBulkForSizes(
        fd: Int32,
        dirPath: String,
        bulkBuf: inout [UInt8],
        trackWatched: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        childDirs: inout [(name: String, dev: dev_t)]
    ) -> Bool {
        var attrList = makeAttrList()
        let prefix = dirPath == "/" ? "/" : dirPath + "/"
        while true {
            let count = bulkBuf.withUnsafeMutableBytes { raw -> Int32 in
                getattrlistbulk(fd, &attrList, raw.baseAddress, raw.count, 0)
            }
            if count == 0 { return true }
            if count < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == ENOTSUP || err == EINVAL || err == ENOSYS { return false }
                local.hadReadError = true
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
                        if let namePtr, nameLen > 0, !isDotOrDotDot(namePtr, length: nameLen) {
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
                            allocBytes += field.loadUnaligned(as: off_t.self)
                            field = field.advanced(by: MemoryLayout<off_t>.size)
                        }
                        if (returned.fileattr & attrgroup_t(ATTR_FILE_RSRCALLOCSIZE)) != 0 {
                            allocBytes += field.loadUnaligned(as: off_t.self)
                        }
                        if linkCount > 1 {
                            local.recordMultiLink(device: dev, fileID: fileID, linkCount: linkCount)
                        }
                        if linkCount <= 1 || hardLinks.isFirstSighting(device: dev, fileID: fileID) {
                            local.bytes += allocBytes
                            if trackWatched, let namePtr, nameLen > 0 {
                                local.considerWatchedFile(
                                    bytes: allocBytes,
                                    modSec: hasMod ? modSec : Int.min,
                                    modNsec: hasMod ? modNsec : 0
                                ) {
                                    let name = String(decoding: UnsafeBufferPointer(start: namePtr, count: nameLen), as: UTF8.self)
                                    return prefix + name
                                }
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
        dirPath: String,
        trackWatched: Bool,
        hardLinks: HardLinkSet,
        progress: DiskSize.WalkProgress?,
        local: inout MeasureAccum,
        childDirs: inout [(name: String, dev: dev_t)]
    ) {
        let dupFD = dup(fd)
        guard dupFD >= 0, let dir = fdopendir(dupFD) else {
            if dupFD >= 0 { close(dupFD) }
            return
        }
        defer { closedir(dir) }

        let prefix = dirPath == "/" ? "/" : dirPath + "/"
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
                        if st.st_nlink > 1 {
                            local.recordMultiLink(device: st.st_dev, fileID: st.st_ino, linkCount: UInt32(st.st_nlink))
                        }
                        if st.st_nlink <= 1 || hardLinks.isFirstSighting(device: st.st_dev, fileID: st.st_ino) {
                            let bytes = Int64(st.st_blocks) * 512
                            local.bytes += bytes
                            if trackWatched {
                                local.considerWatchedFile(
                                    bytes: bytes,
                                    modSec: st.st_mtimespec.tv_sec,
                                    modNsec: st.st_mtimespec.tv_nsec
                                ) {
                                    let name = String(decoding: UnsafeBufferPointer(start: u8, count: nameLen), as: UTF8.self)
                                    return prefix + name
                                }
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
        latestModificationDetails(in: root, skippingNames: skippingNames, limit: limit, collectWatched: false).date
    }

    static func latestModificationDetails(
        in root: URL, skippingNames: Set<String>, limit: Int = 20_000, collectWatched: Bool
    ) -> (date: Date?, watchedFiles: [ScanCache.WatchedFile]) {
        let rootPath = DiskSize.realPath(root.path)
        var bulkBuf = borrowBuffer()
        defer { returnBuffer(bulkBuf) }

        var queue: [String] = [rootPath]
        var qIdx = 0
        var seen = 0
        var accum = MeasureAccum()

        while qIdx < queue.count && seen < limit {
            let dirPath = queue[qIdx]
            qIdx += 1

            let fd = dirPath.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard fd >= 0 else { continue }

            var attrList = makeActivityAttrList()
            var bulkSupported = true
            let prefix = dirPath == "/" ? "/" : dirPath + "/"

            while seen < limit {
                let count = bulkBuf.withUnsafeMutableBytes { raw -> Int32 in
                    getattrlistbulk(fd, &attrList, raw.baseAddress, raw.count, 0)
                }
                if count == 0 { break }
                if count < 0 {
                    let err = errno
                    if err == EINTR { continue }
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
                        }

                        if let namePtr, nameLen > 0, !isDotOrDotDot(namePtr, length: nameLen) {
                            seen += 1
                            if seen > limit { break }
                            if objType == UInt32(VDIR.rawValue) {
                                let name = String(decoding: UnsafeBufferPointer(start: namePtr, count: nameLen), as: UTF8.self)
                                if !skippingNames.contains(name) && !isPackageDirectoryName(name) {
                                    queue.append(prefix + name)
                                }
                            } else if objType == UInt32(VREG.rawValue), hasMod {
                                accum.recordModTime(sec: modSec, nsec: modNsec)
                                if collectWatched {
                                    accum.considerWatchedFile(bytes: 0, modSec: modSec, modNsec: modNsec) {
                                        let name = String(decoding: UnsafeBufferPointer(start: namePtr, count: nameLen), as: UTF8.self)
                                        return prefix + name
                                    }
                                }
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
                                if mode == S_IFDIR {
                                    let name = String(decoding: UnsafeBufferPointer(start: u8, count: nameLen), as: UTF8.self)
                                    if !skippingNames.contains(name) && !isPackageDirectoryName(name) {
                                        queue.append(prefix + name)
                                    }
                                } else if mode == S_IFREG {
                                    accum.recordModTime(sec: st.st_mtimespec.tv_sec, nsec: st.st_mtimespec.tv_nsec)
                                    if collectWatched {
                                        accum.considerWatchedFile(
                                            bytes: 0,
                                            modSec: st.st_mtimespec.tv_sec,
                                            modNsec: st.st_mtimespec.tv_nsec
                                        ) {
                                            let name = String(decoding: UnsafeBufferPointer(start: u8, count: nameLen), as: UTF8.self)
                                            return prefix + name
                                        }
                                    }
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

        let date: Date? = accum.hasModTime
            ? Date(timeIntervalSince1970: Double(accum.maxSec) + Double(accum.maxNsec) / 1e9)
            : nil
        let watched = collectWatched ? (accum.materializeWatchedFiles(relativeTo: rootPath, limit: watchedShallowSubtreeLimit) ?? []) : []
        return (date, watched)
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
