import Foundation

private let xcrun = "/usr/bin/xcrun"

// MARK: - Time Machine local snapshots

/// APFS keeps hourly Time Machine snapshots on the boot volume. Finder counts
/// their blocks as System Data and APFS refuses to report their size.
struct SnapshotProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        guard let result = try? await Shell.run("/usr/bin/tmutil", ["listlocalsnapshots", "/"], timeout: Shell.probeTimeout) else { return [] }
        let count = result.output
            .split(separator: "\n")
            .filter { $0.contains("com.apple.TimeMachine") }
            .count
        guard count > 0 else { return [] }

        return [StorageItem(
            id: "snapshots",
            category: .snapshots,
            name: "\(count) local snapshot\(count == 1 ? "" : "s")",
            detail: "Hidden APFS snapshots kept between Time Machine runs. Size is not reported by APFS; the next backup recreates one.",
            sizeBytes: nil,
            safety: .safe,
            action: .privilegedScript("tmutil deletelocalsnapshots / ; tmutil thinlocalsnapshots / 9999999999999 4")
        )]
    }
}

// MARK: - Simulator devices

struct SimulatorProbe: StorageProbe {
    private let root = URL.home("Library/Developer/CoreSimulator")

    func probe() async -> [StorageItem] {
        let sharedDyld = root.appending(path: "Caches/dyld")
        let systemDyld = URL(fileURLWithPath: "/Library/Developer/CoreSimulator/Caches/dyld")
        let simDevicePaths = [
            URL.home("Library/Developer/CoreSimulator/Devices").path,
            "/Library/Developer/CoreSimulator/Images",
        ]

        async let devicesJSON = ProbeSupport.json(xcrun, ["simctl", "list", "devices", "-j"], watchedPaths: simDevicePaths)
        async let sharedDyldBytes: Int64 = sharedDyld.exists ? DiskSize.allocated(at: sharedDyld) : 0
        async let systemDyldItem = ProbeSupport.directoryItem(
            id: "sim-system-dyld",
            category: .simulators,
            name: "System dyld cache",
            detail: "One shared cache per installed runtime, built by CoreSimulator. Protected by macOS: it goes away with its runtime, not on its own.",
            url: systemDyld,
            safety: .manual,
            action: .manual("Delete the runtime it belongs to (Simulator runtimes above), or:\nxcrun simctl runtime delete <UUID>\nThe cache is rebuilt when the runtime is installed again."),
            minimumBytes: 50 * ProbeSupport.megabyte
        )

        var items: [StorageItem] = []
        var cacheDirectories: [URL] = []
        var cacheBytes: Int64 = 0
        var deviceCount = 0

        struct AvailableDevice: Sendable {
            let name: String
            let udid: String
            let runtimeName: String
            let data: URL
            let dataSize: Int64?
            let caches: [URL]
        }

        var availableDevices: [AvailableDevice] = []

        if let json = await devicesJSON,
           let byRuntime = json["devices"] as? [String: [[String: Any]]] {
            for (runtime, devices) in byRuntime {
                for device in devices {
                    guard let name = device["name"] as? String,
                          let udid = device["udid"] as? String,
                          let dataPath = device["dataPath"] as? String else { continue }
                    let dataSize = (device["dataPathSize"] as? NSNumber)?.int64Value
                    let available = device["isAvailable"] as? Bool ?? false
                    let runtimeName = runtime.replacingOccurrences(of: "com.apple.CoreSimulator.SimRuntime.", with: "")

                    if !available {
                        items.append(StorageItem(
                            id: "sim-unavailable-\(udid)",
                            category: .simulators,
                            name: "Unavailable: \(name)",
                            detail: "Its runtime (\(runtimeName)) is no longer installed, so this device can never boot.",
                            sizeBytes: dataSize,
                            safety: .safe,
                            action: .command(executable: xcrun, arguments: ["simctl", "delete", udid]),
                            revealURL: URL(fileURLWithPath: dataPath)
                        ))
                        continue
                    }

                    deviceCount += 1
                    let data = URL(fileURLWithPath: dataPath)
                    let deviceCaches = [data.appending(path: "Library/Caches"), data.appending(path: "tmp")]
                        .filter(\.exists)
                    cacheDirectories += deviceCaches
                    availableDevices.append(AvailableDevice(
                        name: name, udid: udid, runtimeName: runtimeName,
                        data: data, dataSize: dataSize, caches: deviceCaches
                    ))
                }
            }
        }

        let measuredDevices = await withTaskGroup(of: (Int64, StorageItem?).self) { group in
            for device in availableDevices {
                group.addTask {
                    var deviceCacheBytes: Int64 = 0
                    for directory in device.caches {
                        deviceCacheBytes += await DiskSize.allocated(at: directory)
                    }
                    let eraseBytes = device.dataSize.map { max($0 - deviceCacheBytes, 0) }
                    if let eraseBytes, eraseBytes < 100 * ProbeSupport.megabyte {
                        return (deviceCacheBytes, nil)
                    }
                    let item = StorageItem(
                        id: "sim-erase-\(device.udid)",
                        category: .simulators,
                        name: "Erase \(device.name)",
                        detail: "Resets this \(device.runtimeName) simulator to factory state. Installed apps and their data are lost.",
                        sizeBytes: eraseBytes,
                        safety: .review,
                        action: .eraseSimulator(udid: device.udid),
                        revealURL: device.data
                    )
                    return (deviceCacheBytes, item)
                }
            }
            var totalDeviceCache: Int64 = 0
            var deviceItems: [StorageItem] = []
            for await (bytes, item) in group {
                totalDeviceCache += bytes
                if let item { deviceItems.append(item) }
            }
            return (totalDeviceCache, deviceItems)
        }
        cacheBytes += measuredDevices.0
        items += measuredDevices.1

        if sharedDyld.exists {
            cacheDirectories.append(sharedDyld)
            cacheBytes += await sharedDyldBytes
        }

        if !cacheDirectories.isEmpty, cacheBytes > 0 {
            items.insert(StorageItem(
                id: "sim-caches",
                category: .simulators,
                name: "Device caches (\(deviceCount) devices)",
                detail: "Per-device Caches and tmp plus the shared dyld cache. Rebuilt on the next boot.",
                sizeBytes: cacheBytes,
                safety: .safe,
                action: .steps([.shutdownSimulators, .emptyDirectories(cacheDirectories)]),
                revealURL: root.appending(path: "Devices")
            ), at: 0)
        }

        if let item = await systemDyldItem {
            items.append(item)
        }

        return items
    }
}

