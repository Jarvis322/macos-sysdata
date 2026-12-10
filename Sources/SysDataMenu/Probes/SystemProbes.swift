import Foundation

// MARK: - Logs

struct LogProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        // The unified log store must be cleared with `log erase`; deleting the
        // files by hand corrupts it.
        let diagnostics = URL(fileURLWithPath: "/private/var/db/diagnostics")
        let uuidtext = URL(fileURLWithPath: "/private/var/db/uuidtext")
        async let diagBytes = DiskSize.allocated(at: diagnostics)
        async let uuidBytes = DiskSize.allocated(at: uuidtext)

        let systemReports = URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")
        async let reportsItem = ProbeSupport.directoryItem(
            id: "log-system-reports", category: .logs, name: "System crash reports",
            detail: "Crash and hang reports for system processes.", url: systemReports, safety: .safe,
            action: .privilegedScript("rm -rf /Library/Logs/DiagnosticReports/*")
        )

        let asl = URL(fileURLWithPath: "/private/var/log/asl")
        async let aslItem = ProbeSupport.directoryItem(
            id: "log-asl", category: .logs, name: "Legacy ASL logs",
            detail: "Old-style system logs in /private/var/log/asl.", url: asl, safety: .safe,
            action: .privilegedScript("rm -f /private/var/log/asl/*.asl")
        )

        let userLogs = URL.home("Library/Logs")
        async let userItem = ProbeSupport.directoryItem(
            id: "log-user", category: .logs, name: "User app logs",
            detail: "~/Library/Logs, including your own crash reports and CoreSimulator logs.",
            url: userLogs, safety: .safe, action: .emptyDirectories([userLogs])
        )

        var items: [StorageItem] = []
        let logStore = await diagBytes + uuidBytes
        if logStore > 0 {
            items.append(StorageItem(
                id: "log-unified", category: .logs, name: "Unified log store",
                detail: "Persisted system log (/private/var/db/diagnostics). Cleared with `log erase --all`.",
                sizeBytes: logStore, safety: .safe,
                action: .privilegedScript("log erase --all"), revealURL: diagnostics,
                alsoClaims: [uuidtext]
            ))
        }
        if let item = await reportsItem { items.append(item) }
        if let item = await aslItem { items.append(item) }
        if let item = await userItem { items.append(item) }
        return items
    }
}

// MARK: - Temporary files

/// macOS only sweeps the per-user cache and temp folders on reboot or under
/// disk pressure. Files touched in the last few days are kept.
struct TempProbe: StorageProbe {
    static let keepDays = 3

    func probe() async -> [StorageItem] {
        let cutoff = Date().addingTimeInterval(-Double(Self.keepDays) * 86_400)
        let folders: [(String, String, Int32)] = [
            ("temp-cache", "User cache folder", _CS_DARWIN_USER_CACHE_DIR),
            ("temp-tmp", "User temp folder", _CS_DARWIN_USER_TEMP_DIR),
        ]
        return await ProbeSupport.items(for: folders) { entry in
            let (id, name, key) = entry
            guard let url = confstrDirectory(key) else { return nil }
            let size = await DiskSize.allocated(at: url, olderThan: cutoff)
            guard size >= ProbeSupport.megabyte else { return nil }
            return StorageItem(
                id: id, category: .temp, name: name,
                detail: "\(url.path). Only files older than \(Self.keepDays) days are removed.",
                sizeBytes: size, safety: .safe,
                action: .pruneOlderThan(url, days: Self.keepDays), revealURL: url
            )
        }
    }

    private func confstrDirectory(_ name: Int32) -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard confstr(name, &buffer, buffer.count) > 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self))
    }
}

// MARK: - Docker

