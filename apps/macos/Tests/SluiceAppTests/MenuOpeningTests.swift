import SluiceMenuKit
import AppKit
import XCTest
@testable import SluiceApp

/// The status menu opens in the helper from the copy sent ahead (`prefetch`); opening must not
/// rebuild it (user, 12-17: the text moved after the menu appeared, the helper having replaced
/// the whole open menu with a rebuilt one), and a click on that copy must reach its row.
final class MenuOpeningTests: XCTestCase {
    @MainActor private func statusItem() throws -> (MenuBarStatusItem, Core, () -> Void) {
        let suite = "MenuOpening.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: ApplicationVisibility.menuBarKey)   // no status item of the test's own
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        let item = MenuBarStatusItem(core: core) { _ in }
        return (item, core, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        })
    }

    /// Fails on the old code: opening rebuilt the menu, so the generation changed and the helper
    /// threw away the rows it was showing.
    @MainActor func testOpeningSendsBackTheRowsTheHelperIsShowing() throws {
        let (item, _, cleanup) = try statusItem()
        defer { cleanup() }
        let ahead = try XCTUnwrap(item.buildPrefetch())
        XCTAssertNil(item.buildPrefetch(), "an unchanged closed menu is not sent again")
        let rowsAhead = item.menu.items
        let opened = try XCTUnwrap(item.helperMenuWillOpen())
        XCTAssertTrue(zip(item.menu.items, rowsAhead).allSatisfy { $0 === $1 } && item.menu.items.count == rowsAhead.count,
                      "opening rebuilt the menu")
        XCTAssertEqual(opened.generation, ahead.generation)
        XCTAssertTrue(opened.sameShape(as: ahead), "the helper updates in place, it does not rebuild")
        XCTAssertEqual(opened.rows, ahead.rows)
        item.helperMenuDidClose()
    }

    /// A rebuilt menu with the same rows keeps its generation, so a click made on the copy the
    /// helper showed runs the rebuilt row's action instead of being dropped.
    @MainActor func testAClickOnTheShownCopyReachesTheRebuiltRow() {
        let menu = NSMenu()
        var oldCalls = 0, newCalls = 0
        menu.addItem(MenuBarAction(title: "Safari") { oldCalls += 1 })
        menu.addItem(MenuBarAction(title: "退出") {})
        var serializer = MenuSerializer()
        let shown = serializer.document(menu)
        menu.removeAllItems()
        menu.addItem(MenuBarAction(title: "Safari") { newCalls += 1 })
        menu.addItem(MenuBarAction(title: "退出") {})
        let rebuilt = serializer.document(menu)
        XCTAssertEqual(rebuilt.generation, shown.generation)
        serializer.perform(shown.rows[0].id, generation: shown.generation)
        XCTAssertEqual(newCalls, 1)
        XCTAssertEqual(oldCalls, 0)
        // A different process in that place is a different row: a new generation.
        menu.removeAllItems()
        menu.addItem(MenuBarAction(title: "Chrome") {})
        menu.addItem(MenuBarAction(title: "退出") {})
        XCTAssertNotEqual(serializer.document(menu).generation, shown.generation)
    }

    /// The test row of a menu kept between openings: a test that ended in an earlier opening does
    /// not show 测试完成 the next time (user, 12-17: it flashed).
    @MainActor func testAFinishedTestIsNotTheNextOpeningsResult() {
        var testing = false
        let control = MenuLatencyTestView(isTesting: { testing }, failure: { false }) { testing = true }
        control.runTest()
        testing = false
        control.refresh()
        XCTAssertTrue(control.finishedNow)
        control.resetForOpening()
        XCTAssertFalse(control.finishedNow)
        control.refresh()
        XCTAssertEqual(control.button.title, MenuLatencyTestView.title(testing: false, progress: nil, failed: false, finished: false))
        // A test still running when the menu opens again is still this opening's.
        testing = true
        control.resetForOpening()
        testing = false
        XCTAssertTrue(control.finishedNow)
    }
}
