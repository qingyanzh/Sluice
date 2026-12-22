// swift-tools-version:6.0
import PackageDescription
import Foundation

let package = Package(
    name: "SluiceApp",
    platforms: [.macOS("26.1")],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.6.4"),
    ],
    targets: [
        .target(name: "SluiceMenuIPC"),
        .target(name: "SluicePalette"),
        .target(name: "SluiceMenuKit", dependencies: ["SluiceMenuIPC", "SluicePalette"], path: "Sources/SluiceMenuKit"),
        .target(name: "SluiceHelperShared", path: "Sources/SluiceHelperShared"),
        .target(name: "SluiceCoreHash", path: "Sources/SluiceCoreHash"),
        .target(name: "SluiceCodexShared"),
        .target(name: "SluiceClaudeShared"),
        // The desktop widgets (WidgetKit extension, packaged as Contents/PlugIns/SluiceWidget.appex
        // by build-app.sh) and the snapshot the app writes for them.
        .target(name: "SluiceWidgetShared"),
        .executableTarget(name: "SluiceWidget", dependencies: ["SluiceWidgetShared", "SluicePalette"],
                          swiftSettings: [.unsafeFlags(["-application-extension"])],
                          // The extension's entry is NSExtensionMain, as Xcode links an app extension:
                          // without it `_EXExtension.bootstrap` traps and the gallery stays empty
                          // (checked in the test VM).
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-application_extension", "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
        // The status item in a menu-bar-only process (SluiceMenuKit/MenuBridgeProtocol.swift).
        .executableTarget(name: "SluiceMenuBar", dependencies: ["SluiceMenuKit"], path: "Sources/SluiceMenuBar"),
        .executableTarget(name: "SluiceClaudeExtension", dependencies: ["SluiceClaudeShared"]),
        .executableTarget(name: "SluiceCodexExtension", dependencies: ["SluiceCodexShared"]),
        // Test-only helpers shared by the test targets (Tests/SluiceTestSupport).
        .target(name: "SluiceTestSupport", path: "Tests/SluiceTestSupport"),
        .testTarget(name: "SluiceCodexExtensionTests", dependencies: ["SluiceCodexExtension", "SluiceCodexShared", "SluiceTestSupport"]),
        .executableTarget(
            name: "SluiceApp",
            dependencies: ["SluiceMenuKit", "SluicePalette", "SluiceHelperShared", "SluiceCodexShared", "SluiceClaudeShared", "SluiceWidgetShared", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/SluiceApp",
            // build-app.sh embeds Sparkle.framework in Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        // Privileged launchd daemon that runs the core as root for enhanced mode (docs/architecture.md section 8).
        .executableTarget(name: "SluiceHelper", dependencies: ["SluiceHelperShared", "SluiceCoreHash"], path: "Sources/SluiceHelper"),
        .testTarget(name: "SluiceHelperTests", dependencies: ["SluiceHelper"]),
        .testTarget(name: "SluiceAppTests", dependencies: ["SluiceApp", "SluiceMenuKit", "SluicePalette", "SluiceClaudeExtension", "SluiceClaudeShared", "SluiceTestSupport"], exclude: ["Fixtures", "Snapshots"]),
    ] + (ProcessInfo.processInfo.environment["SLUICE_BUILD_EXTENSION"] == "1" ? [
        .executableTarget(name: "SluiceTunnel", dependencies: ["SluiceHelperShared"], path: "Sources/SluiceTunnel",
            linkerSettings: [.unsafeFlags(["-L", ProcessInfo.processInfo.environment["SLUICE_CORE_LIB_DIR"] ?? "../../target/release", "-lsluice", "-framework", "Security", "-framework", "SystemConfiguration", "-framework", "CoreFoundation", "-framework", "NetworkExtension"])])
    ] : [])
)
