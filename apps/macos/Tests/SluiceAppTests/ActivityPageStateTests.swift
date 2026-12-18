import XCTest
import SwiftUI
@testable import SluiceApp

/// The activity page's leftovers (todo 25): the status band's failing rows change slowly, Esc
/// is the shared rule, and the page's state can be given instead of read live.
@MainActor final class ActivityPageStateTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private typealias Target = ActivityFacts.FailingTarget

    private func target(_ host: String, _ count: Int = 2) -> Target { Target(host: host, count: count) }

    // MARK: Failing rows

    private func hosts(_ shown: ActivityFacts.FailingHold.Shown) -> [String] { shown.rows.map(\.host) }

    /// A host crossing the threshold of two back and forth keeps its row: the page below does
    /// not move every time it dips under. Held, it reads as recent (not live).
    func testARowStaysWhileItsTargetDipsOutForLessThanAMinute() {
        var hold = ActivityFacts.FailingHold()
        XCTAssertEqual(hosts(hold.update([target("a.example")], uptime: 0)), ["a.example"])
        let dipped = hold.update([], uptime: 1)
        XCTAssertEqual(hosts(dipped), ["a.example"])
        XCTAssertEqual(dipped.rows.map(\.live), [false], "held, not failing now")
        XCTAssertEqual(hold.update([target("a.example", 3)], uptime: 2).rows, [.init(target: target("a.example", 3), live: true)],
                       "back again: the count is replaced in place, live again")
        XCTAssertEqual(hosts(hold.update([], uptime: 61)), ["a.example"])
        XCTAssertEqual(hold.update([], uptime: 62).rows, [], "gone a full minute: the row goes")
    }

    /// Rows keep the order they came in; a busier newcomer does not push in above them.
    func testRowsKeepTheirOrderWhenCountsChange() {
        var hold = ActivityFacts.FailingHold()
        _ = hold.update([target("a.example", 2)], uptime: 0)
        let rows = hold.update([target("b.example", 9), target("a.example", 3)], uptime: 1).rows
        XCTAssertEqual(rows.map(\.host), ["a.example", "b.example"])
        XCTAssertEqual(rows.map(\.target.count), [3, 9])
    }

    /// With every row taken a newcomer waits for a free one; it never replaces a row.
    func testANewcomerWaitsWhileTheRowsAreTaken() {
        var hold = ActivityFacts.FailingHold()
        _ = hold.update([target("a"), target("b"), target("c")], uptime: 0)
        XCTAssertEqual(hosts(hold.update([target("d", 9), target("b"), target("c")], uptime: 1)), ["a", "b", "c"])
        XCTAssertEqual(hosts(hold.update([target("d", 9), target("b"), target("c")], uptime: 62)), ["b", "c", "d"],
                       "a's row went after a minute; d takes the free row at the end")
    }

    /// A busy host waiting behind three quieter rows is counted on the line under them, not
    /// hidden (review 12-14: 50 failures behind three hosts with two). The line is held like a
    /// row, so it does not come and go each second either.
    func testTargetsWaitingBehindTheRowsAreCountedOnOneLine() {
        var hold = ActivityFacts.FailingHold()
        XCTAssertEqual(hold.update([target("a"), target("b"), target("c")], uptime: 0).more, 0, "no one waiting: no line")
        let busy = hold.update([target("d", 50), target("e", 4), target("a"), target("b"), target("c")], uptime: 1)
        XCTAssertEqual(hosts(busy), ["a", "b", "c"])
        XCTAssertEqual(busy.more, 2)
        XCTAssertFalse(busy.isEmpty)
        XCTAssertEqual(hold.update([target("a"), target("b"), target("c")], uptime: 2).more, 2, "held: the line stays put")
        XCTAssertEqual(hold.update([target("a"), target("b"), target("c")], uptime: 61).more, 0, "none waiting for a minute: the line goes")
    }

    /// Nothing fails while the core is stopped: the rows go at once.
    func testTheRowsGoAtOnceWhenTheCoreStops() {
        var hold = ActivityFacts.FailingHold()
        _ = hold.update([target("a")], uptime: 0)
        XCTAssertEqual(hold.update(nil, uptime: 1), .init())
        XCTAssertEqual(hold.update([], uptime: 2), .init(), "a target cleared with the core does not come back")
    }

    /// The hold is timed on the monotonic clock the inspection is given: the wall clock set back
    /// an hour does not keep a row, and the clock's own minute does let it go.
    @MainActor func testTheHoldIsTimedOnTheMonotonicClock() {
        var clock: TimeInterval = 100
        let inspection = ActivityInspection(guarded: false)
        inspection.uptime = { clock }
        let input = ExitFlowTracker.Input(now: t0, measuredAt: t0, connections: [], guards: [],
                                          defaultNode: nil, defaultIP: nil, defaultGroup: nil, names: [:])
        inspection.update(input, failing: [target("a")], animated: false)
        var earlier = input
        earlier.now = t0.addingTimeInterval(-3600)
        clock = 130
        inspection.update(earlier, failing: [], animated: false)
        XCTAssertEqual(inspection.failing.rows.map(\.host), ["a"], "30 s on the clock: still held")
        clock = 161
        inspection.update(earlier, failing: [], animated: false)
        XCTAssertEqual(inspection.failing, .init(), "a minute on the clock: gone, whatever the wall clock says")
    }

    /// A stop, start or restart of the core clears the rows at once, without waiting for the
    /// next read (`ActivityView` calls this on every change of the core's state).
    @MainActor func testACoreStateChangeClearsTheRowsAtOnce() {
        let inspection = ActivityFixture.inspection()
        XCTAssertFalse(inspection.failing.isEmpty)
        inspection.coreStateChanged()
        XCTAssertEqual(inspection.failing, .init())
    }

    // MARK: The page's state, given

    /// A prepared inspection carries the flow, the failing rows and the guard flag the page
    /// draws, from fixed inputs only.
    @MainActor func testAPreparedInspectionHoldsWhatThePageDraws() {
        let inspection = ActivityFixture.inspection()
        XCTAssertEqual(inspection.failing.rows.map(\.host), ["api.example.com"])
        XCTAssertEqual(inspection.guarded, false, "no guard: the hint under the flow shows")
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
        XCTAssertEqual(guarded.guarded, true)
    }

    /// Before the first read the guard flag is unknown and the hint stays hidden (it flashed on
    /// a page with a guard); seeded from the guard's state it is known at once.
    @MainActor func testTheGuardFlagIsUnknownUntilReadOrSeeded() {
        XCTAssertNil(ActivityInspection().guarded)
        XCTAssertEqual(ActivityInspection(guarded: true).guarded, true)
    }

    // MARK: Emphasis

    /// Esc (or the inspector) clears the selection while the pointer still rests where it
    /// clicked: the pointer's mark goes with it, so nothing stays faded (VM round 19).
    func testClearingTheSelectionLeavesNothingEmphasised() {
        var emphasis = ExitFlowEmphasis()
        emphasis.pointer(.app("curl"), inside: true)
        XCTAssertEqual(emphasis.focus(selected: .app("curl")), .app("curl"))
        emphasis.reset()
        XCTAssertNil(emphasis.focus(selected: nil), "selection gone: nothing in focus, nothing faded")
    }

    /// Moving between rows: the next row's enter may come before the last row's leave.
    func testTheNextRowsEnterIsNotUndoneByTheLastRowsLeave() {
        var emphasis = ExitFlowEmphasis()
        emphasis.pointer(.app("a"), inside: true)
        emphasis.pointer(.exit("US"), inside: true)
        emphasis.pointer(.app("a"), inside: false)
        XCTAssertEqual(emphasis.focus(selected: nil), .exit("US"))
        emphasis.pointer(.exit("US"), inside: false)
        XCTAssertEqual(emphasis.focus(selected: .exit("HK")), .exit("HK"), "with the pointer gone, the selection")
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

    /// A page's Esc is armed only while something is selected, the page is the one showing
    /// (a kept-alive page stays in the window while hidden) and no overlay is up.
    func testEscIsArmedOnlyOnTheShownPageWithNoOverlay() {
        XCTAssertTrue(EscapeKey.armed(selected: true, pageActive: true, overlayShown: false))
        XCTAssertFalse(EscapeKey.armed(selected: false, pageActive: true, overlayShown: false), "nothing selected")
        XCTAssertFalse(EscapeKey.armed(selected: true, pageActive: false, overlayShown: false), "a hidden page")
        XCTAssertFalse(EscapeKey.armed(selected: true, pageActive: true, overlayShown: true), "the command palette is up")
    }

    /// The modifier reads both from the environment: a hidden page's monitor and one under the
    /// palette are not active.
    @MainActor func testTheModifierReadsThePageAndOverlayFromTheEnvironment() throws {
        func monitor(pageActive: Bool, overlayShown: Bool) throws -> EscapeKey.Monitor {
            let host = NSHostingView(rootView: Color.clear.frame(width: 40, height: 40)
                .escapeClearsSelection(true) {}
                .environment(\.pageActive, pageActive).environment(\.overlayShown, overlayShown))
            host.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
            host.layoutSubtreeIfNeeded()
            func find(_ view: NSView) -> EscapeKey.Monitor? {
                if let monitor = view as? EscapeKey.Monitor { return monitor }
                for child in view.subviews { if let found = find(child) { return found } }
                return nil
            }
            return try XCTUnwrap(find(host))
        }
        XCTAssertTrue(try monitor(pageActive: true, overlayShown: false).active)
        XCTAssertFalse(try monitor(pageActive: false, overlayShown: false).active)
        XCTAssertFalse(try monitor(pageActive: true, overlayShown: true).active)
    }
}
