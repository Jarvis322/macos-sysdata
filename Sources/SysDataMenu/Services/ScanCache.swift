import Darwin
import Foundation
import os

/// Measurements shared between the probes of one scan.
///
/// Several probes measure the same folders: a probe measures a cache, and the
/// catch-all later walks the folder that holds it. While a scan runs, a folder
/// measured once is answered from here, and identical read-only commands
/// (`simctl`, `pnpm store path`) run once.
///
/// Nothing outlives the scan. A cache kept between scans would have to learn
/// from FSEvents what changed, and FSEvents misses the changes that matter
/// most here: a file growing through a handle that stays open (logs,
/// databases, disk images) reports nothing until it is closed, and a folder
/// replaced by a rename is reported only as its parent. A stale size is worse
/// than a slow one, because people delete by these numbers.
final class ScanCache: Sendable {
    static let shared = ScanCache()

    private struct CachedDirectorySizes {
        let skippingFingerprint: UInt64
        let maxDepth: Int
        let sizes: [String: Int64]
    }

    private struct State {
        var activeScans = 0
        var measurements: [String: DiskSize.Measurement] = [:]
        var directorySizes: [String: CachedDirectorySizes] = [:]
        var projectActivities: [String: Date?] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let commandCache = CommandCoalescer()

    /// Internal for tests, which need a cache no other scan shares.
    init() {}

    /// Runs `body` with sharing switched on. Code that measures outside a
    /// scan, such as the unit tests, never reads or writes the cache.
    func withActiveScan<T>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let isFirst = state.withLock { s -> Bool in
            s.activeScans += 1
            return s.activeScans == 1
        }
        if isFirst { await commandCache.reset() }
        defer { endScan() }
        return try await body()
    }

    var isActive: Bool {
        state.withLock { $0.activeScans > 0 }
    }

    /// Runs an expensive read-only command once per scan, however many probes ask.
    func coalescedCommand(key: String, run: @escaping @Sendable () async -> Data?) async -> Data? {
        guard isActive else { return await run() }
        return await commandCache.value(forKey: key, compute: run)
    }

    func lookupMeasurement(forRealPath path: String) -> DiskSize.Measurement? {
        guard let cached = state.withLock({ $0.activeScans > 0 ? $0.measurements[path] : nil }) else {
            return nil
        }
        // Deleted since it was measured, by this app or anything else.
        var st = stat()
        guard lstat(path, &st) == 0 else {
            invalidate(realPath: path)
            return nil
        }
        return cached
    }

    func storeMeasurement(_ measurement: DiskSize.Measurement, forRealPath path: String) {
        guard !measurement.stalled else { return }
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.measurements[path] = measurement
        }
    }

    func lookupDirectorySizes(forRealPath path: String, maxDepth: Int, skipping: Set<String>) -> [String: Int64]? {
        let fingerprint = Self.fingerprint(skipping)
        let root = Self.normalizePath(path)
        guard let cached = state.withLock({ s -> [String: Int64]? in
            guard s.activeScans > 0,
                  let entry = s.directorySizes[root],
                  entry.maxDepth == maxDepth,
                  entry.skippingFingerprint == fingerprint
            else { return nil }
            return entry.sizes
        }) else { return nil }

        var st = stat()
        guard lstat(root, &st) == 0 else {
            invalidate(realPath: root)
            return nil
        }
        return cached
    }

    func storeDirectorySizes(_ sizes: [String: Int64], forRealPath path: String, maxDepth: Int, skipping: Set<String>) {
        let entry = CachedDirectorySizes(
            skippingFingerprint: Self.fingerprint(skipping), maxDepth: maxDepth, sizes: sizes
        )
        let root = Self.normalizePath(path)
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.directorySizes[root] = entry
        }
    }

    func lookupActivityDate(forRealPath path: String) -> Date?? {
        state.withLock { $0.activeScans > 0 ? $0.projectActivities[path] : nil }
    }

    func storeActivityDate(_ date: Date?, forRealPath path: String) {
        state.withLock { s in
            guard s.activeScans > 0 else { return }
            s.projectActivities[path] = date
        }
    }

    /// Forgets every answer that covers `url`, after it was deleted or shrunk
    /// while a scan was running.
    func invalidate(url: URL) {
        invalidate(realPath: DiskSize.realPath(url.standardizedFileURL.path))
    }

    func invalidate(realPath target: String) {
        let changed = Self.normalizePath(target)
        // The changed path, everything inside it, and every folder holding it.
        @Sendable func overlaps(_ cached: String) -> Bool {
            cached == changed
                || cached == "/"
                || changed.hasPrefix(cached + "/")
                || cached.hasPrefix(changed + "/")
        }
        state.withLock { s in
            s.measurements = s.measurements.filter { !overlaps($0.key) }
            s.directorySizes = s.directorySizes.filter { !overlaps($0.key) }
            s.projectActivities = s.projectActivities.filter { !overlaps($0.key) }
        }
    }

    private func endScan() {
        state.withLock { s in
            s.activeScans = max(s.activeScans - 1, 0)
            guard s.activeScans == 0 else { return }
            s.measurements.removeAll()
            s.directorySizes.removeAll()
            s.projectActivities.removeAll()
        }
    }

    private static func normalizePath(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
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
