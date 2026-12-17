import SluiceMenuKit
import AppKit
import XCTest
@testable import SluiceApp

final class MenuLatencyControlTests: XCTestCase {
    /// F2 lines its title up with the system rows by measuring them once the menu is on screen
    /// (checked in the VM); off screen it keeps its own inset and the system's row height.
    @MainActor func testTestControlHasTheSystemRowHeightAndHoverSelection() throws {
        let control = MenuLatencyTestView(isTesting: { false }, failure: { false }, action: {})
        XCTAssertNil(control.measuredTitleInset)
        XCTAssertEqual(control.frame.height, MenuColumnView.rowHeight)
        control.alignWithSystemRows()
        XCTAssertNil(control.measuredTitleInset, "nothing to measure without a menu window")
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
        XCTAssertEqual(control.button.title, "测试失败 · 点按重试")
        XCTAssertTrue(control.button.isEnabled)
    }

    /// The helper's row (user, 12-17: 点击延迟测试后会直接显示测试完成，然后才开始测试): its click
    /// reaches the app a moment later, so the owner is not yet testing when the row refreshes. A
    /// click is not a test that ran; 测试完成 comes from the owner.
    @MainActor func testAClickAloneNeverReadsFinished() {
        var testing = false, finished = false
        let helperRow = MenuLatencyTestView(isTesting: { testing }, failure: { false }, finished: { finished }) {}
        helperRow.runTest()
        XCTAssertEqual(helperRow.button.title, "测试延迟", "the app has not started the test yet")
        testing = true; helperRow.refresh()
        XCTAssertTrue(helperRow.button.title.contains("正在测试"))
        testing = false; helperRow.refresh()
        XCTAssertEqual(helperRow.button.title, "测试延迟", "ended, but the owner has not said it finished")
        finished = true; helperRow.refresh()
        XCTAssertEqual(helperRow.button.title, "测试完成 · 重新测试")

        // The app's own row: an action the core declines (no test starts) is not a finished test.
        let declined = MenuLatencyTestView(isTesting: { false }, failure: { false }) {}
        declined.runTest()
        XCTAssertEqual(declined.button.title, "测试延迟")
        XCTAssertFalse(declined.finishedNow)
    }

}
