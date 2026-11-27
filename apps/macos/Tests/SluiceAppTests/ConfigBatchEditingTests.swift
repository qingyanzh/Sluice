import XCTest
@testable import SluiceApp

final class ConfigBatchEditingTests: XCTestCase {
    func testRulePatchChangesOnlySelectedFieldsAndPreservesUnknownLines() throws {
        let text = "[Rule]\r\n# keep\r\n  DOMAIN,a.test,DIRECT,no-resolve\r\nFUTURE,unknown\r\nDOMAIN,b.test,REJECT,other\r\nFINAL,DIRECT\r\n"
        var document = StructuredConfig(text)
        let selected = Set(document.rules.prefix(2).map(\.id))
        try document.applyBatch(.init(policy: "REJECT"), to: selected, in: "Rule")
        XCTAssertEqual(document.rules.map { $0.value.policy }, ["REJECT", "REJECT", "DIRECT"])
        XCTAssertEqual(document.rules.map { $0.value.options }, ["no-resolve", "other", ""])
        XCTAssertTrue(document.serialise().contains("\r\n# keep\r\n  DOMAIN,a.test,REJECT,no-resolve\r\nFUTURE,unknown\r\n"))
        try document.applyBatch(.init(options: ""), to: selected, in: "Rule")
        XCTAssertEqual(document.rules.map { $0.value.options }, ["", "", ""])
    }

    func testInvalidBatchIsAtomicAndRejectsStaleSelection() throws {
        let text = "[Rule]\nDOMAIN,a.test,DIRECT\nFINAL,DIRECT\n"
        var document = StructuredConfig(text)
        let ids = Set(document.rules.map(\.id))
        XCTAssertThrowsError(try document.applyBatch(.init(policy: "REJECT", options: "bad\nvalue"), to: ids, in: "Rule"))
        XCTAssertEqual(document.serialise(), text)
        XCTAssertThrowsError(try document.applyBatch(.init(policy: "REJECT"), to: ids.union([500]), in: "Rule"))
        XCTAssertEqual(document.serialise(), text)
        XCTAssertThrowsError(try document.applyBatch(.init(policy: "missing"), to: ids, in: "Rule"))
        XCTAssertEqual(document.serialise(), text)
    }

    func testGroupPatchKeepsNamesMembersSourcesAndFutureParameters() throws {
        let text = "[Proxy Group]\nA = select, DIRECT, use=one|two, future=yes\nB = fallback, A, interval=60, tolerance=50\nC = select, REJECT\n"
        var document = StructuredConfig(text)
        let selected = Set(document.groups.prefix(2).map(\.id))
        try document.applyBatch(.init(groupType: "url-test", url: "https://example.test/check", interval: "300"), to: selected, in: "Proxy Group")
        XCTAssertEqual(document.groups.map { $0.value.name }, ["A", "B", "C"])
        XCTAssertEqual(document.groups.map { $0.value.members }, [["DIRECT"], ["A"], ["REJECT"]])
        XCTAssertEqual(document.groups[0].value.sources, ["one", "two"])
        XCTAssertEqual(document.groups[0].value.parameter("future"), "yes")
        XCTAssertEqual(document.groups[1].value.parameter("tolerance"), "50")
        XCTAssertEqual(document.groups.map { $0.value.type }, ["url-test", "url-test", "select"])
        let saved = document.serialise()
        XCTAssertThrowsError(try document.applyBatch(.init(interval: "-1"), to: selected, in: "Proxy Group"))
        XCTAssertEqual(document.serialise(), saved)
    }

    func testBatchDeleteUsesOriginalLineIDsAndKeepsComments() throws {
        var document = StructuredConfig("[Rule]\nDOMAIN,a.test,DIRECT\n# keep\nDOMAIN,b.test,REJECT\n\nFINAL,DIRECT\n[Host]\nx=1.2.3.4\n")
        try document.deleteBatch(Set(document.rules.prefix(2).map(\.id)), in: "Rule")
        XCTAssertEqual(document.serialise(), "[Rule]\n# keep\n\nFINAL,DIRECT\n[Host]\nx=1.2.3.4\n")
    }

