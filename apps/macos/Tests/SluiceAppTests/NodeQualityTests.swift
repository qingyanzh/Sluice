import XCTest
@testable import SluiceApp

final class NodeQualityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testResultsGoIntoHourlyBucketsAndSummarise() {
        var ledger = NodeQualityLedger()
        ledger.record("HK", latency: 100, at: now)
        ledger.record("HK", latency: 300, at: now.addingTimeInterval(60))
        ledger.record("HK", latency: nil, at: now.addingTimeInterval(120))
        ledger.record("HK", latency: 200, at: now.addingTimeInterval(3 * 3600))
        XCTAssertEqual(ledger.nodes["HK"]?.count, 2, "one bucket per hour")
        let day = ledger.summary("HK", hours: 24, now: now.addingTimeInterval(3 * 3600))
        XCTAssertEqual(day.samples, 4)
        XCTAssertEqual(day.failures, 1)
        XCTAssertEqual(day.averageMs, 200)
        XCTAssertEqual(day.availability, 0.75)
        XCTAssertNil(ledger.summary("JP", hours: 24, now: now).availability)
    }

    func testOnlyTwoWeeksAreKept() {
        var ledger = NodeQualityLedger()
        ledger.record("Old", latency: 50, at: now)
        ledger.record("HK", latency: 50, at: now)
        let later = now.addingTimeInterval(Double(NodeQualityLedger.keptHours + 2) * 3600)
        ledger.record("HK", latency: 60, at: later)
        XCTAssertEqual(ledger.nodes["HK"]?.count, 1, "recording drops the node's old hours")
        ledger.prune(now: later)
        XCTAssertNil(ledger.nodes["Old"], "a node with nothing left goes")
    }

    @MainActor func testOnlyChangedValuesAreNewMeasurements() {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("node-quality-\(UUID().uuidString).json")
        let history = NodeQualityHistory(file: file)
        history.receive(["HK": 120, "JP": -1], now: now)
        history.receive(["HK": 120, "JP": -1], now: now.addingTimeInterval(10))
        history.receive(["HK": 90, "JP": -1], now: now.addingTimeInterval(20))
        let hk = history.ledger.summary("HK", hours: 1, now: now)
        XCTAssertEqual(hk.samples, 2)
        XCTAssertEqual(history.ledger.summary("JP", hours: 1, now: now).failures, 1)
    }

    func testDailyViewCoversEachDay() {
        var ledger = NodeQualityLedger()
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        ledger.record("HK", latency: 80, at: now)
        let days = ledger.daily("HK", days: 3, now: now, calendar: calendar)
        XCTAssertEqual(days.count, 3)
        XCTAssertNil(days[0].summary.availability)
        XCTAssertEqual(days[2].summary.averageMs, 80)
    }
}
