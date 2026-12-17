import XCTest
@testable import SluiceApp

/// A profile keeps one final rule, whichever way a rule is written (`StructuredConfig.secondFinal`).
final class SecondFinalRuleTests: XCTestCase {
    private let profile = "[Rule]\nDOMAIN,a.example,DIRECT\nFINAL,Proxy\n"

    private func rule(_ line: String) throws -> StructuredConfig.Rule {
        try XCTUnwrap(StructuredConfig("[Rule]\n\(line)\n").rules.first?.value)
    }

    func testAnotherFinalIsRefused() throws {
        let document = StructuredConfig(profile)
        let final = try rule("FINAL,DIRECT")
        XCTAssertTrue(document.secondFinal(final, at: nil), "added")
        let domain = try XCTUnwrap(document.rules.first { !$0.value.isFinal })
        XCTAssertTrue(document.secondFinal(final, at: domain.id), "another rule turned into a final one")
    }

    func testTheFinalRuleItselfAndOtherRulesPass() throws {
        let document = StructuredConfig(profile)
        let existing = try XCTUnwrap(document.rules.first { $0.value.isFinal })
        XCTAssertFalse(document.secondFinal(try rule("FINAL,DIRECT"), at: existing.id), "the final rule edited")
        XCTAssertFalse(document.secondFinal(try rule("DOMAIN,b.example,Proxy"), at: nil))
        XCTAssertFalse(StructuredConfig("[Rule]\nDOMAIN,a.example,DIRECT\n").secondFinal(try rule("FINAL,DIRECT"), at: nil),
                       "a profile without one may add it")
    }
}
