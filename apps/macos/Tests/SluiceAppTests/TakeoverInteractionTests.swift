import SluiceMenuKit
import AppKit
import XCTest
@testable import SluiceApp

final class TakeoverInteractionTests: XCTestCase {
    @MainActor func testMenuTestControlKeepsItsMenuAndRefreshesStartAndCompletionOnce() {
        var testing = false, failed = false, refreshes = 0
        let view = MenuLatencyTestView(isTesting: { testing }, failure: { failed }, action: { testing = true })
        view.refreshResults = { refreshes += 1 }
        let menu = NSMenu()
        let item = NSMenuItem(); item.view = view; menu.addItem(item)
        view.button.performClick(nil)
        XCTAssertTrue(testing)
        XCTAssertFalse(view.button.isEnabled)
        XCTAssertTrue(view.button.title.contains("正在测试"))
        XCTAssertTrue(item.menu === menu)
        XCTAssertEqual(refreshes, 1, "Replace old values with the testing state immediately")
        testing = false; view.refresh(); view.refresh()
        XCTAssertEqual(refreshes, 2, "Refresh the completed result exactly once")
        XCTAssertTrue(view.button.title.contains("测试完成"))
        view.button.performClick(nil); testing = false; failed = true; view.refresh()
        XCTAssertTrue(view.button.title.contains("测试失败"))
    }

    func testColumnDraggingClampsAndPersistsIndependentlyOfViewportSize() {
        let original: [CGFloat] = [0.3, 0.3, 0.4]
        let moved = ColumnSizing.resize(original, divider: 0, delta: 10000, available: 600)
        XCTAssertEqual(moved.reduce(0, +), 1, accuracy: 0.001)
        XCTAssertEqual(moved[1], 0.1, accuracy: 0.001)
        XCTAssertEqual(moved[2], original[2])
        let saved = ColumnSizing.saving(moved, key: "Rule", in: Data())
        XCTAssertEqual(ColumnSizing.shares(in: saved, key: "Rule", fallback: original), moved)
        XCTAssertEqual(ColumnSizing.shares(in: saved, key: "Group", fallback: original), original)
    }

}
