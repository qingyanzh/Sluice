import XCTest
@testable import SluiceApp

/// The rules page's hit counts come from the running core by place (`RuleHits.byRow`), and only
/// where the core has the same rule there: the profile on disk may have changed since it loaded.
final class RuleHitsTests: XCTestCase {
    func testCountsGoToTheRowAtTheSamePlaceWithTheSameRule() {
        let rows = [
            RuleRow(id: 1, type: "DOMAIN", value: "a.example", policy: "REJECT", options: ""),
            RuleRow(id: 2, type: "DOMAIN-SUFFIX", value: "b.example", policy: "DIRECT", options: ""),
            RuleRow(id: 3, type: "FINAL", value: "", policy: "DIRECT", options: ""),
        ]
        let hits = [
            RuleHits(index: 0, rule: "DOMAIN,a.example", policy: "REJECT", hits: 4),
            RuleHits(index: 1, rule: "DOMAIN-SUFFIX,changed.example", policy: "DIRECT", hits: 9),
            RuleHits(index: 2, rule: "FINAL", policy: "DIRECT", hits: 12),
        ]
        XCTAssertEqual(RuleHits.byRow(hits, rows: rows), [1: 4, 3: 12], "a rule the core has otherwise shows no count")
    }
}
