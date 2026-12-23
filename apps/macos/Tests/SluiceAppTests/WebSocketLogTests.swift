import SwiftUI
import XCTest
@testable import SluiceApp

final class WebSocketLogTests: XCTestCase {
    func testAMessageIsItsOwnPartOfTheBody() throws {
        let json = #"{"method":"GET","url":"wss://a/","request_headers":[],"status":101,"response_headers":[],"duration_ms":1,"error":null,"scripts":[],"request_body":{"size":2,"truncated":false,"encoding":null,"base64":"aGk="},"response_body":{"size":8,"truncated":false,"encoding":null,"base64":"eWVzeyJhIjp9"},"messages":{"list":[{"ms":1,"client":true,"op":1,"offset":0,"kept":2,"size":2,"compressed":false},{"ms":2,"client":false,"op":1,"offset":3,"kept":4,"size":9,"compressed":false},{"ms":3,"client":false,"op":2,"offset":90,"kept":4,"size":4,"compressed":true}],"more":3}}"#
        let exchange = try JSONDecoder().decode(HTTPExchange.self, from: Data(json.utf8))
        let log = try XCTUnwrap(exchange.messages)
        XCTAssertEqual(WebSocketLog.body(log.list[0], of: exchange).text, "hi")
        let cut = WebSocketLog.body(log.list[1], of: exchange)
        XCTAssertEqual(cut.text, #"{"a""#); XCTAssertTrue(cut.truncated)
        XCTAssertTrue(WebSocketLog.body(log.list[2], of: exchange).data.isEmpty, "a place outside the kept bytes is no crash")
        XCTAssertTrue(WebSocketLog.body(log.list[2], of: exchange).isOpaque)
    }

    func testConditionsAreWrittenAsTheCoreReadsThem() throws {
        let text = String(decoding: try JSONEncoder().encode(NetworkConditions(latencyMs: 5, failPercent: 1)), as: UTF8.self)
        XCTAssertTrue(text.contains("\"latency_ms\":5") && text.contains("\"fail_percent\":1"))
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(nil as NetworkConditions?), as: UTF8.self), "null")
        XCTAssertFalse(NetworkConditions.presets.contains { $0.conditions.changesNothing })
    }

    @MainActor func testArrowsMoveWithinAPickList() {
        typealias List = PickList<Int, Int, EmptyView>
        XCTAssertEqual(List.moved([1, 2, 3], from: nil, down: true), 1)
        XCTAssertEqual(List.moved([1, 2, 3], from: 3, down: true), 3)
        XCTAssertEqual(List.moved([1, 2, 3], from: 2, down: false), 1)
        XCTAssertNil(List.moved([], from: nil, down: true))
    }
}
