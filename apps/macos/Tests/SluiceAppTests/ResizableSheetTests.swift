import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class ResizableSheetTests: XCTestCase {
    @MainActor func testNativeSheetCanGrowAndUpdatesPreserveUserSize() async throws {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 440), styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let minimum = NSSize(width: 480, height: 280)
        panel.contentView = NSHostingView(rootView: Text("Edit fixture").resizableSheet(width: 560, minHeight: 280))
        // SwiftUI attaches the resize observer on a later run-loop turn; a loaded CI machine
        // can take far longer than a fixed delay, so wait for it (up to 5 s).
        let deadline = Date().addingTimeInterval(5)
        while !panel.styleMask.contains(.resizable) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(panel.styleMask.contains(.resizable))
        XCTAssertEqual(panel.contentMinSize, minimum)
        XCTAssertGreaterThan(panel.contentMaxSize.width, 1600)
        XCTAssertGreaterThan(panel.contentMaxSize.height, 1000)
        for size in [NSSize(width: 1000, height: 800), NSSize(width: 600, height: 400)] {
            panel.setContentSize(size)
            let resized = panel.frame
            SheetResizeObserver.ResizeView.configure(panel, minimum: minimum)
            XCTAssertEqual(panel.frame, resized, "Editing a field must not reset the chosen window size")
        }
    }

    /// SwiftUI's `Settings` scene opens a window without `.resizable`; the settings view must add it.
    @MainActor func testSettingsWindowMakesItsWindowResizable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "SettingsResize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: SettingsWindow().environmentObject(core).defaultAppStorage(defaults))
        let deadline = Date().addingTimeInterval(5)
        while !window.styleMask.contains(.resizable) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertEqual(window.contentMinSize, NSSize(width: 860, height: 600))
        XCTAssertGreaterThan(window.contentMaxSize.width, 2000)
        XCTAssertGreaterThan(window.contentMaxSize.height, 2000)
    }

    @MainActor func testGroupEditorFitsLargeAndSmallSheetWithoutChangingMembers() {
        var group = StructuredConfig.Group()
        group.name = "Work"
        group.members = (1...80).map { "Node \($0)" }
        let original = group
        let controller = NSHostingController(rootView: GroupConfigSheet(group: group, isNew: false, policies: group.members) { _ in nil })
        let host = controller.view
        for size in [NSSize(width: 820, height: 680), NSSize(width: 1300, height: 900), NSSize(width: 720, height: 560)] {
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(controller.sizeThatFits(in: size).width, size.width)
            XCTAssertLessThanOrEqual(controller.sizeThatFits(in: size).height, size.height)
        }
        XCTAssertEqual(group, original)
    }
}
