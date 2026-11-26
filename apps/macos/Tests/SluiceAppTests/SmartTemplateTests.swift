import XCTest
@testable import SluiceApp

final class SmartTemplateTests: XCTestCase {
    /// The core reports which template version a smart profile runs and where it came from.
    func testTemplateStatusDecodesAndReads() throws {
        let json = #"{"group":"Sluice 模板","url":"sluice:template/smart-cn","node_count":0,"template":{"version":2026112501,"from":"signed"}}"#
        let status = try JSONDecoder().decode(SubscriptionStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.template, TemplateInfo(version: 2026112501, from: "signed"))
        XCTAssertEqual(status.template?.versionText, "2026.11.25-01")
        XCTAssertEqual(TemplateInfo(version: 0, from: "builtin").versionText, L("未标版本"))
        XCTAssertEqual(TemplateInfo(version: 7, from: "builtin").versionText, "7")
        XCTAssertEqual(TemplateInfo(version: 1, from: "builtin").sourceText, L("应用内置"))
        XCTAssertEqual(TemplateInfo(version: 1, from: "signed-cache").sourceText, L("在线更新 · 最近一次检查失败"))
        // An ordinary subscription has none.
        let plain = try JSONDecoder().decode(SubscriptionStatus.self, from: Data(#"{"group":"A","url":"https://a.example","node_count":3}"#.utf8))
        XCTAssertNil(plain.template)
    }

    /// Mainland China by region or by time zone: an English system in Shanghai still gets the mainland template.
    func testSuggestionUsesRegionOrMainlandTimeZone() {
        XCTAssertEqual(SmartTemplate.suggested(region: "CN", timeZone: "America/Los_Angeles"), .cn)
        XCTAssertEqual(SmartTemplate.suggested(region: "US", timeZone: "Asia/Shanghai"), .cn)
        XCTAssertEqual(SmartTemplate.suggested(region: "HK", timeZone: "Asia/Hong_Kong"), .global)
        XCTAssertEqual(SmartTemplate.suggested(region: nil, timeZone: "Europe/London"), .global)
    }
}
