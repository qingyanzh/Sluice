import XCTest
@testable import SluiceApp

final class SubscriptionTrafficTests: XCTestCase {
    private func node(_ name: String, _ bytes: UInt64) -> TrafficTotal {
        try! JSONDecoder().decode(TrafficTotal.self, from: Data(#"{"name":"\#(name)","up":\#(bytes),"down":0}"#.utf8))
    }

    func testAddsGrowthPerSourceAndRestartsWithANewCoreRun() {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        var ledger = SubscriptionTrafficLedger()
        ledger.record(nodes: [node("@A/HK", 100), node("@A/JP", 50), node("@B/US", 10), node("Local", 999)], run: "1", now: day)
        XCTAssertEqual(ledger.today("A", now: day), 150)
        XCTAssertEqual(ledger.today("B", now: day), 10)
        ledger.record(nodes: [node("@A/HK", 160), node("@A/JP", 50), node("@B/US", 10)], run: "1", now: day)
        XCTAssertEqual(ledger.today("A", now: day), 210)
        // A new core run starts its counters at zero.
        ledger.record(nodes: [node("@A/HK", 5)], run: "2", now: day)
        XCTAssertEqual(ledger.today("A", now: day), 215)
        XCTAssertEqual(ledger.recent("A", count: 2, now: day), [0, 215])
        XCTAssertEqual(ledger.sources(now: day), ["A", "B"])
    }
}
