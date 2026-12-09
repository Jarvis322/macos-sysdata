import CoreServices
import Darwin
import Foundation
import os
import WidgetSnapshot

/// FSEvents-backed incremental directory measurement cache + per-scan /
/// FSEvents-validated shell command and project-activity cache.
///
/// On a cold scan (no prior cache), `FastWalker` walks the disk in parallel
/// using `getattrlistbulk(2)` and records each measured directory (plus heavy
/// self-contained subtrees down to depth 6) alongside the `fseventsd` event ID
/// captured *before* the walk started.
///
/// On every subsequent scan — including after quitting and relaunching the app
/// — `ScanCache` loads its compact binary snapshot in a few milliseconds,
/// replays only the macOS FSEvents recorded since that watermark, invalidates
/// only the directories (and watched commands) that overlap a changed path,
/// and serves every untouched subtree straight from memory.
final class ScanCache: @unchecked Sendable {
    static let shared = ScanCache()

    struct CachedMeasurement: Sendable, Equatable {
        let bytes: Int64
        let lastModified: Date?
    }

    struct CachedDirectorySizes: Sendable, Equatable {
        let skippingFingerprint: UInt64
        let maxDepth: Int
        /// Subset of `skipping` paths strictly under this entry's root.
        /// Non-dropped FSEvents strictly inside a skipped subtree cannot change
        /// the unskipped totals recorded in `sizes`, so background churn inside
        /// claimed caches (e.g. Chrome cache or `/private/var/db/diagnostics`)
        /// does not force `LargeFolderProbe` to re-walk `~/Library` or
        /// `/private/var`.
        let skippedUnderRoot: [String]
        let sizes: [String: Int64]
    }

    struct CachedCommand: Sendable, Equatable {
        let output: Data?
        let watchedPaths: [String]
    }

    struct CachedActivity: Sendable, Equatable {
        let date: Date?
    }

    struct DiskPayload: Sendable, Equatable {
        let version: UInt32
        let volumeUUID: String
        let eventID: UInt64
        let measurements: [String: CachedMeasurement]
        let directorySizes: [String: CachedDirectorySizes]
        let commands: [String: CachedCommand]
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
        var commands: [String: CachedCommand] = [:]
        var projectActivities: [String: CachedActivity] = [:]
        var dirtySinceSave = false
        var pendingSave: Task<Void, Never>?
    }

    static let schemaVersion: UInt32 = 5
    private static let binaryMagic: [UInt8] = [0x53, 0x44, 0x4D, 0x43] // "SDMC"
    private static let maxPersistedMeasurements = 16_000

