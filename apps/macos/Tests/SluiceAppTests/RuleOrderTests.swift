import XCTest
@testable import SluiceApp

final class RuleOrderTests: XCTestCase {
    func testAPrependedRuleGoesBeforeATemplateImport() {
        var document = StructuredConfig("[Rule]\n# mine\nSUBSCRIPTION-RULES,Sluice 模板\nFINAL,默认出口\n")
        var rule = StructuredConfig.Rule()
        rule.type = "DOMAIN-SUFFIX"; rule.value = "google.com"; rule.policy = "REJECT"
        document.prependRule(rule)
        let lines = document.serialise().components(separatedBy: "\n")
        XCTAssertEqual(lines.firstIndex(of: "DOMAIN-SUFFIX,google.com,REJECT"), 2, "after the comment, before the import: \(lines)")
    }

    func testRenamingAGroupRenamesDNSRuleOutbounds() {
        let text = "[DNS Rule]\n{\"matcher\":\"FINAL\",\"outbound\":\"Old\",\"servers\":[\"https://1.1.1.1/dns-query\"]}\n{\"matcher\":\"FINAL\",\"outbound\":\"Other\"}\n"
        let renamed = PolicyChanges.renamingDNSRuleOutbound(from: "Old", to: "New", in: text)
        XCTAssertTrue(renamed.contains("\"outbound\":\"New\""))
        XCTAssertTrue(renamed.contains("\"outbound\":\"Other\""))
        XCTAssertFalse(renamed.contains("\"Old\""))
    }

    func testATemplateGroupCanBeOverriddenLocallyUnderItsOwnName() throws {
        let name = "@Sluice 模板/group/AI"
        let imported = PolicyGroup(group: name, type: "select", selected: "DIRECT", options: [GroupOption(name: "DIRECT", latencyMs: nil)])
        var group = StructuredConfig.Group()
        group.name = name; group.type = "select"; group.members = ["DIRECT"]
        let text = "[Proxy Group]\n默认出口 = select, DIRECT\n[Rule]\nFINAL,默认出口\n"
        let saved = try PolicyChanges.upsert(group, originalName: nil, usage: PolicyGroupUse(), in: text, knownGroups: [imported])
        XCTAssertTrue(saved.contains("\(name) = select"), saved)
        XCTAssertThrowsError(try PolicyChanges.upsert(group, originalName: nil, usage: PolicyGroupUse(), in: saved, knownGroups: [imported]), "a second local copy is a duplicate")
    }
}

final class LibraryImportNamingTests: XCTestCase {
    func testANestedImportedChainFollowsItsSiblingsNewName() {
        let library = NodeLibrary.header + "[Proxy Group]\nA = relay, X, Y\n"
        let (text, added) = NodeLibrary.addingNodes([], chains: ["A = relay, Entry, A直连", "B = relay, A, B直连"], to: library, taken: ["A": "chain", "X": "n", "Y": "n"])
        XCTAssertEqual(added, ["A 2", "B"])
        XCTAssertTrue(text.contains("B = relay, A 2, B直连"), text)
    }
}

final class FeedbackRedactionTests: XCTestCase {
    func testShareLinksOfEverySchemeAndJSONCredentialsAreRedacted() {
        let text = #"juicity://01010101-0101-0101-0101-010101010101:demo-secret@proxy.example:443 and {"password":"demo-secret","token":"demo-token"} and ssh://u:p@h:22"#
        let out = ReportCenter.redact(text)
        XCTAssertFalse(out.contains("demo-secret") || out.contains("demo-token") || out.contains("u:p@h"), out)
        XCTAssertTrue(ReportCenter.redact("password=a b").contains("[REDACTED]"))
    }
}