// MARK: - Simulator runtimes

struct RuntimeProbe: StorageProbe {
    func probe() async -> [StorageItem] {
        let runtimePaths = [
            "/Library/Developer/CoreSimulator/Images",
            "/Library/Developer/CoreSimulator/Volumes",
            "/Applications",
        ]
        let simDevicePaths = [
            URL.home("Library/Developer/CoreSimulator/Devices").path,
            "/Library/Developer/CoreSimulator/Images",
        ]
        // Run all three simctl queries concurrently (and coalesce + cache via FSEvents).
        async let runtimeJSON = ProbeSupport.json(xcrun, ["simctl", "runtime", "list", "-j"], watchedPaths: runtimePaths)
        async let matchJSON = ProbeSupport.json(xcrun, ["simctl", "runtime", "match", "list", "-j"], watchedPaths: runtimePaths)
        async let devicesJSON = ProbeSupport.json(xcrun, ["simctl", "list", "devices", "-j"], watchedPaths: simDevicePaths)

        guard let json = await runtimeJSON else { return [] }
        let chosenBuilds = await matchJSON.map(Self.chosenBuilds)
        let devices = await devicesJSON?["devices"] as? [String: [Any]]

        return json.compactMap { identifier, value -> StorageItem? in
            guard let runtime = value as? [String: Any],
                  runtime["deletable"] as? Bool ?? false,
                  let version = runtime["version"] as? String,
                  let build = runtime["build"] as? String else { return nil }
            let platform = platformName(runtime["platformIdentifier"] as? String ?? "")
            let size = (runtime["sizeBytes"] as? NSNumber)?.int64Value
            // simctl knows when a runtime was last booted, which is a truer
            // answer than any file date under the image: mounting it for a
            // build touches nothing the way running a simulator does.
            let lastUsedAt = (runtime["lastUsedAt"] as? String).flatMap(Self.parseTimestamp)
            let lastUsed = (runtime["lastUsedAt"] as? String).map { "Last used \($0.prefix(10)). " } ?? ""
            let unused = chosenBuilds.map { chosen in
                Self.isUnused(
                    build: build, runtimeIdentifier: runtime["runtimeIdentifier"] as? String,
                    chosenBuilds: chosen, devices: devices
                )
            } ?? false
            let detail = unused
                ? "\(lastUsed)No installed Xcode builds against this runtime, and no simulator is on it. Xcode > Settings > Components downloads it again if you ever need it."
                : "\(lastUsed)Simulators on this runtime stop working. Xcode > Settings > Components downloads it again."

            return StorageItem(
                id: "runtime-\(identifier)",
                category: .runtimes,
                name: unused ? "\(platform) \(version) (\(build)) · unused" : "\(platform) \(version) (\(build))",
                detail: detail,
                sizeBytes: size,
                safety: .review,
                action: .command(executable: xcrun, arguments: ["simctl", "runtime", "delete", identifier]),
                revealURL: (runtime["path"] as? String).map { URL(fileURLWithPath: $0) },
                lastModified: lastUsedAt
            )
        }
        .sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }

