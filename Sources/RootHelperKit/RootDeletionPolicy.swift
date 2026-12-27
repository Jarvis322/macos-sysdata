import Darwin
import Foundation

/// Which paths the helper may delete.
///
/// Checked by the helper, whatever the app sent, and by the app beforehand so
/// that it asks for the password for the rest. The rule is an allowlist of
/// the places apps and developers install things, minus what macOS or its
/// security depends on, minus the shared folders themselves: something inside
/// /Library/Frameworks can go, /Library/Frameworks cannot.
public struct RootDeletionPolicy: Sendable {
    /// Only what is strictly inside one of these.
    private static let roots = [
        "/Library", "/Applications", "/opt", "/usr/local", "/Users/Shared",
        "/private/var/log", "/private/var/tmp",
    ]

    /// Not these, nor anything in them.
    private static let untouchable = [
        "/Library/Apple", "/Library/Application Support/Apple", "/Library/Application Support/com.apple.TCC",
        "/Library/Catacomb", "/Library/CoreAnalytics", "/Library/DirectoryServices", "/Library/DriverExtensions",
        "/Library/Extensions", "/Library/Filesystems", "/Library/GPUBundles", "/Library/KernelCollections",
        "/Library/Keychains", "/Library/LaunchAgents", "/Library/LaunchDaemons", "/Library/OpenDirectory",
        "/Library/OSAnalytics", "/Library/Preferences", "/Library/PrivilegedHelperTools", "/Library/Sandbox",
        "/Library/Security", "/Library/StagedDriverExtensions", "/Library/StagedExtensions",
        "/Library/StartupItems", "/Library/SystemExtensions", "/Library/SystemMigration", "/Library/Trial",
        "/Library/Updates",
    ]

    /// Shared folders: what is in them may go, they themselves may not.
    private static let containers = [
        "/Applications/Utilities", "/Library/Application Support", "/Library/Audio", "/Library/Audio/Plug-Ins",
        "/Library/Caches", "/Library/ColorSync", "/Library/Components", "/Library/Developer",
        "/Library/Developer/CoreSimulator", "/Library/Fonts", "/Library/Frameworks", "/Library/Input Methods",
        "/Library/Internet Plug-Ins", "/Library/Java", "/Library/Logs", "/Library/PreferencePanes",
        "/Library/Printers", "/Library/QuickLook", "/Library/Receipts", "/Library/Screen Savers",
        "/Library/Scripts", "/Library/User Pictures", "/Library/User Template", "/Library/WebServer",
        "/usr/local/bin", "/usr/local/lib", "/usr/local/share",
    ]

    private static let untouchableInHome = [
        "/Library/Keychains", "/Library/Application Support/com.apple.TCC", "/Library/Mobile Documents",
        "/Library/CloudStorage",
    ]

    private static let containersInHome = [
        "/Applications", "/Desktop", "/Documents", "/Downloads", "/Library", "/Library/Application Support",
        "/Library/Caches", "/Library/Containers", "/Library/Developer", "/Library/Group Containers",
        "/Library/Logs", "/Library/Preferences", "/Movies", "/Music", "/Pictures", "/Public",
    ]

    private let home: String?

    /// `home` is the calling account's own folder. Other accounts' folders are
    /// never on the list.
    public init(home: String?) {
        // Accounts that live elsewhere (root, daemons, a network home) get no
        // home rule rather than one that opens up a system folder.
        guard let home, home.hasPrefix("/Users/"), home != "/Users/Shared",
              home.dropFirst("/Users/".count).allSatisfy({ $0 != "/" }), home.count > "/Users/".count else {
            self.home = nil
            return
        }
        self.home = home
    }

    public init(user: uid_t) {
        self.init(home: getpwuid(user).map { String(cString: $0.pointee.pw_dir) })
    }

    /// `path` has to be absolute and already free of `.`, `..`, doubled and
    /// trailing slashes; anything else is refused rather than cleaned up.
    public func accepts(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0") else { return false }
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }

        let target = Self.folded(path)
        func isInside(_ folder: String) -> Bool { target.hasPrefix(Self.folded(folder) + "/") }
        func isOrIsInside(_ folder: String) -> Bool { target == Self.folded(folder) || isInside(folder) }
        /// Deleting a folder deletes what is in it, protected or not.
        func holds(_ folder: String) -> Bool { Self.folded(folder).hasPrefix(target + "/") }

        let inHome = home.map { isInside($0) } ?? false
        guard inHome || Self.roots.contains(where: isInside) else { return false }
        let untouchable = Self.untouchable + (home.map { home in Self.untouchableInHome.map { home + $0 } } ?? [])
        let containers = Self.containers + (home.map { home in Self.containersInHome.map { home + $0 } } ?? [])
        return !untouchable.contains { isOrIsInside($0) || holds($0) }
            && !containers.contains { target == Self.folded($0) || holds($0) }
    }

    /// The startup disk ignores case and Unicode form, so the rules must too:
    /// /library/keychains is the same folder.
    private static func folded(_ path: String) -> String {
        path.decomposedStringWithCanonicalMapping.lowercased()
    }
}
