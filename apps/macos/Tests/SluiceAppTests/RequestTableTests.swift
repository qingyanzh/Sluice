import XCTest
@testable import SluiceApp

final class RequestTableTests: XCTestCase {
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
        .init(min: 80, ideal: 100), .init(min: 100, ideal: 200, grow: 1), .init(min: 50, ideal: 60, hide: 1),
    ])

    func testColumnsShrinkThenHideAndNeverOverflow() {
        let padding: [CGFloat] = [10, 10, 10]
        XCTAssertEqual(columns.widths(available: 490, padding: padding), [100, 300, 60], "spare width goes to the flexible column")
        XCTAssertEqual(columns.widths(available: 390, padding: padding), [100, 200, 60])
        XCTAssertEqual(columns.widths(available: 260, padding: padding), [80, 100, 50])
        XCTAssertEqual(columns.widths(available: 230, padding: padding)[2], nil, "the least important column hides")
        for width in stride(from: CGFloat(230), through: 600, by: 7) {
            let used = columns.widths(available: width, padding: padding).enumerated()
                .reduce(CGFloat(0)) { $0 + ($1.element.map { $0 + padding[0] } ?? 0) }
            XCTAssertLessThanOrEqual(used, width, "at \(width)")
        }
    }
}
