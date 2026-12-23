import XCTest
import AppKit
import SwiftUI
@testable import SluiceApp

@MainActor final class RuleInlineEditTests: XCTestCase {
    func testLocalRowsMapToTheirProfileLinesInOrderAndSourceRowsStayOut() {
        let text = """
        [General]
        [Rule]
        DOMAIN-SUFFIX,a.com,Proxy
        SUBSCRIPTION-RULES,tpl
        DOMAIN-SUFFIX,a.com,Proxy
        FINAL,Proxy
        """
        let rows = [
            RuleRow(id: 1, type: "DOMAIN-SUFFIX", value: "a.com", policy: "Proxy", options: ""),
            RuleRow(id: 2, type: "DOMAIN", value: "t.com", policy: "DIRECT", options: "", source: "tpl", sourceID: "x"),
            RuleRow(id: 3, type: "DOMAIN-SUFFIX", value: "a.com", policy: "Proxy", options: ""),
            RuleRow(id: 4, type: "FINAL", value: "", policy: "Proxy", options: ""),
        ]
        let map = RuleView.localLines(rows: rows, text: text, path: "")
        XCTAssertEqual(map[1]?.line, 2)
        XCTAssertNil(map[2])
        XCTAssertEqual(map[3]?.line, 4)
        XCTAssertEqual(map[4]?.line, 5)
        XCTAssertTrue(map[4]?.isFinal == true)
    }

    func testInsertingBeforeALinePutsTheRuleThere() {
        var document = StructuredConfig("[Rule]\nDOMAIN,a.com,DIRECT\nFINAL,DIRECT\n")
        var rule = StructuredConfig.Rule(); rule.type = "DOMAIN"; rule.value = "b.com"; rule.policy = "DIRECT"
        document.insertRule(rule, before: 1)
        XCTAssertEqual(document.serialise(), "[Rule]\nDOMAIN,b.com,DIRECT\nDOMAIN,a.com,DIRECT\nFINAL,DIRECT\n")
    }
}
