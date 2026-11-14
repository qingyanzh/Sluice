import XCTest
@testable import SluiceApp

final class RuleCatalogTests: XCTestCase {
    func testEveryRuleTypeTheEditorReadsHasAnExplainedKind() {
        for type in StructuredConfig.Rule.types {
            let kind = RuleKind.kind(type)
            XCTAssertNotNil(kind, "\(type) needs a RuleKind")
            XCTAssertFalse(kind?.summary.isEmpty ?? true)
            XCTAssertFalse(kind?.detail.isEmpty ?? true)
        }
        XCTAssertEqual(RuleKind.kind("DEST-PORT")?.id, "DST-PORT")
        XCTAssertEqual(RuleKind.kind("network")?.id, "PROTOCOL")
    }

    func testValuesAreCheckedPerKind() {
        let check = { (type: String, value: String) in RuleKind.kind(type)!.problem(with: value) }
        XCTAssertNil(check("DOMAIN-SUFFIX", "google.com"))
        XCTAssertNotNil(check("DOMAIN-SUFFIX", "https://google.com/"))
        XCTAssertNil(check("IP-CIDR", "192.168.0.0/16"))
        XCTAssertNotNil(check("IP-CIDR", "192.168.0.1"))
        XCTAssertNotNil(check("IP-CIDR", "fc00::/7"))
        XCTAssertNil(check("IP-CIDR6", "fc00::/7"))
        XCTAssertNil(check("GEOIP", "CN"))
        XCTAssertNotNil(check("GEOIP", "China"))
        XCTAssertNil(check("IP-ASN", "AS13335"))
        XCTAssertNil(check("DST-PORT", "8000-9000"))
        XCTAssertNil(check("DST-PORT", ">1024"))
        XCTAssertNotNil(check("DST-PORT", "9000-8000"))
        XCTAssertNotNil(check("DST-PORT", "70000"))
        XCTAssertNil(check("SRC-IP", "192.168.1.20"))
        XCTAssertNil(check("PROTOCOL", "quic"))
        XCTAssertNotNil(check("URL-REGEX", "(unclosed"))
        XCTAssertNil(check("FINAL", ""))
        XCTAssertNotNil(check("RULE-SET", "rules.list"))
    }

    func testCombinedConditionsRoundTripAndAreChecked() throws {
        let value = "((DOMAIN-SUFFIX,example.com),(DST-PORT,443))"
        let parts = try XCTUnwrap(RuleKind.conditions(value))
        XCTAssertEqual(parts.map(\.type), ["DOMAIN-SUFFIX", "DST-PORT"])
        XCTAssertEqual(RuleKind.serialise(parts), value)
        XCTAssertNil(RuleKind.kind("AND")!.problem(with: value))
        XCTAssertNotNil(RuleKind.kind("NOT")!.problem(with: value), "NOT takes exactly one condition")
        XCTAssertNotNil(RuleKind.kind("AND")!.problem(with: "((RULE-SET,https://a.b/c))"), "rule sets cannot be nested")
        XCTAssertNotNil(RuleKind.kind("OR")!.problem(with: "((GEOIP,China))"))
    }
}
