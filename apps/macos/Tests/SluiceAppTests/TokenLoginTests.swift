import XCTest
import SluiceCodexShared
@testable import SluiceApp

final class TokenLoginTests: XCTestCase {
    private func event(_ source: String, at date: Date, login: String? = nil, account: String? = nil) -> TokenEvent {
        TokenEvent(date: date, source: source, model: "m", account: account, id: nil,
                   counts: .init(input: 1, cacheRead: 0, cacheWrite: 0, output: 0), login: login)
    }

    func testCurrentLoginDoesNotProveWhoWroteTheLine() {
        let now = Date()
        var timeline = ClaudeAccountTimeline()
        _ = timeline.note("A", at: now.addingTimeInterval(-3600))
        let logins = TokenLogins.Snapshot(codexEmail: "x@a.com", claudeEmail: "c@a.com", timeline: timeline)
        XCTAssertNil(TokenLogins.stamp(event("cli", at: now.addingTimeInterval(-60)), tool: .claude, logins: logins, now: now))
        XCTAssertNil(TokenLogins.stamp(event("cli", at: now.addingTimeInterval(-7200)), tool: .claude, logins: logins, now: now))
        XCTAssertEqual(TokenLogins.stamp(event("claude-desktop", at: now.addingTimeInterval(-600)), tool: .claude, logins: logins, now: now), "desktop:A")
        XCTAssertNil(TokenLogins.stamp(event("codex_cli_rs", at: now), tool: .codex, logins: logins, now: now))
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


    @MainActor func testWorkspaceConflictsOverrideHistoricalEmailGuessesConsistently() {
        let a = CodexAccount(id: "a", label: "A", email: "a@test", workspace: "ws-a")
        let b = CodexAccount(id: "b", label: "B", email: "b@test", workspace: "ws-b")
        let usage = event("cli", at: .now, login: "email:b@test", account: "ws-a")
        XCTAssertEqual(TokenUsageStore.codexAccount(usage, accounts: [a, b]), "A")
        XCTAssertTrue(TokenUsageStore.isCodexAccount(usage, a, among: [a, b]))
        XCTAssertFalse(TokenUsageStore.isCodexAccount(usage, b, among: [a, b]))
    }

    @MainActor func testRecordedUnknownDoesNotFollowALaterDesktopTimelineOrSoleAccount() {
        let now = Date(timeIntervalSince1970:1_800_000_000)
        var timeline = ClaudeAccountTimeline()
        _ = timeline.note("later",at:now-100)
        var usage = event("claude-desktop",at:now)
        usage.attributionRecorded = true
        XCTAssertNil(TokenUsageStore.claudeAccountKey(usage,timeline:timeline,soleAccount:"only"))
        let restored = TokenLedger.events(TokenLedger.file([usage],tool:.claude))
        XCTAssertNil(TokenUsageStore.claudeAccountKey(restored[0],timeline:timeline,soleAccount:"only"))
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
