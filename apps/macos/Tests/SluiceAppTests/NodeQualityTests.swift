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

    /// The history is the core's record of every test: repeated failures and equal readings are
    /// each a test, a pass without a round trip counts as available without a latency.
    func testTheCoresRecordsBecomeTheHistory() throws {
        let ms = UInt64(now.timeIntervalSince1970 * 1000)
        let json = """
            {"retention_ms":1,"per_node_limit":1,"total_limit":1,"records":[
              {"time_ms":\(ms),"node":"HK","identity":"ss|hk|1","source":"background","test_url":"u","outbound":"HK","ok":true,"connect_ms":10,"first_response_ms":90,"rtt_ms":40,"rtt_unavailable":null,"error":null},
              {"time_ms":\(ms + 1000),"node":"HK","identity":"ss|hk|1","source":"background","test_url":"u","outbound":"HK","ok":true,"connect_ms":10,"first_response_ms":90,"rtt_ms":40,"rtt_unavailable":null,"error":null},
              {"time_ms":\(ms + 2000),"node":"HK","identity":null,"source":"manual","test_url":"u","outbound":null,"ok":false,"connect_ms":null,"first_response_ms":null,"rtt_ms":null,"rtt_unavailable":null,"error":"refused"},
              {"time_ms":\(ms + 3000),"node":"HK","identity":null,"source":"manual","test_url":"u","outbound":null,"ok":false,"connect_ms":null,"first_response_ms":null,"rtt_ms":null,"rtt_unavailable":null,"error":"refused"},
              {"time_ms":\(ms + 4000),"node":"HK","identity":null,"source":"cli","test_url":"u","outbound":"HK","ok":true,"connect_ms":10,"first_response_ms":90,"rtt_ms":null,"rtt_unavailable":"closed","error":null}
            ]}
            """
        struct Answer: Decodable { let records: [NodeTestRecord] }
        let records = try JSONDecoder().decode(Answer.self, from: Data(json.utf8)).records
        var ledger = NodeQualityLedger()
        ledger.replace("HK", with: records)
        let hk = ledger.summary("HK", hours: 1, now: now.addingTimeInterval(5))
        XCTAssertEqual(hk.samples, 5)
        XCTAssertEqual(hk.failures, 2)
        XCTAssertEqual(hk.availability, 0.6)
        XCTAssertEqual(hk.averageMs, 40, "the average is of round trips only")
        ledger.replace("HK", with: Array(records.prefix(1)))
        XCTAssertEqual(ledger.summary("HK", hours: 1, now: now).samples, 1, "a reload replaces, never adds")
        // Older than a day the core sends hours: they count the same way.
        let hourMs = UInt64(now.addingTimeInterval(-3 * 86400).timeIntervalSince1970 * 1000) / 3_600_000 * 3_600_000
        let hour = NodeTestHour(hourMs: hourMs, tests: 12, failures: 3, rttCount: 9, rttTotalMs: 9 * 50)
        ledger.replace("HK", with: Array(records.prefix(1)), hours: [hour])
        let week = ledger.summary("HK", hours: 24 * 7, now: now)
        XCTAssertEqual(week.samples, 13)
        XCTAssertEqual(week.failures, 3)
        XCTAssertEqual(week.averageMs, (9 * 50 + 40) / 10)
    }

    /// The app's own history (old reading, only changes recorded) is set aside, never merged.
    func testTheOldHistoryIsSetAsideNotRead() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-quality-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{}".utf8).write(to: folder.appendingPathComponent("node-quality.json"))
        NodeTestHistory.setAsideLegacyHistory(in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("node-quality.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("node-quality.legacy.json").path))
        NodeTestHistory.setAsideLegacyHistory(in: folder)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("node-quality.legacy.json").path), "nothing to do twice")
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
