// swift-tools-version:6.2
// A standalone experiment (docs/design-notes.md, "侧栏底层改用系统 List 的实验"): not part of
// the Sluice targets, no core, no network.
import PackageDescription

let package = Package(
    name: "SidebarList",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "SidebarList", swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
