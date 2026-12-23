import XCTest
@testable import SluiceApp

/// The request inspector's decision chain (`RequestDecision`), a pure reading of the recorded
/// request and the groups as they are now.
final class RequestDecisionTests: XCTestCase {
    private func row(_ fields: String) throws -> DashboardRequest {
        let json = #"{"id":7,"time_ms":1000,"end_ms":2000,"network":"tcp","target":"api.openai.com:443""# + fields + "}"
        return DashboardRequest(try JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
    }
    private func group(_ name: String, _ type: String, _ selected: String, _ options: [String]) -> PolicyGroup {
        PolicyGroup(group: name, type: type, selected: selected, options: options.map { GroupOption(name: $0, latencyMs: nil) })
    }

    func testAManualGroupLeadsToItsNodeAndOffersItsMembers() throws {
        let request = try row(#","rule":"DOMAIN-SUFFIX,openai.com","policy":"AI","outbound":"US","remote":"us.example.com:443""#)
        let decision = RequestDecision.make(request, groups: [group("AI", "select", "US", ["US", "JP"])])
        XCTAssertEqual(RuleReading(rule: request.rule, position: nil).title, "openai.com")
        XCTAssertEqual(decision.groups.map(\.name), ["AI"])
        XCTAssertNil(decision.groups[0].nowSelected)
        XCTAssertEqual(decision.groups[0].choices, ["US", "JP"])
        XCTAssertEqual(decision.ending, .node("US"))
        XCTAssertEqual(decision.server, "us.example.com:443")
    }

    func testNestedGroupsAreFilledInOnlyWhenTheCurrentChoicesReachTheRecordedNode() throws {
        let request = try row(#","rule":"FINAL","policy":"Proxy","outbound":"HK","remote":"hk.example.com:8388""#)
        let groups = [group("Proxy", "select", "Auto", ["Auto", "HK", "JP"]), group("Auto", "url-test", "HK", ["HK", "JP"])]
        let decision = RequestDecision.make(request, groups: groups)
        XCTAssertEqual(decision.groups.map(\.name), ["Proxy", "Auto"])
        XCTAssertEqual(decision.groups.map(\.took), ["Auto", "HK"])
        XCTAssertNil(decision.groups[0].nowSelected, "Proxy did lead to Auto")
        XCTAssertEqual(RuleReading(rule: request.rule, position: nil).title, L("最终规则"))

        // Auto picks JP now: the path no longer reaches HK, so the chain stays as recorded and
        // Proxy says what it picks now.
        let moved = [groups[0], group("Auto", "url-test", "JP", ["HK", "JP"])]
        let recorded = RequestDecision.make(request, groups: moved)
        XCTAssertEqual(recorded.groups.map(\.name), ["Proxy"])
        XCTAssertEqual(recorded.groups[0].nowSelected, "Auto")
    }

    func testDirectAndRefusedRequestsEndWithoutANode() throws {
        let direct = RequestDecision.make(try row(#","rule":"IP-CIDR,192.168.0.0/16","policy":"DIRECT","outbound":"DIRECT","remote":"192.168.64.1:80""#), groups: [])
        XCTAssertEqual(direct.ending, .direct)
        // Answered here: no node, and no server of one.
        let local = RequestDecision.make(try row(#","rule":"Map Local","policy":"LOCAL-ANSWER","outbound":"LOCAL-ANSWER""#), groups: [])
        XCTAssertEqual(local.ending, .local)
        XCTAssertFalse(local.ending.connects)
        XCTAssertTrue(direct.groups.isEmpty)
        XCTAssertEqual(direct.server, "192.168.64.1:80")

        let refused = try row(#","rule":"DOMAIN,ads.example","policy":"REJECT","outbound":"REJECT""#)
        let decision = RequestDecision.make(refused, groups: [])
        XCTAssertEqual(decision.ending, .reject)
        XCTAssertNil(decision.server)
        XCTAssertEqual(RequestDecision.verdict(refused, httpStatus: nil, httpFailed: false), .refused)
    }

    func testTheVerdictReadsTheRecordedOutcome() throws {
        let done = try row(#","rule":"FINAL","policy":"DIRECT","outbound":"DIRECT""#)
        XCTAssertEqual(RequestDecision.verdict(done, httpStatus: nil, httpFailed: false), .done)
        XCTAssertEqual(RequestDecision.verdict(done, httpStatus: 404, httpFailed: false), .httpError(404))
        XCTAssertEqual(RequestDecision.verdict(done, httpStatus: nil, httpFailed: true), .failed)
    }

    /// The rule link reads what the rule matches first, its kind and place second, the raw text last.
    func testRulesReadBySemanticsBeforeTheirRawText() {
        let geoip = RuleReading(rule: "GEOIP-DAT,https://gh-proxy.example.net/https://github.com/x/geoip/releases/latest/download/geoip.dat|CN", position: 1)
        XCTAssertEqual(geoip.title, "GEOIP CN")
        XCTAssertEqual(geoip.detail, "规则集 geoip.dat · 第\u{00A0}1\u{00A0}条")
        XCTAssertTrue(geoip.raw.hasPrefix("GEOIP-DAT,https://"))
        let set = RuleReading(rule: "RULE-SET,https://rules.example.net/surge/Apple.list", position: 3)
        XCTAssertEqual(set.title, "规则集 Apple.list")
        XCTAssertEqual(set.detail, "第\u{00A0}3\u{00A0}条")
        let final = RuleReading(rule: "FINAL", position: 6)
        XCTAssertEqual(final.title, "最终规则")
        XCTAssertEqual(final.detail, "无其他规则命中 · 第\u{00A0}6\u{00A0}条")
        let suffix = RuleReading(rule: "DOMAIN-SUFFIX,openai.com", position: nil)
        XCTAssertEqual(suffix.title, "openai.com")
        XCTAssertEqual(suffix.detail, "域名后缀")
        XCTAssertEqual(RuleReading(rule: "GEOIP,cn", position: 2).title, "GEOIP CN")
    }
}
