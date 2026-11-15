import XCTest
@testable import SluiceApp

final class RequestListMergeTests: XCTestCase {
    private func requests(_ ids: ClosedRange<Int>) -> [Connection] {
        ids.map { Connection(id: $0, time: "", proto: "TCP", target: "t\($0).example:443", policy: "P", rule: "FINAL", outbound: "P", process: nil, src: nil) }
    }

    func testRequestsTheCoreDroppedStayInTheList() {
        let shown = requests(1...500)
        let next = Core.mergedConnections(old: shown, fresh: requests(301...800), limit: 2000)
        XCTAssertEqual(next.map(\.id), Array(1...800), "what fell off the core's 500 stays")
        XCTAssertEqual(Core.mergedConnections(old: next, fresh: requests(301...800), limit: 2000), next, "nothing changes when nothing new came")
        XCTAssertEqual(Core.mergedConnections(old: requests(1...2500), fresh: requests(2001...2600), limit: 2000).count, 2000, "capped")
    }

    func testARestartedCoreDoesNotEmptyTheList() {
        let shown = requests(1...300)
        XCTAssertEqual(Core.mergedConnections(old: shown, fresh: [], limit: 2000), shown, "an empty new core keeps what was shown")
        let next = Core.mergedConnections(old: shown, fresh: requests(1...5), limit: 2000)
        XCTAssertEqual(next.count, 305, "the earlier run's requests stay, before the new ones")
        XCTAssertTrue(next.prefix(300).allSatisfy { $0.id < 0 && !$0.hasHTTP }, "kept under ids of their own")
        XCTAssertEqual(next.suffix(5).map(\.id), Array(1...5))
        XCTAssertEqual(Set(next.map(\.id)).count, next.count, "ids stay unique")
        let again = Core.mergedConnections(old: next, fresh: requests(1...3).map { var c = $0; c.id += 0; return c }, limit: 2000)
        XCTAssertEqual(Set(again.map(\.id)).count, again.count, "a second restart too")
    }
}
