import Foundation
import os

// MARK: - iOS device backups

struct BackupProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        let root = URL.home("Library/Application Support/MobileSync/Backup")
        var items: [StorageItem] = []

        for backup in root.children() where backup.isDirectory {
            let info = NSDictionary(contentsOf: backup.appending(path: "Info.plist")) as? [String: Any]
            let device = info?["Device Name"] as? String ?? backup.lastPathComponent
            let version = info?["Product Version"] as? String ?? "unknown iOS"
            let date = (info?["Last Backup Date"] as? Date).map {
                $0.formatted(date: .abbreviated, time: .omitted)
            } ?? "unknown date"

            if let item = await ProbeSupport.directoryItem(
                id: "backup-\(backup.lastPathComponent)", category: .backups,
                name: device,
                detail: "\(version), last backup \(date). Your only local copy of this device unless it is also in iCloud.",
                url: backup, safety: .review, action: .removePaths([backup])
            ) {
                items.append(item)
            }
        }
        return items
    }
}

// MARK: - /Users/Shared and other accounts

struct SharedProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        let shared = URL(fileURLWithPath: "/Users/Shared")
        let minimum = 20 * ProbeSupport.megabyte

        var candidates: [URL] = []
        for entry in shared.children() where entry.isDirectory {
            let appSupport = entry.appending(path: "Application Support")
            if entry.lastPathComponent == "Library" && appSupport.exists {
                candidates += appSupport.children().filter(\.isDirectory)
            } else {
                candidates.append(entry)
            }
        }

        let currentUser = URL.home.lastPathComponent
        let otherAccounts = URL(fileURLWithPath: "/Users").children()
            .filter { $0.isDirectory && $0.lastPathComponent != currentUser && $0.lastPathComponent != "Shared" }

        async let sharedItems = ProbeSupport.items(for: candidates) { candidate in
            await ProbeSupport.directoryItem(
                id: "shared-\(candidate.path)", category: .shared,
                name: candidate.lastPathComponent,
                detail: "In /Users/Shared, counted as \"Other Users & Shared\". Owned by the app that created it.",
                url: candidate, safety: .review, action: .removePaths([candidate]), minimumBytes: minimum
            )
        }
        async let accountItems = ProbeSupport.items(for: otherAccounts) { account in
            let size = await DiskSize.allocated(at: account)
            return StorageItem(
                id: "shared-user-\(account.lastPathComponent)", category: .shared,
                name: "Account: \(account.lastPathComponent)",
                detail: size > 0 ? "Another user's home folder." : "Another user's home folder (not readable from this account).",
                sizeBytes: size > 0 ? size : nil, safety: .manual,
                action: .manual("System Settings > Users & Groups > select the account > remove."),
                revealURL: account
            )
        }

        let items = await sharedItems + accountItems
        return items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }
}

// MARK: - Android

