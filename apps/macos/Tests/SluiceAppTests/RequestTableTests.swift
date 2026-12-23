import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class RequestTableTests: XCTestCase {
    private func connection(_ id: Int, down: Int = 1) throws -> Connection {
        let json = #"{"id":\#(id),"time_ms":1794760469000,"network":"tcp","target":"a.test:443","policy":"P","rule":"FINAL","outbound":"HK","down":\#(down)}"#
        return try JSONDecoder().decode(Connection.self, from: Data(json.utf8))
    }

    /// `Table` keeps old data arrays per row, so unchanged rows must be the same objects:
    /// otherwise each kept array holds its own copy of every row.
    @MainActor func testUnchangedRowsAreTheSameObjects() throws {
        let rows = DashboardRows()
        let first = try [connection(2), connection(1)]
        let before = rows.recent(first)
        var next = first
        next[0] = try connection(2, down: 9)
        next.insert(try connection(3), at: 0)
        let after = rows.recent(next)
        XCTAssertEqual(after.map(\.id), ["recent:3", "recent:2", "recent:1"])
        XCTAssertTrue(after[2] === before[1], "an unchanged row is reused")
        XCTAssertFalse(after[1] === before[0], "a changed row is rebuilt")
        XCTAssertEqual(after[1].down, 9)
        XCTAssertTrue(rows.recent(next)[0] === after[0])
    }

    private let columns = TableColumnFit(columns: [
        .init(id: "a", ideal: 100), .init(id: "b", ideal: 200), .init(id: "c", ideal: 60, hide: 2), .init(id: "d", ideal: 60, hide: 1),
    ])

    /// Narrow windows hide the least important columns first; people's own choices from the header
    /// menu win over the fit.
    func testColumnsHideByPriorityAndPeopleChoicesWin() {
        let all = { (_: String) in Visibility.automatic }
        let full = TableColumnFit.margins + 420 + 4 * TableColumnFit.spacing
        XCTAssertEqual(columns.hidden(width: full, visibility: all), [])
        XCTAssertEqual(columns.hidden(width: full - 1, visibility: all), ["d"])
        XCTAssertEqual(columns.hidden(width: 300, visibility: all), ["c", "d"])
        XCTAssertEqual(columns.hidden(width: 300) { $0 == "d" ? .visible : .automatic }, ["c"], "a column shown by name stays")
        XCTAssertEqual(columns.hidden(width: full - 1) { $0 == "b" ? .hidden : .automatic }, [], "a column people hid makes room")
    }

    /// Widths recorded at another table width are dropped when the table is built again, so it fills.
    func testWidthsRecordedAtAnotherWidthAreStale() {
        XCTAssertFalse(FittedColumns<DashboardRequest>.isStale(recordedAt: 860, width: 860))
        XCTAssertFalse(FittedColumns<DashboardRequest>.isStale(recordedAt: 860, width: 845), "a scroller's width does not rebuild the table")
        XCTAssertTrue(FittedColumns<DashboardRequest>.isStale(recordedAt: 460, width: 860))
        XCTAssertTrue(FittedColumns<DashboardRequest>.isStale(recordedAt: 0, width: 860), "unknown counts as stale")
    }

    func testRequestsFitBesideTheInspectorAtTheMinimumPanelWidth() {
        let width: CGFloat = 680 - DS.panelInspectorWidth
        let fit = DashboardRequestsView.columns
        let hidden = fit.hidden(width: width) { _ in .automatic }
        let shown = fit.columns.filter { !hidden.contains($0.id) }
        XCTAssertEqual(shown.map(\.id), ["time", "client", "url"])
        // The address then takes what is left, no less than its minimum.
        XCTAssertLessThanOrEqual(shown.reduce(TableColumnFit.margins) { $0 + ($1.id == "url" ? NativeRequestTable.minimum["url"]! : $1.ideal) + TableColumnFit.spacing }, width,
                                 "the required columns must leave room for an always-visible scroller")
    }

    /// The address has room for a host and a path's end before any column that can give way shows,
    /// and in English no title of a column shown is wider than the column.
    @MainActor func testTheAddressComesBeforeTheOtherColumnsAndTitlesFit() throws {
        for width: CGFloat in [500, 668, 800, 970, 1200] {
            let fit = DashboardRequestsView.columns, hidden = fit.hidden(width: width) { _ in .automatic }
            let others = fit.columns.filter { !hidden.contains($0.id) && $0.id != "url" }
            guard others.count > 2 else { continue }
            let room = width - fit.ends - fit.between - others.reduce(0) { $0 + $1.ideal + fit.between }
            XCTAssertGreaterThanOrEqual(room, 220, "\(width)")
        }
        try EnglishFixture.run {
            for fit in [DashboardRequestsView.columns, DashboardRequestsView.activeColumns].map(NativeRequestTable.titled) {
                for column in fit.columns where column.hide != nil || column.id == "downRate" {
                    let title = try XCTUnwrap(NativeRequestTable.titlesByID.first { $0.id == column.id }).title
                    XCTAssertGreaterThanOrEqual(column.ideal, CardHeaderCell.width(of: title, sorts: true), title)
                }
            }
            XCTAssertEqual(L(NativeRequestTable.title("client", "客户端")), "Client")
            XCTAssertEqual(L("客户端"), "Clients")
        }
    }

    func testTheHeaderMenuKeepsWhatPeopleAskedFor() {
        var stored = TableColumnCustomization<DashboardRequest>()
        stored[visibility: "rule"] = .hidden
        let fit = FittedColumns(stored: stored, fitted: ["downRate"])
        XCTAssertEqual(fit.shown[visibility: "downRate"], .hidden)
        var shownByName = fit.shown
        shownByName[visibility: "downRate"] = .automatic
        XCTAssertEqual(fit.receiving(shownByName)[visibility: "downRate"], .visible, "shown from the menu while fitted: kept shown")
        XCTAssertEqual(fit.receiving(fit.shown)[visibility: "downRate"], .automatic, "still fitted: people's choice unchanged")
        XCTAssertEqual(fit.receiving(fit.shown)[visibility: "rule"], .hidden)
    }

    /// The clip view's frame changes while AppKit lays the scroll view out; the table changes its
    /// columns only on the next turn of the run loop, once for any number of changes (the 3.0.1
    /// crash came from updating column constraints inside that layout).
    func testAWidthChangeWaitsForTheNextRunLoopTurnAndComesOnce() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let table = RequestTableView(frame: .zero)
        var calls = 0
        table.widthChanged = { calls += 1 }
        scroll.documentView = table
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        calls = 0
        scroll.contentView.setFrameSize(NSSize(width: 500, height: 300))
        scroll.contentView.setFrameSize(NSSize(width: 520, height: 300))
        XCTAssertEqual(calls, 0, "not from inside the frame change")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(calls, 1, "two changes in one turn: one update")
    }
}
