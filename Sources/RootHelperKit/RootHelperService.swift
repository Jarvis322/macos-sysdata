import Darwin
import Foundation

/// The helper's side: accepts connections, runs operations one at a time and
/// quits once nobody is connected.
///
/// The code-signing check is set on the listener by the executable, before
/// this delegate is ever consulted. The account check is here: a deletion as
/// root is an administrator's to make, and Touch ID on a standard account
/// proves who is at the Mac, not that they administer it.
public final class RootHelperService: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    public struct Outcome: Sendable, Equatable {
        public let status: Int32
        public let output: String
        public let timedOut: Bool

        public init(status: Int32, output: String, timedOut: Bool = false) {
            self.status = status
            self.output = output
            self.timedOut = timedOut
        }
    }

    private let isAdministrator: @Sendable (uid_t) -> Bool
    private let run: @Sendable (RootOperation, RootDeletionPolicy) -> Outcome
    private let idleDelay: TimeInterval
    private let onIdle: @Sendable () -> Void
    private let work = DispatchQueue(label: "local.sysdata.menu.helper.work")
    /// Guards the two counters, the only mutable state.
    private let lock = NSLock()
    private var connections = 0
    /// Connections ever accepted, so an idle timer can tell that nobody came
    /// back while it waited.
    private var accepted = 0

    public init(
        isAdministrator: @escaping @Sendable (uid_t) -> Bool = RootHelperService.isAdministrator,
        run: @escaping @Sendable (RootOperation, RootDeletionPolicy) -> Outcome = RootHelperService.runOperation,
        idleDelay: TimeInterval = 60,
        onIdle: @escaping @Sendable () -> Void = {}
    ) {
        self.isAdministrator = isAdministrator
        self.run = run
        self.idleDelay = idleDelay
        self.onIdle = onIdle
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        lock.withLock { connections += 1; accepted += 1 }
        connection.exportedInterface = NSXPCInterface(with: RootHelperXPC.self)
        connection.exportedObject = Session(
            service: self, allowed: isAdministrator(connection.effectiveUserIdentifier),
            policy: RootDeletionPolicy(user: connection.effectiveUserIdentifier)
        )
        connection.invalidationHandler = { [weak self] in self?.connectionEnded() }
        connection.resume()
        return true
    }

    private func connectionEnded() {
        let seen = lock.withLock { connections -= 1; return accepted }
        // Not at once: a batch opens one connection per item, and launchd
        // holds back a service that keeps quitting and starting. Queued
        // behind any operation still running, so quitting never cuts one off.
        work.asyncAfter(deadline: .now() + idleDelay) { [self] in
            if lock.withLock({ connections == 0 && accepted == seen }) { onIdle() }
        }
    }

    private final class Session: NSObject, RootHelperXPC, Sendable {
        private let service: RootHelperService
        private let allowed: Bool
        private let policy: RootDeletionPolicy

        init(service: RootHelperService, allowed: Bool, policy: RootDeletionPolicy) {
            self.service = service
            self.allowed = allowed
            self.policy = policy
        }

        func status(reply: @escaping @Sendable (Int, Bool) -> Void) {
            reply(RootHelperContract.version, allowed)
        }

        func perform(_ operation: Data, reply: @escaping @Sendable (Int32, String, Bool) -> Void) {
            guard allowed else { return reply(EPERM, "This account is not an administrator.", false) }
            guard let operation = try? JSONDecoder().decode(RootOperation.self, from: operation),
                  operation.isAcceptable(under: policy) else {
                return reply(EINVAL, "The helper does not do that.", false)
            }
            service.work.async { [service, policy] in
                let outcome = service.run(operation, policy)
                reply(outcome.status, outcome.output, outcome.timedOut)
            }
        }
    }

    public static func isAdministrator(_ user: uid_t) -> Bool {
        guard let entry = getpwuid(user) else { return false }
        var count: Int32 = 256
        var groups = [Int32](repeating: 0, count: Int(count))
        // -1 means there were more; the first 256 are still filled in.
        _ = getgrouplist(entry.pointee.pw_name, Int32(bitPattern: entry.pointee.pw_gid), &groups, &count)
        let administrators: Int32 = 80
        return groups.prefix(min(max(Int(count), 0), groups.count)).contains(administrators)
    }

    public static func runOperation(_ operation: RootOperation, policy: RootDeletionPolicy) -> Outcome {
        let timeout = RootHelperContract.operationTimeout
        guard case .paths(let paths) = operation else { return run(script: operation.script, timeout: timeout) }
        let report = RootDeletion.delete(paths, until: Date().addingTimeInterval(timeout), accepts: policy.accepts)
        // A folder that refuses everything can fail thousands of times over.
        let shown = report.failures.prefix(20)
        let more = report.failures.count - shown.count
        return Outcome(
            status: report.succeeded ? 0 : 1,
            output: (shown + (more > 0 ? ["… +\(more)"] : [])).joined(separator: "\n"),
            timedOut: report.timedOut
        )
    }

    static func run(script: String, timeout: TimeInterval) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        // Nothing inherited: only the system's own tools can be found.
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return Outcome(status: -1, output: error.localizedDescription)
        }
        let pid = process.processIdentifier
        let deadline = DispatchWorkItem {
            // `Process` makes the shell the leader of its own group.
            if kill(-pid, SIGKILL) != 0 { kill(pid, SIGKILL) }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: deadline)
        let started = Date()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        let timedOut = process.terminationReason == .uncaughtSignal && Date().timeIntervalSince(started) >= timeout
        return Outcome(
            status: process.terminationStatus, output: String(decoding: output, as: UTF8.self), timedOut: timedOut
        )
    }
}