struct DockerProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        let vms = URL.home("Library/Containers/com.docker.docker/Data/vms")

        guard let docker = Shell.which("docker"),
              Self.hasLikelyRunningDaemon(),
              let df = try? await Shell.run(docker, ["system", "df", "--format", "{{json .}}"], mergeStderr: false, timeout: Shell.probeTimeout),
              df.succeeded
        else {
            guard vms.exists else { return [] }
            return [await ProbeSupport.directoryItem(
                id: "docker-vm", category: .docker, name: "Docker disk image",
                detail: "Docker is not running, so it cannot be pruned right now.",
                url: vms, safety: .manual,
                action: .manual("Start Docker Desktop, then:\ndocker system prune -f\ndocker builder prune -f"),
                minimumBytes: 100 * ProbeSupport.megabyte
            )].compactMap { $0 }
        }

        // Colima and OrbStack keep everything `docker system df` reports in a
        // VM disk of their own, which the hidden-folder scan also lists whole.
        // Claiming inside it lets that row drop out instead of counting the
        // same images twice.
        async let endpointResult = try? Shell.run(
            docker, ["context", "inspect", "--format", "{{.Endpoints.docker.Host}}"],
            mergeStderr: false, timeout: Shell.probeTimeout
        )
        async let projectUsage = DockerProjects.usage(docker: docker)
        let endpoint = await endpointResult
        let host = endpoint.flatMap { $0.succeeded ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
        let engine = host.map { Self.engineData(forEndpoint: $0) } ?? []
        var items = Self.items(
            fromSystemDF: df.output, docker: docker, reveal: engine.first ?? vms, claims: engine,
            host: host.flatMap { $0.isEmpty ? nil : $0 }
        )
        if let usage = await projectUsage {
            items += DockerProjects.items(from: usage, docker: docker, engineData: engine)
        }
        return items
    }

    /// Cheap pre-check so scans don't pay ~300 ms spawning `docker` when no
    /// local daemon socket or custom `DOCKER_HOST` is present.
    private static func hasLikelyRunningDaemon() -> Bool {
        if let host = ProcessInfo.processInfo.environment["DOCKER_HOST"], !host.isEmpty { return true }
        let sockets = [
            "/var/run/docker.sock",
            URL.home(".docker/run/docker.sock").path,
            URL.home(".orbstack/run/docker.sock").path,
            URL.home(".rd/docker.sock").path,
        ]
        if sockets.contains(where: { FileManager.default.fileExists(atPath: $0) }) { return true }
        // Colima profiles keep sockets under ~/.colima/<profile>/docker.sock.
        let colima = URL.home(".colima")
        if colima.exists {
            return colima.children().contains { $0.appending(path: "docker.sock").exists }
        }
        return false
    }

    /// The folders holding the VM disk of the engine behind a Docker endpoint,
    /// or none for Docker Desktop (its `vms` folder is handled above) and for
    /// anything unrecognised.
    nonisolated static func engineData(
        forEndpoint endpoint: String, resolve: (String) -> String = DiskSize.realPath
    ) -> [URL] {
        let host = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard host.hasPrefix("unix://") else { return [] }
        // OrbStack points /var/run/docker.sock at its own socket, so the
        // default context names the link rather than ~/.orbstack.
        let socket = URL(fileURLWithPath: resolve(String(host.dropFirst("unix://".count))))
        let path = socket.path
        if path.contains("/.colima/") {
            // ~/.colima/<profile>/docker.sock. The VM disk itself is in
            // ~/.colima/_lima, which the catch-all otherwise lists on its own.
            let profile = socket.deletingLastPathComponent()
            return [profile, profile.deletingLastPathComponent().appending(path: "_lima")]
        }
        if path.contains("/.orbstack/") {
            // ~/.orbstack/run/docker.sock, with the VM disk at
            // ~/.orbstack/data/data.img (OrbStack's FAQ).
            let run = socket.deletingLastPathComponent()
            return [run, run.deletingLastPathComponent().appending(path: "data")]
        }
        return []
    }

    /// One row per kind of thing Docker can let go of, each with the prune
    /// command that frees exactly that.
    ///
    /// It used to be one row, "unused images, containers and build cache",
    /// sized at everything `docker system df` calls reclaimable and running
    /// `docker system prune -f`. That command removes only dangling images and
    /// dangling build cache, so the row promised gigabytes of unused images it
    /// would never touch. Split, each size is what its own command frees, and
    /// volumes — where databases live — are a separate decision.
    ///
    /// `host` is the daemon these sizes came from. Without it the prune would
    /// go to whichever context is current when it runs, and a
    /// `docker context use` in between would prune another machine.
    static func items(
        fromSystemDF output: String, docker: String, reveal: URL?, claims: [URL] = [], host: String? = nil
    ) -> [StorageItem] {
        let reclaimable = reclaimableByType(output)
        let kinds: [(type: String, id: String, name: String, detail: String, safety: Safety, arguments: [String])] = [
            ("Build Cache", "docker-build-cache", "Docker build cache",
             "Layers kept to speed up the next build. docker builder prune -a; the next build rebuilds them.",
             .safe, ["builder", "prune", "-a", "-f"]),
            ("Images", "docker-images", "Unused Docker images",
             "Images no container uses. docker image prune -a; pulled again when something runs them.",
             .review, ["image", "prune", "-a", "-f"]),
            ("Containers", "docker-containers", "Stopped Docker containers",
             "Containers that are not running, with whatever they wrote inside themselves. docker container prune.",
             .review, ["container", "prune", "-f"]),
            ("Local Volumes", "docker-volumes", "Unused Docker volumes",
             "Volumes no container is attached to. Databases often keep their data here, so look before deleting. docker volume prune -a.",
             .review, ["volume", "prune", "-a", "-f"]),
        ]
        return kinds.compactMap { kind in
            guard let bytes = reclaimable[kind.type], bytes > 0 else { return nil }
            return StorageItem(
                id: kind.id, category: .docker, name: kind.name, detail: kind.detail,
                sizeBytes: bytes, safety: kind.safety,
                action: .command(executable: docker, arguments: (host.map { ["--host", $0] } ?? []) + kind.arguments),
                revealURL: reveal,
                alsoClaims: claims
            )
        }
    }

    /// `docker system df --format '{{json .}}'` prints one object per line:
    /// `{"Type":"Images","Reclaimable":"1.211GB (45%)",…}`.
    static func reclaimableByType(_ output: String) -> [String: Int64] {
        var result: [String: Int64] = [:]
        for line in output.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = row["Type"] as? String,
                  let text = row["Reclaimable"] as? String else { continue }
            result[type, default: 0] += parseDockerSize(text)
        }
        return result
    }

    /// Parses Docker's "1.23GB (45%)" strings.
    static func parseDockerSize(_ text: String) -> Int64 {
        let scanner = Scanner(string: text)
        guard let value = scanner.scanDouble() else { return 0 }
        let unit = scanner.scanCharacters(from: .letters)?.uppercased() ?? "B"
        let multiplier: Double = switch unit {
        case "KB": 1e3
        case "MB": 1e6
        case "GB": 1e9
        case "TB": 1e12
        default: 1
        }
        return Int64(value * multiplier)
    }
}

