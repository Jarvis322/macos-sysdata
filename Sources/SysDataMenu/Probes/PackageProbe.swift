import Darwin
import Foundation

/// Download caches of every package manager found on the machine. Each one is
/// refilled on demand, and the tool's own prune command is used when it has one
/// so its bookkeeping stays consistent.
struct PackageProbe: StorageProbe {
    private struct Cache: Sendable {
        let id: String
        let name: String
        let url: URL
        let tool: String?
        let arguments: [String]
        var detail: String
        /// Almost every cache here is refilled on demand, so deleting one costs
        /// a download. The exception is a store found without its tool, where
        /// the app is inferring rather than knowing.
        var safety: Safety = .safe
    }

    func probe() async -> [StorageItem] {
        var caches: [Cache] = [
            // The folder itself rather than `brew cleanup`, which also
            // uninstalls older versions of installed formulae from the Cellar:
            // more than this row measures, and more than a Safe row should do.
            Cache(id: "brew", name: "Homebrew downloads", url: .home("Library/Caches/Homebrew"),
                  tool: nil, arguments: [], detail: "Bottles and source tarballs. Homebrew downloads them again when needed."),
            Cache(id: "npm", name: "npm cache", url: .home(".npm/_cacache"),
                  tool: "npm", arguments: ["cache", "clean", "--force"], detail: "Package tarballs and metadata."),
            Cache(id: "yarn", name: "Yarn cache", url: .home("Library/Caches/Yarn"),
                  tool: "yarn", arguments: ["cache", "clean"], detail: "Package tarballs."),
            Cache(id: "pip", name: "pip cache", url: .home("Library/Caches/pip"),
                  tool: "pip3", arguments: ["cache", "purge"], detail: "Wheels and HTTP cache."),
            Cache(id: "uv", name: "uv cache", url: .home(".cache/uv"),
                  tool: "uv", arguments: ["cache", "clean"], detail: "Python wheels and interpreters."),
            Cache(id: "pods", name: "CocoaPods cache", url: .home("Library/Caches/CocoaPods"),
                  tool: "pod", arguments: ["cache", "clean", "--all"], detail: "Pod specs and sources."),
            Cache(id: "gradle", name: "Gradle caches", url: .home(".gradle/caches"),
                  tool: nil, arguments: [], detail: "Dependency jars and build cache. Re-downloaded on the next build."),
            Cache(id: "cargo", name: "Cargo registry", url: .home(".cargo/registry"),
                  tool: nil, arguments: [], detail: "Crate sources and downloads."),
            Cache(id: "swiftpm", name: "SwiftPM cache", url: .home("Library/Caches/org.swift.swiftpm"),
                  tool: nil, arguments: [], detail: "Package repository clones."),
            Cache(id: "go", name: "Go build cache", url: .home("Library/Caches/go-build"),
                  tool: nil, arguments: [], detail: "Compiled Go packages."),
            Cache(id: "cypress", name: "Cypress binaries", url: .home("Library/Caches/Cypress"),
                  tool: nil, arguments: [], detail: "Downloaded Cypress versions."),
            Cache(id: "playwright", name: "Playwright browsers", url: .home("Library/Caches/ms-playwright"),
                  tool: nil, arguments: [], detail: "Downloaded browser builds. Reinstalled by `npx playwright install`."),
        ]

        // Asking pnpm is the only way to find a store in a custom location,
        // but it is also the one case where pnpm cannot be asked: uninstalling
        // it leaves the store on disk, and from then on nothing references it
        // and nothing reports it.
        if let pnpm = Shell.which("pnpm") {
            let pnpmWatched = [
                URL.home(".config/pnpm").path,
                URL.home("Library/Preferences/pnpm").path,
                URL.home(".npmrc").path,
            ]
            if let data = await ScanCache.shared.coalescedCommand(
                key: "\(pnpm)\u{0}store\u{0}path",
                watchedPaths: pnpmWatched,
                run: {
                    guard let result = try? await Shell.run(pnpm, ["store", "path"], mergeStderr: false, timeout: Shell.probeTimeout),
                          result.succeeded else { return nil }
                    return result.output.data(using: .utf8)
                }
            ),
               let output = String(data: data, encoding: .utf8) {
                let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty {
                    caches.append(Cache(id: "pnpm", name: "pnpm store", url: URL(fileURLWithPath: path),
                                        tool: "pnpm", arguments: ["store", "prune"],
                                        detail: "Unreferenced packages in the content-addressable store."))
                }
            }
            // pnpm is here but would not answer. Its store is wherever it was
            // configured, and guessing a default path would be reporting a
            // folder pnpm may not even be using.
        } else if let store = Self.defaultPnpmStore {
            // No pnpm on the search path. That usually means it was
            // uninstalled and its store was left behind — but it can also mean
            // a version manager put it somewhere this app does not look, and
            // the difference is invisible from here. So the item says what was
            // observed rather than what it concludes, and goes to the Trash
            // instead of being deleted outright.
            caches.append(Cache(id: "pnpm", name: "pnpm store", url: store, tool: nil, arguments: [],
                                detail: "pnpm was not found on this Mac, so nothing appears to be using this store. If you run pnpm through a version manager, it is still in use.",
                                safety: .review))
        }

        // Programs started with uvx — MCP servers, for one — run for hours
        // and hold uv's cache lock the whole time. `uv cache clean` then waits
        // for them without end, and would delete the environments they run
        // from if it got the lock. While any are running, cleaning is theirs
        // to allow.
        let runningUV = await Self.runningUVProcesses()
        if runningUV > 0, let index = caches.firstIndex(where: { $0.id == "uv" }) {
            caches[index].safety = .manual
            let running = runningUV == 1 ? "1 uv process is" : "\(runningUV) uv processes are"
            caches[index].detail = "\(running) running, such as tools started with uvx. They hold this cache: cleaning it would wait for them and remove the environments they run from. Quit them first."
        }

        // Measured together with the Homebrew prefixes below; one after
        // another, this was the slowest probe of the scan.
        async let cacheItems = ProbeSupport.items(for: caches) { cache in
            let action: ReclaimAction
            if cache.id == "uv", runningUV > 0 {
                action = .manual("# Quit the programs started with uvx first, then:\nuv cache clean")
            } else if let tool = cache.tool, let executable = Shell.which(tool) {
                action = .command(executable: executable, arguments: cache.arguments)
            } else {
                action = .emptyDirectories([cache.url])
            }
            return await ProbeSupport.directoryItem(
                id: "pkg-\(cache.id)", category: .packages, name: cache.name, detail: cache.detail,
                url: cache.url, safety: cache.safety, action: action, minimumBytes: ProbeSupport.megabyte
            )
        }

        // The whole prefix, not just Cellar: formulae also install real files
        // into share/ and lib/, and casks live in Caskroom.
        let prefixes = ["/opt/homebrew", "/usr/local"].map { URL(fileURLWithPath: $0) }
            .filter { $0.appending(path: "bin/brew").exists }
        async let homebrewItems = ProbeSupport.items(for: prefixes) { url in
            let prefix = url.path
            return await ProbeSupport.directoryItem(
                id: "pkg-homebrew-\(prefix)", category: .packages, name: "Homebrew installation",
                detail: "\(prefix): every formula and cask installed with brew. Remove what you no longer use.",
                url: url, safety: .manual,
                action: .manual("brew leaves            # formulae you asked for\nbrew list --cask\nbrew uninstall <formula>\nbrew uninstall --cask <name>\nbrew autoremove"),
                minimumBytes: 100 * ProbeSupport.megabyte
            )
        }
        let items = await cacheItems + homebrewItems

        return items.sorted { ($0.sizeBytes ?? 0) > ($1.sizeBytes ?? 0) }
    }

    /// How many `uv` processes are running now, read directly via `libproc`
    /// instead of spawning `/usr/bin/pgrep`.
    static func runningUVProcesses() async -> Int {
        var count = proc_listallpids(nil, 0)
        guard count > 0 else { return 0 }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        count = pids.withUnsafeMutableBytes { raw in
            proc_listallpids(raw.baseAddress, Int32(raw.count))
        }
        guard count > 0 else { return 0 }
        let n = min(Int(count), pids.count)
        var uvCount = 0
        var nameBuf = [CChar](repeating: 0, count: 64)
        for i in 0..<n {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let len = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
            if len == 2 && nameBuf[0] == CChar(UInt8(ascii: "u")) && nameBuf[1] == CChar(UInt8(ascii: "v")) {
                uvCount += 1
            }
        }
        return uvCount
    }

    /// pnpm's default store directories, in the order pnpm itself prefers them.
    /// Only consulted when the command is not on the search path; an installed
    /// pnpm is always asked, because the store can be configured anywhere.
    static var defaultPnpmStore: URL? {
        [URL.home("Library/pnpm/store"), URL.home(".local/share/pnpm/store"), URL.home(".pnpm-store")]
            .first { $0.exists }
    }
}
