import Foundation
import RootHelperKit
import ServiceManagement

/// The optional background service that deletes root-owned items after Touch
/// ID, so macOS's administrator prompt, which takes only a password, is not
/// needed for them.
///
/// Off until the person turns it on, and then off until an administrator
/// allows it in System Settings. The app asks for Touch ID itself before
/// every use; the service checks that it is this app asking, signed by its
/// developer, for an administrator's account.
enum RootHelper {
    enum State: Equatable { case off, needsApproval, on }

    struct Unavailable: LocalizedError {
        var errorDescription: String? {
            L("The background service stopped answering, so this may not have been deleted. Scan again to check.")
        }
    }

    private static var service: SMAppService { .daemon(plistName: RootHelperContract.plistName) }

    static var state: State {
        switch service.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        default: .off
        }
    }

    static func register() throws {
        do {
            try service.register()
        } catch where service.status == .requiresApproval {
            // Registering throws when approval is still missing, which is
            // the expected first answer and not a failure.
        }
        UserDefaults.standard.set(UpdateCheck.current, forKey: registeredVersionKey)
    }

    static func unregister() async throws {
        guard state != .off else { return }
        try await service.unregister()
    }

    private static let registeredVersionKey = "rootHelperRegisteredVersion"

    /// launchd may refuse a service whose executable changed under it, so an
    /// update registers the new one again.
    static func renewAfterUpdate() async throws {
        guard state != .off, UserDefaults.standard.string(forKey: registeredVersionKey) != UpdateCheck.current else { return }
        try await service.unregister()
        try register()
    }

    static func openApproval() { SMAppService.openSystemSettingsLoginItems() }

    /// Whether the service answers, speaks this version and accepts this
    /// account. Asked before Touch ID, so a service that does not work means
    /// the password prompt instead of a delete that fails.
    static func isReady() async -> Bool {
        guard state == .on else { return false }
        return await isReady(over: connect())
    }

    /// A service that is missing or refused fails at once, so the wait is only
    /// ever used up on a busy Mac. Five seconds ran out during a scan, and the
    /// password prompt came back for no visible reason.
    static func isReady(over connection: NSXPCConnection, timeout: TimeInterval = 30) async -> Bool {
        let answer: (version: Int, allowed: Bool)? = await ask(connection, timeout: timeout) { helper, reply in
            helper.status { reply(($0, $1)) }
        }
        return answer?.version == RootHelperContract.version && answer?.allowed == true
    }

    static func run(_ operation: RootOperation) async throws -> CommandResult {
        try await run(operation, over: connect())
    }

    static func run(_ operation: RootOperation, over connection: NSXPCConnection) async throws -> CommandResult {
        let data = try JSONEncoder().encode(operation)
        // A little past the service's own limit, so its answer wins.
        let limit = RootHelperContract.operationTimeout + 30
        let result: CommandResult? = await ask(connection, timeout: limit) { helper, reply in
            helper.perform(data) { reply(CommandResult(status: $0, output: $1, timedOut: $2)) }
        }
        guard let result else { throw Unavailable() }
        return result
    }

    private static func connect() -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: RootHelperContract.machServiceName, options: .privileged)
        connection.setCodeSigningRequirement(RootHelperContract.helperRequirement)
        return connection
    }

    /// One question over one connection. Nil when the connection breaks or
    /// nothing comes back in time.
    private static func ask<Answer: Sendable>(
        _ connection: NSXPCConnection, timeout: TimeInterval,
        _ question: (RootHelperXPC, @escaping @Sendable (Answer) -> Void) -> Void
    ) async -> Answer? {
        connection.remoteObjectInterface = NSXPCInterface(with: RootHelperXPC.self)
        defer { connection.invalidate() }
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            connection.invalidationHandler = { once.resume(nil) }
            connection.interruptionHandler = { once.resume(nil) }
            connection.resume()
            guard let helper = connection.remoteObjectProxyWithErrorHandler({ _ in once.resume(nil) }) as? RootHelperXPC else {
                return once.resume(nil)
            }
            question(helper) { once.resume($0) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) { once.resume(nil) }
        }
    }

    /// A reply, an error and a timeout can all arrive; the first one counts.
    private final class Once<Answer: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Answer?, Never>?

        init(_ continuation: CheckedContinuation<Answer?, Never>) { self.continuation = continuation }

        func resume(_ answer: Answer?) {
            let waiting = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: answer)
        }
    }
}