    func testGroupDeletionRejectsExternalReferencesButAllowsSelectedInternalReferences() throws {
        let text = "[Proxy Group]\nA = select, DIRECT\nB = select, A\nC = select, REJECT\n[Rule]\nFINAL,C\n"
        var document = StructuredConfig(text)
        XCTAssertThrowsError(try document.deleteBatch([document.groups[0].id], in: "Proxy Group"))
        XCTAssertEqual(document.serialise(), text)
        XCTAssertThrowsError(try document.deleteBatch([document.groups[2].id], in: "Proxy Group"))
        XCTAssertEqual(document.serialise(), text)
        try document.deleteBatch(Set(document.groups.prefix(2).map(\.id)), in: "Proxy Group")
        XCTAssertEqual(document.groups.map { $0.value.name }, ["C"])
    }

    func testMoveMultipleBlocksKeepsOrderCommentsAndReturnsNewSelection() {
        let text = "[Rule]\r\nDOMAIN,a.test,DIRECT\r\n# stays here\r\nDOMAIN,b.test,DIRECT\r\nDOMAIN,c.test,DIRECT\r\n\r\nDOMAIN,d.test,DIRECT\r\nDOMAIN,e.test,DIRECT\r\nFINAL,DIRECT\r\n"
        var document = StructuredConfig(text)
        let ids = document.rules.map(\.id)
        let moved = document.moveBatch([ids[1], ids[2], ids[4]], by: -1, in: "Rule")
        XCTAssertEqual(document.rules.map { $0.value.value }, ["b.test", "c.test", "a.test", "e.test", "d.test", ""])
        XCTAssertEqual(moved, [ids[0], ids[1], ids[3]])
        XCTAssertTrue(document.serialise().contains("DOMAIN,b.test,DIRECT\r\n# stays here\r\nDOMAIN,c.test,DIRECT"))
        let restored = document.moveBatch(moved, by: 1, in: "Rule")
        XCTAssertEqual(restored, [ids[1], ids[2], ids[4]])
        XCTAssertEqual(document.serialise(), text)
    }

    func testDraggingRowsPutsThemInFrontOfTheDropTargetInTheirOrder() {
        let text = "[Rule]\nDOMAIN,a.test,DIRECT\nDOMAIN,b.test,DIRECT\nDOMAIN,c.test,DIRECT\nDOMAIN,d.test,DIRECT\nFINAL,DIRECT\n"
        var document = StructuredConfig(text)
        let ids = document.rules.map(\.id)
        let moved = document.moveBatch([ids[3], ids[1]], before: ids[0], in: "Rule")
        XCTAssertEqual(document.rules.map { $0.value.value }, ["b.test", "d.test", "a.test", "c.test", ""])
        XCTAssertEqual(moved, [ids[0], ids[1]], "the moved rows stay selected where they landed")
        XCTAssertEqual(document.moveBatch([ids[0]], before: ids[0], in: "Rule"), [ids[0]], "dropping a row on itself changes nothing")
        _ = document.moveBatch([ids[0]], before: nil, in: "Rule")
        XCTAssertEqual(document.rules.map { $0.value.value }, ["d.test", "a.test", "c.test", "", "b.test"], "no target means the end")
    }

    /// Dragging a rule in the “规则” page list puts it in front of the rule dropped on; FINAL
    /// takes drops but never moves itself.
    func testARuleDraggedOntoAnotherGoesInFrontOfIt() throws {
        let text = "[Rule]\nDOMAIN,a.example,DIRECT\nDOMAIN,b.example,DIRECT\nDOMAIN,c.example,DIRECT\nFINAL,DIRECT\n"
        let rules = StructuredConfig(text).rules
        let edit = { (index: Int) in InlineRuleEdit(line: rules[index].id, rule: rules[index].value, snapshot: text) }
        let moved = try XCTUnwrap(InlineRuleEdit.reordering(edit(2), before: edit(0)))
        XCTAssertEqual(StructuredConfig(moved).rules.map(\.value.value), ["c.example", "a.example", "b.example", ""])
        let last = try XCTUnwrap(InlineRuleEdit.reordering(edit(0), before: edit(3)))
        XCTAssertEqual(StructuredConfig(last).rules.map(\.value.value), ["b.example", "c.example", "a.example", ""])
        XCTAssertNil(InlineRuleEdit.reordering(edit(3), before: edit(0)), "FINAL stays last")
        XCTAssertNil(InlineRuleEdit.reordering(edit(1), before: edit(1)))
    }
}
