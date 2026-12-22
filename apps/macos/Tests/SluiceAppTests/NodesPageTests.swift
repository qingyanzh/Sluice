import XCTest
import SluiceMenuKit
@testable import SluiceApp

/// The nodes page: one reading per node everywhere, rows held while a test
/// runs, the inspector's hours and groups.
@MainActor final class NodesPageTests: XCTestCase {
    private func group(_ name: String, _ type: String = "select", selected: String, _ options: [(String, Int?)]) -> PolicyGroup {
        PolicyGroup(group: name, type: type, selected: selected, options: options.map { GroupOption(name: $0.0, latencyMs: $0.1) })
    }

    private func status(_ json: String) throws -> SubscriptionStatus {
        try JSONDecoder().decode(SubscriptionStatus.self, from: Data(json.utf8))
    }

    // MARK: one reading

    /// A node in two groups whose core readings differ (each group tests with its own address),
    /// reached directly and through a group's choice: the nodes table, the policy table and its
    /// inspector, and the status menu all read one figure.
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
            let rows = PolicyRows.make(groups, query: "", sort: [], context: PolicyGroupContext(lookup: lookup))
            let members = rows.flatMap(\.members)
            XCTAssertEqual(Set(members.filter { $0.option?.name == "HK" }.map(\.latency)), [expected], "HK in both groups")
            XCTAssertEqual(rows.map(\.latency), [expected, expected], "each group by the node it uses")
            XCTAssertEqual(members.first { $0.option?.name == "自动" }?.latency, expected)
            // The policy inspector's member and the menu's badge read the same function.
            XCTAssertEqual(PolicyRows.latency(of: "HK", lookup: lookup), expected)
            XCTAssertEqual(lookup.latency("HK"), expected)
            // REJECT has no reading: counted neither as 未测试 nor as 失败.
            XCTAssertNil(members.first { $0.option?.name == "REJECT" }?.latency)
        }
    }

    /// No page works a node's latency out by itself: the readings come from the one lookup.
    func testNoPageReadsLatenciesAroundTheLookup() throws {
        var offenders: [String] = []
        // A group's members are counted by `PolicyGroupFacts` (PolicyGroupCellTests).
        for name in ["NodeBrowser.swift", "NodeCells.swift", "NodeInspector.swift", "NodeModels.swift", "MenuBar.swift", "MenuBarSections.swift", "PolicyBrowserView.swift", "PolicyCells.swift", "PolicyInspector.swift",
                     "ActivityInspector.swift", "ExitInspector.swift", "AppInspector.swift", "ThisMacInspector.swift", "PolicyGroupFacts.swift"] {
            let lines = try String(contentsOf: SourceTree.file(name), encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains("nodeLatencies[") || line.contains("latencyMs ??") || line.contains("latencyMs != nil }") {
                offenders.append("\(name):\(i + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "a latency read beside `PolicyLatencyLookup.latency`")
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

    /// One very long node name must not push protocol, region and server out of a wide table:
    /// the name column's ideal is capped, longer names are cut at their end.
    func testALongNameDoesNotTakeTheWholeTable() {
        let long = NodeRow(record: NodeRecord(line: String(repeating: "台湾 台北 05 IPLC 专线 Netflix 解锁 ", count: 4) + "= http, h, 1", id: "x", section: "Proxy"),
                           latency: nil, testing: false, region: "")
        XCTAssertEqual(NodesView.longestName([long]), 320)
    }

    /// A failed test says which step failed, not "操作未完成".
    func testAFailedTestSaysWhy() {
        XCTAssertEqual(NodeTestFailure.reason("connect to upstream proxy: connect to 127.0.0.1:1099: Connection refused (os error 61)"), L("连接被拒绝"))
        XCTAssertEqual(NodeTestFailure.reason("connect to 203.0.113.6:1080: deadline has elapsed"), L("连接超时"))
        XCTAssertEqual(NodeTestFailure.reason("failed to lookup address information: nodename nor servname provided"), L("无法解析服务器地址"))
        XCTAssertEqual(NodeTestFailure.reason("tls handshake eof"), L("TLS 握手未完成"))
        XCTAssertEqual(NodeTestFailure.reason(#"relay hop "Local B 日本": SOCKS5 server rejected the requested authentication method"#),
                       String(format: L("经过「%@」时%@"), "Local B 日本", L("代理认证未通过")))
        XCTAssertFalse(NodeTestFailure.reason("something new happened").contains("something"), "never the raw English as the reason")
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

    /// Several nodes sum up by source, most first.
    func testASelectionSumsUpBySource() {
        let nodes = [NodeRecord(subscription: SubscriptionNode(id: "@A/1", name: "1", source: "A", kind: "ss", server: "h", port: 1)),
                     NodeRecord(subscription: SubscriptionNode(id: "@B/2", name: "2", source: "B", kind: "ss", server: "h", port: 1)),
                     NodeRecord(subscription: SubscriptionNode(id: "@B/3", name: "3", source: "B", kind: "ss", server: "h", port: 1))]
        XCTAssertEqual(NodesSelectionInspector.sources(nodes).map(\.0), ["B", "A"])
        XCTAssertEqual(NodesSelectionInspector.sources(nodes).map(\.1), [2, 1])
    }
}