// MARK: - Trash

struct TrashProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        let trash = URL.home(".Trash")
        return [await ProbeSupport.directoryItem(
            id: "trash", category: .trash, name: "Trash",
            detail: "Items waiting in the Trash.", url: trash, safety: .safe,
            action: .emptyDirectories([trash])
        )].compactMap { $0 }
    }
}

// MARK: - Miscellaneous system locations

struct SystemProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        let installers = URL(fileURLWithPath: "/Applications").children()
            .filter { $0.lastPathComponent.hasPrefix("Install macOS") && $0.pathExtension == "app" }
        async let installerItems = ProbeSupport.items(for: installers) { installer in
            await ProbeSupport.directoryItem(
                id: "sys-installer-\(installer.lastPathComponent)", category: .system,
                name: installer.deletingPathExtension().lastPathComponent,
                detail: "A downloaded macOS installer. Re-downloadable from Software Update.",
                url: installer, safety: .review, action: .removePaths([installer])
            )
        }

        let ipswFolders = URL.home("Library/iTunes").children()
            .filter { $0.lastPathComponent.hasSuffix("Software Updates") }
        async let ipswItems = ProbeSupport.items(for: ipswFolders) { folder in
            await ProbeSupport.directoryItem(
                id: "sys-ipsw-\(folder.lastPathComponent)", category: .system,
                name: folder.lastPathComponent, detail: "Downloaded device firmware (.ipsw).",
                url: folder, safety: .safe, action: .emptyDirectories([folder])
            )
        }

        let mailDownloads = URL.home("Library/Containers/com.apple.mail/Data/Library/Mail Downloads")
        async let mailItem = ProbeSupport.directoryItem(
            id: "sys-mail-downloads", category: .system, name: "Mail attachment downloads",
            // Review: an attachment opened from Mail, edited and saved is
            // saved here, and the message keeps only the original.
            detail: "Attachments opened from Mail. The originals stay in the messages, but changes saved to an opened attachment are only here.",
            url: mailDownloads, safety: .review, action: .emptyDirectories([mailDownloads]),
            minimumBytes: ProbeSupport.megabyte
        )

        let systemCaches = URL(fileURLWithPath: "/Library/Caches")
        let removableCaches = systemCaches.children(includeHidden: true).filter(Self.isRemovable)
        async let cacheMeasurements: [DiskSize.Measurement] = withTaskGroup(of: DiskSize.Measurement.self) { group in
            for entry in removableCaches {
                group.addTask { await DiskSize.measure(at: entry) }
            }
            var list: [DiskSize.Measurement] = []
            for await m in group { list.append(m) }
            return list
        }

        let appSupport = URL(fileURLWithPath: "/Library/Application Support").children()
            .filter { $0.isDirectory && !SoundLibraryProbe.appSupportFolders.contains($0.lastPathComponent) }
        async let appSupportItems = ProbeSupport.items(for: appSupport) { entry in
            await ProbeSupport.directoryItem(
                id: "sys-app-support-\(entry.lastPathComponent)", category: .system,
                name: "System app data: \(entry.lastPathComponent)",
                detail: "/Library/Application Support. Installed for all users; uninstall the app instead when it has an uninstaller.",
                url: entry, safety: .review, action: .removePaths([entry]), minimumBytes: 200 * ProbeSupport.megabyte
            )
        }

        let commandLineTools = URL(fileURLWithPath: "/Library/Developer/CommandLineTools")
        async let activeDevDir = ProbeSupport.activeDeveloperDirectory()
        async let cltMeasured: DiskSize.Measurement? = commandLineTools.exists
            ? DiskSize.measure(at: commandLineTools)
            : nil

        async let cryptexItem = ProbeSupport.directoryItem(
            id: "sys-cryptex", category: .system, name: "macOS cryptexes",
            detail: "Sealed system components (Safari, dyld caches) under /private/var/run. Part of macOS.",
            url: URL(fileURLWithPath: "/private/var/run/com.apple.security.cryptexd"), safety: .manual,
            action: .manual("Managed by macOS. Cannot be removed."),
            minimumBytes: 100 * ProbeSupport.megabyte
        )

        async let vmItem = ProbeSupport.directoryItem(
            id: "sys-vm", category: .system, name: "Swap and sleep image",
            detail: "Managed by the kernel. Shrinks after a restart.",
            url: URL(fileURLWithPath: "/private/var/vm"), safety: .manual,
            action: .manual("Restart the Mac. To drop the sleep image permanently:\nsudo pmset -a hibernatemode 0\nsudo rm /private/var/vm/sleepimage"),
            minimumBytes: 100 * ProbeSupport.megabyte
        )

        async let icloudItem = ProbeSupport.directoryItem(
            id: "sys-icloud", category: .system, name: "iCloud Drive local copies",
            detail: "Files kept on disk for offline access.",
            url: URL.home("Library/Mobile Documents"), safety: .manual,
            action: .manual("System Settings > Apple Account > iCloud > Drive > turn on Optimize Mac Storage,\nor right-click a folder in Finder > Remove Download."),
            minimumBytes: 500 * ProbeSupport.megabyte
        )

        async let daemonItem = ProbeSupport.directoryItem(
            id: "sys-daemon-containers", category: .system, name: "macOS service data",
            detail: "Containers for macOS's own background services. Not deleted by this app.",
            url: URL.home("Library/Daemon Containers"), safety: .manual,
            action: .manual("macOS manages these itself. If one grows without stopping, restarting the Mac or updating macOS is the safe fix; deleting them can break the service that owns them."),
            minimumBytes: 500 * ProbeSupport.megabyte
        )

        var items: [StorageItem] = []
        items += await installerItems
        items += await ipswItems
        if let item = await mailItem { items.append(item) }

        let measuredCaches = await cacheMeasurements
        var cacheBytes: Int64 = 0
        var newest: Date?
        for measured in measuredCaches {
            cacheBytes += measured.bytes
            if let modified = measured.lastModified, modified > (newest ?? .distantPast) { newest = modified }
        }
        if !removableCaches.isEmpty, cacheBytes >= 10 * ProbeSupport.megabyte {
            items.append(StorageItem(
                id: "sys-library-caches", category: .system, name: "System-wide caches",
                detail: "/Library/Caches. Regenerated by the daemons that own them.",
                sizeBytes: cacheBytes, safety: .safe,
                action: .privilegedScript(Self.removeScript(for: removableCaches)),
                revealURL: systemCaches, lastModified: newest
            ))
        }

        items += await appSupportItems

        let active = await activeDevDir
        let hasXcode = URL(fileURLWithPath: "/Applications").children()
            .contains { $0.lastPathComponent.hasPrefix("Xcode") && $0.pathExtension == "app" }
            && active.map { !$0.hasPrefix(commandLineTools.path) } == true
        if let clt = await cltMeasured {
            if clt.stalled {
                items.append(ProbeSupport.unansweredItem(
                    id: "sys-clt", category: .system, name: "Command Line Tools", url: commandLineTools
                ))
            } else if clt.bytes >= 1 {
                items.append(StorageItem(
                    id: "sys-clt", category: .system, name: "Command Line Tools",
                    detail: hasXcode
                        ? "Xcode is installed and already provides these tools. Reinstall with `xcode-select --install`."
                        : "Compilers and SDK for the terminal. Needed when Xcode is not installed.",
                    sizeBytes: clt.bytes, safety: hasXcode ? .review : .manual,
                    action: hasXcode
                        ? .privilegedScript("rm -rf /Library/Developer/CommandLineTools")
                        : .manual("Keep it, or remove with:\nsudo rm -rf /Library/Developer/CommandLineTools"),
                    revealURL: commandLineTools, lastModified: clt.lastModified
                ))
            }
        }

        if let item = await cryptexItem { items.append(item) }

        items.append(StorageItem(
            id: "sys-spotlight", category: .system, name: "Spotlight index",
            detail: "/.Spotlight-V100 is readable only by root, so its size is unknown. Rebuilding it drops stale entries.",
            sizeBytes: nil, safety: .manual,
            action: .manual("sudo mdutil -E /"),
            revealURL: nil
        ))

        if let item = await vmItem { items.append(item) }
        if let item = await icloudItem { items.append(item) }
        if let item = await daemonItem { items.append(item) }

        return items
    }

    /// Whether anything on this Mac could remove this path.
    ///
    /// macOS protects some files from every user, root included: data vaults,
    /// and anything the system marks restricted. They cannot be deleted, and
    /// they cannot even be looked at — `lstat` returns "Operation not
    /// permitted" — which is the cheapest test there is. Listing directories
    /// sometimes hands them over and sometimes does not, so the check is made
    /// per entry rather than trusted to the enumeration.
    static func isRemovable(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        let protectedFlags = UInt32(SF_RESTRICTED) | UInt32(UF_DATAVAULT)
        return info.st_flags & protectedFlags == 0
    }

    /// `rm -rf` over named paths rather than a glob, quoted for the shell the
    /// administrator prompt runs it in.
    static func removeScript(for urls: [URL]) -> String {
        "rm -rf " + urls.map { Shell.shellQuote($0.path) }.joined(separator: " ")
    }
}
