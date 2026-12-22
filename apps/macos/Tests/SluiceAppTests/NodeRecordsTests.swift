import XCTest
@testable import SluiceApp

/// The one node lookup every page uses (`Core.nodeRecords`): a group's member or a connection's
/// exit is found whether it is a subscription's node, the profile's own or the node library's.
final class NodeRecordsTests: XCTestCase {
    @MainActor func testEveryKindOfNodeIsFoundByTheNameItIsWrittenWith() {
        let subscription = SubscriptionNode(id: "@机场/香港%2001", name: "香港 01", source: "机场", kind: "ss", server: "hk.example", port: 443)
        let other = SubscriptionNode(id: "@机场/日本%2001", name: "日本 01", source: "机场", kind: "ss", server: "jp.example", port: 443)
        let profile = """
        [Proxy]
        Relay X = socks5, 127.0.0.1, 1083
        香港 01 = http, local.example, 8080
        """
        let library = """
        [Proxy]
        Home = trojan, home.example, 443, password=p
        """
        let records = Core.nodeRecords(subscription: [subscription, other], profile: profile, library: library)
        XCTAssertEqual(records["@机场/香港%2001"]?.endpoint.contains("hk.example"), true, "a subscription's node by its reference")
        // A group's member without a source is the local node to the core. Read as the subscription's,
        // the policy inspector gave a node that answers another one's failure and no groups.
        XCTAssertEqual(records["香港 01"]?.endpoint.contains("local.example"), true, "the local node keeps its bare name")
        XCTAssertEqual(records["日本 01"]?.endpoint.contains("jp.example"), true, "with nothing local, a bare name finds the subscription's")
        XCTAssertEqual(records["Relay X"]?.endpoint.contains("127.0.0.1"), true, "the profile's own node, with its server")
        XCTAssertEqual(records["Home"]?.inLibrary, true, "the node library's")
        XCTAssertNil(records["Nothing"])
    }

    /// A group meant to take nodes from a source or by a filter but left with none: the core
    /// gives it REJECT alone and says nothing, so the policy page says what is wrong.
    func testAGroupLeftWithNothingSaysWhy() throws {
        let profile = """
        [Proxy Group]
        失效订阅 = select, use=Delta
        法国 = select, use=Alpha, node-filter="法国"
        拒绝 = select, REJECT
        香港 = select, use=Alpha
        """
        let definitions = Dictionary(StructuredConfig(profile).groups.map { ($0.value.name, $0.value) }, uniquingKeysWith: { a, _ in a })
        let statuses = try JSONDecoder().decode([SubscriptionStatus].self, from: Data(#"""
        [{"group":"Delta","url":"http://x","last_error":"download failed","node_count":0},
         {"group":"Alpha","url":"http://y","node_count":60}]
        """#.utf8))
        func group(_ name: String, _ options: [String]) -> PolicyGroup {
            PolicyGroup(group: name, type: "select", selected: options[0], options: options.map { GroupOption(name: $0, latencyMs: nil) })
        }
        // One word for the group's state on every page: the failing subscription is the detail.
        let failing = PolicyGroupContext.problem(group("失效订阅", ["REJECT"]), definition: definitions["失效订阅"], subscriptions: statuses)
        XCTAssertEqual(failing?.title, "无可用节点")
        XCTAssertTrue(failing?.detail.contains("Delta") == true)
        XCTAssertEqual(PolicyGroupContext.problem(group("法国", ["REJECT"]), definition: definitions["法国"], subscriptions: statuses)?.title, "无可用节点")
        XCTAssertNil(PolicyGroupContext.problem(group("拒绝", ["REJECT"]), definition: definitions["拒绝"], subscriptions: statuses), "REJECT on purpose is no problem")
        XCTAssertNil(PolicyGroupContext.problem(group("香港", ["香港 01", "香港 02"]), definition: definitions["香港"], subscriptions: statuses))
    }

    /// The editor's hints are the core's own defaults (it said 50 ms while the core used 100 ms).
    func testTheEditorsHintsAreTheCoresDefaults() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../src/config/group.rs").standardizedFileURL, encoding: .utf8)
        XCTAssertTrue(source.contains("number(\"interval\", \(StructuredConfig.Group.defaultInterval))"))
        XCTAssertTrue(source.contains("number(\"tolerance\", \(StructuredConfig.Group.defaultTolerance))"))
        let name = { (metric: String) in metric == "rtt" ? "Rtt" : "FirstResponse" }
        XCTAssertTrue(source.contains("DEFAULT_LATENCY_METRIC: LatencyMetric = LatencyMetric::\(name(StructuredConfig.Group.defaultLatencyMetric))"))
        XCTAssertTrue(source.contains("LEGACY_TOLERANCE_METRIC: LatencyMetric = LatencyMetric::\(name(StructuredConfig.Group.legacyToleranceMetric))"))
    }

    /// What a url-test line compares, as the core reads it: a tolerance alone means first responses.
    func testTheSelectionBasisReadsAsTheCoreReadsIt() {
        XCTAssertEqual(StructuredConfig.Group(line: "Auto = url-test, A, B")?.latencyMetric, "rtt")
        XCTAssertEqual(StructuredConfig.Group(line: "Auto = url-test, A, B, tolerance=150")?.latencyMetric, "first-response")
        XCTAssertEqual(StructuredConfig.Group(line: "Auto = url-test, A, B, tolerance=150, latency-metric=rtt")?.latencyMetric, "rtt")
    }

    /// REJECT carries no reading (neither 未测试 nor 失败); DIRECT shows its real result.
    func testRejectHasNoReadingAndDirectKeepsItsOwn() {
        XCTAssertNil(PolicyRows.latency(of: "REJECT", lookup: PolicyLatencyLookup(groups: [], measurements: ["REJECT": -1])))
        XCTAssertEqual(PolicyRows.latency(of: "DIRECT", lookup: PolicyLatencyLookup(groups: [], measurements: ["DIRECT": 12])), 12)
        XCTAssertEqual(PolicyRows.latency(of: "DIRECT", lookup: PolicyLatencyLookup(groups: [], measurements: ["DIRECT": -1])), -1)
        XCTAssertFalse(PolicyRows.isMeasurable("REJECT"))
        XCTAssertTrue(PolicyRows.isMeasurable("DIRECT"))
    }
}