    private static let cacheFile: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL.home("Library/Caches")
        return caches.appending(path: "local.sysdata.menu/scan-cache.bin")
    }()

    /// Legacy JSON cache paths cleaned up automatically on save or clear.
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

    /// Small metadata directories written by this app itself at the end of a
    /// scan (binary cache, history log, widget snapshot). Ignoring non-dropped
    /// FSEvents under them prevents a scan's own bookkeeping writes from
    /// invalidating `~/Library` on the very next scan.
    private static let ignoredSelfDirs: [String] = {
        var dirs: [String] = [
            normalizePath(DiskSize.realPath(cacheFile.deletingLastPathComponent().path)),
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

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Coalesces in-flight read-only subprocess queries within the same scan.
    private let commandCache = CommandCoalescer()

    private init() {}

    /// Runs `body` with incremental FSEvents caching and subprocess coalescing
    /// enabled. Isolated unit tests that call `DiskSize.measure` directly never
    /// activate a scan, so tests remain completely deterministic.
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

    /// Waits for any background cache write kicked off by `endScan()`. Used by
    /// short-lived CLI runs (`--json`) so the updated watermark persists before
    /// process exit while the GUI stays non-blocking.
    func flushPendingSave() async {
        let task = state.withLock { $0.pendingSave }
        await task?.value
    }

    /// Coalesces an expensive read-only probe command within one scan, and
    /// optionally persists its result across scans while none of `watchedPaths`
    /// have changed in FSEvents.
    func coalescedCommand(
        key: String,
        watchedPaths: [String] = [],
        run: @escaping @Sendable () async -> Data?
    ) async -> Data? {
        guard isActive else { return await run() }

        if !watchedPaths.isEmpty {
            if let hit = state.withLock({ s -> Data?? in
                guard s.activeScans > 0, let entry = s.commands[key] else { return nil }
                return .some(entry.output)
            }) {
                return hit
            }
        }

        let value = await commandCache.value(forKey: key, compute: run)

        if !watchedPaths.isEmpty {
            let normalized = watchedPaths.map { Self.normalizePath(DiskSize.realPath($0)) }
            state.withLock { s in
                guard s.activeScans > 0 else { return }
                s.commands[key] = CachedCommand(output: value, watchedPaths: normalized)
                s.dirtySinceSave = true
            }
        }
        return value
    }

    func lookupMeasurement(forRealPath path: String) -> DiskSize.Measurement? {
        guard let cached = state.withLock({ s -> CachedMeasurement? in
            guard s.activeScans > 0 else { return nil }
            return s.measurements[path]
        }) else { return nil }

        // Confirm the path still exists on disk (<1 µs syscall).
        var st = stat()
        guard lstat(path, &st) == 0 else {
            invalidate(realPath: path)
            return nil
        }
        return DiskSize.Measurement(bytes: cached.bytes, lastModified: cached.lastModified)
    }

    func storeMeasurement(_ measurement: DiskSize.Measurement, forRealPath path: String) {
        guard !measurement.stalled else { return }
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.measurements[path] = CachedMeasurement(bytes: measurement.bytes, lastModified: measurement.lastModified)
            s.dirtySinceSave = true
        }
    }

    func lookupDirectorySizes(forRealPath path: String, maxDepth: Int, skipping: Set<String>) -> [String: Int64]? {
        let fp = Self.fingerprint(skipping)
        let normalized = Self.normalizePath(path)
        guard let cached = state.withLock({ s -> [String: Int64]? in
            guard s.activeScans > 0,
                  let entry = s.directorySizes[normalized],
                  entry.maxDepth == maxDepth,
                  entry.skippingFingerprint == fp
            else { return nil }
            return entry.sizes
        }) else { return nil }

        var st = stat()
        guard lstat(normalized, &st) == 0 else {
            invalidate(realPath: normalized)
            return nil
        }
        return cached
    }

    func storeDirectorySizes(_ sizes: [String: Int64], forRealPath path: String, maxDepth: Int, skipping: Set<String>) {
        let fp = Self.fingerprint(skipping)
        let normalizedRoot = Self.normalizePath(path)
        let prefix = normalizedRoot == "/" ? "/" : normalizedRoot + "/"
        let skippedUnderRoot = skipping
            .map { Self.normalizePath($0) }
            .filter { $0.hasPrefix(prefix) }
            .sorted()
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.directorySizes[normalizedRoot] = CachedDirectorySizes(
                skippingFingerprint: fp,
                maxDepth: maxDepth,
                skippedUnderRoot: skippedUnderRoot,
                sizes: sizes
            )
            s.dirtySinceSave = true
        }
    }

    func lookupActivityDate(forRealPath path: String) -> Date?? {
        guard let cached = state.withLock({ s -> CachedActivity? in
            guard s.activeScans > 0 else { return nil }
            return s.projectActivities[path]
        }) else { return nil }

        var st = stat()
        guard lstat(path, &st) == 0 else {
            invalidate(realPath: path)
            return nil
        }
        return .some(cached.date)
    }

    func storeActivityDate(_ date: Date?, forRealPath path: String) {
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.projectActivities[path] = CachedActivity(date: date)
            s.dirtySinceSave = true
        }
    }

    /// Immediately drops cached sizes overlapping `url` (called after deletes or shrinks).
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

    func clearAll() {
        state.withLock { s in
            s.measurements.removeAll()
            s.directorySizes.removeAll()
            s.commands.removeAll()
            s.projectActivities.removeAll()
            s.watermarkEventID = 0
            s.dirtySinceSave = true
        }
        try? FileManager.default.removeItem(at: Self.cacheFile)
        for legacy in Self.legacyCacheFiles {
            try? FileManager.default.removeItem(at: legacy)
        }
    }

    // MARK: - Scan Lifecycle

    private func beginScan() async {
        let shouldPrepare = state.withLock { s -> Bool in
            s.activeScans += 1
            return s.activeScans == 1
        }
        guard shouldPrepare else { return }

        await commandCache.reset()

        await Task.detached(priority: .userInitiated) { [self] in
            self.prepareCacheForNewScan()
        }.value
    }

    private func endScan() {
        let (payloadToSave, previousSave) = state.withLock { s -> (DiskPayload?, Task<Void, Never>?) in
            s.activeScans = max(s.activeScans - 1, 0)
            guard s.activeScans == 0 else { return (nil, nil) }
            if s.pendingWatermarkEventID > 0 {
                s.watermarkEventID = s.pendingWatermarkEventID
                s.pendingWatermarkEventID = 0
            }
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
                commands: s.commands,
                projectActivities: s.projectActivities
            )
            return (payload, s.pendingSave)
        }

        Task { await commandCache.reset() }

        if let payloadToSave {
            let saveTask = Task.detached(priority: .utility) {
                await previousSave?.value
                Self.saveToDisk(payloadToSave)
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
        let loadedDisk = needsLoad ? Self.loadFromDisk() : nil

        let (savedUUID, savedEventID) = state.withLock { s -> (String, UInt64) in
            if !s.loaded {
                s.loaded = true
                if let disk = loadedDisk, disk.version == Self.schemaVersion {
                    s.volumeUUID = disk.volumeUUID
                    s.watermarkEventID = disk.eventID
                    s.measurements = disk.measurements
                    s.directorySizes = disk.directorySizes
                    s.commands = disk.commands
                    s.projectActivities = disk.projectActivities
                }
            }
            s.pendingWatermarkEventID = nowEventID
            return (s.volumeUUID, s.watermarkEventID)
        }

        guard let currentUUID, !currentUUID.isEmpty else {
            state.withLock { s in
                s.measurements.removeAll()
                s.directorySizes.removeAll()
                s.commands.removeAll()
                s.projectActivities.removeAll()
                s.volumeUUID = ""
                s.watermarkEventID = 0
            }
            return
        }

        if savedUUID != currentUUID || savedEventID == 0 || savedEventID > nowEventID {
            state.withLock { s in
                s.measurements.removeAll()
                s.directorySizes.removeAll()
                s.commands.removeAll()
                s.projectActivities.removeAll()
                s.volumeUUID = currentUUID
                s.watermarkEventID = 0
                s.dirtySinceSave = true
            }
            return
        }

        if savedEventID == nowEventID {
            return
        }

        let replay = Self.replayDirtyPaths(since: FSEventStreamEventId(savedEventID))
        state.withLock { s in
            s.volumeUUID = currentUUID
            if replay.mustResetAll {
                s.measurements.removeAll()
                s.directorySizes.removeAll()
                s.commands.removeAll()
                s.projectActivities.removeAll()
                s.dirtySinceSave = true
            } else if !replay.dirtyPaths.isEmpty || !replay.recursiveDirtyPaths.isEmpty {
                Self.pruneEntries(
                    in: &s,
                    dirtyPaths: replay.dirtyPaths,
                    recursiveDirtyPaths: replay.recursiveDirtyPaths
                )
                s.dirtySinceSave = true
            }
        }
    }

    // MARK: - FSEvents Historical Replay

    private struct ReplayResult {
        var mustResetAll = false
        var dirtyPaths: Set<String> = []
        var recursiveDirtyPaths: Set<String> = []
    }

    private final class ReplayBox: @unchecked Sendable {
        var result = ReplayResult()
        let done = DispatchSemaphore(value: 0)
        var signaled = false

        func finish() {
            guard !signaled else { return }
            signaled = true
            done.signal()
        }
    }

    private static func isIgnoredSelfPath(_ path: String) -> Bool {
        for dir in ignoredSelfDirs {
            if path == dir || path.hasPrefix(dir + "/") {
                return true
            }
        }
        return false
    }

    private static func replayDirtyPaths(since eventID: FSEventStreamEventId) -> ReplayResult {
        let box = ReplayBox()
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
                    if !dropped && ScanCache.isIgnoredSelfPath(p) {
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

        func shouldInvalidate(_ cachedPath: String) -> Bool {
            if dirtyAncestors.contains(cachedPath) { return true }
            if !recursiveDirtyPaths.isEmpty {
                var current = cachedPath
                while let slash = current.lastIndex(of: "/"), slash != current.startIndex {
                    current = String(current[..<slash])
                    if recursiveDirtyPaths.contains(current) { return true }
                }
            }
            return false
        }

        state.measurements = state.measurements.filter { !shouldInvalidate($0.key) }
        state.directorySizes = state.directorySizes.filter {
            !Self.shouldInvalidateDirectorySizes(
                $0.key, entry: $0.value,
                dirtyAncestors: dirtyAncestors,
                dirtyPaths: dirtyPaths,
                recursiveDirtyPaths: recursiveDirtyPaths
            )
        }
        state.commands = state.commands.filter { entry in
            !entry.value.watchedPaths.contains(where: shouldInvalidate)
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
            var current = rootPath
            while let slash = current.lastIndex(of: "/"), slash != current.startIndex {
                current = String(current[..<slash])
                if recursiveDirtyPaths.contains(current) { covered = true; break }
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

    private static func loadFromDisk() -> DiskPayload? {
        guard let data = try? Data(contentsOf: cacheFile) else { return nil }
        return decodeBinary(data)
    }

    private static func saveToDisk(_ payload: DiskPayload) {
        let dir = cacheFile.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = encodeBinary(payload)
        try? data.write(to: cacheFile, options: .atomic)
        for legacy in legacyCacheFiles {
            if FileManager.default.fileExists(atPath: legacy.path) {
                try? FileManager.default.removeItem(at: legacy)
            }
        }
    }

    static func encodeBinary(_ payload: DiskPayload) -> Data {
        var out = Data()
        out.reserveCapacity(64 + payload.measurements.count * 96 + payload.directorySizes.count * 256)

        func writeUInt8(_ v: UInt8) { out.append(v) }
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

        out.append(contentsOf: binaryMagic)
        writeUInt32(payload.version)
        writeString(payload.volumeUUID)
        writeUInt64(payload.eventID)

        writeUInt32(UInt32(payload.measurements.count))
        for (path, m) in payload.measurements {
            writeString(path)
            writeInt64(m.bytes)
            writeOptionalDate(m.lastModified)
        }

        writeUInt32(UInt32(payload.directorySizes.count))
        for (path, entry) in payload.directorySizes {
            writeString(path)
            writeUInt64(entry.skippingFingerprint)
            writeInt32(Int32(entry.maxDepth))
            writeUInt32(UInt32(entry.skippedUnderRoot.count))
            for skipped in entry.skippedUnderRoot {
                writeString(skipped)
            }
            writeUInt32(UInt32(entry.sizes.count))
            for (subPath, bytes) in entry.sizes {
                writeString(subPath)
                writeInt64(bytes)
            }
        }

        writeUInt32(UInt32(payload.commands.count))
        for (key, cmd) in payload.commands {
            writeString(key)
            if let blob = cmd.output {
                writeUInt8(1)
                writeUInt32(UInt32(blob.count))
                out.append(blob)
            } else {
                writeUInt8(0)
            }
            writeUInt32(UInt32(cmd.watchedPaths.count))
            for watched in cmd.watchedPaths {
                writeString(watched)
            }
        }

        writeUInt32(UInt32(payload.projectActivities.count))
        for (path, act) in payload.projectActivities {
            writeString(path)
            writeOptionalDate(act.date)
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
                      let mod = readOptionalDate()
                else { return nil }
                measurements[path] = CachedMeasurement(bytes: bytes, lastModified: mod)
            }

            guard let dCount = readUInt32(), dCount <= 10_000 else { return nil }
            var directorySizes: [String: CachedDirectorySizes] = [:]
            directorySizes.reserveCapacity(Int(dCount))
            for _ in 0..<dCount {
                guard let path = readString(),
                      let fp = readUInt64(),
                      let maxDepth = readInt32(),
                      let skipCount = readUInt32(), skipCount <= 20_000
                else { return nil }
                var skippedUnderRoot: [String] = []
                skippedUnderRoot.reserveCapacity(Int(skipCount))
                for _ in 0..<skipCount {
                    guard let s = readString() else { return nil }
                    skippedUnderRoot.append(s)
                }
                guard let sCount = readUInt32(), sCount <= 200_000 else { return nil }
                var sizes: [String: Int64] = [:]
                sizes.reserveCapacity(Int(sCount))
                for _ in 0..<sCount {
                    guard let subPath = readString(), let bytes = readInt64() else { return nil }
                    sizes[subPath] = bytes
                }
                directorySizes[path] = CachedDirectorySizes(
                    skippingFingerprint: fp,
                    maxDepth: Int(maxDepth),
                    skippedUnderRoot: skippedUnderRoot,
                    sizes: sizes
                )
            }

            guard let cCount = readUInt32(), cCount <= 10_000 else { return nil }
            var commands: [String: CachedCommand] = [:]
            commands.reserveCapacity(Int(cCount))
            for _ in 0..<cCount {
                guard let key = readString(), let hasOutput = readUInt8() else { return nil }
                let output: Data?
                if hasOutput == 1 {
                    guard let len = readUInt32(), let ptr = readBytes(Int(len)) else { return nil }
                    output = Data(bytes: ptr, count: Int(len))
                } else if hasOutput == 0 {
                    output = nil
                } else {
                    return nil
                }
                guard let wCount = readUInt32(), wCount <= 10_000 else { return nil }
                var watched: [String] = []
                watched.reserveCapacity(Int(wCount))
                for _ in 0..<wCount {
                    guard let wp = readString() else { return nil }
                    watched.append(wp)
                }
                commands[key] = CachedCommand(output: output, watchedPaths: watched)
            }

            guard let aCount = readUInt32(), aCount <= 50_000 else { return nil }
            var projectActivities: [String: CachedActivity] = [:]
            projectActivities.reserveCapacity(Int(aCount))
            for _ in 0..<aCount {
                guard let path = readString(), let date = readOptionalDate() else { return nil }
                projectActivities[path] = CachedActivity(date: date)
            }

            guard offset == end else { return nil }
            return DiskPayload(
                version: version,
                volumeUUID: volumeUUID,
                eventID: eventID,
                measurements: measurements,
                directorySizes: directorySizes,
                commands: commands,
                projectActivities: projectActivities
            )
        }
    }
}

/// Actor that deduplicates identical async shell queries within one scan.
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
