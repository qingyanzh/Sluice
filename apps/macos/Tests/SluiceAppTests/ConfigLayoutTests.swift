import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class ConfigLayoutTests: XCTestCase {
    @MainActor func testLargeGroupConfigFitsNarrowAndWideEditorSizes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let members = (1...120).map { "@Source/Hong%20Kong%20\($0)" }
        let groups = (1...30).map { "Group \($0) = select, " + members.joined(separator: ", ") }
        let text = "[General]\n[Proxy Group]\n" + groups.joined(separator: "\n") + "\n[Rule]\nFINAL,DIRECT\n"
        let config = root.appendingPathComponent("base.conf")
        try text.write(to: config, atomically: true, encoding: .utf8)
        let suite = "ConfigLayout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let draft = ConfigDraft()
        draft.refresh(path: core.configPath, disk: text)
        draft.editorMode = "策略组"
        let hosting = NSHostingView(rootView: ConfigView(draft: draft).environmentObject(core))
        for size in [NSSize(width: 640, height: 540), NSSize(width: 1180, height: 820), NSSize(width: 2200, height: 1200), NSSize(width: 680, height: 560)] {
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(hosting.fittingSize.width, size.width, "Long members must not increase the minimum width")
            XCTAssertLessThanOrEqual(hosting.fittingSize.height, size.height, "Long members must not increase the minimum height")
        }
        XCTAssertEqual(draft.text, text, "Resizing must preserve the complete config")
        let preview = StructuredConfigEditors.memberPreview(members)
        XCTAssertTrue(preview.contains("Hong Kong 1"))
        XCTAssertTrue(preview.contains("另 117 个成员"))
        XCTAssertFalse(preview.contains("%20"))
    }
}
