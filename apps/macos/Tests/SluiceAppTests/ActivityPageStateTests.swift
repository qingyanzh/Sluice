import XCTest
@testable import SluiceApp

/// The activity page's leftovers (todo 25): the status band's failing rows change slowly, Esc
/// is the shared rule, and the page's state can be given instead of read live.
final class ActivityPageStateTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private typealias Target = ActivityFacts.FailingTarget

    private func target(_ host: String, _ count: Int = 2) -> Target { Target(host: host, count: count) }

    // MARK: Failing rows

    /// A host crossing the threshold of two back and forth keeps its row: the page below does
    /// not move every time it dips under.
    func testARowStaysWhileItsTargetDipsOutForLessThanAMinute() {
        var hold = ActivityFacts.FailingHold()
        XCTAssertEqual(hold.update([target("a.example")], now: t0).map(\.host), ["a.example"])
        XCTAssertEqual(hold.update([], now: t0.addingTimeInterval(1)).map(\.host), ["a.example"])
        XCTAssertEqual(hold.update([target("a.example", 3)], now: t0.addingTimeInterval(2)), [target("a.example", 3)],
                       "back again: the count is replaced in place")
        XCTAssertEqual(hold.update([], now: t0.addingTimeInterval(61)).map(\.host), ["a.example"])
        XCTAssertEqual(hold.update([], now: t0.addingTimeInterval(62)), [], "gone a full minute: the row goes")
    }

    /// Rows keep the order they came in; a busier newcomer does not push in above them.
    func testRowsKeepTheirOrderWhenCountsChange() {
        var hold = ActivityFacts.FailingHold()
        _ = hold.update([target("a.example", 2)], now: t0)
        let rows = hold.update([target("b.example", 9), target("a.example", 3)], now: t0.addingTimeInterval(1))
        XCTAssertEqual(rows.map(\.host), ["a.example", "b.example"])
        XCTAssertEqual(rows.map(\.count), [3, 9])
    }

    /// With every row taken a newcomer waits for a free one; it never replaces a row.
    func testANewcomerWaitsWhileTheRowsAreTaken() {
        var hold = ActivityFacts.FailingHold()
        _ = hold.update([target("a"), target("b"), target("c")], now: t0)
        XCTAssertEqual(hold.update([target("d", 9), target("b"), target("c")], now: t0.addingTimeInterval(1)).map(\.host), ["a", "b", "c"])
        XCTAssertEqual(hold.update([target("d", 9), target("b"), target("c")], now: t0.addingTimeInterval(62)).map(\.host), ["b", "c", "d"],
                       "a's row went after a minute; d takes the free row at the end")
    }

    /// Nothing fails while the core is stopped: the rows go at once.
    func testTheRowsGoAtOnceWhenTheCoreStops() {
        var hold = ActivityFacts.FailingHold()
        _ = hold.update([target("a")], now: t0)
        XCTAssertEqual(hold.update(nil, now: t0.addingTimeInterval(1)), [])
        XCTAssertEqual(hold.update([], now: t0.addingTimeInterval(2)), [], "a target cleared with the core does not come back")
    }

    // MARK: The page's state, given

    /// A prepared inspection carries the flow, the failing rows and the guard flag the page
    /// draws, from fixed inputs only.
    @MainActor func testAPreparedInspectionHoldsWhatThePageDraws() {
        let inspection = ActivityFixture.inspection()
        XCTAssertEqual(inspection.failing.map(\.host), ["api.example.com"])
        XCTAssertFalse(inspection.guarded, "no guard: the hint under the flow shows")
        let hk = inspection.model.exits.first { $0.id == "HK" }
        XCTAssertEqual(hk?.ip, "203.0.113.8", "the default exit's address is the input's, not a lookup's")
        XCTAssertTrue(hk?.isDefault ?? false)
        XCTAssertEqual(Set(inspection.model.apps.filter { $0.folded == 0 }.map(\.id)), ["com.apple.Safari", "com.openai.chat", "com.apple.Music"])
        // Built twice from the same inputs, the same picture.
        XCTAssertEqual(ActivityFixture.inspection().model, inspection.model)
    }

    /// The guard flag follows the flow's own read of the guards.
    @MainActor func testTheGuardFlagComesWithTheFlowsRead() {
        let guarded = ActivityFixture.inspection(guards: [ExitFlowModel.Guard(name: "chatgpt", policy: "AI")])
        XCTAssertTrue(guarded.guarded)
    }

    // MARK: Esc

    /// Esc is the page's only while the page can take it: the same rule as the table pages.
    func testEscIsTakenOnlyInItsOwnWindowWithNothingElseUsingIt() {
        XCTAssertTrue(EscapeKey.handles(keyCode: 53, active: true, sameWindow: true, sheetShown: false, editingText: false))
        XCTAssertFalse(EscapeKey.handles(keyCode: 36, active: true, sameWindow: true, sheetShown: false, editingText: false), "Return is not Esc")
        XCTAssertFalse(EscapeKey.handles(keyCode: 53, active: false, sameWindow: true, sheetShown: false, editingText: false), "nothing selected")
        XCTAssertFalse(EscapeKey.handles(keyCode: 53, active: true, sameWindow: false, sheetShown: false, editingText: false), "another window")
        XCTAssertFalse(EscapeKey.handles(keyCode: 53, active: true, sameWindow: true, sheetShown: true, editingText: false), "a sheet's Esc")
        XCTAssertFalse(EscapeKey.handles(keyCode: 53, active: true, sameWindow: true, sheetShown: false, editingText: true), "a text field's Esc")
    }
}