    /// The runtime builds the installed SDKs are matched to, from
    /// `simctl runtime match list -j`.
    static func chosenBuilds(from match: [String: Any]) -> Set<String> {
        Set(match.values.compactMap { ($0 as? [String: Any])?["chosenRuntimeBuild"] as? String })
    }

    /// A runtime no installed SDK is matched to, with no simulator on it, is
    /// one nothing on this Mac can reach: building for the platform picks a
    /// different one, and there is no device to boot. Several gigabytes each,
    /// and they pile up — every Xcode update downloads a new one and leaves
    /// the old one where it was.
    ///
    /// Without the device list, nothing is claimed: a runtime whose devices
    /// could not be counted might have some.
    static func isUnused(
        build: String, runtimeIdentifier: String?,
        chosenBuilds: Set<String>, devices: [String: [Any]]?
    ) -> Bool {
        guard !chosenBuilds.contains(build), let devices, let runtimeIdentifier else { return false }
        return devices[runtimeIdentifier]?.isEmpty ?? true
    }

    /// simctl reports ISO-8601 in UTC, today without fractional seconds.
    /// Both spellings are accepted so a future Xcode adding them does not
    /// silently drop the date.
    static func parseTimestamp(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601))
            ?? (try? Date(text, strategy: .iso8601.time(includingFractionalSeconds: true)))
    }

    private func platformName(_ identifier: String) -> String {
        switch identifier {
        case "com.apple.platform.iphonesimulator": "iOS"
        case "com.apple.platform.watchsimulator": "watchOS"
        case "com.apple.platform.appletvsimulator": "tvOS"
        case "com.apple.platform.xrsimulator": "visionOS"
        default: identifier.components(separatedBy: ".").last ?? identifier
        }
    }
}

// MARK: - Xcode

struct XcodeProbe: StorageProbe {
    private let root = URL.home("Library/Developer/Xcode")

    /// One row per project in DerivedData, so each can be seen — and, in the
    /// Projects view, archived — with the rest of what that project costs.
    /// What belongs to no project (the module and symbol caches) stays one
    /// row under the id the whole folder used to have, so its history goes on.
    private func derivedData() async -> [StorageItem] {
        let folder = root.appending(path: "DerivedData")
        let detail = "Build products and indexes. Rebuilt on the next build."
        var projectEntries: [(entry: URL, project: URL)] = []
        var shared: [URL] = []
        for entry in folder.children(includeHidden: false) where entry.isDirectory {
            if let project = Self.project(ofDerivedData: entry) {
                projectEntries.append((entry, project))
            } else {
                shared.append(entry)
            }
        }

        async let projectItems = ProbeSupport.items(for: projectEntries) { pair in
            let (entry, project) = pair
            let exists = project.exists
            guard let measured = await ProbeSupport.directoryItem(
                id: "xcode-deriveddata-\(entry.lastPathComponent)", category: .xcode,
                name: "DerivedData: \(project.lastPathComponent)",
                detail: exists
                    ? "\(project.abbreviatedPath). \(detail)"
                    : "\(project.abbreviatedPath), which no longer exists. Nothing will rebuild this.",
                url: entry, safety: .safe, action: .removePaths([entry]), minimumBytes: ProbeSupport.megabyte
            ) else { return nil }
            let activity = exists ? ProjectProbe.lastActivity(in: project) : nil
            return StorageItem(
                id: measured.id, category: measured.category, name: measured.name,
                detail: measured.detail, sizeBytes: measured.sizeBytes, safety: measured.safety,
                action: measured.action, revealURL: measured.revealURL,
                lastModified: activity ?? measured.lastModified, project: project,
                builtAt: measured.lastModified
            )
        }

        async let sharedMeasurements: [DiskSize.Measurement] = withTaskGroup(of: DiskSize.Measurement.self) { group in
            for entry in shared {
                group.addTask { await DiskSize.measure(at: entry) }
            }
            var list: [DiskSize.Measurement] = []
            for await m in group { list.append(m) }
            return list
        }

        var items = await projectItems
        var sharedBytes: Int64 = 0
        var sharedModified: Date?
        for measured in await sharedMeasurements {
            sharedBytes += measured.bytes
            if let date = measured.lastModified, date > (sharedModified ?? .distantPast) { sharedModified = date }
        }
        if sharedBytes > 0 {
            items.append(StorageItem(
                id: "xcode-DerivedData", category: .xcode, name: "DerivedData",
                detail: "Module and symbol caches shared by every project. \(detail)",
                sizeBytes: sharedBytes, safety: .safe, action: .removePaths(shared),
                revealURL: folder, lastModified: sharedModified
            ))
        }
        return items
    }

