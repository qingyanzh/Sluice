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
        let dialog = CGSize(width: 900, height: 640), editor = CGSize(width: 1040, height: 700)
        let sheets: [(String, CGSize, AnyView)] = [
            ("local-rules", dialog, AnyView(LocalRulesSheet())),
            ("library-removal", dialog, AnyView(LibraryRemovalSheet(removal: removal, removed: {}))),
            ("script-result", editor, AnyView(try ScriptEditorFixture.tried(in: root))),
            ("script-result-narrow", CGSize(width: 820, height: 560), AnyView(try ScriptEditorFixture.tried(in: root))),
            ("script-error", editor, AnyView(try ScriptEditorFixture.broken(in: root))),
            ("script-runs", editor, AnyView(try ScriptEditorFixture.runs(in: root))),
            ("script-new", editor, AnyView(ScriptEditorFixture.new(in: root))),
            ("scripts-page", CGSize(width: 820, height: 420), AnyView(ScriptsView().environment(try ScriptEditorFixture.core(in: root)))),
            ("scripts-inspector", CGSize(width: 340, height: 900), AnyView(ScriptsInspectorPane(model: try ScriptEditorFixture.inspection()))),
        ]
        // English is longer: the editor's fields and its footer must hold it.
        try EnglishFixture.run {
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
            let host = NSHostingView(rootView: try ScriptEditorFixture.tried(in: root).environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "en_US")).environment(\.colorScheme, .light).tint(DS.accent).background(DS.sheet).transaction(SnapshotBaseline.still))
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 820, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            SnapshotBaseline.settle(host, fixture: "script-english")
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try SnapshotBaseline.check(bitmap, name: "dialog-script-english")
            window.contentView = nil
        }
        for dark in [false, true] {
            NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for (name, size, sheet) in sheets {
                let host = NSHostingView(rootView: sheet.environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "zh_Hans_CN")).environment(\.colorScheme, dark ? .dark : .light).tint(DS.accent).background(DS.sheet).transaction(SnapshotBaseline.still))
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height), styleMask: [.titled], backing: .buffered, defer: false)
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
