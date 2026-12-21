import Foundation

enum WindowClosePolicy {
    static let preferenceKey = "quitWhenClosingWindow"

    // The first-launch question also closes when someone chooses window mode.
    // Only a request to close the main window should ever quit the app.
    static func shouldQuit(
        isMainWindow: Bool, showsMenuBarIcon: Bool, hasPendingWork: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        isMainWindow && !showsMenuBarIcon && !hasPendingWork && defaults.bool(forKey: preferenceKey)
    }
}
