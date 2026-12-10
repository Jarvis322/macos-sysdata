import CoreServices
import Darwin
import Foundation
import os
import WidgetSnapshot

/// Disk-validated, FSEvents-backed measurement cache with per-scan command
/// coalescing.
///
/// Within a single scan, probes share directory measurements, catch-all
/// directory-size maps, project activity dates, and identical read-only CLI
/// commands (`simctl`, `pnpm store path`).
///
/// Across scans (when backed by a `storageURL`, as `ScanCache.shared` is),
/// measurements, catch-all maps, and project activity dates persist in a
/// compact binary file under `~/Library/Caches/local.sysdata.menu/scan-cache.bin`
/// alongside the `fseventsd` watermark captured *before* the walk started.
///
/// Because users delete files based on these sizes, FSEvents alone is never
/// trusted:
/// 1. Every cached entry carries an `EntryStamp` (`dev`, `ino`, file type,
///    `mtime`, `ctime`, and for regular files `size`, `blocks`, `nlink`),
///    re-checked via `lstat(2)` on every lookup. This catches folders replaced
///    by rename (new APFS inode), single-file edits, and direct directory
///    mutations even if FSEvents hasn't flushed yet.
/// 2. Cached directory entries also store a bounded watchlist of files inside
///    the subtree (every file for small folders, plus the largest and most
///    recently modified files for large trees) whose `EntryStamp`s are
///    re-checked via `lstat(2)` on lookup. This catches in-place growth of
///    logs, databases, and disk images even without a close event.
/// 3. At the start of each scan, `libproc` enumerates open writable file
///    descriptors (`FWRITE`) across accessible processes (~4 ms), immediately
///    invalidating any path with an open writer and excluding it from disk
///    persistence until closed. Known root-daemon live log/swap locations are
///    never persisted across scans.
/// 4. FSEvents pruning invalidates dirty directories, all of their ancestors,
///    and their direct children (covering single-file items and renamed child
///    folders).
/// 5. Command outputs (`simctl`, `pnpm`, `xcode-select`) are coalesced within
///    a single scan only and are never persisted across scans.
final class ScanCache: Sendable {
    static let shared = ScanCache(storageURL: defaultCacheFile, cleanLegacyFiles: true)

    /// Snapshot of a path's kernel metadata captured via `lstat(2)`.
    struct EntryStamp: Sendable, Equatable {
        let dev: dev_t
        let ino: UInt64
        let mode: UInt16
        let mtimeSec: Int64
        let mtimeNsec: Int32
        let ctimeSec: Int64
        let ctimeNsec: Int32
        let size: Int64
        let blocks: Int64
        let nlink: UInt32

        init(
            dev: dev_t, ino: UInt64, mode: UInt16,
            mtimeSec: Int64, mtimeNsec: Int32,
            ctimeSec: Int64, ctimeNsec: Int32,
            size: Int64, blocks: Int64, nlink: UInt32
        ) {
            self.dev = dev
            self.ino = ino
            self.mode = mode
            self.mtimeSec = mtimeSec
            self.mtimeNsec = mtimeNsec
            self.ctimeSec = ctimeSec
            self.ctimeNsec = ctimeNsec
            self.size = size
            self.blocks = blocks
            self.nlink = nlink
        }

        init(stat st: stat) {
            let fileType = UInt16(st.st_mode & S_IFMT)
            let isReg = fileType == UInt16(S_IFREG)
            self.dev = st.st_dev
            self.ino = st.st_ino
            self.mode = fileType
            self.mtimeSec = Int64(st.st_mtimespec.tv_sec)
            self.mtimeNsec = Int32(st.st_mtimespec.tv_nsec)
            self.ctimeSec = Int64(st.st_ctimespec.tv_sec)
            self.ctimeNsec = Int32(st.st_ctimespec.tv_nsec)
            self.size = isReg ? Int64(st.st_size) : 0
            self.blocks = isReg ? Int64(st.st_blocks) : 0
            self.nlink = isReg ? UInt32(st.st_nlink) : 0
        }

        static func capture(atRealPath path: String) -> EntryStamp? {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            return EntryStamp(stat: st)
        }

        func matchesDisk(atRealPath path: String) -> Bool {
            var st = stat()
            guard lstat(path, &st) == 0 else { return false }
            let fileType = UInt16(st.st_mode & S_IFMT)
            guard st.st_dev == dev,
                  st.st_ino == ino,
                  fileType == mode,
                  Int64(st.st_mtimespec.tv_sec) == mtimeSec,
                  Int32(st.st_mtimespec.tv_nsec) == mtimeNsec,
                  Int64(st.st_ctimespec.tv_sec) == ctimeSec,
                  Int32(st.st_ctimespec.tv_nsec) == ctimeNsec
            else { return false }
            if mode == UInt16(S_IFREG) {
                return Int64(st.st_size) == size
                    && Int64(st.st_blocks) == blocks
                    && UInt32(st.st_nlink) == nlink
            }
            return true
        }
    }

    struct WatchedFile: Sendable, Equatable {
        /// Path relative to the owning cached directory (e.g. `sub/app.log`).
        let relativePath: String
        let stamp: EntryStamp
    }

    struct CachedMeasurement: Sendable, Equatable {
        let bytes: Int64
        let lastModified: Date?
        /// True when every hard link observed inside this subtree stayed
        /// inside it. Only self-contained entries may be reused as a child
        /// subtree inside a larger parent walk (#31); top-level standalone
        /// `DiskSize.measure` calls may reuse non-self-contained totals too.
        let isSelfContained: Bool
        let stamp: EntryStamp
        let watchedFiles: [WatchedFile]
    }

    struct CachedDirectorySizes: Sendable, Equatable {
        let skippingFingerprint: UInt64
        let maxDepth: Int
        let stamp: EntryStamp
        /// Subset of `skipping` paths strictly under this entry's root.
        /// Non-dropped FSEvents strictly inside a skipped subtree cannot change
        /// the unskipped totals recorded in `sizes`.
        let skippedUnderRoot: [String]
        let watchedFiles: [WatchedFile]
        let sizes: [String: Int64]
    }

