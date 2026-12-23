import XCTest
@testable import SluiceApp

final class RuleSetSourcesTests: XCTestCase {
    func testRuleSetsAreReadFromRulesNestedOnesIncludedOnceEach() {
        let text = """
        [Rule]
        RULE-SET,https://r.example/ads.list,REJECT
        OR,((RULE-SET,https://r.example/ads.list),(DOMAIN-SET,https://r.example/cdn.txt)),DIRECT
        MRS-SET,https://r.example/cn.mrs|DIRECT,DIRECT
        DOMAIN,x.example,DIRECT
        FINAL,DIRECT
        [URL Rewrite]
        RULE-SET,https://not-a-rule.example,x
        """
        let sources = RuleSetSources.sources(in: text)
        XCTAssertEqual(sources.map(\.kind), ["RULE-SET", "DOMAIN-SET", "MRS-SET"])
        XCTAssertEqual(sources.map(\.source), ["https://r.example/ads.list", "https://r.example/cdn.txt", "https://r.example/cn.mrs"])
        XCTAssertEqual(RuleSetLabel.short("https://r.example/lists/ads.list"), "r.example / ads.list")
        XCTAssertEqual(RuleSetLabel.short("/Users/me/rules/local.list"), "local.list")
    }

    func testStatusDecodesWhatTheCoreSends() throws {
        let json = #"[{"source":"https://r.example/ads.list","kind":"RULE-SET","geosite":null,"remote":true,"entries":12,"updated_at":1700000000,"from":"network","error":null,"hits":3,"rules":[{"index":2,"rule":"RULE-SET,https://r.example/ads.list","policy":"REJECT"}]},{"source":"geosite.dat","kind":"DOMAIN-SET","geosite":"cn","entries":0,"rules":[]}]"#
        let sets = try JSONDecoder().decode([RuleSetStatus].self, from: Data(json.utf8))
        XCTAssertEqual(sets[0].rules.first?.policy, "REJECT")
        XCTAssertEqual(sets[0].hits, 3)
        XCTAssertEqual(sets[1].label, "GEOSITE cn")
    }

    /// `[Ruleset <name>]` is written in the profile: not a file the profile is missing.
    func testSectionsOfTheProfileAreNotFiles() {
        let text = "[Ruleset Media]\nDOMAIN,a.test\n[ Rule ]\n[Ruleset  Two Words ]\n[Rulesets]\n[Rule]\nRULE-SET,Media,Proxy\n"
        XCTAssertEqual(RuleSetSources.inlineNames(in: text), ["Media", "Two Words"])
        XCTAssertEqual(RuleSetLabel.origin("Media", from: "inline"), "写在配置中")
        XCTAssertEqual(RuleSetLabel.origin("Media", from: nil), "本地文件")
    }
}
