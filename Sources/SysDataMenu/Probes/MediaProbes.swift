import Foundation

// MARK: - Virtual machines

/// VM disks are the single largest files most people own and Finder files
/// every one of them under System Data.
struct VirtualMachineProbe: StorageProbe {
    private struct Source {
        let directory: URL
        let suffix: String?
        let product: String
    }

    private static let sources: [Source] = [
        Source(directory: .home("Parallels"), suffix: "pvm", product: "Parallels"),
        Source(directory: .home("Documents/Parallels"), suffix: "pvm", product: "Parallels"),
        Source(directory: .home("Library/Containers/com.utmapp.UTM/Data/Documents"), suffix: "utm", product: "UTM"),
        Source(directory: .home("Virtual Machines.localized"), suffix: "vmwarevm", product: "VMware Fusion"),
        Source(directory: .home("Documents/Virtual Machines.localized"), suffix: "vmwarevm", product: "VMware Fusion"),
        Source(directory: .home("VirtualBox VMs"), suffix: nil, product: "VirtualBox"),
        Source(directory: .home(".tart/vms"), suffix: nil, product: "Tart"),
    ]

    func probe() async -> [StorageItem] {
        var items: [StorageItem] = []
        // Three of these live under ~/Documents or inside another app's
        // container, which macOS asks about one dialog at a time. They are
        // worth finding, but only once the single grant that covers them all
        // exists.
        let readable = ProbeSupport.hasFullDiskAccess
            ? Self.sources
            : Self.sources.filter { source in
                !ProbeSupport.protectedLocations.contains { source.directory.path.hasPrefix($0.path + "/") }
            }
        for source in readable {
            for machine in source.directory.children()
            where machine.isDirectory && (source.suffix == nil || machine.pathExtension == source.suffix) {
                if let item = await ProbeSupport.directoryItem(
                    id: "vm-\(machine.path)", category: .vms,
                    name: "\(source.product): \(machine.deletingPathExtension().lastPathComponent)",
                    detail: "A whole virtual machine, including everything installed inside it.",
                    url: machine, safety: .review, action: .removePaths([machine]),
                    minimumBytes: 50 * ProbeSupport.megabyte
                ) {
                    items.append(item)
                }
            }
        }
        return items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }
}

// MARK: - Media, chat and creative app caches

/// Apps that keep multi-gigabyte caches outside ~/Library/Caches, where the
/// generic scan would only see the parent folder.
struct AppCacheProbe: StorageProbe {
    struct Entry: Sendable {
        let id: String
        let name: String
        let path: String
        let detail: String
        let safety: Safety
    }

    static let entries: [Entry] = [
        Entry(id: "slack", name: "Slack cache", path: "Library/Application Support/Slack/Cache",
              detail: "Message and file previews. Rebuilt as you use Slack.", safety: .safe),
        Entry(id: "slack-sw", name: "Slack service worker cache", path: "Library/Application Support/Slack/Service Worker/CacheStorage",
              detail: "Web app assets. Re-downloaded on next launch.", safety: .safe),
        Entry(id: "discord", name: "Discord cache", path: "Library/Application Support/discord/Cache",
              detail: "Media previews. Rebuilt as you use Discord.", safety: .safe),
        Entry(id: "teams", name: "Microsoft Teams cache", path: "Library/Containers/com.microsoft.teams2/Data/Library/Caches",
              detail: "Rebuilt as you use Teams.", safety: .safe),
        Entry(id: "zoom", name: "Zoom data", path: "Library/Application Support/zoom.us",
              detail: "Update packages and logs. Zoom re-downloads what it needs.", safety: .review),
        // Storage inside it is also Spotify's default "Offline storage
        // location": downloaded songs and podcasts sit next to the streamed
        // cache, in the same encrypted files, so the two cannot be told apart
        // (#32).
        Entry(id: "spotify", name: "Spotify cache and downloads", path: "Library/Application Support/Spotify/PersistentCache",
              detail: "Streamed audio and downloaded songs. Downloads have to be downloaded again.", safety: .review),
        Entry(id: "safari", name: "Safari cache", path: "Library/Containers/com.apple.Safari/Data/Library/Caches",
              detail: "Page cache. History and logins stay.", safety: .safe),
        Entry(id: "adobe-media", name: "Adobe media cache", path: "Library/Application Support/Adobe/Common/Media Cache Files",
              detail: "Premiere and After Effects render caches. Rebuilt when a project opens.", safety: .safe),
        Entry(id: "adobe-caches", name: "Adobe caches", path: "Library/Caches/Adobe",
              detail: "Creative Cloud app caches.", safety: .safe),
        Entry(id: "adobe-cc", name: "Creative Cloud installers", path: "Library/Application Support/Adobe/Adobe Desktop Common",
              detail: "Downloaded installers and update payloads.", safety: .review),
        Entry(id: "steam", name: "Steam games", path: "Library/Application Support/Steam/steamapps",
              detail: "Installed games. Uninstall from Steam to keep your saves in sync.", safety: .review),
        Entry(id: "epic", name: "Epic Games launcher data", path: "Library/Application Support/Epic",
              detail: "Launcher caches and downloads.", safety: .review),
        Entry(id: "xcode-device-logs", name: "iOS device logs", path: "Library/Developer/Xcode/iOS Device Logs",
              detail: "Crash logs copied from connected devices.", safety: .safe),
        Entry(id: "photos-cache", name: "Photos caches", path: "Library/Containers/com.apple.photolibraryd/Data/Library/Caches",
              detail: "Thumbnails and derivatives. Your library is untouched.", safety: .safe),
        Entry(id: "quicklook", name: "Quick Look thumbnails", path: "Library/Caches/com.apple.QuickLook.thumbnailcache",
              detail: "Preview thumbnails. Rebuilt on demand.", safety: .safe),
    ]

