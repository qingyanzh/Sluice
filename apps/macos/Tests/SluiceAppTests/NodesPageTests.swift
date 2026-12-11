import XCTest
import SluiceMenuKit
@testable import SluiceApp

/// The nodes page (design-system.md 7.3): one reading per node everywhere, the conclusion above
/// the table, rows held while a test runs, the inspector's hours and groups.
final class NodesPageTests: XCTestCase {
    private func group(_ name: String, _ type: String = "select", selected: String, _ options: [(String, Int?)]) -> PolicyGroup {
        PolicyGroup(group: name, type: type, selected: selected, options: options.map { GroupOption(name: $0.0, latencyMs: $0.1) })
    }

    private func status(_ json: String) throws -> SubscriptionStatus {
        try JSONDecoder().decode(SubscriptionStatus.self, from: Data(json.utf8))
    }

    // MARK: one reading

    /// A node in two groups whose core readings differ (each group tests with its own address),
    /// reached directly and through a group's choice: the nodes table, the policy table and its
    /// inspector, and the status menu all read one figure (6.9 同源).
    func testOneNodeReadsTheSameEverywhere() {
        let groups = [group("自动", "url-test", selected: "HK", [("HK", 40), ("JP", 90)]),
                      group("手选", selected: "自动", [("自动", nil), ("HK", 55), ("REJECT", nil)])]
        for measurements in [[:], ["HK": 48]] as [[String: Int]] {
            let lookup = PolicyLatencyLookup(groups: groups, measurements: measurements)
            let expected = measurements["HK"] ?? 40
            // The nodes table's row.
            let record = NodeRecord(line: "HK = trojan, hk.example, 443, password=x", id: "Proxy:HK", section: "Proxy")
            XCTAssertEqual(NodeRow.latency(of: record, lookup: lookup), expected)
            // The policy table: the member in each group, the groups by the node they use, the
            // nested member by what it leads to.
            let rows = PolicyRows.make(groups, query: "", sort: [], lookup: lookup, testingGroups: [], testingNodes: [])
            let members = rows.flatMap(\.members)
            XCTAssertEqual(Set(members.filter { $0.option?.name == "HK" }.map(\.latency)), [expected], "HK in both groups")
            XCTAssertEqual(rows.map(\.latency), [expected, expected], "each group by the node it uses")
            XCTAssertEqual(members.first { $0.option?.name == "自动" }?.latency, expected)
            // The policy inspector's member and the menu's badge read the same function.
            XCTAssertEqual(PolicyRows.latency(of: "HK", lookup: lookup), expected)
            XCTAssertEqual(lookup.latency("HK"), expected)
            // REJECT has no reading: counted neither as 未测试 nor as 超时.
            XCTAssertNil(members.first { $0.option?.name == "REJECT" }?.latency)
        }
    }

