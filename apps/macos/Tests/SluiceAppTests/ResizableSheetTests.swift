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
