import XCTest
@testable import SluiceApp

@MainActor final class ListReorderTests: XCTestCase {
    func testThePointerHalfPicksTheSlot() {
        XCTAssertEqual(ListReorder.gap(row: 3, y: 5, height: 30), 3)
        XCTAssertEqual(ListReorder.gap(row: 3, y: 20, height: 30), 4)
        // The open slot above a row belongs to the slot, not to the row's halves.
        XCTAssertEqual(ListReorder.gap(row: 3, y: 8, height: 42, inset: 12), 3)
        XCTAssertEqual(ListReorder.gap(row: 3, y: 30, height: 42, inset: 12), 4)
    }

    /// Down by one used to do nothing (the row was put "in front of" the row below it, where it
    /// already was); up and down are now the same rule.
    func testRowsMoveDownAndUpAlike() {
        let ids = [1, 2, 3, 4, 5]
        XCTAssertEqual(ListReorder.reordered(ids, moving: [2], gap: 3), [1, 3, 2, 4, 5])
        XCTAssertEqual(ListReorder.reordered(ids, moving: [4], gap: 1), [1, 4, 2, 3, 5])
        XCTAssertNil(ListReorder.reordered(ids, moving: [2], gap: 2))
        XCTAssertNil(ListReorder.reordered(ids, moving: [2], gap: 1))
        XCTAssertEqual(ListReorder.reordered(ids, moving: [1, 3], gap: 5), [2, 4, 5, 1, 3])
        XCTAssertEqual(ListReorder.reordered(ids, moving: [2, 5], gap: 0), [2, 5, 1, 3, 4])
    }

    func testThePayloadNamesItsListAndRows() {
        let text = ListReorder.payload([3, 1], list: "rules")
        XCTAssertEqual(ListReorder.ids(in: text, list: "rules"), [1, 3])
        XCTAssertNil(ListReorder.ids(in: text, list: "batch-Rule"))
        XCTAssertNil(ListReorder.ids(in: "google.com", list: "rules"))
    }

    // MARK: the rules page

    private let profile = """
    [Rule]
    DOMAIN-SUFFIX,a.com,Proxy
    DOMAIN-SUFFIX,b.com,Proxy
    SUBSCRIPTION-RULES,Feed
    DOMAIN-SUFFIX,c.com,DIRECT
    DOMAIN-SUFFIX,d.com,DIRECT
    FINAL,Proxy
    """

    /// The list as the core reports it: the source's rules where its line is.
    private var rows: [RuleRow] {
        [("DOMAIN-SUFFIX", "a.com", "Proxy", nil), ("DOMAIN-SUFFIX", "b.com", "Proxy", nil),
         ("DOMAIN", "s1.com", "Proxy", "Feed"), ("DOMAIN", "s2.com", "Proxy", "Feed"),
         ("DOMAIN-SUFFIX", "c.com", "DIRECT", nil), ("DOMAIN-SUFFIX", "d.com", "DIRECT", nil), ("FINAL", "", "Proxy", nil)]
            .enumerated().map { index, rule in
                RuleRow(id: index + 1, type: rule.0, value: rule.1, policy: rule.2, options: "", source: rule.3, sourceID: rule.3.map { _ in "\(index)" })
            }
    }

