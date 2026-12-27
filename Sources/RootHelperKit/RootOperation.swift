import Foundation

/// Everything the app ever does as root, named one by one.
///
/// The helper takes one of these, never a command line. A service that ran
/// whatever text it was sent would hand root to anything that found a way to
/// talk to it; this one clears a few fixed places and deletes paths that
/// `RootDeletionPolicy` allows.
/// The password prompt runs the same `script`, so what the confirmation shows
/// is what runs either way.
public enum RootOperation: Codable, Equatable, Sendable {
    case systemCrashReports
    case legacyLogs
    case unifiedLogStore
    /// Names directly inside /Library/Caches, not paths.
    case systemCaches([String])
    case commandLineTools
    case localSnapshots
    /// Absolute paths, with links in their parents already resolved.
    case paths([String])

    public static let systemCachesFolder = "/Library/Caches"

    public var script: String {
        switch self {
        case .systemCrashReports:
            "rm -rf /Library/Logs/DiagnosticReports/*"
        case .legacyLogs:
            "rm -f /private/var/log/asl/*.asl"
        case .unifiedLogStore:
            "log erase --all"
        case .systemCaches(let names):
            // Named entries rather than a glob: a glob also reached the ones
            // macOS protects from everyone, and every delete reported those.
            "rm -rf " + names.map { Self.shellQuote("\(Self.systemCachesFolder)/\($0)") }.joined(separator: " ")
        case .commandLineTools:
            "rm -rf /Library/Developer/CommandLineTools"
        case .localSnapshots:
            "tmutil deletelocalsnapshots / ; tmutil thinlocalsnapshots / 9999999999999 4"
        case .paths(let paths):
            "rm -rf " + paths.map(Self.shellQuote).joined(separator: " ")
        }
    }

    /// Whether the helper may run it for this caller. Only cache names and
    /// paths come from outside; a name has to stay a direct child of the
    /// folder it is joined to.
    public func isAcceptable(under policy: RootDeletionPolicy) -> Bool {
        switch self {
        case .systemCaches(let names):
            !names.isEmpty && names.allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0")
            }
        case .paths(let paths):
            !paths.isEmpty && paths.allSatisfy(policy.accepts)
        case .systemCrashReports, .legacyLogs, .unifiedLogStore, .commandLineTools, .localSnapshots:
            true
        }
    }

    public static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
