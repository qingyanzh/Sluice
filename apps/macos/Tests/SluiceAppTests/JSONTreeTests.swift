import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class JSONTreeTests: XCTestCase {
    /// A lazy stack leaves out, or draws in another's place, the rows that share an id.
    func testRowsOfRepeatedNamesHaveTheirOwnIDs() throws {
        // Field 1 three times, a message each: { 2: n }.
        let message = try XCTUnwrap(Protobuf.read(Data([0x0A, 2, 0x10, 1, 0x0A, 2, 0x10, 2, 0x0A, 2, 0x10, 3])))
        let object = try XCTUnwrap(JSONNode.parse(#"{"a":{"x":1},"a":{"x":2},"a~2":3,"a/b":4,"a":5}"#))
        for (node, count) in [(message, 4), (object, 8)] {
            let rows = JSONTreeRow.rows(of: node, toggled: [], query: "")
            XCTAssertGreaterThanOrEqual(rows.count, count)
            XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "\(rows.map(\.id))")
        }
        let rows = JSONTreeRow.rows(of: object, toggled: [], query: "")
        XCTAssertEqual(rows[1].id, "/a", "a name that is there once, or first, keeps its way")
        let second = try XCTUnwrap(rows.first { $0.value == .object([("x", .number("2"))]) })
        let closed = JSONTreeRow.rows(of: object, toggled: [second.id], query: "")
        XCTAssertEqual(closed.count, rows.count - 1, "one of them closes, not both")
    }
}
