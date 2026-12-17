import XCTest
@testable import SluiceApp

/// Where a rule came from, as the rules page names it (`RuleOrigin`): the core names a module's
/// rules since 12-17; only a template's rule can be turned off from the page.
final class RuleOriginTests: XCTestCase {
    private func row(source: String? = nil, id: String? = nil, kind: String? = nil) -> RuleRow {
        RuleRow(id: 1, type: "DOMAIN", value: "a.example", policy: "REJECT", options: "", source: source, sourceID: id, sourceKind: kind)
    }

    func testAModuleRuleNamesItsModuleAndCannotBeTurnedOffHere() {
        let rule = row(source: "Ads", id: "0", kind: "module")
        let origin = RuleOrigin(rule: rule, local: false)
        XCTAssertTrue(origin.isModule)
        XCTAssertEqual(origin.short, "Ads")
        XCTAssertEqual(origin.long, L("来自模块「Ads」"))
        XCTAssertFalse(rule.fromTemplate, "skip= belongs to SUBSCRIPTION-RULES, not to modules")
    }

    func testATemplateRuleAndOlderCoresReadAsBefore() {
        let template = row(source: "Sluice", id: "r12", kind: "template")
        XCTAssertTrue(template.fromTemplate)
        XCTAssertFalse(RuleOrigin(rule: template, local: false).isModule)
        XCTAssertTrue(row(source: "Sluice", id: "r12").fromTemplate, "no kind: a template's, as older cores said")
        let unnamed = RuleOrigin(rule: row(), local: false)
        XCTAssertTrue(unnamed.isModule)
        XCTAssertEqual(unnamed.short, L("来自模块"))
        XCTAssertEqual(RuleOrigin(rule: row(), local: true).short, L("本地"))
    }
}
