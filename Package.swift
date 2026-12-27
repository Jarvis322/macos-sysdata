// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SysDataMenu",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "WidgetSnapshot",
            path: "Sources/WidgetSnapshot"
        ),
        // The desktop widget. Built as an executable and packed into the app
        // as PlugIns/SysDataWidget.appex by scripts/build-app.sh, since SwiftPM
        // has no app-extension product.
        .executableTarget(
            name: "SysDataWidget",
            dependencies: ["WidgetSnapshot"],
            path: "Sources/SysDataWidget"
        ),
        // What the app and its root helper share: the operations, the XPC
        // contract and the service itself, kept here so tests can reach it.
        .target(
            name: "RootHelperKit",
            path: "Sources/RootHelperKit"
        ),
        // The optional launch daemon, packed into the app by
        // scripts/build-app.sh.
        .executableTarget(
            name: "SysDataHelper",
            dependencies: ["RootHelperKit"],
            path: "Sources/SysDataHelper"
        ),
        .executableTarget(
            name: "SysDataMenu",
            dependencies: ["WidgetSnapshot", "RootHelperKit"],
            path: "Sources/SysDataMenu",
            // The catalogue is the source the .lproj tables are generated
            // from, not a resource. Xcode's build system, which the universal
            // build uses, compiles it into the same files scripts/compile-
            // strings.sh already produced, and the two collide.
            exclude: ["Resources/Localizable.xcstrings"],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "SysDataMenuTests",
            dependencies: ["SysDataMenu", "RootHelperKit"],
            path: "Tests/SysDataMenuTests"
        ),
    ]
)