struct AndroidProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        let avdRoot = URL.home(".android/avd")
        let avds = avdRoot.children().filter { $0.pathExtension == "avd" }

        let sdkRoot = ProcessInfo.processInfo.environment["ANDROID_HOME"].map { URL(fileURLWithPath: $0) }
            ?? URL.home("Library/Android/sdk")
        let images = sdkRoot.appending(path: "system-images").children().filter(\.isDirectory)

        let components: [(String, String)] = [
            ("platforms", "Platform"), ("build-tools", "Build tools"), ("ndk", "NDK"),
            ("cmake", "CMake"), ("sources", "Sources"),
        ]
        var versionedComponents: [(folder: String, label: String, version: URL)] = []
        for (folder, label) in components {
            for version in sdkRoot.appending(path: folder).children() where version.isDirectory {
                versionedComponents.append((folder, label, version))
            }
        }
        let sdkFolders = ["emulator", "cmdline-tools", "platform-tools", "extras", "skins", "licenses"]
        let studioCaches = URL.home("Library/Caches/Google").children()
            .filter { $0.lastPathComponent.hasPrefix("AndroidStudio") }

        async let avdItems = ProbeSupport.items(for: avds) { avd in
            let ini = avdRoot.appending(path: avd.deletingPathExtension().lastPathComponent + ".ini")
            return await ProbeSupport.directoryItem(
                id: "android-avd-\(avd.lastPathComponent)", category: .android,
                name: "Emulator: \(avd.deletingPathExtension().lastPathComponent)",
                detail: "Android Virtual Device disk. Everything installed on this emulator is lost.",
                url: avd, safety: .review, action: .removePaths([avd, ini])
            )
        }
        async let imageItems = ProbeSupport.items(for: images) { api in
            await ProbeSupport.directoryItem(
                id: "android-image-\(api.lastPathComponent)", category: .android,
                name: "System image \(api.lastPathComponent)",
                detail: "Emulator OS image. Emulators using it stop booting; SDK Manager can reinstall it.",
                url: api, safety: .review, action: .removePaths([api])
            )
        }
        async let componentItems = ProbeSupport.items(for: versionedComponents) { entry in
            await ProbeSupport.directoryItem(
                id: "android-\(entry.folder)-\(entry.version.lastPathComponent)", category: .android,
                name: "\(entry.label) \(entry.version.lastPathComponent)",
                detail: "Android SDK component. SDK Manager can reinstall it.",
                url: entry.version, safety: .review, action: .removePaths([entry.version]),
                minimumBytes: 20 * ProbeSupport.megabyte
            )
        }
        async let folderItems = ProbeSupport.items(for: sdkFolders) { folder in
            let url = sdkRoot.appending(path: folder)
            return await ProbeSupport.directoryItem(
                id: "android-\(folder)", category: .android, name: "SDK \(folder)",
                detail: "Android SDK component. SDK Manager can reinstall it.",
                url: url, safety: .review, action: .removePaths([url]), minimumBytes: 20 * ProbeSupport.megabyte
            )
        }
        async let cacheItems = ProbeSupport.items(for: studioCaches) { cache in
            await ProbeSupport.directoryItem(
                id: "android-studio-cache-\(cache.lastPathComponent)", category: .android,
                name: "\(cache.lastPathComponent) caches", detail: "IDE indexes. Rebuilt on next launch.",
                url: cache, safety: .safe, action: .emptyDirectories([cache]), minimumBytes: 10 * ProbeSupport.megabyte
            )
        }

        let items = await avdItems + imageItems + componentItems + folderItems + cacheItems
        return items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }
}

// MARK: - Large per-app data

/// Finds the folders under ~/Library that are large enough to matter and that
/// no other probe already covers. A few well-known heavy hitters get a proper
/// name and instructions.
struct AppDataProbe: StorageProbe {
    private static let threshold = 200 * ProbeSupport.megabyte
    private static let cacheThreshold = 100 * ProbeSupport.megabyte

    /// Folder names other probes own, so they are not listed twice.
    private static let coveredCaches: Set<String> = [
        "Homebrew", "Yarn", "pip", "CocoaPods", "org.swift.swiftpm", "go-build", "Cypress",
        "ms-playwright", "com.apple.dt.Xcode", "Google", "Adobe", "com.apple.QuickLook.thumbnailcache",
        "JetBrains",
    ]
    private static let coveredAppSupport: Set<String> = [
        "MobileSync", "Claude", "Google", "Slack", "discord", "zoom.us", "Spotify", "Adobe", "Steam", "Epic",
        "JetBrains",
    ]
    private static let coveredContainers: Set<String> = [
        "com.microsoft.teams2", "com.apple.Safari", "com.apple.photolibraryd", "com.utmapp.UTM", "com.apple.mail",
        // Docker's disk image lives here and is already the Docker rows.
        "com.docker.docker",
    ]

