import XCTest
import SluiceCodexShared
@testable import SluiceApp

final class CodexQuotaPresentationTests: XCTestCase {
    private func quota(_ minutes: Int?, name: String = "codex · primary") -> CodexQuota {
        CodexQuota(name: name, usedPercent: 56, windowMinutes: minutes, resetsAt: nil)
    }
    func testFiveHourAndWeeklyTitlesFollowActualWindowRatherThanBucketPosition() {
        XCTAssertEqual(CodexQuotaPresentation(quota(300)).title, L("五小时额度"))
        XCTAssertEqual(CodexQuotaPresentation(quota(10_080, name: "codex · secondary")).title, L("周额度"))
        XCTAssertEqual(CodexQuotaPresentation(quota(10_080)).title, L("周额度"))
        XCTAssertEqual(CodexQuotaPresentation(quota(300, name: "codex · secondary")).title, L("五小时额度"))
    }
    func testUnknownWindowDoesNotInventWeeklyOrMonthlyQuota() {
        for minutes in [15, 60, 1_440, 43_200, 20_160] {
            let title = CodexQuotaPresentation(quota(minutes)).title
            XCTAssertFalse(title.contains("primary")); XCTAssertFalse(title.contains("codex"))
            XCTAssertNotEqual(title, L("五小时额度")); XCTAssertNotEqual(title, L("周额度"))
        }
        XCTAssertEqual(CodexQuotaPresentation(quota(nil)).title, L("主要额度"))
        XCTAssertEqual(CodexQuotaPresentation(quota(-1, name: "codex · secondary")).title, L("其他额度"))
    }

    func testSharedQuotaColourBoundaries() {
        for remaining in [0.0, 10, 19.99] {
            XCTAssertEqual(SavedAccountQuota(title: "", remaining: remaining).tint, DS.quotaCritical)
        }
        for remaining in [20.0, 40, 50] {
            XCTAssertEqual(SavedAccountQuota(title: "", remaining: remaining).tint, DS.quotaCaution)
        }
        for remaining in [50.01, 100, nil] as [Double?] {
            XCTAssertEqual(SavedAccountQuota(title: "", remaining: remaining).tint, DS.accent)
        }
    }

    func testSharedResetCountdownUsesWindowAndRoundsUpPartialMinutes() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var quota = SavedAccountQuota(title: "", remaining: 50,
                                      resetsAt: now.addingTimeInterval(2 * 3_600 + 3 * 60 + 1),
                                      windowMinutes: 300)
        XCTAssertEqual(quota.resetText(at: now), String(format: L("%lld 小时 %lld 分钟后重置"), 2, 4))
        XCTAssertEqual(quota.resetText(at: now.addingTimeInterval(1)),
                       String(format: L("%lld 小时 %lld 分钟后重置"), 2, 3))
        quota.windowMinutes = 10_080
        quota.resetsAt = now.addingTimeInterval(2 * 86_400 + 3 * 3_600 + 4 * 60)
        XCTAssertEqual(quota.resetText(at: now), String(format: L("%lld 天 %lld 小时 %lld 分钟后重置"), 2, 3, 4))
        quota.resetsAt = now.addingTimeInterval(30)
        XCTAssertEqual(quota.resetText(at: now), String(format: L("%lld 天 %lld 小时 %lld 分钟后重置"), 0, 0, 1))
        quota.resetsAt = now
        XCTAssertEqual(quota.resetText(at: now), L("等待额度重置"))
        XCTAssertEqual(quota.resetText(at: now.addingTimeInterval(60)), L("等待额度重置"))
        quota.resetsAt = nil
        XCTAssertNil(quota.resetText(at: now))
    }

    func testUnknownWindowKeepsAbsoluteResetDate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for window in [nil, 60, 1_440, 20_160] as [Int?] {
            let quota = SavedAccountQuota(title: "", remaining: 50, resetsAt: now, windowMinutes: window)
            XCTAssertEqual(quota.resetText(at: now), L("重置：") + SavedAccountCard.compactDate(now))
        }
    }
}
