import XCTest
@testable import SluiceApp

/// Save in an editing sheet waits for a change that checks (`EditedForm`), the rule the in-place
/// pages keep with `FormSaveRow` and `Core.formDrafts`: what is compared is the value as it would
/// be written, so opening an entry and settling it into the form is no change.
@MainActor final class EditedFormTests: XCTestCase {
    func testSaveWaitsForAChangeThatChecks() {
        XCTAssertFalse(EditedForm.canSave("a", opened: "a", isNew: false, valid: true), "Nothing changed yet")
        XCTAssertTrue(EditedForm.canSave("b", opened: "a", isNew: false, valid: true))
        XCTAssertFalse(EditedForm.canSave("b", opened: "a", isNew: false, valid: false), "A change that does not check")
        XCTAssertFalse(EditedForm.canSave("a", opened: nil, isNew: false, valid: true), "Before the editor knows what it opened")
        XCTAssertTrue(EditedForm.canSave("a", opened: nil, isNew: true, valid: true), "A new entry is added once it checks, prefilled or not")
        XCTAssertFalse(EditedForm.canSave("", opened: nil, isNew: true, valid: false))
    }

    func testARuleSettlingIntoTheFormIsNoChange() throws {
        let opened = try XCTUnwrap(StructuredConfig.Rule(line: "DEST-PORT,443,Proxy"))
        var settled = opened
        settled.type = "DST-PORT"  // what the sheet does on appearing
        XCTAssertEqual(RuleConfigSheet.written(settled), RuleConfigSheet.written(opened))
        var spaced = settled; spaced.value = " 443 "
        XCTAssertEqual(RuleConfigSheet.written(spaced), RuleConfigSheet.written(opened), "Trimmed on save, so no change")
        var edited = settled; edited.policy = "DIRECT"
        XCTAssertNotEqual(RuleConfigSheet.written(edited), RuleConfigSheet.written(opened))
        var back = edited; back.policy = "Proxy"
        XCTAssertEqual(RuleConfigSheet.written(back), RuleConfigSheet.written(opened), "Changed back is no change")
    }

    func testAGroupIsComparedAsItIsWritten() throws {
        let opened = try XCTUnwrap(StructuredConfig.Group(line: "Auto = url-test, HK, JP, tolerance=50"))
        let written = GroupConfigSheet.written(opened)
        XCTAssertEqual(written.parameter("latency-metric"), "first-response", "A tolerance alone was written in first responses")
        XCTAssertEqual(StructuredConfig.Group(line: written.serialised), written, "What is written reads back the same")
        var renamed = opened; renamed.name = " Auto "
        XCTAssertEqual(GroupConfigSheet.written(renamed).serialised, written.serialised)
        var edited = opened; edited.members.append("SG")
        XCTAssertNotEqual(GroupConfigSheet.written(edited).serialised, written.serialised)
    }

    /// VM round 25: an existing rule set on a path relative to the profile could not be saved.
    func testAnExistingRelativeRuleSetSavesOnceChanged() throws {
        let opened = try XCTUnwrap(StructuredConfig.Rule(line: "RULE-SET,rules/custom.list,Proxy"))
        let valid = { (rule: StructuredConfig.Rule) in RuleKind.kind(rule.type)?.problem(with: rule.value) == nil }
        XCTAssertTrue(valid(opened), "the core reads this path, so the sheet does too")
        XCTAssertFalse(EditedForm.canSave(RuleConfigSheet.written(opened), opened: RuleConfigSheet.written(opened), isNew: false, valid: valid(opened)))
        var edited = opened; edited.options = "no-resolve"
        XCTAssertTrue(EditedForm.canSave(RuleConfigSheet.written(edited), opened: RuleConfigSheet.written(opened), isNew: false, valid: valid(edited)))
    }

    func testAChainIsComparedByItsHops() throws {
        let group = try XCTUnwrap(StructuredConfig.Group(line: "Chain = relay, A, B"))
        let opened = ProxyChainEditor.written(group, hops: ProxyChainHop.editable(group.members))
        XCTAssertEqual(ProxyChainEditor.written(group, hops: ProxyChainHop.editable(["A", "B"])), opened, "New hop ids are no change")
        XCTAssertNotEqual(ProxyChainEditor.written(group, hops: ProxyChainHop.editable(["B", "A"])), opened)
    }

    func testProfileEntriesAreComparedByTheirLine() throws {
        let host = try XCTUnwrap(DNSHostEntry(line: "example.com = 192.0.2.1"))
        let opened = ProfileConfigEntrySheet.written(section: "Host", host: host, rule: DNSRuleEntry(), rewrite: RewriteEntry(kind: .url)).line
        var spaced = host; spaced.address = " 192.0.2.1 "
        XCTAssertEqual(ProfileConfigEntrySheet.written(section: "Host", host: spaced, rule: DNSRuleEntry(), rewrite: RewriteEntry(kind: .url)).line, opened)
        var edited = host; edited.address = "192.0.2.2"
        XCTAssertNotEqual(ProfileConfigEntrySheet.written(section: "Host", host: edited, rule: DNSRuleEntry(), rewrite: RewriteEntry(kind: .url)).line, opened)
    }

    func testModuleArgumentsAreComparedAsSaved() {
        let entry = ModuleEntry(name: "M", location: "https://example.test/m.sgmodule", arguments: [("region", "HK"), ("other", "1")], updateInterval: 86400)
        let declared = [["region", "HK"]]
        let opened = ModuleArgumentsSheet.updated(entry, declared: declared, values: ["region": "HK", "other": "1"], hours: 24)
        XCTAssertEqual(ModuleArgumentsSheet.updated(entry, declared: declared, values: ["region": " HK "], hours: 24), opened)
        XCTAssertNotEqual(ModuleArgumentsSheet.updated(entry, declared: declared, values: ["region": "JP"], hours: 24), opened)
        XCTAssertNotEqual(ModuleArgumentsSheet.updated(entry, declared: declared, values: ["region": "HK"], hours: 12), opened)
    }
}

/// VM round 26: with modules loaded, the rules come from the core's list, which prints a rule set
/// without its options; the profile's own rows take them from the profile line.
@MainActor final class RuleRowOptionsTests: XCTestCase {
    func testAProfileRuleSetShowsItsNoResolve() {
        let text = "[Rule]\nRULE-SET,rules/custom.list,Proxy,no-resolve\nFINAL,DIRECT\n"
        let fromCore = [RuleRow(id: 1, type: "RULE-SET", value: "rules/custom.list", policy: "Proxy", options: ""),
                        RuleRow(id: 2, type: "FINAL", value: "", policy: "DIRECT", options: "")]
        let rows = RuleView.withProfileOptions(fromCore, lines: RuleView.localLines(rows: fromCore, text: text))
        XCTAssertEqual(rows[0].options, "no-resolve")
        XCTAssertEqual(rows[1].options, "")
    }
}
