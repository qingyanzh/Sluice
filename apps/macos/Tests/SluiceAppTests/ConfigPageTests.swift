import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The 配置 page: its overview is of the profile in use, and its text can be searched.
@MainActor final class ConfigPageTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = "ConfigPageTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: folder)
    }

    private func window(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: 900, height: 600))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }
    private func turn() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }

    /// A profile made on the page comes into use while the page shows: its own rules are counted,
    /// not the last one's, and unsaved text of the last one is kept for it.
    func testTheOverviewFollowsTheProfileInUse() throws {
        let many = "[Rule]\nDOMAIN,a.example,DIRECT\nDOMAIN,b.example,DIRECT\nFINAL,DIRECT\n", blank = "[Rule]\nFINAL,DIRECT\n"
        try many.write(to: folder.appendingPathComponent("many.conf"), atomically: true, encoding: .utf8)
        try blank.write(to: folder.appendingPathComponent("blank.conf"), atomically: true, encoding: .utf8)
        let core = Core(defaults: defaults, profilesDirectory: folder, discoverExisting: false)
        core.configPath = folder.appendingPathComponent("many.conf").path
        let draft = ConfigDraft()
        let window = window(ConfigView(draft: draft).environment(core).defaultAppStorage(defaults))
        defer { window.contentView = nil }
        turn()
        XCTAssertEqual(draft.saved, many)
        core.configPath = folder.appendingPathComponent("blank.conf").path
        turn()
        XCTAssertEqual(draft.saved, blank)
        // Written by an undo, say.
        try many.write(toFile: core.configPath, atomically: true, encoding: .utf8)
        core.configRevision += 1
        turn()
        XCTAssertEqual(draft.saved, many)
    }

    /// ⌘F in the text opens its find bar; ⌘G and ⇧⌘G go through what it found.
    func testTheTextHasItsOwnFind() throws {
        let window = window(ConfigEditor(text: .constant("[Rule]\nFINAL,DIRECT\n")))
        defer { window.contentView = nil }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? { view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first }
        func key(_ character: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                           context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code))
        }
        let view = try XCTUnwrap(find(NSTextView.self, in: window.contentView!))
        XCTAssertFalse(window.performKeyEquivalent(with: try key("f", 3)), "not in the text: the page's search has it")
        XCTAssertTrue(window.makeFirstResponder(view))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("f", 3)))
        XCTAssertTrue(view.enclosingScrollView?.isFindBarVisible == true)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("g", 5)))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("g", 5, [.command, .shift])))
        // 编辑 → 查找 chosen with the mouse, too.
        view.enclosingScrollView?.isFindBarVisible = false
        XCTAssertTrue(window.makeFirstResponder(view))
        XCTAssertTrue(SourceTextView.find(in: window))
        XCTAssertTrue(view.enclosingScrollView?.isFindBarVisible == true)
    }
}