    /// No page works a node's latency out by itself: the readings come from the one lookup.
    func testNoPageReadsLatenciesAroundTheLookup() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/SluiceApp").standardized
        var offenders: [String] = []
        // The policy page's group cell and the activity inspector's group section still count their
        // group's own option readings (left to those pages' owners; development.md).
        for name in ["NodeBrowser.swift", "MenuBar.swift", "NodesConclusion.swift"] {
            let lines = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains("nodeLatencies[") || line.contains("latencyMs ??") || line.contains("latencyMs != nil }") {
                offenders.append("\(name):\(i + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "a latency read beside `PolicyLatencyLookup.latency`")
    }

    // MARK: conclusion

    func testTheConclusionCountsAvailableNodesAndSaysHowItKnows() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let conclusion = NodesConclusion.make(latencies: [40, 320, -1, nil], subscriptions: [], lastTested: now.addingTimeInterval(-60),
                                              automatic: Core.automaticRetestInterval, now: now)
        XCTAssertEqual(conclusion.headline, L("2 个节点可用"), "a slow node answers; a timeout and an untested one do not count")
        XCTAssertTrue(conclusion.basis.hasPrefix(L("共 4 个")))
        XCTAssertTrue(conclusion.basis.contains(L("每 5 分钟自动测试")))
        XCTAssertTrue(conclusion.basis.contains(DisplayFormat.moment(now.addingTimeInterval(-60), now: now)))
        XCTAssertEqual(conclusion.exceptions, [], "normal: one line")
        XCTAssertEqual(NodesConclusion.make(latencies: [nil], subscriptions: [], lastTested: nil, automatic: nil, now: now).headline, L("尚未测试延迟"))
        XCTAssertTrue(NodesConclusion.make(latencies: [], subscriptions: [], lastTested: nil, automatic: nil, now: now).empty)
    }

    /// Only what needs a hand, each with its button: a failed update says why and what is still
    /// in use; one left with no node after its filter and one about to expire need attention.
    func testTheConclusionListsOnlyTheExceptions() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let failed = try status(#"{"group":"机场 B","url":"https://b.example.org/s","last_error":"HTTP 403","last_fetch":1799900000,"node_count":12}"#)
        let empty = try status(#"{"group":"机场 C","url":"https://c.example","last_fetch":1799990000,"node_count":0}"#)
        let expiring = try status(#"{"group":"机场 A","url":"https://a.example","last_fetch":1799990000,"expire":1800300000,"node_count":8}"#)
        let healthy = try status(#"{"group":"机场 D","url":"https://d.example","last_fetch":1799990000,"expire":1900000000,"node_count":8}"#)
        let conclusion = NodesConclusion.make(latencies: [40], subscriptions: [
            .init(name: "机场 B", status: failed, nodes: 12, failure: "订阅服务器拒绝访问（403）"),
            .init(name: "机场 C", status: empty, nodes: 0),
            .init(name: "机场 A", status: expiring, nodes: 8),
            .init(name: "机场 D", status: healthy, nodes: 8),
        ], lastTested: nil, automatic: nil, scopeMissing: 2, profile: "base", now: now)
        XCTAssertEqual(conclusion.exceptions.map(\.id), ["sub:机场 B", "sub:机场 C", "sub:机场 A", "scope"])
        let failure = conclusion.exceptions[0]
        XCTAssertEqual(failure.verdict, .problem)
        XCTAssertEqual(failure.action, .update)
        XCTAssertTrue(failure.text.contains("订阅服务器拒绝访问（403）"), "the catalog's sentence, not the raw error")
        XCTAssertTrue(failure.text.contains(L("12 个节点")), "what is still in use")
        XCTAssertEqual(failure.help, "HTTP 403", "the core's own words on hover")
        XCTAssertEqual(conclusion.exceptions[1].verdict, .attention)
        XCTAssertEqual(conclusion.exceptions[1].action, .edit("机场 C"))
        XCTAssertEqual(conclusion.exceptions[2].verdict, .attention)
        XCTAssertNil(conclusion.exceptions[2].action, "nothing to press for a date")
        XCTAssertEqual(conclusion.exceptions[3].action, .scope)
    }

    // MARK: table

    /// While a test runs the rows stay where they were when it began; new rows follow.
    func testRowsHoldTheirOrderWhileATestRuns() {
        func row(_ name: String, _ latency: Int?) -> NodeRow {
            NodeRow(record: NodeRecord(line: "\(name) = http, h, 1", id: "Proxy:" + name, section: "Proxy"), latency: latency, testing: false, region: "")
        }
        let before = NodeSort.ordered([row("A", 300), row("B", 100), row("C", nil)], key: "latency", held: nil)
        XCTAssertEqual(before.map(\.name), ["B", "A", "C"])
        let during = NodeSort.ordered([row("A", 50), row("B", 100), row("C", 20), row("D", 10)], key: "latency", held: before.map(\.id))
        XCTAssertEqual(during.map(\.name), ["B", "A", "C", "D"], "held while testing; a new row after")
        XCTAssertEqual(NodeSort.ordered(during, key: "latency", held: nil).map(\.name), ["D", "C", "A", "B"], "sorted again once it ends")
    }

    // MARK: inspector

    func testTheLedgerGivesTheLastDayHourByHour() {
        var ledger = NodeQualityLedger()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        ledger.record("HK", latency: 40, at: now)
        ledger.record("HK", latency: 60, at: now)
        ledger.record("HK", latency: nil, at: now.addingTimeInterval(-3 * 3600))
        ledger.record("HK", latency: 50, at: now.addingTimeInterval(-30 * 3600))
        let hours = ledger.hourly("HK", hours: 24, now: now)
        XCTAssertEqual(hours.count, 24)
        XCTAssertEqual(hours.last?.averageMs, 50, "now is the last bar")
        XCTAssertTrue(NodeHourlyBars.failed(hours[20]), "three hours ago every test failed")
        XCTAssertEqual(hours.filter { $0.samples > 0 }.count, 2, "a day ago is out of the window")
    }

    func testANodeIsListedInTheGroupsThatHaveItAndMarkedWhereInUse() {
        let groups = [group("香港自动", "url-test", selected: "HK", [("HK", 40), ("JP", 90)]),
                      group("Proxy", selected: "香港自动", [("香港自动", nil), ("HK", 40)]),
                      group("AI", selected: "US", [("US", nil)])]
        XCTAssertEqual(NodeUses.of("HK", in: groups), [.init(group: "香港自动", current: true), .init(group: "Proxy", current: false)])
        XCTAssertEqual(NodeUses.of("SG", in: groups), [])
    }
}
