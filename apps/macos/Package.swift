// swift-tools-version:5.10
import PackageDescription
import Foundation

let package = Package(
    name: "SluiceApp",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.6.4"),
    ],
    targets: [
        .target(name: "SluiceMenuIPC"),
        .target(name: "SluiceMenuKit", dependencies: ["SluiceMenuIPC"], path: "Sources/SluiceMenuKit"),
        .target(name: "SluiceHelperShared", path: "Sources/SluiceHelperShared"),
        .target(name: "SluiceCoreHash", path: "Sources/SluiceCoreHash"),
        .target(name: "SluiceCodexShared"),
        .target(name: "SluiceClaudeShared"),
        // The status item in a menu-bar-only process (SluiceMenuKit/MenuBridgeProtocol.swift).
        .executableTarget(name: "SluiceMenuBar", dependencies: ["SluiceMenuKit"], path: "Sources/SluiceMenuBar",
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "14.0", "-Xlinker", "26.0"])]),
        .executableTarget(name: "SluiceClaudeExtension", dependencies: ["SluiceClaudeShared"]),
        .executableTarget(name: "SluiceCodexExtension", dependencies: ["SluiceCodexShared"]),
        // Test-only helpers shared by the test targets (Tests/SluiceTestSupport).
        .target(name: "SluiceTestSupport", path: "Tests/SluiceTestSupport"),
        .testTarget(name: "SluiceCodexExtensionTests", dependencies: ["SluiceCodexExtension", "SluiceCodexShared", "SluiceTestSupport"]),
        .executableTarget(
            name: "SluiceApp",
            dependencies: ["SluiceMenuKit", "SluiceHelperShared", "SluiceCodexShared", "SluiceClaudeShared", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/SluiceApp",
            // build-app.sh embeds Sparkle.framework in Contents/Frameworks.
            // Record the macOS 26 SDK as the build SDK (deployment stays 14): apps that report an
            // older SDK run in the compatibility appearance and get no system Liquid Glass.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                                           "-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "14.0", "-Xlinker", "26.0"])]
        ),
        // Privileged launchd daemon that runs the core as root for enhanced mode (docs/architecture.md section 8).
        .executableTarget(name: "SluiceHelper", dependencies: ["SluiceHelperShared", "SluiceCoreHash"], path: "Sources/SluiceHelper"),
        .testTarget(name: "SluiceHelperTests", dependencies: ["SluiceHelper"]),
        .testTarget(name: "SluiceAppTests", dependencies: ["SluiceApp", "SluiceMenuKit", "SluiceClaudeExtension", "SluiceClaudeShared", "SluiceTestSupport"], resources: [.copy("Fixtures")]),
    ] + (ProcessInfo.processInfo.environment["SLUICE_BUILD_EXTENSION"] == "1" ? [
        .executableTarget(name: "SluiceTunnel", dependencies: ["SluiceHelperShared"], path: "Sources/SluiceTunnel",
            linkerSettings: [.unsafeFlags(["-L", ProcessInfo.processInfo.environment["SLUICE_CORE_LIB_DIR"] ?? "../../target/release", "-lsluice", "-framework", "Security", "-framework", "SystemConfiguration", "-framework", "CoreFoundation", "-framework", "NetworkExtension"])])
    ] : [])
)