    func probe() async -> [StorageItem] {
        // Safari's and other apps' caches live in their containers, which
        // are left alone until Full Disk Access covers them all at once.
        let readable = ProbeSupport.hasFullDiskAccess
            ? Self.entries
            : Self.entries.filter { entry in
                let path = URL.home(entry.path).path
                return !ProbeSupport.protectedLocations.contains { path.hasPrefix($0.path + "/") }
            }
        async let entryItems = ProbeSupport.items(for: readable) { entry in
            let url = URL.home(entry.path)
            return await ProbeSupport.directoryItem(
                id: "cache-\(entry.id)", category: .apps, name: entry.name, detail: entry.detail,
                url: url, safety: entry.safety, action: .emptyDirectories([url]),
                minimumBytes: 20 * ProbeSupport.megabyte
            )
        }

        // Final Cut Pro render files live inside each library bundle, under
        // two folders macOS keeps behind TCC.
        let fcpRoots = ProbeSupport.hasFullDiskAccess ? [URL.home("Movies"), URL.home("Documents")] : []
        let libraries = fcpRoots.flatMap { $0.children().filter { $0.pathExtension == "fcpbundle" } }
        async let fcpItems = ProbeSupport.items(for: libraries) { library in
            let renders = library.children().filter(\.isDirectory)
                .map { $0.appending(path: "Render Files") }
                .filter(\.exists)
            guard !renders.isEmpty else { return nil }
            var total: Int64 = 0
            for folder in renders { total += await DiskSize.allocated(at: folder) }
            guard total >= 20 * ProbeSupport.megabyte else { return nil }
            return StorageItem(
                id: "fcp-renders-\(library.path)", category: .apps,
                name: "Final Cut render files: \(library.deletingPathExtension().lastPathComponent)",
                detail: "Regenerated when the project is opened. Prefer File > Delete Generated Library Files in Final Cut.",
                sizeBytes: total, safety: .safe, action: .emptyDirectories(renders), revealURL: library
            )
        }

        let items = await entryItems + fcpItems
        return items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }
}

// MARK: - Logic Pro and GarageBand sound libraries

/// The instruments, loops and Apple Loops that Logic Pro and GarageBand
/// download, tens of gigabytes in /Library where no app lists them.
///
/// Never deleted here: the two apps share the content, and Logic keeps a
/// record of which packs are installed that a plain delete would leave wrong.
struct SoundLibraryProbe: StorageProbe {
    var root = URL(fileURLWithPath: "/Library")

    /// Folders under `/Library/Application Support` this probe reports, so
    /// the system probe does not offer them again with a delete button.
    static let appSupportFolders: Set<String> = ["Logic", "GarageBand"]

    private static let instructions = """
        Logic Pro > Sound Library > Open Sound Library Manager removes packs \
        you do not use. GarageBand has no remove option and downloads what a \
        project needs again.
        """

    func probe() async -> [StorageItem] {
        let entries: [(id: String, name: String, path: String)] = [
            ("logic", "Logic Pro sound library", "Application Support/Logic"),
            ("garageband", "GarageBand sound library", "Application Support/GarageBand"),
            ("apple-loops", "Apple Loops", "Audio/Apple Loops/Apple"),
        ]
        var items: [StorageItem] = []
        for entry in entries {
            let url = root.appending(path: entry.path)
            if let item = await ProbeSupport.directoryItem(
                id: "sound-\(entry.id)", category: .apps, name: entry.name,
                detail: "Instruments and loops downloaded by Logic Pro and GarageBand, shared by both.",
                url: url, safety: .manual, action: .manual(Self.instructions),
                minimumBytes: 100 * ProbeSupport.megabyte
            ) {
                items.append(item)
            }
        }
        return items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }
}

// MARK: - Chat apps

/// Chat apps keep every photo and video they ever received in a group
/// container. The generic scan would offer the whole container for deletion,
/// which signs the person out and takes every chat not backed up with it.
struct ChatAppProbe: StorageProbe {
    var groupContainers = URL.home("Library/Group Containers")

    static let containers: [(folder: String, app: String)] = [
        ("group.net.whatsapp.WhatsApp.shared", "WhatsApp"),
    ]

    func probe() async -> [StorageItem] {
        // Group containers prompt one app at a time until Full Disk Access
        // covers them all.
        guard ProbeSupport.hasFullDiskAccess else { return [] }
        var items: [StorageItem] = []
        for (folder, app) in Self.containers {
            let url = groupContainers.appending(path: folder)
            if let item = await ProbeSupport.directoryItem(
                id: "chat-\(folder)", category: .apps, name: "\(app) chats and media",
                detail: "Messages and every photo, video and document received in \(app).",
                url: url, safety: .manual,
                action: .manual("Remove large chats or media from inside \(app). Deleting this folder signs you out and loses any chat that is not backed up."),
                minimumBytes: 100 * ProbeSupport.megabyte
            ) {
                items.append(item)
            }
        }
        return items
    }
}
