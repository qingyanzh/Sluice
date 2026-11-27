import XCTest
@testable import SluiceApp

final class PublicRuleSetsTests: XCTestCase {
    func testEveryCommonRuleSetIsAnHTTPSListWithAUniqueNameInAGroup() {
        let sets = PublicRuleSet.all
        XCTAssertEqual(Set(sets.map(\.name)).count, sets.count)
        XCTAssertEqual(Set(sets.map(\.url)).count, sets.count)
        for set in sets {
            XCTAssertTrue(set.url.hasPrefix("https://"), set.url)
            XCTAssertTrue(set.url.hasSuffix("/\(set.name).list"), set.url)
        }
        for group in PublicRuleSet.Group.allCases {
            XCTAssertFalse(sets.filter { $0.group == group }.isEmpty, group.rawValue)
        }
    }

    func testARulesAddressIsRecognisedAsACommonSet() {
        let openAI = PublicRuleSet.all.first { $0.name == "OpenAI" }!
        XCTAssertEqual(PublicRuleSet.named(" \(openAI.url) "), openAI)
        XCTAssertNil(PublicRuleSet.named("https://example.com/rules.list"))
    }
}