    func probe() async -> [StorageItem] {
        let claudeVM = URL.home("Library/Application Support/Claude/vm_bundles")
        let chromeModel = URL.home("Library/Application Support/Google/Chrome/OptGuideOnDeviceModel")
        let hasFDA = ProbeSupport.hasFullDiskAccess
        let googleCaches = URL.home("Library/Caches/Google")
        let androidStudio = Set(googleCaches.children().map(\.lastPathComponent).filter { $0.hasPrefix("AndroidStudio") })

        async let claudeItem = ProbeSupport.directoryItem(
            id: "app-claude-vm", category: .ai, name: "Claude local VM bundles",
            detail: "Virtual machine images used by Claude's local sandbox. Downloaded again when the feature is used.",
            url: claudeVM, safety: .review, action: .removePaths([claudeVM]), minimumBytes: Self.threshold
        )
        async let chromeItem = ProbeSupport.directoryItem(
            id: "app-chrome-model", category: .ai, name: "Chrome on-device AI model",
            detail: "Gemini Nano. Set chrome://flags/#optimization-guide-on-device-model to Disabled first, or Chrome downloads it again.",
            url: chromeModel, safety: .review, action: .removePaths([chromeModel]), minimumBytes: Self.threshold
        )
        async let supportItems = scan(
            URL.home("Library/Application Support"), prefix: "app-support", label: "App data",
            detail: "Deleting resets that app.", safety: .review,
            threshold: Self.threshold, skipping: Self.coveredAppSupport
        )
        async let containerItems: [StorageItem] = hasFDA
            ? scan(
                URL.home("Library/Containers"), prefix: "app-container", label: "Sandboxed app data",
                detail: "Deleting resets that app.", safety: .review, threshold: Self.threshold,
                skipping: Self.coveredContainers, protectsAppleData: true
            )
            : []
        async let groupContainerItems: [StorageItem] = hasFDA
            ? scan(
                URL.home("Library/Group Containers"), prefix: "app-group", label: "App group data",
                detail: "Shared between an app and its extensions. Deleting resets them.", safety: .review,
                threshold: Self.threshold, skipping: Set(ChatAppProbe.containers.map(\.folder)), protectsAppleData: true
            )
            : []
        async let cacheItems = scan(
            URL.home("Library/Caches"), prefix: "app-cache", label: "Cache",
            detail: "Regenerated by the app.", safety: .safe,
            threshold: Self.cacheThreshold, skipping: Self.coveredCaches
        )
        async let googleCacheItems = scan(
            googleCaches, prefix: "app-cache-google", label: "Cache",
            detail: "Regenerated by the app.", safety: .safe,
            threshold: Self.cacheThreshold, skipping: androidStudio
        )

        var items: [StorageItem] = []
        if let item = await claudeItem { items.append(item) }
        if let item = await chromeItem { items.append(item) }
        items += await supportItems
        items += await containerItems
        items += await groupContainerItems
        items += await cacheItems
        items += await googleCacheItems

        return items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }

    /// `protectsAppleData` lists Apple's own containers with their size but
    /// never offers to delete them: they hold the local copy of what syncs
    /// with iCloud — Notes, Reminders, Messages — and a delete there can take
    /// data that has not reached the cloud yet.
    private func scan(
        _ root: URL, prefix: String, label: String, detail: String, safety: Safety,
        threshold: Int64, skipping: Set<String>, protectsAppleData: Bool = false
    ) async -> [StorageItem] {
        let entries = root.children().filter { $0.isDirectory && !skipping.contains($0.lastPathComponent) }
        return await ProbeSupport.items(for: entries) { entry in
            let isProtected = protectsAppleData && Self.isAppleOwned(entry.lastPathComponent)
            return await ProbeSupport.directoryItem(
                id: "\(prefix)-\(entry.lastPathComponent)", category: .apps,
                name: "\(label): \(entry.lastPathComponent)",
                detail: isProtected ? "Apple app data, some of it synced with iCloud. Not deleted by this app." : detail,
                url: entry,
                safety: isProtected ? .manual : safety,
                action: isProtected ? .manual(Self.appleDataInstructions) : .removePaths([entry]),
                minimumBytes: threshold
            )
        }
    }