    private func ruleLines(_ text: String) -> [String] {
        ConfigText.lines(of: "Rule", in: text).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    func testALocalRuleMovesDownOneRow() throws {
        let local = RuleView.localLines(rows: rows, text: profile)
        let text = try XCTUnwrap(RuleView.reordered(rows: rows, local: local, moving: [1], gap: 2))
        XCTAssertEqual(ruleLines(text), ["DOMAIN-SUFFIX,b.com,Proxy", "DOMAIN-SUFFIX,a.com,Proxy", "SUBSCRIPTION-RULES,Feed",
                                         "DOMAIN-SUFFIX,c.com,DIRECT", "DOMAIN-SUFFIX,d.com,DIRECT", "FINAL,Proxy"])
    }

    func testSeveralRulesMoveTogetherPastTheSource() throws {
        let local = RuleView.localLines(rows: rows, text: profile)
        // a.com and b.com dropped between c.com and d.com.
        let text = try XCTUnwrap(RuleView.reordered(rows: rows, local: local, moving: [1, 2], gap: 5))
        XCTAssertEqual(ruleLines(text), ["SUBSCRIPTION-RULES,Feed", "DOMAIN-SUFFIX,c.com,DIRECT", "DOMAIN-SUFFIX,a.com,Proxy",
                                         "DOMAIN-SUFFIX,b.com,Proxy", "DOMAIN-SUFFIX,d.com,DIRECT", "FINAL,Proxy"])
    }

    func testTheSlotsAroundSourceRulesAndFinal() throws {
        let local = RuleView.localLines(rows: rows, text: profile)
        // Between the source's two rules: no line of its own to go to.
        XCTAssertNil(RuleView.reordered(rows: rows, local: local, moving: [5], gap: 3))
        // Just after the source's last rule: in front of c.com, which is where it is already.
        XCTAssertNil(RuleView.reordered(rows: rows, local: local, moving: [5], gap: 4))
        // Right after b.com (above the source): before the source's line.
        let text = try XCTUnwrap(RuleView.reordered(rows: rows, local: local, moving: [6], gap: 2))
        XCTAssertEqual(ruleLines(text)[2], "DOMAIN-SUFFIX,d.com,DIRECT")
        // Below FINAL, and FINAL itself, never move.
        XCTAssertNil(RuleView.reordered(rows: rows, local: local, moving: [1], gap: 7))
        XCTAssertNil(RuleView.reordered(rows: rows, local: local, moving: [7], gap: 0))
        // Source rules are not local: they do not move.
        XCTAssertNil(RuleView.reordered(rows: rows, local: local, moving: [3], gap: 0))
    }

    func testRulesMoveToTheTopAheadOfSourcesAndToTheEndBeforeFinal() throws {
        let local = RuleView.localLines(rows: rows, text: profile)
        let top = try XCTUnwrap(RuleView.movedToEdge(rows: rows, local: local, moving: [5, 6], top: true))
        XCTAssertEqual(ruleLines(top), ["DOMAIN-SUFFIX,c.com,DIRECT", "DOMAIN-SUFFIX,d.com,DIRECT", "DOMAIN-SUFFIX,a.com,Proxy",
                                        "DOMAIN-SUFFIX,b.com,Proxy", "SUBSCRIPTION-RULES,Feed", "FINAL,Proxy"])
        let bottom = try XCTUnwrap(RuleView.movedToEdge(rows: rows, local: local, moving: [1], top: false))
        XCTAssertEqual(ruleLines(bottom), ["DOMAIN-SUFFIX,b.com,Proxy", "SUBSCRIPTION-RULES,Feed", "DOMAIN-SUFFIX,c.com,DIRECT",
                                           "DOMAIN-SUFFIX,d.com,DIRECT", "DOMAIN-SUFFIX,a.com,Proxy", "FINAL,Proxy"])
        // Already first, already last, FINAL, or a source rule: nothing to do.
        XCTAssertNil(RuleView.movedToEdge(rows: rows, local: local, moving: [1], top: true))
        XCTAssertNil(RuleView.movedToEdge(rows: rows, local: local, moving: [6], top: false))
        XCTAssertNil(RuleView.movedToEdge(rows: rows, local: local, moving: [7], top: true))
        XCTAssertNil(RuleView.movedToEdge(rows: rows, local: local, moving: [3], top: true))
    }

    /// The system table hands a drop the dragged rows' profile lines; they map back to the rows,
    /// the selected ones first, and text that is not a movable local rule moves nothing.
    func testDroppedLinesMapBackToTheDraggedRows() {
        let local = RuleView.localLines(rows: rows, text: profile)
        XCTAssertEqual(RuleView.dragged(["DOMAIN-SUFFIX,c.com,DIRECT"], rows: rows, local: local, selection: []), [5])
        XCTAssertEqual(RuleView.dragged(["DOMAIN-SUFFIX,a.com,Proxy", "DOMAIN-SUFFIX,d.com,DIRECT"], rows: rows, local: local, selection: [1, 6]), [1, 6])
        // A source rule, FINAL, or text from elsewhere.
        XCTAssertNil(RuleView.dragged(["DOMAIN,s1.com,Proxy"], rows: rows, local: local, selection: []))
        XCTAssertNil(RuleView.dragged(["FINAL,Proxy"], rows: rows, local: local, selection: []))
        XCTAssertNil(RuleView.dragged(["DOMAIN,a.com,Proxy", "hello"], rows: rows, local: local, selection: []))
        XCTAssertNil(RuleView.dragged([], rows: rows, local: local, selection: []))
        // Two drops of the same line are two rows, never one twice.
        let twice = rows + [RuleRow(id: 8, type: "DOMAIN-SUFFIX", value: "a.com", policy: "Proxy", options: "")]
        let text = profile.replacingOccurrences(of: "FINAL,Proxy", with: "DOMAIN-SUFFIX,a.com,Proxy\nFINAL,Proxy")
        let both = RuleView.localLines(rows: twice, text: text)
        XCTAssertEqual(RuleView.dragged(["DOMAIN-SUFFIX,a.com,Proxy", "DOMAIN-SUFFIX,a.com,Proxy"], rows: twice, local: both, selection: [8]), [1, 8])
    }

    func testARuleKeyIgnoresSpacesAndCase() {
        XCTAssertEqual(RuleView.key(type: "domain-suffix", value: "a .com", policy: "Proxy"), RuleView.key(type: "DOMAIN-SUFFIX", value: "a.com", policy: "Proxy"))
        XCTAssertNotEqual(RuleView.key(type: "DOMAIN", value: "a.com", policy: "Proxy"), RuleView.key(type: "DOMAIN", value: "a.com", policy: "DIRECT"))
    }
}
