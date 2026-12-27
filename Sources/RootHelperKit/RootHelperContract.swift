import Foundation

/// What the app and the helper have to agree on.
public enum RootHelperContract {
    /// Raised when `RootOperation` or the protocol below changes. A helper
    /// left running from before an update answers with the old number, and
    /// the app then asks for the password instead of guessing.
    public static let version = 1

    public static let machServiceName = "local.sysdata.menu.helper"
    public static let plistName = "local.sysdata.menu.helper.plist"

    /// Long enough for a large delete; the app waits as long for a password.
    public static let operationTimeout: TimeInterval = 20 * 60

    /// Who may talk to the helper, and who the app accepts as the helper:
    /// this identifier, signed with this team's Developer ID certificate.
    /// The two marker extensions are what Apple's own Developer ID
    /// requirement checks, so a development certificate is not enough.
    private static func requirement(identifier: String) -> String {
        "identifier \"\(identifier)\" and anchor apple generic"
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"6NK6D7LL79\""
    }

    public static let appRequirement = requirement(identifier: "local.sysdata.menu")
    public static let helperRequirement = requirement(identifier: machServiceName)
}

@objc public protocol RootHelperXPC {
    /// The contract version, and whether this caller's account may use it.
    func status(reply: @escaping @Sendable (Int, Bool) -> Void)
    /// `operation` is a JSON `RootOperation`. Answers with the exit status,
    /// what the command printed, and whether it was stopped for taking too long.
    func perform(_ operation: Data, reply: @escaping @Sendable (Int32, String, Bool) -> Void)
}
