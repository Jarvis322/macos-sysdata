import Foundation
import RootHelperKit
import Testing

@testable import SysDataMenu

/// The service runs as root, so what it refuses matters more than what it
/// does. These talk to the real service object over a real XPC connection;
/// only launchd and the signature check are missing.
struct RootHelperTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var operations: [RootOperation] = []
        func add(_ operation: RootOperation) { lock.withLock { operations.append(operation) } }
        var all: [RootOperation] { lock.withLock { operations } }
    }

    /// Keeps the listener and its delegate alive for one test.
    private final class Host {
        let log = Log()
        let service: RootHelperService
        let listener = NSXPCListener.anonymous()

        init(administrator: Bool = true, status: Int32 = 0, output: String = "") {
            let log = log
            service = RootHelperService(isAdministrator: { _ in administrator }, run: { operation, _ in
                log.add(operation)
                return .init(status: status, output: output)
            })
            listener.delegate = service
            listener.resume()
        }

        deinit { listener.invalidate() }

        func connect() -> NSXPCConnection { NSXPCConnection(listenerEndpoint: listener.endpoint) }
    }

    private func item(_ id: String, _ action: ReclaimAction) -> StorageItem {
        StorageItem(id: id, category: .logs, name: id, detail: "", sizeBytes: 1, safety: .safe, action: action)
    }

    @Test func anOperationArrivesAndItsResultComesBack() async throws {
        let host = Host(status: 3, output: "no luck")
        #expect(await RootHelper.isReady(over: host.connect()))
        let result = try await RootHelper.run(.systemCaches(["one", "it's two"]), over: host.connect())
        #expect(result.status == 3)
        #expect(result.output == "no luck")
        #expect(host.log.all == [.systemCaches(["one", "it's two"])])
    }

    /// Touch ID on a standard account proves who is there, not that they may
    /// delete as root.
    @Test func aStandardAccountIsRefused() async throws {
        let host = Host(administrator: false)
        #expect(await RootHelper.isReady(over: host.connect()) == false)
        let result = try await RootHelper.run(.legacyLogs, over: host.connect())
        #expect(!result.succeeded)
        #expect(host.log.all.isEmpty)
    }

    @Test(arguments: [[], [""], ["."], [".."], ["../Extensions"], ["a/b"], ["/etc"], ["ok", "../x"], ["a\0b"]])
    func aNameThatLeavesTheCachesFolderNeverRuns(names: [String]) async throws {
        let host = Host()
        let result = try await RootHelper.run(.systemCaches(names), over: host.connect())
        #expect(!result.succeeded)
        #expect(host.log.all.isEmpty)
    }

    @Test func aPathOutsideThePolicyNeverRuns() async throws {
        let host = Host()
        let refused = try await RootHelper.run(.paths(["/Library/Example", "/etc/hosts"]), over: host.connect())
        #expect(!refused.succeeded)
        #expect(host.log.all.isEmpty, "one bad path refuses the whole request")
        #expect(try await RootHelper.run(.paths(["/Library/Example"]), over: host.connect()).succeeded)
    }

    @Test func aServiceThatIsGoneIsAnErrorAndNotAHang() async {
        let host = Host()
        host.listener.invalidate()
        #expect(await RootHelper.isReady(over: host.connect()) == false)
        await #expect(throws: RootHelper.Unavailable.self) {
            try await RootHelper.run(.legacyLogs, over: host.connect())
        }
    }

    @Test func theAccountCheckKnowsRootFromNobody() {
        #expect(RootHelperService.isAdministrator(0))
        #expect(!RootHelperService.isAdministrator(uid_t(bitPattern: -2)))
    }

    /// The card promises a password only when one is coming.
    @Test func thePasswordIsAnnouncedOnlyWhenItWillBeAsked() {
        let logs = item("logs", .privilegedScript(.unifiedLogStore))
        let rootFolder = item("root", .removePaths([URL(fileURLWithPath: "/private/var/db")]))
        #expect(ScanModel.asksForPassword([logs], helperIsOn: false))
        #expect(!ScanModel.asksForPassword([logs], helperIsOn: true))
        #expect(ScanModel.asksForPassword([logs, rootFolder], helperIsOn: true),
                "the service refuses this one, so it still needs the password")
    }
}