    /// Whether a container or group container belongs to Apple, by the bundle
    /// or group identifier macOS names it after.
    static func isAppleOwned(_ name: String) -> Bool {
        name.hasPrefix("com.apple.") || name.hasPrefix("group.com.apple.")
    }

    private static let appleDataInstructions = """
        This is Apple's own app data. Part of it is the local copy of what syncs \
        with iCloud, so this app will not delete it. Clear it from the app that \
        owns it, or see System Settings > General > Storage.
        """
}

// MARK: - Project build folders

/// node_modules, .build, Pods and DerivedData folders inside the usual project
/// locations. Finder files most of their contents under System Data.
struct ProjectProbe: StorageProbe {
    private static let roots = ["Desktop", "Documents", "Developer", "Projects", "Projeler"].map(URL.home)
    private static let targets: Set<String> = [
        "node_modules", ".build", "Pods", "DerivedData",
        // Build output of the web frameworks, all of them rebuilt by the
        // project's own build command and none of them worth keeping.
        ".next", ".nuxt", ".svelte-kit", ".astro", ".angular", ".turbo",
        ".parcel-cache", ".expo",
    ]
    private static let maxDepth = 4
    private static let threshold = 30 * ProbeSupport.megabyte

    /// The code folders of plugged-in drives. Nil asks the system, and only
    /// when the person has switched drive search on; tests pass their own.
    var externalRoots: [URL]?

    func probe() async -> [StorageItem] {
        let external = externalRoots
            ?? (UserDefaults.standard.bool(forKey: ExternalVolumes.preferenceKey) ? ExternalVolumes.projectRoots() : [])
        var found: [URL] = []
        // Desktop and Documents are behind TCC; walking them before Full Disk
        // Access exists asks for each one by name. The build folders under
        // them are worth finding, but not at the price of two dialogs during
        // the first ten seconds of the app's life.
        let readable = ProbeSupport.hasFullDiskAccess
            ? Self.roots
            : Self.roots.filter { root in
                !ProbeSupport.protectedLocations.contains { $0.path == root.path }
            }
        for root in readable + external where root.exists {
            collect(root, depth: 0, into: &found)
        }

        let stops = Self.roots + external
        // A monorepo's node_modules and .build folders share one root, and
        // each used to walk it again for the same date.
        let activity = ActivityCache()
        let items = await ProbeSupport.items(for: found) { folder in
            let project = folder.deletingLastPathComponent()
            let tool: String = switch folder.lastPathComponent {
            case "node_modules": "npm install"
            case ".build": "swift build"
            case "Pods": "pod install"
            case ".next": "next build"
            case ".nuxt": "nuxt build"
            case ".svelte-kit": "vite build"
            case ".astro": "astro build"
            case ".angular", ".turbo", ".parcel-cache", ".expo": "the next build"
            default: "the next build"
            }
            guard let measured = await ProbeSupport.directoryItem(
                id: "project-\(folder.path)", category: .projects,
                name: "\(project.lastPathComponent)/\(folder.lastPathComponent)",
                detail: "\(project.abbreviatedPath). Recreated by \(tool).",
                url: folder, safety: .review, action: .removePaths([folder]), minimumBytes: Self.threshold
            ) else { return nil }
            // Dated by the project, not by the folder: node_modules is as
            // old as the last install, which says nothing about whether
            // anyone still works on the code next to it.
            let root = Self.projectRoot(of: project, stoppingAt: stops)
            return StorageItem(
                id: measured.id, category: measured.category, name: measured.name,
                detail: measured.detail, sizeBytes: measured.sizeBytes, safety: measured.safety,
                action: measured.action, revealURL: measured.revealURL,
                lastModified: activity.lastActivity(in: root) ?? measured.lastModified,
                project: root, builtAt: measured.lastModified
            )
        }
        return items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }

    /// `lastActivity` per project root, for one scan.
    private final class ActivityCache: Sendable {
        private let dates = OSAllocatedUnfairLock<[URL: Date?]>(initialState: [:])

        func lastActivity(in root: URL) -> Date? {
            if let known = dates.withLock({ $0[root] }) { return known }
            // Walked outside the lock: two folders of one project that ask at
            // the same moment may both walk it, which costs time, not
            // correctness.
            let date = ProjectProbe.lastActivity(in: root)
            dates.withLock { $0[root] = .some(date) }
            return date
        }
    }

    /// The project a folder belongs to: the nearest enclosing git repository,
    /// so a monorepo's apps/web/node_modules and apps/api/.build count as one
    /// project, or the folder itself when there is none. Never one of the
    /// folders projects are searched in, and never above the home folder.
    static func projectRoot(of folder: URL, stoppingAt stops: [URL] = roots) -> URL {
        let start = folder.standardizedFileURL
        let stopPaths = Set(stops.map(\.standardizedFileURL.path) + [URL.home.standardizedFileURL.path])
        var current = start
        while !stopPaths.contains(current.path), current.path.count > 1 {
            if FileManager.default.fileExists(atPath: current.appending(path: ".git").path) { return current }
            current = current.deletingLastPathComponent().standardizedFileURL
        }
        return start
    }

    private static let activitySkipNames: Set<String> = targets.union([".git"])

    /// When someone last changed anything in a project: the newest file in
    /// it, leaving out the build folders this probe offers and the git object
    /// store, plus git's index, which moves on every commit and checkout.
    ///
    /// A directory's own date only moves when its direct entries change, so
    /// an edit three folders down would not show at the top; the walk is what
    /// finds it. It stops after a bounded number of entries so a huge
    /// repository costs no more than a small one.
    static func lastActivity(in project: URL, limit: Int = 20_000, cache: ScanCache = .shared) -> Date? {
        let useCache = limit == 20_000 && cache.isActive && DiskSize.isOnBootVolume(project)
        let real = useCache ? DiskSize.realPath(project.path) : ""
        if useCache, let cached = cache.lookupActivityDate(forRealPath: real) {
            return cached
        }

        let preWalkStamp = useCache ? ScanCache.EntryStamp.capture(atRealPath: real) : nil
        var newest: Date?
        var indexStat = stat()
        let indexPath = project.appending(path: ".git/index").path
        var gitIndexStamp: ScanCache.EntryStamp?
        if stat(indexPath, &indexStat) == 0 {
            let ts = indexStat.st_mtimespec
            newest = Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9)
            if useCache {
                gitIndexStamp = ScanCache.EntryStamp.capture(atRealPath: real + "/.git/index")
            }
        }
        let walked = FastWalker.latestModificationDetails(
            in: project, skippingNames: activitySkipNames, limit: limit, collectWatched: useCache
        )
        if let date = walked.date, date > (newest ?? .distantPast) {
            newest = date
        }

        if useCache, let preWalkStamp {
            cache.storeActivityDate(
                newest,
                forRealPath: real,
                stamp: preWalkStamp,
                gitIndexStamp: gitIndexStamp,
                watchedFiles: walked.watchedFiles
            )
        }
        return newest
    }

    private func collect(_ directory: URL, depth: Int, into found: inout [URL]) {
        guard depth <= Self.maxDepth else { return }
        for child in directory.children(includeHidden: true) where child.isDirectory {
            let name = child.lastPathComponent
            if Self.targets.contains(name) {
                found.append(child)
            } else if !name.hasPrefix(".") && name != "Library" {
                collect(child, depth: depth + 1, into: &found)
            }
        }
    }
}
