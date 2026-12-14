import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// Renders the dialogs not covered by `PageSnapshotTests` (the rule list editor and the library
/// removal review) and compares them with their baselines (`SnapshotBaseline`).
final class DialogSnapshotTests: XCTestCase {
    @MainActor func testDialogSnapshots() throws {
        guard SnapshotBaseline.active else { return }
        if try SnapshotBaseline.runIsolated("DialogSnapshotTests/testDialogSnapshots", in: Self.self) { return }
        let restore = SnapshotBaseline.prepare()
        defer { restore() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try "[General]\n[Proxy Group]\nProxy = select, DIRECT\n[Rule]\nDOMAIN,localhost,DIRECT\nDOMAIN-SUFFIX,local,DIRECT\nDOMAIN-SUFFIX,lan,DIRECT\nFINAL,Proxy\n"
            .write(to: config, atomically: true, encoding: .utf8)
        let suite = "DialogSnapshots.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let removal = LibraryRemoval(item: .subscription("测试"), impacts: [
            NodeLibrary.Impact(profile: "测试", scope: true),
            NodeLibrary.Impact(profile: "工作", groups: ["香港", "自动"], emptied: ["香港"]),
        ])
        let sheets: [(String, AnyView)] = [
            ("local-rules", AnyView(LocalRulesSheet())),
            ("library-removal", AnyView(LibraryRemovalSheet(removal: removal, removed: {}))),
        ]
        for dark in [false, true] {
            NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for (name, sheet) in sheets {
                let host = NSHostingView(rootView: sheet.environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "zh_Hans_CN")).environment(\.colorScheme, dark ? .dark : .light).tint(DS.accent).background(DS.sheet).transaction(SnapshotBaseline.still))
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                SnapshotBaseline.settle(host, fixture: "\(name)\(dark ? "-dark" : "")")
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try SnapshotBaseline.check(bitmap, name: "dialog-\(name)\(dark ? "-dark" : "")")
                window.contentView = nil
            }
        }
    }
}
