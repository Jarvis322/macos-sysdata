import Foundation
import Testing
@testable import SysDataMenu

struct WindowClosePolicyTests {
    @MainActor @Test func authorizationKeepsTheAppAliveUntilItReturns() {
        let model = ScanModel(scansAutomatically: false)
        #expect(!model.hasPendingWorkOnClose)
        model.isAuthenticating = true
        #expect(model.hasPendingWorkOnClose)
        model.isAuthenticating = false
        #expect(!model.hasPendingWorkOnClose)
    }

    @Test(arguments: [false, true], [false, true])
    func onlyTheIdleMainWindowCanQuit(isMainWindow: Bool, hasPendingWork: Bool) throws {
        let suite = "WindowClosePolicyTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        func shouldQuit(withIcon: Bool) -> Bool {
            WindowClosePolicy.shouldQuit(
                isMainWindow: isMainWindow, showsMenuBarIcon: withIcon,
                hasPendingWork: hasPendingWork, defaults: defaults
            )
        }

        #expect(!shouldQuit(withIcon: false))
        defaults.set(true, forKey: WindowClosePolicy.preferenceKey)
        #expect(shouldQuit(withIcon: false) == (isMainWindow && !hasPendingWork))
        #expect(!shouldQuit(withIcon: true))
        defaults.set(false, forKey: WindowClosePolicy.preferenceKey)
        #expect(!shouldQuit(withIcon: false))
    }
}