    struct CachedActivity: Sendable, Equatable {
        let date: Date?
        let stamp: EntryStamp
        let gitIndexStamp: EntryStamp?
        let watchedFiles: [WatchedFile]
    }

    struct DiskPayload: Sendable, Equatable {
        let version: UInt32
        let volumeUUID: String
        let eventID: UInt64
        let measurements: [String: CachedMeasurement]
        let directorySizes: [String: CachedDirectorySizes]
        let projectActivities: [String: CachedActivity]
    }

    private struct State {
        var activeScans = 0
        var loaded = false
        var volumeUUID: String = ""
        var watermarkEventID: UInt64 = 0
        var pendingWatermarkEventID: UInt64 = 0
        var measurements: [String: CachedMeasurement] = [:]
        var directorySizes: [String: CachedDirectorySizes] = [:]
        var projectActivities: [String: CachedActivity] = [:]
        /// Paths (and their ancestors) that had an open writable file
        /// descriptor during this scan. Excluded from disk persistence so a
        /// file that grows and closes right before the next scan is re-walked.
        var openWritablePaths: Set<String> = []
        var volatileAncestors: Set<String> = []
        var dirtySinceSave = false
        var pendingSave: Task<Void, Never>?
    }

    static let schemaVersion: UInt32 = 7
    private static let binaryMagic: [UInt8] = [0x53, 0x44, 0x4D, 0x43] // "SDMC"
    private static let maxPersistedMeasurements = 16_000

