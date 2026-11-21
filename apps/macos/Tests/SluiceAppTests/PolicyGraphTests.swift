import XCTest
@testable import SluiceApp

final class PolicyGraphTests: XCTestCase {
    func testTheGraphFollowsRulesToGroupsToNodesAndFindsUnusedGroupsAndLoops() {
        let graph = PolicyGraph(
            groups: [("Proxy", "select", ["Auto", "HK", "DIRECT"]), ("Auto", "url-test", ["HK", "JP"]),
                     ("Spare", "select", ["JP"]), ("A", "select", ["B"]), ("B", "select", ["A", "SG"])],
            rules: [(1, "REJECT", false), (2, "Proxy", false), (3, "Proxy", false), (4, "A", false), (5, "Proxy", true)])
        XCTAssertEqual(graph.roots, ["REJECT", "Proxy", "A"])
        XCTAssertEqual(graph.finalPolicy, "Proxy")
        XCTAssertEqual(graph.node("Proxy")?.rules, [2, 3, 5])
        XCTAssertEqual(graph.node("HK")?.parents.sorted(), ["Auto", "Proxy"])
        XCTAssertEqual(graph.unused, ["Spare"])
        XCTAssertEqual(graph.cycles, ["A", "B"])
        XCTAssertEqual(graph.exits(from: "Proxy"), ["DIRECT", "HK", "JP"])
        XCTAssertEqual(graph.exits(from: "A"), ["SG"], "a loop does not hang the walk")
        XCTAssertEqual(graph.exits(from: "HK"), ["HK"])
    }

    func testARequestOpensTheRuleThatDecidedIt() throws {
        let json = #"{"id":1,"time_ms":1763000000000,"network":"https","target":"www.google.com:443","policy":"Proxy","rule":"DOMAIN-SUFFIX,google.com","outbound":"HK","src":"127.0.0.1:5","up":1,"down":2}"#
        let facts = RequestFacts(try JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
        let entries = RequestMenu.entries(for: facts, policies: [], canEditRules: true, canClose: false)
        XCTAssertTrue(entries.contains { if case .action(_, _, .showRule("DOMAIN-SUFFIX,google.com")) = $0 { return true }; return false })
        XCTAssertTrue(RuleView.same("DOMAIN-SUFFIX,google.com", "domain-suffix,google.com"))
        XCTAssertTrue(RuleView.same("FINAL,Proxy", "FINAL"), "the core may name FINAL with its policy")
        XCTAssertFalse(RuleView.same("DOMAIN,google.com", "DOMAIN-SUFFIX,google.com"))
    }
}
