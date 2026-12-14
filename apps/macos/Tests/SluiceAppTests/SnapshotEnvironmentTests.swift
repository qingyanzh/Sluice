import AppKit
import XCTest
@testable import SluiceApp

final class SnapshotEnvironmentTests: XCTestCase {
    /// Every app window sets `.tint(DS.accent)` at its root, and the system tints glass buttons
    /// with an inherited tint. A fixture hosted without it showed clear buttons where the app
    /// drew accent ones (2026-12-03), so every snapshot root carries the app's root tint.
    func testFixtureRootsCarryTheAppTint() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        var found: [String] = []
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" && file.lastPathComponent.hasSuffix("SnapshotTests.swift") {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where line.contains("SnapshotBaseline.still") && line.contains(".foregroundStyle(DS.ink)") {
                if !line.contains(".tint(DS.accent)") { found.append("\(file.lastPathComponent):\(number + 1)") }
            }
        }
        XCTAssertEqual(found, [], "host fixtures with the app's root .tint(DS.accent)")
    }

    @MainActor func testAnEarlierLegacyScrollViewDoesNotChangeTheFixtureLayout() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .legacy
        scroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        let previous = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        let restore = SnapshotBaseline.prepare()
        SnapshotBaseline.settle(scroll, fixture: "legacy-scroll-view")
        XCTAssertEqual(scroll.scrollerStyle, .overlay)
        XCTAssertEqual(scroll.contentSize.width, 300, "a legacy scrollbar must not take 17 pt from the rule editor")
        restore()
        XCTAssertEqual(UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary, previous as NSDictionary)
    }
}
