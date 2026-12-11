import XCTest
@testable import SluiceApp

/// The policy table's rows (design-system.md 7.3): what a group leads to and what a search keeps.
final class PolicyRowsTests: XCTestCase {
    private func group(_ name: String, _ type: String = "select", selected: String, _ options: [(String, Int?)]) -> PolicyGroup {
        PolicyGroup(group: name, type: type, selected: selected, options: options.map { GroupOption(name: $0.0, latencyMs: $0.1) })
    }

    private var groups: [PolicyGroup] {
        [group("Proxy", selected: "自动", [("自动", nil), ("HK", 40), ("JP", -1)]),
         group("自动", "url-test", selected: "SG", [("SG", 120), ("US", 300)]),
         group("均衡", "load-balance", selected: "*", [("HK", 40), ("SG", 120)])]
    }

    func testAGroupLeadsThroughNestedGroupsToItsNode() {
        let rows = PolicyRows.make(groups, query: "", sort: [KeyPathComparator(\PolicyRow.place)], lookup: PolicyLatencyLookup(groups: groups, measurements: [:]), testingGroups: [], testingNodes: [])
        XCTAssertEqual(rows.map(\.name), ["Proxy", "自动", "均衡"])
        XCTAssertEqual(rows[0].latency, 120, "Proxy → 自动 → SG")
        XCTAssertEqual(rows[0].members.first?.latency, 120, "a nested group member reads what it leads to")
        XCTAssertNotNil(rows[0].members.first?.nested)
        XCTAssertNil(rows[2].latency, "a load-balance group spreads each connection: no one reading")
        XCTAssertEqual(rows[0].members.map(\.place), [1, 2, 3])
    }

    func testAGroupLoopEndsWithoutHanging() {
        let loop = [group("A", selected: "B", [("B", nil)]), group("B", selected: "A", [("A", nil)])]
        let rows = PolicyRows.make(loop, query: "", sort: [], lookup: PolicyLatencyLookup(groups: loop, measurements: [:]), testingGroups: [], testingNodes: [])
        XCTAssertEqual(rows.count, 2)
        XCTAssertNil(rows[0].latency)
    }

    func testASearchKeepsMatchingGroupsWholeAndOthersByTheirMatchingMembers() {
        let rows = PolicyRows.make(groups, query: "jp", sort: [], lookup: PolicyLatencyLookup(groups: groups, measurements: [:]), testingGroups: [], testingNodes: [])
        XCTAssertEqual(rows.map(\.name), ["Proxy"])
        XCTAssertEqual(rows[0].members.map(\.name), ["JP"])
        let byGroup = PolicyRows.make(groups, query: "自动", sort: [], lookup: PolicyLatencyLookup(groups: groups, measurements: [:]), testingGroups: [], testingNodes: [])
        XCTAssertEqual(byGroup.first { $0.name == "自动" }?.members.count, 2, "a group that matches keeps every member")
    }

    func testMembersSortWithinTheirGroupOnly() {
        let rows = PolicyRows.make(groups, query: "", sort: [KeyPathComparator(\PolicyRow.latencyKey)], lookup: PolicyLatencyLookup(groups: groups, measurements: [:]), testingGroups: [], testingNodes: [])
        XCTAssertEqual(rows.map(\.name), ["Proxy", "自动", "均衡"], "groups keep the profile's order")
        XCTAssertEqual(rows[0].members.map(\.name), ["HK", "自动", "JP"], "fast first, failed last")
    }
}