    /// The project a DerivedData folder was built for, from the workspace
    /// path Xcode records in its info.plist: the folder holding the
    /// .xcodeproj or .xcworkspace, or the package folder itself.
    static func project(ofDerivedData folder: URL) -> URL? {
        guard let info = NSDictionary(contentsOf: folder.appending(path: "info.plist")),
              let path = info["WorkspacePath"] as? String, !path.isEmpty else { return nil }
        var workspace = URL(fileURLWithPath: path).standardizedFileURL
        // project.xcworkspace lives inside the .xcodeproj it belongs to.
        while ["xcodeproj", "xcworkspace"].contains(workspace.pathExtension) {
            workspace = workspace.deletingLastPathComponent()
        }
        return workspace.exists ? ProjectProbe.projectRoot(of: workspace) : workspace
    }

    /// A link to another Xcode is listed through the bundle it points to;
    /// deleting the link itself would free nothing.
    private static func isSymlink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    func probe() async -> [StorageItem] {
        let entries: [(String, String, String, Safety)] = [
            ("iOS DeviceSupport", "iOS DeviceSupport", "Symbols copied from connected iPhones and iPads. Copied again on the next connection.", .safe),
            ("watchOS DeviceSupport", "watchOS DeviceSupport", "Symbols copied from connected watches.", .safe),
            ("tvOS DeviceSupport", "tvOS DeviceSupport", "Symbols copied from connected Apple TVs.", .safe),
            ("visionOS DeviceSupport", "visionOS DeviceSupport", "Symbols copied from connected Vision Pro devices.", .safe),
            ("Preview simulators", "UserData/Previews/Simulator Devices", "Devices SwiftUI previews spin up. Recreated on demand.", .safe),
            ("Archives", "Archives", "Release archives with dSYMs. Keep any build you still need to symbolicate crashes for.", .review),
        ]

        let root = self.root
        async let derivedItems = derivedData()
        async let subfolderItems = ProbeSupport.items(for: entries) { entry in
            let (name, relative, detail, safety) = entry
            let url = root.appending(path: relative)
            return await ProbeSupport.directoryItem(
                id: "xcode-\(relative)", category: .xcode, name: name, detail: detail,
                url: url, safety: safety, action: .emptyDirectories([url])
            )
        }

        let caches = URL.home("Library/Caches/com.apple.dt.Xcode")
        async let cachesItem = ProbeSupport.directoryItem(
            id: "xcode-caches", category: .xcode, name: "Xcode caches",
            detail: "Documentation and download caches.", url: caches,
            safety: .safe, action: .emptyDirectories([caches]), minimumBytes: ProbeSupport.megabyte
        )
        async let activeDir = ProbeSupport.activeDeveloperDirectory()

        var items = await derivedItems + subfolderItems
        if let item = await cachesItem { items.append(item) }

        guard let active = await activeDir else { return items }
        guard !active.hasPrefix("/Library/Developer/CommandLineTools") else { return items }
        let activeReal = DiskSize.realPath(active) + "/"
        let inactiveApps = URL(fileURLWithPath: "/Applications").children().filter { app in
            app.lastPathComponent.hasPrefix("Xcode") && app.pathExtension == "app"
                && !activeReal.hasPrefix(DiskSize.realPath(app.path) + "/") && !Self.isSymlink(app)
        }
        items += await ProbeSupport.items(for: inactiveApps) { app in
            await ProbeSupport.directoryItem(
                id: "xcode-app-\(app.lastPathComponent)", category: .xcode,
                name: "Inactive \(app.lastPathComponent)",
                detail: "Not the selected developer directory (\(active)).",
                url: app, safety: .review, action: .removePaths([app])
            )
        }

        return items
    }
}
