import SluiceMenuKit
import AppKit
import XCTest
@testable import SluiceApp

final class MenuLatencyControlTests: XCTestCase {
    @MainActor func testTestControlMatchesNodeTextColumnAndHasHoverSelection() throws {
        let menu = NSMenu()
        let item = NSMenuItem(title: "HK", action: nil, keyEquivalent: "")
        item.image = NSImage(size: NSSize(width: 12, height: 12))
        menu.addItem(item)
        MenuBarStatusItem.alignRightColumn(of: menu, [.init(item: item, name: "HK", detail: "100 ms")])
        let row = try XCTUnwrap(item.view as? MenuColumnView)
        let control = MenuLatencyTestView(isTesting: { false }, failure: { false }, action: {})
        XCTAssertEqual(control.titleLeadingInset, row.nameRect.minX)
        XCTAssertEqual(control.frame.height, MenuColumnView.policyRowHeight)
        control.setHovered(true)
        XCTAssertTrue(control.hovered)
        XCTAssertFalse(try XCTUnwrap(control.subviews.first as? NSVisualEffectView).isHidden)
        control.setHovered(false)
        XCTAssertTrue(try XCTUnwrap(control.subviews.first as? NSVisualEffectView).isHidden)
    }

    @MainActor func testClickKeepsMenuOpenShowsProgressAndRefreshesEvenWhenValuesStayEqual() {
        let menu = NSMenu()
        let item = NSMenuItem(title: "测试延迟", action: nil, keyEquivalent: "")
        var testing = false, calls = 0, refreshes = 0
        let control = MenuLatencyTestView(isTesting: { testing }, failure: { false }) { calls += 1; testing = true }
        control.refreshResults = { refreshes += 1 }
        item.view = control; menu.addItem(item)
        control.button.performClick(nil)
        XCTAssertEqual(calls, 1)
        XCTAssertFalse(control.button.isEnabled)
        XCTAssertTrue(control.button.title.contains("正在测试"))
        XCTAssertEqual(refreshes, 1)
        control.runTest(); XCTAssertEqual(calls, 1, "Busy clicks cannot enqueue duplicate probes")
        testing = false; control.refresh(); control.refresh()
        XCTAssertEqual(refreshes, 2, "Always refresh on completion, even if milliseconds are unchanged")
        XCTAssertTrue(control.button.isEnabled)
        XCTAssertTrue(control.button.title.contains("测试完成"))
        XCTAssertTrue(item.menu === menu)
        control.button.performClick(nil)
        XCTAssertEqual(calls, 2, "Each retry must execute a new test")
    }

    @MainActor func testRejectedOrFastFailedActionIsVisibleWithoutWaitingForTimer() {
        var failed = false
        let control = MenuLatencyTestView(isTesting: { false }, failure: { failed }) { failed = true }
        control.runTest()
        XCTAssertEqual(control.button.title, "测试失败 · 点击重试")
        XCTAssertTrue(control.button.isEnabled)
    }
}
