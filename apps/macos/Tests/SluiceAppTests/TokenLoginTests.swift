import XCTest
import SluiceCodexShared
@testable import SluiceApp

final class TokenLoginTests: XCTestCase {
    private func event(_ source: String, at date: Date, login: String? = nil, account: String? = nil) -> TokenEvent {
        TokenEvent(date: date, source: source, model: "m", account: account, id: nil,
                   counts: .init(input: 1, cacheRead: 0, cacheWrite: 0, output: 0), login: login)
    }

    func testFreshLinesAreStampedWithTheSignedInAccount() {
        let now = Date()
        var timeline = ClaudeAccountTimeline()
        _ = timeline.note("A", at: now.addingTimeInterval(-3600))
        let logins = TokenLogins.Snapshot(codexEmail: "x@a.com", claudeEmail: "c@a.com", timeline: timeline)
        XCTAssertEqual(TokenLogins.stamp(event("cli", at: now.addingTimeInterval(-60)), tool: .claude, logins: logins, now: now), "email:c@a.com")
        XCTAssertNil(TokenLogins.stamp(event("cli", at: now.addingTimeInterval(-7200)), tool: .claude, logins: logins, now: now))
        XCTAssertEqual(TokenLogins.stamp(event("claude-desktop", at: now.addingTimeInterval(-600)), tool: .claude, logins: logins, now: now), "desktop:A")
        XCTAssertEqual(TokenLogins.stamp(event("codex_cli_rs", at: now), tool: .codex, logins: logins, now: now), "email:x@a.com")
    }

    @MainActor func testStampedLoginsDecideTheAccount() {
        let a = CodexAccount(id: "1", label: "工作", email: "W@a.com", workspace: "ws")
        let b = CodexAccount(id: "2", label: "个人", email: "p@a.com", workspace: "ws")
        // Two logins share the workspace: only the stamped login tells them apart.
        XCTAssertNil(TokenUsageStore.codexAccount(event("c", at: .now, account: "ws"), accounts: [a, b]))
        XCTAssertEqual(TokenUsageStore.codexAccount(event("c", at: .now, login: "email:p@a.com", account: "ws"), accounts: [a, b]), "个人")
        XCTAssertTrue(TokenUsageStore.isCodexAccount(event("c", at: .now, login: "email:w@a.com"), a, among: [a, b]))
        XCTAssertEqual(TokenUsageStore.claudeAccountKey(event("cli", at: .now, login: "email:c@a.com"), timeline: .init()), "email:c@a.com")
        XCTAssertEqual(TokenUsageStore.claudeAccountKey(event("claude-desktop", at: .now, login: "desktop:B"), timeline: .init()), "B")
    }

    func testTheLedgerKeepsTheLogin() throws {
        let e = event("cli", at: Date(timeIntervalSince1970: 1_800_000_000), login: "email:c@a.com")
        let data = try JSONEncoder().encode(TokenLedger.file([e], tool: .claude))
        XCTAssertEqual(TokenLedger.events(try JSONDecoder().decode(TokenLedger.File.self, from: data)).first?.login, "email:c@a.com")
    }

    func testCodexEmailIsReadFromTheIDToken() throws {
        let claims = try JSONSerialization.data(withJSONObject: ["email": "Me@A.com"])
        let payload = claims.base64EncodedString().replacingOccurrences(of: "=", with: "")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try JSONSerialization.data(withJSONObject: ["tokens": ["id_token": "h.\(payload).s"]]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(TokenLogins.codexEmail(url), "me@a.com")
    }

    @MainActor func testRegionCodesReadTheSameInGeoIPAndGeoSite() {
        XCTAssertEqual(RuleCell.displayValue(type: "GEOSITE", value: "cn"), "CN")
        XCTAssertEqual(RuleCell.displayValue(type: "GEOSITE", value: "geolocation-!cn"), "geolocation-!CN")
        XCTAssertEqual(RuleCell.displayValue(type: "GEOSITE", value: "steam@cn"), "steam@CN")
        XCTAssertEqual(RuleCell.displayValue(type: "GEOSITE", value: "category-ads-all"), "category-ads-all")
        XCTAssertEqual(RuleCell.displayValue(type: "GEOIP", value: "cn"), "CN")
        XCTAssertEqual(RuleCell.displayValue(type: "DOMAIN", value: "cn"), "cn")
    }
}