    static let defaultCacheFile: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL.home("Library/Caches")
        return caches.appending(path: "local.sysdata.menu/scan-cache.bin")
    }()

    /// Legacy JSON cache paths cleaned up automatically when `shared` saves or clears.
    private static let legacyCacheFiles: [URL] = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL.home("Library/Caches")
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.home("Library/Application Support")
        return [
            caches.appending(path: "local.sysdata.menu/scan-cache.json"),
            appSupport.appending(path: "SysDataMenu/scan-cache.json"),
        ]
    }()

    /// Live log and swap directories typically written continuously through
    /// open handles owned by root daemons (whose FDs a non-root process cannot
    /// inspect via `libproc`). Always walked fresh on every scan (<10 ms).
    private static let alwaysVolatileRoots: [String] = {
        let candidates = [
            "/private/var/db/diagnostics",
            "/private/var/db/uuidtext",
            "/private/var/log",
            "/Library/Logs",
            "/private/var/vm",
            URL.home("Library/Logs").path,
        ]
        return candidates.map { normalizePath(DiskSize.realPath($0)) }
    }()

    /// Small metadata directories written by this app itself at the end of a
    /// scan (cache file, history log, widget snapshot). Ignoring non-dropped
    /// FSEvents under them prevents a scan's own bookkeeping writes from
    /// invalidating `~/Library` on the very next scan.
    private static let ignoredSelfDirs: [String] = {
        var dirs: [String] = [
            normalizePath(DiskSize.realPath(defaultCacheFile.deletingLastPathComponent().path)),
        ]
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let ownSupport = appSupport.appending(path: "SysDataMenu").path
            dirs.append(normalizePath(DiskSize.realPath(ownSupport)))
        }
        if let widgetFile = WidgetSnapshot.fileURL {
            let ownWidget = widgetFile.deletingLastPathComponent().path
            dirs.append(normalizePath(DiskSize.realPath(ownWidget)))
        }
        return dirs
    }()

    private let storageURL: URL?
    private let ownStorageDir: String?
    private let cleanLegacyFiles: Bool
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let commandCache = CommandCoalescer()

    /// Creates an isolated cache. When `storageURL` is `nil`, the cache lives
    /// in memory for one scan only (used by tests that want ephemeral scoping);
    /// when set, entries persist across scans in that file with full disk
    /// validation.
    init(storageURL: URL? = nil, cleanLegacyFiles: Bool = false) {
        self.storageURL = storageURL
        self.ownStorageDir = storageURL.map {
            Self.normalizePath(DiskSize.realPath($0.deletingLastPathComponent().path))
        }
        self.cleanLegacyFiles = cleanLegacyFiles
    }

    /// Runs `body` with caching and per-scan command coalescing active.
    func withActiveScan<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async rethrows -> T {
        await beginScan()
        defer { endScan() }
        return try await body()
    }

    var isActive: Bool {
        state.withLock { $0.activeScans > 0 }
    }

    /// Waits for any background binary cache write kicked off by `endScan()`.
    /// Used by short-lived CLI runs (`--json`) and persistence tests.
    func flushPendingSave() async {
        let task = state.withLock { $0.pendingSave }
        await task?.value
    }

    /// Runs an expensive read-only command once per scan, however many probes
    /// ask. Command outputs are never persisted across scans so environment
    /// variables (`DEVELOPER_DIR`, pnpm config) and simulator state stay fresh.
    func coalescedCommand(key: String, run: @escaping @Sendable () async -> Data?) async -> Data? {
        guard isActive else { return await run() }
        return await commandCache.value(forKey: key, compute: run)
    }

    func lookupMeasurement(
        forRealPath path: String, requireSelfContained: Bool = false
    ) -> DiskSize.Measurement? {
        let normalized = Self.normalizePath(path)
        guard let cached = state.withLock({ s -> CachedMeasurement? in
            guard s.activeScans > 0 else { return nil }
            return s.measurements[normalized]
        }) else { return nil }

        if requireSelfContained && !cached.isSelfContained {
            return nil
        }
        guard Self.validate(stamp: cached.stamp, watchedFiles: cached.watchedFiles, atRealPath: normalized) else {
            invalidate(realPath: normalized)
            return nil
        }
        return DiskSize.Measurement(bytes: cached.bytes, lastModified: cached.lastModified)
    }

    func storeMeasurement(
        _ measurement: DiskSize.Measurement,
        forRealPath path: String,
        isSelfContained: Bool = true,
        stamp: EntryStamp? = nil,
        watchedFiles: [WatchedFile] = []
    ) {
        guard !measurement.stalled else { return }
        let normalized = Self.normalizePath(path)
        guard let resolvedStamp = stamp ?? EntryStamp.capture(atRealPath: normalized) else { return }
        let entry = CachedMeasurement(
            bytes: measurement.bytes,
            lastModified: measurement.lastModified,
            isSelfContained: isSelfContained,
            stamp: resolvedStamp,
            watchedFiles: watchedFiles
        )
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.measurements[normalized] = entry
            s.dirtySinceSave = true
        }
    }

    func lookupDirectorySizes(forRealPath path: String, maxDepth: Int, skipping: Set<String>) -> [String: Int64]? {
        let fp = Self.fingerprint(skipping)
        let root = Self.normalizePath(path)
        guard let cached = state.withLock({ s -> CachedDirectorySizes? in
            guard s.activeScans > 0,
                  let entry = s.directorySizes[root],
                  entry.maxDepth == maxDepth,
                  entry.skippingFingerprint == fp
            else { return nil }
            return entry
        }) else { return nil }

        guard Self.validate(stamp: cached.stamp, watchedFiles: cached.watchedFiles, atRealPath: root) else {
            invalidate(realPath: root)
            return nil
        }
        return cached.sizes
    }

    func storeDirectorySizes(
        _ sizes: [String: Int64],
        forRealPath path: String,
        maxDepth: Int,
        skipping: Set<String>,
        stamp: EntryStamp? = nil,
        watchedFiles: [WatchedFile] = []
    ) {
        let root = Self.normalizePath(path)
        guard let resolvedStamp = stamp ?? EntryStamp.capture(atRealPath: root) else { return }
        let fp = Self.fingerprint(skipping)
        let prefix = root == "/" ? "/" : root + "/"
        let skippedUnderRoot = skipping
            .map { Self.normalizePath($0) }
            .filter { $0.hasPrefix(prefix) }
            .sorted()
        let entry = CachedDirectorySizes(
            skippingFingerprint: fp,
            maxDepth: maxDepth,
            stamp: resolvedStamp,
            skippedUnderRoot: skippedUnderRoot,
            watchedFiles: watchedFiles,
            sizes: sizes
        )
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.directorySizes[root] = entry
            s.dirtySinceSave = true
        }
    }

    func lookupActivityDate(forRealPath path: String) -> Date?? {
        let normalized = Self.normalizePath(path)
        guard let cached = state.withLock({ s -> CachedActivity? in
            guard s.activeScans > 0 else { return nil }
            return s.projectActivities[normalized]
        }) else { return nil }

        guard Self.validate(stamp: cached.stamp, watchedFiles: cached.watchedFiles, atRealPath: normalized) else {
            invalidate(realPath: normalized)
            return nil
        }
        let gitIndexPath = normalized + "/.git/index"
        let currentGitIndex = EntryStamp.capture(atRealPath: gitIndexPath)
        guard currentGitIndex == cached.gitIndexStamp else {
            invalidate(realPath: normalized)
            return nil
        }
        return .some(cached.date)
    }

    func storeActivityDate(
        _ date: Date?,
        forRealPath path: String,
        stamp: EntryStamp? = nil,
        gitIndexStamp: EntryStamp? = nil,
        watchedFiles: [WatchedFile] = []
    ) {
        let normalized = Self.normalizePath(path)
        guard let resolvedStamp = stamp ?? EntryStamp.capture(atRealPath: normalized) else { return }
        let entry = CachedActivity(
            date: date,
            stamp: resolvedStamp,
            gitIndexStamp: gitIndexStamp,
            watchedFiles: watchedFiles
        )
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.projectActivities[normalized] = entry
            s.dirtySinceSave = true
        }
    }

    /// Immediately drops cached entries overlapping `url` (called after deletes
    /// or shrinks).
    func invalidate(url: URL) {
        invalidate(realPath: DiskSize.realPath(url.standardizedFileURL.path))
    }

    func invalidate(realPath target: String) {
        let normalized = Self.normalizePath(target)
        state.withLock { s in
            Self.pruneEntries(in: &s, dirtyPaths: [normalized], recursiveDirtyPaths: [normalized])
            s.dirtySinceSave = true
        }
    }

    /// Drops every cached entry in memory and deletes the on-disk cache file.
    func clearAll() {
        state.withLock { s in
            s.measurements.removeAll()
            s.directorySizes.removeAll()
            s.projectActivities.removeAll()
            s.watermarkEventID = 0
            s.dirtySinceSave = false
            s.loaded = true
        }
        if let storageURL {
            try? FileManager.default.removeItem(at: storageURL)
        }
        if cleanLegacyFiles {
            for legacy in Self.legacyCacheFiles {
                try? FileManager.default.removeItem(at: legacy)
            }
        }
    }

    // MARK: - Disk Validation

    private static func validate(stamp: EntryStamp, watchedFiles: [WatchedFile], atRealPath root: String) -> Bool {
        guard stamp.matchesDisk(atRealPath: root) else { return false }
        guard !watchedFiles.isEmpty else { return true }
        let prefix = root == "/" ? "/" : root + "/"
        for watched in watchedFiles {
            if !watched.stamp.matchesDisk(atRealPath: prefix + watched.relativePath) {
                return false
            }
        }
        return true
    }

    // MARK: - Scan Lifecycle

    private func beginScan() async {
        let shouldPrepare = state.withLock { s -> Bool in
            s.activeScans += 1
            return s.activeScans == 1
        }
        guard shouldPrepare else { return }

        await commandCache.reset()

        guard storageURL != nil else { return }

        await Task.detached(priority: .userInitiated) { [self] in
            self.prepareCacheForNewScan()
        }.value
    }

    private func endScan() {
        guard let storageURL else {
            state.withLock { s in
                s.activeScans = max(s.activeScans - 1, 0)
                guard s.activeScans == 0 else { return }
                s.measurements.removeAll()
                s.directorySizes.removeAll()
                s.projectActivities.removeAll()
                s.openWritablePaths.removeAll()
                s.volatileAncestors.removeAll()
            }
            return
        }

        let (payloadToSave, previousSave) = state.withLock { s -> (DiskPayload?, Task<Void, Never>?) in
            s.activeScans = max(s.activeScans - 1, 0)
            guard s.activeScans == 0 else { return (nil, nil) }
            if s.pendingWatermarkEventID > 0 {
                s.watermarkEventID = s.pendingWatermarkEventID
                s.pendingWatermarkEventID = 0
            }

            // Never carry volatile entries (open writers or root-daemon live
            // log/swap paths) past the end of this scan, so a file that grows
            // and closes right before the next scan is always re-walked.
            let volatileAncestors = s.volatileAncestors
            let openWriters = s.openWritablePaths
            s.measurements = s.measurements.filter { path, _ in
                !Self.isVolatilePath(path, volatileAncestors: volatileAncestors)
            }
            s.directorySizes = s.directorySizes.filter { root, entry in
                !Self.isVolatileDirectorySizes(
                    root, entry: entry,
                    openWriters: openWriters,
                    volatileAncestors: volatileAncestors
                )
            }
            s.projectActivities = s.projectActivities.filter { path, _ in
                !Self.isVolatilePath(path, volatileAncestors: volatileAncestors)
            }
            s.openWritablePaths.removeAll()
            s.volatileAncestors.removeAll()

            guard s.dirtySinceSave, !s.volumeUUID.isEmpty, s.watermarkEventID > 0 else { return (nil, nil) }
            s.dirtySinceSave = false
            let prunedMeasurements = Self.capMeasurements(s.measurements, limit: Self.maxPersistedMeasurements)
            if prunedMeasurements.count != s.measurements.count {
                s.measurements = prunedMeasurements
            }
            let payload = DiskPayload(
                version: Self.schemaVersion,
                volumeUUID: s.volumeUUID,
                eventID: s.watermarkEventID,
                measurements: prunedMeasurements,
                directorySizes: s.directorySizes,
                projectActivities: s.projectActivities
            )
            return (payload, s.pendingSave)
        }

        Task { await commandCache.reset() }

        if let payloadToSave {
            let cleanLegacy = cleanLegacyFiles
            let saveTask = Task.detached(priority: .utility) {
                await previousSave?.value
                Self.saveToDisk(payloadToSave, to: storageURL, cleanLegacyFiles: cleanLegacy)
            }
            state.withLock { $0.pendingSave = saveTask }
        }
    }

    private func prepareCacheForNewScan() {
        let currentUUID = Self.bootDataVolumeUUID()
        // Capture watermark *before* any walk runs, so mutations occurring
        // during this scan are always replayed on the next scan.
        let nowEventID = UInt64(FSEventsGetCurrentEventId())

        let needsLoad = state.withLock { !$0.loaded }
        let loadedDisk: DiskPayload? = (needsLoad && storageURL != nil)
            ? Self.loadFromDisk(from: storageURL!)
            : nil

        let (savedUUID, savedEventID) = state.withLock { s -> (String, UInt64) in
            if !s.loaded {
                s.loaded = true
                if let disk = loadedDisk, disk.version == Self.schemaVersion {
                    s.volumeUUID = disk.volumeUUID
                    s.watermarkEventID = disk.eventID
                    s.measurements = disk.measurements
                    s.directorySizes = disk.directorySizes
                    s.projectActivities = disk.projectActivities
                }
            }
            s.pendingWatermarkEventID = nowEventID
            return (s.volumeUUID, s.watermarkEventID)
        }

        // Always inspect live open writable FDs (~4 ms) so files growing
        // through an open handle are invalidated immediately and excluded from
        // persistence at the end of this scan.
        let openWriters = Self.openWritablePaths()
        let volatileAncestors = Self.buildVolatileAncestors(openWriters: openWriters)

        guard let currentUUID, !currentUUID.isEmpty else {
            state.withLock { s in
                s.measurements.removeAll()
                s.directorySizes.removeAll()
                s.projectActivities.removeAll()
                s.openWritablePaths = openWriters
                s.volatileAncestors = volatileAncestors
                s.volumeUUID = ""
                s.watermarkEventID = 0
            }
            return
        }

        if savedUUID != currentUUID || savedEventID == 0 || savedEventID > nowEventID {
            state.withLock { s in
                s.measurements.removeAll()
                s.directorySizes.removeAll()
                s.projectActivities.removeAll()
                s.openWritablePaths = openWriters
                s.volatileAncestors = volatileAncestors
                s.volumeUUID = currentUUID
                s.watermarkEventID = 0
                s.dirtySinceSave = true
            }
            return
        }

        let replay: ReplayResult = savedEventID == nowEventID
            ? ReplayResult()
            : Self.replayDirtyPaths(since: FSEventStreamEventId(savedEventID), extraIgnoredDir: ownStorageDir)

        state.withLock { s in
            s.volumeUUID = currentUUID
            s.openWritablePaths = openWriters
            s.volatileAncestors = volatileAncestors
            if replay.mustResetAll {
                s.measurements.removeAll()
                s.directorySizes.removeAll()
                s.projectActivities.removeAll()
                s.dirtySinceSave = true
            } else {
                var allDirty = replay.dirtyPaths
                allDirty.formUnion(openWriters)
                for vRoot in Self.alwaysVolatileRoots {
                    allDirty.insert(vRoot)
                }
                if !allDirty.isEmpty || !replay.recursiveDirtyPaths.isEmpty {
                    Self.pruneEntries(
                        in: &s,
                        dirtyPaths: allDirty,
                        recursiveDirtyPaths: replay.recursiveDirtyPaths
                    )
                    s.dirtySinceSave = true
                }
            }
        }
    }

    // MARK: - Live Open Writable File Descriptor Sweep (libproc)

    /// Returns normalized paths of vnodes currently opened with `FWRITE`
    /// across all processes this user can inspect via `libproc`.
    static func openWritablePaths() -> Set<String> {
        let bytesNeeded = proc_listallpids(nil, 0)
        guard bytesNeeded > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(bytesNeeded) + 64)
        let actualBytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard actualBytes > 0 else { return [] }
        let pidCount = Int(actualBytes) / MemoryLayout<pid_t>.size

        var paths: Set<String> = []
        var fdBuf = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)

        for i in 0..<pidCount {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let fdBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard fdBytes > 0 else { continue }
            let neededCount = Int(fdBytes) / MemoryLayout<proc_fdinfo>.size
            if neededCount > fdBuf.count {
                fdBuf = [proc_fdinfo](repeating: proc_fdinfo(), count: neededCount + 64)
            }
            let got = fdBuf.withUnsafeMutableBytes { raw in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
            }
            guard got > 0 else { continue }
            let count = Int(got) / MemoryLayout<proc_fdinfo>.size
            for j in 0..<count where fdBuf[j].proc_fdtype == PROX_FDTYPE_VNODE {
                var vinfo = vnode_fdinfowithpath()
                let rc = proc_pidfdinfo(
                    pid,
                    fdBuf[j].proc_fd,
                    PROC_PIDFDVNODEPATHINFO,
                    &vinfo,
                    Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                )
                guard rc > 0, (vinfo.pfi.fi_openflags & UInt32(FWRITE)) != 0 else { continue }
                let rawPath = withUnsafePointer(to: &vinfo.pvip.vip_path) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                        String(cString: $0)
                    }
                }
                guard !rawPath.isEmpty, !rawPath.hasPrefix("/dev/") else { continue }
                let normalized = normalizePath(rawPath)
                if isIgnoredSelfPath(normalized) { continue }
                paths.insert(normalized)
                if normalized.hasPrefix("/var/") {
                    paths.insert("/private" + normalized)
                } else if normalized.hasPrefix("/tmp/") {
                    paths.insert("/private" + normalized)
                }
            }
        }
        return paths
    }

    private static func buildVolatileAncestors(openWriters: Set<String>) -> Set<String> {
        var ancestors: Set<String> = []
        ancestors.reserveCapacity((openWriters.count + alwaysVolatileRoots.count) * 4)
        func addWithAncestors(_ path: String) {
            ancestors.insert(path)
            var current = path
            while let slash = current.lastIndex(of: "/"), slash != current.startIndex {
                current = String(current[..<slash])
                if !ancestors.insert(current).inserted { break }
            }
        }
        for path in openWriters { addWithAncestors(path) }
        for path in alwaysVolatileRoots { addWithAncestors(path) }
        return ancestors
    }

    private static func isVolatilePath(_ path: String, volatileAncestors: Set<String>) -> Bool {
        if volatileAncestors.contains(path) { return true }
        for root in alwaysVolatileRoots {
            if path == root || path.hasPrefix(root + "/") { return true }
        }
        return false
    }

    private static func isVolatileDirectorySizes(
        _ rootPath: String,
        entry: CachedDirectorySizes,
        openWriters: Set<String>,
        volatileAncestors: Set<String>
    ) -> Bool {
        for root in alwaysVolatileRoots {
            if rootPath == root || rootPath.hasPrefix(root + "/") { return true }
        }
        guard volatileAncestors.contains(rootPath) else { return false }
        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
        for writer in openWriters {
            if writer == rootPath { return true }
            guard writer.hasPrefix(rootPrefix) else { continue }
            let insideSkipped = entry.skippedUnderRoot.contains { skipped in
                writer.hasPrefix(skipped + "/")
            }
            if !insideSkipped { return true }
        }
        for vRoot in alwaysVolatileRoots {
            if vRoot == rootPath { return true }
            guard vRoot.hasPrefix(rootPrefix) else { continue }
            let insideSkipped = entry.skippedUnderRoot.contains { skipped in
                vRoot == skipped || vRoot.hasPrefix(skipped + "/")
            }
            if !insideSkipped { return true }
        }
        return false
    }

    // MARK: - FSEvents Historical Replay

    private struct ReplayResult {
        var mustResetAll = false
        var dirtyPaths: Set<String> = []
        var recursiveDirtyPaths: Set<String> = []
    }

    private final class ReplayBox: @unchecked Sendable {
        var result = ReplayResult()
        let extraIgnoredDir: String?
        let done = DispatchSemaphore(value: 0)
        var signaled = false

        init(extraIgnoredDir: String?) {
            self.extraIgnoredDir = extraIgnoredDir
        }

        func finish() {
            guard !signaled else { return }
            signaled = true
            done.signal()
        }
    }

    private static func isIgnoredSelfPath(_ path: String, extraDir: String? = nil) -> Bool {
        if let extraDir, path == extraDir || path.hasPrefix(extraDir + "/") {
            return true
        }
        for dir in ignoredSelfDirs {
            if path == dir || path.hasPrefix(dir + "/") {
                return true
            }
        }
        return false
    }

    private static func replayDirtyPaths(
        since eventID: FSEventStreamEventId, extraIgnoredDir: String? = nil
    ) -> ReplayResult {
        let box = ReplayBox(extraIgnoredDir: extraIgnoredDir)
        let unmanaged = Unmanaged.passRetained(box)
        var context = FSEventStreamContext(
            version: 0,
            info: unmanaged.toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let box = Unmanaged<ReplayBox>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as NSArray
            let count = min(numEvents, paths.count)

            for i in 0..<count {
                let flags = eventFlags[i]
                if (flags & UInt32(kFSEventStreamEventFlagHistoryDone)) != 0 {
                    box.finish()
                    return
                }
                if (flags & UInt32(kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged)) != 0 {
                    box.result.mustResetAll = true
                    continue
                }
                guard let rawPath = paths[i] as? String else { continue }
                let path = ScanCache.normalizePath(rawPath)
                let dropped = (flags & UInt32(
                    kFSEventStreamEventFlagMustScanSubDirs
                        | kFSEventStreamEventFlagUserDropped
                        | kFSEventStreamEventFlagKernelDropped
                )) != 0
                if dropped && (path == "/" || path == "/System/Volumes/Data") {
                    box.result.mustResetAll = true
                    continue
                }
                func record(_ p: String) {
                    if !dropped && ScanCache.isIgnoredSelfPath(p, extraDir: box.extraIgnoredDir) {
                        return
                    }
                    box.result.dirtyPaths.insert(p)
                    if dropped {
                        box.result.recursiveDirtyPaths.insert(p)
                    }
                }
                record(path)
                if path.hasPrefix("/System/Volumes/Data/") {
                    record(String(path.dropFirst("/System/Volumes/Data".count)))
                }
                if path.hasPrefix("/var/") {
                    record("/private" + path)
                }
                if path.hasPrefix("/tmp/") {
                    record("/private" + path)
                }
            }
        }

        let pathsToWatch = ["/"] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            eventID,
            0.0,
            flags
        ) else {
            unmanaged.release()
            return ReplayResult(mustResetAll: true)
        }

        let queue = DispatchQueue(label: "local.sysdata.fsevents.replay", qos: .userInitiated)
        FSEventStreamSetDispatchQueue(stream, queue)
        let started = FSEventStreamStart(stream)

        var timedOut = false
        if started {
            timedOut = box.done.wait(timeout: .now() + .seconds(2)) == .timedOut
        } else {
            timedOut = true
        }

        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        queue.sync {}
        let result = box.result
        unmanaged.release()

        if timedOut {
            return ReplayResult(mustResetAll: true)
        }
        return result
    }

    private static func parentPath(of path: String) -> String? {
        guard path.count > 1, let slash = path.lastIndex(of: "/") else { return nil }
        return slash == path.startIndex ? "/" : String(path[..<slash])
    }

    private static func pruneEntries(
        in state: inout State,
        dirtyPaths: Set<String>,
        recursiveDirtyPaths: Set<String>
    ) {
        guard !dirtyPaths.isEmpty || !recursiveDirtyPaths.isEmpty else { return }
        var dirtyAncestors = Set<String>()
        dirtyAncestors.reserveCapacity(dirtyPaths.count * 4)
        for dirty in dirtyPaths {
            dirtyAncestors.insert(dirty)
            var current = dirty
            while let slash = current.lastIndex(of: "/"), slash != current.startIndex {
                current = String(current[..<slash])
                if !dirtyAncestors.insert(current).inserted { break }
            }
        }

        func shouldInvalidate(_ cachedPath: String, isRegularFile: Bool = false) -> Bool {
            if dirtyAncestors.contains(cachedPath) { return true }
            // Single-file items emit FSEvents on their parent directory rather
            // than the file path itself. Renamed/replaced sibling directories
            // are caught by `EntryStamp` (`ino`/`ctime`/`mtime`) on lookup
            // without falsely invalidating unrelated siblings (e.g. `~/Library`
            // when a dotfile in `~` changes).
            if isRegularFile, let parent = parentPath(of: cachedPath), dirtyPaths.contains(parent) {
                return true
            }
            if !recursiveDirtyPaths.isEmpty {
                var current = cachedPath
                while let slash = current.lastIndex(of: "/"), slash != current.startIndex {
                    current = String(current[..<slash])
                    if recursiveDirtyPaths.contains(current) { return true }
                }
                if recursiveDirtyPaths.contains("/") { return true }
            }
            return false
        }

        state.measurements = state.measurements.filter { path, entry in
            !shouldInvalidate(path, isRegularFile: entry.stamp.mode == UInt16(S_IFREG))
        }
        state.directorySizes = state.directorySizes.filter {
            !Self.shouldInvalidateDirectorySizes(
                $0.key, entry: $0.value,
                dirtyAncestors: dirtyAncestors,
                dirtyPaths: dirtyPaths,
                recursiveDirtyPaths: recursiveDirtyPaths
            )
        }
        state.projectActivities = state.projectActivities.filter { !shouldInvalidate($0.key) }
    }

    static func shouldInvalidateDirectorySizes(
        _ rootPath: String,
        entry: CachedDirectorySizes,
        dirtyAncestors: Set<String>,
        dirtyPaths: Set<String>,
        recursiveDirtyPaths: Set<String>
    ) -> Bool {
        var covered = dirtyAncestors.contains(rootPath)
        if !covered && !recursiveDirtyPaths.isEmpty {
            if recursiveDirtyPaths.contains("/") {
                covered = true
            } else {
                var current = rootPath
                while let slash = current.lastIndex(of: "/"), slash != current.startIndex {
                    current = String(current[..<slash])
                    if recursiveDirtyPaths.contains(current) { covered = true; break }
                }
            }
        }
        guard covered else { return false }

        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
        if !recursiveDirtyPaths.isEmpty {
            for r in recursiveDirtyPaths {
                if r == rootPath || r == "/" || rootPath.hasPrefix(r + "/") || r.hasPrefix(rootPrefix) {
                    return true
                }
            }
        }
        for d in dirtyPaths {
            if d == rootPath { return true }
            guard d.hasPrefix(rootPrefix) else { continue }
            let insideSkipped = entry.skippedUnderRoot.contains { skipped in
                d.hasPrefix(skipped + "/")
            }
            if !insideSkipped { return true }
        }
        return false
    }

    // MARK: - Helpers

    private static func capMeasurements(
        _ measurements: [String: CachedMeasurement], limit: Int
    ) -> [String: CachedMeasurement] {
        guard measurements.count > limit else { return measurements }
        let kept = measurements.sorted { lhs, rhs in
            if lhs.value.bytes != rhs.value.bytes {
                return lhs.value.bytes > rhs.value.bytes
            }
            return lhs.key.count < rhs.key.count
        }.prefix(limit)
        var result: [String: CachedMeasurement] = [:]
        result.reserveCapacity(limit)
        for (k, v) in kept { result[k] = v }
        return result
    }

    private static func normalizePath(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func bootDataVolumeUUID() -> String? {
        var st = stat()
        guard stat(URL.home.path, &st) == 0,
              let cfUUID = FSEventsCopyUUIDForDevice(st.st_dev)
        else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, cfUUID) as String?
    }

    private static func fingerprint(_ paths: Set<String>) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for path in paths.sorted() {
            for byte in path.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            hash ^= 0xFF
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    // MARK: - Compact Binary Persistence

    private static func loadFromDisk(from url: URL) -> DiskPayload? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decodeBinary(data)
    }

    private static func saveToDisk(_ payload: DiskPayload, to url: URL, cleanLegacyFiles: Bool) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = encodeBinary(payload)
        try? data.write(to: url, options: .atomic)
        if cleanLegacyFiles {
            for legacy in legacyCacheFiles {
                if FileManager.default.fileExists(atPath: legacy.path) {
                    try? FileManager.default.removeItem(at: legacy)
                }
            }
        }
    }

    static func encodeBinary(_ payload: DiskPayload) -> Data {
        var out = Data()
        out.reserveCapacity(64 + payload.measurements.count * 160 + payload.directorySizes.count * 384)

        func writeUInt8(_ v: UInt8) { out.append(v) }
        func writeUInt16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func writeUInt32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func writeInt32(_ v: Int32) {
            writeUInt32(UInt32(bitPattern: v))
        }
        func writeUInt64(_ v: UInt64) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func writeInt64(_ v: Int64) {
            writeUInt64(UInt64(bitPattern: v))
        }
        func writeString(_ s: String) {
            let utf8 = s.utf8
            writeUInt32(UInt32(utf8.count))
            out.append(contentsOf: utf8)
        }
        func writeOptionalDate(_ date: Date?) {
            if let date {
                writeUInt8(1)
                writeUInt64(date.timeIntervalSince1970.bitPattern)
            } else {
                writeUInt8(0)
            }
        }
        func writeStamp(_ s: EntryStamp) {
            writeInt32(s.dev)
            writeUInt64(s.ino)
            writeUInt16(s.mode)
            writeInt64(s.mtimeSec)
            writeInt32(s.mtimeNsec)
            writeInt64(s.ctimeSec)
            writeInt32(s.ctimeNsec)
            if s.mode == UInt16(S_IFREG) {
                writeInt64(s.size)
                writeInt64(s.blocks)
                writeUInt32(s.nlink)
            }
        }
        func writeWatched(_ files: [WatchedFile]) {
            writeUInt32(UInt32(files.count))
            for f in files {
                writeString(f.relativePath)
                writeStamp(f.stamp)
            }
        }

        out.append(contentsOf: binaryMagic)
        writeUInt32(payload.version)
        writeString(payload.volumeUUID)
        writeUInt64(payload.eventID)

        writeUInt32(UInt32(payload.measurements.count))
        for (path, m) in payload.measurements {
            writeString(path)
            writeInt64(m.bytes)
            writeOptionalDate(m.lastModified)
            writeUInt8(m.isSelfContained ? 1 : 0)
            writeStamp(m.stamp)
            writeWatched(m.watchedFiles)
        }

        writeUInt32(UInt32(payload.directorySizes.count))
        for (path, entry) in payload.directorySizes {
            writeString(path)
            writeUInt64(entry.skippingFingerprint)
            writeInt32(Int32(entry.maxDepth))
            writeStamp(entry.stamp)
            writeUInt32(UInt32(entry.skippedUnderRoot.count))
            for skipped in entry.skippedUnderRoot {
                writeString(skipped)
            }
            writeWatched(entry.watchedFiles)
            writeUInt32(UInt32(entry.sizes.count))
            for (subPath, bytes) in entry.sizes {
                writeString(subPath)
                writeInt64(bytes)
            }
        }

        writeUInt32(UInt32(payload.projectActivities.count))
        for (path, act) in payload.projectActivities {
            writeString(path)
            writeOptionalDate(act.date)
            writeStamp(act.stamp)
            if let gitStamp = act.gitIndexStamp {
                writeUInt8(1)
                writeStamp(gitStamp)
            } else {
                writeUInt8(0)
            }
            writeWatched(act.watchedFiles)
        }

        return out
    }

    static func decodeBinary(_ data: Data) -> DiskPayload? {
        data.withUnsafeBytes { raw -> DiskPayload? in
            guard let base = raw.baseAddress else { return nil }
            let end = raw.count
            var offset = 0

            func readBytes(_ n: Int) -> UnsafeRawPointer? {
                guard n >= 0, n <= end - offset else { return nil }
                let ptr = base.advanced(by: offset)
                offset += n
                return ptr
            }
            func readUInt8() -> UInt8? {
                guard let ptr = readBytes(1) else { return nil }
                return ptr.loadUnaligned(as: UInt8.self)
            }
            func readUInt16() -> UInt16? {
                guard let ptr = readBytes(2) else { return nil }
                return UInt16(littleEndian: ptr.loadUnaligned(as: UInt16.self))
            }
            func readUInt32() -> UInt32? {
                guard let ptr = readBytes(4) else { return nil }
                return UInt32(littleEndian: ptr.loadUnaligned(as: UInt32.self))
            }
            func readInt32() -> Int32? {
                readUInt32().map { Int32(bitPattern: $0) }
            }
            func readUInt64() -> UInt64? {
                guard let ptr = readBytes(8) else { return nil }
                return UInt64(littleEndian: ptr.loadUnaligned(as: UInt64.self))
            }
            func readInt64() -> Int64? {
                readUInt64().map { Int64(bitPattern: $0) }
            }
            func readString() -> String? {
                guard let len = readUInt32(), let ptr = readBytes(Int(len)) else { return nil }
                let buf = UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: UInt8.self), count: Int(len))
                return String(decoding: buf, as: UTF8.self)
            }
            func readOptionalDate() -> Date?? {
                guard let flag = readUInt8() else { return nil }
                if flag == 0 { return .some(nil) }
                guard flag == 1, let bits = readUInt64() else { return nil }
                return .some(Date(timeIntervalSince1970: Double(bitPattern: bits)))
            }
            func readStamp() -> EntryStamp? {
                guard let dev = readInt32(),
                      let ino = readUInt64(),
                      let mode = readUInt16(),
                      let mtimeSec = readInt64(),
                      let mtimeNsec = readInt32(),
                      let ctimeSec = readInt64(),
                      let ctimeNsec = readInt32()
                else { return nil }
                let size: Int64
                let blocks: Int64
                let nlink: UInt32
                if mode == UInt16(S_IFREG) {
                    guard let s = readInt64(), let b = readInt64(), let n = readUInt32() else { return nil }
                    size = s
                    blocks = b
                    nlink = n
                } else {
                    size = 0
                    blocks = 0
                    nlink = 0
                }
                return EntryStamp(
                    dev: dev, ino: ino, mode: mode,
                    mtimeSec: mtimeSec, mtimeNsec: mtimeNsec,
                    ctimeSec: ctimeSec, ctimeNsec: ctimeNsec,
                    size: size, blocks: blocks, nlink: nlink
                )
            }
            func readWatched() -> [WatchedFile]? {
                guard let count = readUInt32(), count <= 64 else { return nil }
                var list: [WatchedFile] = []
                list.reserveCapacity(Int(count))
                for _ in 0..<count {
                    guard let rel = readString(), let st = readStamp() else { return nil }
                    list.append(WatchedFile(relativePath: rel, stamp: st))
                }
                return list
            }

            guard let magicPtr = readBytes(4) else { return nil }
            for i in 0..<4 {
                guard magicPtr.load(fromByteOffset: i, as: UInt8.self) == binaryMagic[i] else { return nil }
            }
            guard let version = readUInt32(), version == schemaVersion else { return nil }
            guard let volumeUUID = readString(), let eventID = readUInt64() else { return nil }

            guard let mCount = readUInt32(), mCount <= 200_000 else { return nil }
            var measurements: [String: CachedMeasurement] = [:]
            measurements.reserveCapacity(Int(mCount))
            for _ in 0..<mCount {
                guard let path = readString(),
                      let bytes = readInt64(),
                      let mod = readOptionalDate(),
                      let selfFlag = readUInt8(), selfFlag <= 1,
                      let stamp = readStamp(),
                      let watched = readWatched()
                else { return nil }
                measurements[path] = CachedMeasurement(
                    bytes: bytes,
                    lastModified: mod,
                    isSelfContained: selfFlag == 1,
                    stamp: stamp,
                    watchedFiles: watched
                )
            }

            guard let dCount = readUInt32(), dCount <= 10_000 else { return nil }
            var directorySizes: [String: CachedDirectorySizes] = [:]
            directorySizes.reserveCapacity(Int(dCount))
            for _ in 0..<dCount {
                guard let path = readString(),
                      let fp = readUInt64(),
                      let maxDepth = readInt32(),
                      let stamp = readStamp(),
                      let skipCount = readUInt32(), skipCount <= 20_000
                else { return nil }
                var skippedUnderRoot: [String] = []
                skippedUnderRoot.reserveCapacity(Int(skipCount))
                for _ in 0..<skipCount {
                    guard let s = readString() else { return nil }
                    skippedUnderRoot.append(s)
                }
                guard let watched = readWatched(),
                      let sCount = readUInt32(), sCount <= 200_000
                else { return nil }
                var sizes: [String: Int64] = [:]
                sizes.reserveCapacity(Int(sCount))
                for _ in 0..<sCount {
                    guard let subPath = readString(), let bytes = readInt64() else { return nil }
                    sizes[subPath] = bytes
                }
                directorySizes[path] = CachedDirectorySizes(
                    skippingFingerprint: fp,
                    maxDepth: Int(maxDepth),
                    stamp: stamp,
                    skippedUnderRoot: skippedUnderRoot,
                    watchedFiles: watched,
                    sizes: sizes
                )
            }

            guard let aCount = readUInt32(), aCount <= 50_000 else { return nil }
            var projectActivities: [String: CachedActivity] = [:]
            projectActivities.reserveCapacity(Int(aCount))
            for _ in 0..<aCount {
                guard let path = readString(),
                      let date = readOptionalDate(),
                      let stamp = readStamp(),
                      let hasGit = readUInt8()
                else { return nil }
                let gitStamp: EntryStamp?
                if hasGit == 1 {
                    guard let g = readStamp() else { return nil }
                    gitStamp = g
                } else if hasGit == 0 {
                    gitStamp = nil
                } else {
                    return nil
                }
                guard let watched = readWatched() else { return nil }
                projectActivities[path] = CachedActivity(
                    date: date, stamp: stamp, gitIndexStamp: gitStamp, watchedFiles: watched
                )
            }

            guard offset == end else { return nil }
            return DiskPayload(
                version: version,
                volumeUUID: volumeUUID,
                eventID: eventID,
                measurements: measurements,
                directorySizes: directorySizes,
                projectActivities: projectActivities
            )
        }
    }
}

/// Deduplicates identical async shell queries within one scan.
private actor CommandCoalescer {
    private var tasks: [String: Task<Data?, Never>] = [:]

    func value(forKey key: String, compute: @escaping @Sendable () async -> Data?) async -> Data? {
        if let existing = tasks[key] {
            return await existing.value
        }
        let task = Task { await compute() }
        tasks[key] = task
        return await task.value
    }

    func reset() {
        tasks.removeAll()
    }
}
