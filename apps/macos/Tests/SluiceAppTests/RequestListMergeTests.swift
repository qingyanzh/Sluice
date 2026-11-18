import XCTest
@testable import SluiceApp

final class RequestListMergeTests: XCTestCase {
    private func requests(_ ids: ClosedRange<Int>) -> [Connection] {
        ids.map { Connection(id: $0, time: "", proto: "TCP", target: "t\($0).example:443", policy: "P", rule: "FINAL", outbound: "P", process: nil, src: nil, startMs: Int64($0)) }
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
        let restarted = requests(1...5).map { var c = $0; c.startMs += 1000; return c }
        let next = Core.mergedConnections(old: shown, fresh: restarted, limit: 2000)
        XCTAssertEqual(next.count, 305, "the earlier run's requests stay, before the new ones")
        XCTAssertTrue(next.prefix(300).allSatisfy { $0.id < 0 && !$0.hasHTTP }, "kept under ids of their own")
        XCTAssertEqual(next.suffix(5).map(\.id), Array(1...5))
        XCTAssertEqual(Set(next.map(\.id)).count, next.count, "ids stay unique")
        let again = Core.mergedConnections(old: next, fresh: requests(1...3).map { var c = $0; c.startMs += 2000; return c }, limit: 2000)
        XCTAssertEqual(Set(again.map(\.id)).count, again.count, "a second restart too")
    }

    func testPartialAndOlderSnapshotsDoNotRemoveOrRenumberRequests() {
        let shown = requests(1...10)
        let partial = requests(3...5) + requests(8...11)
        let next = Core.mergedConnections(old: shown, fresh: Array(partial.reversed()), limit: 2000)
        XCTAssertEqual(next.map(\.id), Array(1...11), "Missing snapshot rows stay under their original IDs, in order")
        XCTAssertEqual(Core.mergedConnections(old: next, fresh: requests(1...5), limit: 2000), next,
                       "An older snapshot is not a core restart")
        let capped = Core.mergedConnections(old: next, fresh: partial, limit: 6)
        XCTAssertEqual(capped.map(\.id), Array(6...11))
    }

    func testRefreshUpdatesExistingRequestsWithoutMovingThem() {
        let shown = requests(1...10)
        var updated = shown[4]
        updated.down = 4096
        updated.endMs = 20
        let next = Core.mergedConnections(old: shown, fresh: [updated], limit: 2000)
        XCTAssertEqual(next.map(\.id), shown.map(\.id))
        XCTAssertEqual(next[4], updated)
    }

    func testRestartReusingIDsIsDetectedEvenAfterPassingThePreviousMaximum() {
        let shown = requests(1...3)
        let restarted = requests(2...8).map { var c = $0; c.startMs += 1000; return c }
        let next = Core.mergedConnections(old: shown, fresh: restarted, limit: 2000)
        XCTAssertEqual(next.count, 10)
        XCTAssertTrue(next.prefix(3).allSatisfy { $0.id < 0 })
        XCTAssertEqual(Array(next.suffix(7)), restarted)
    }
}
