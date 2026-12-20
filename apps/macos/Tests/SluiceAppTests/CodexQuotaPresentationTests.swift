import XCTest
import SwiftUI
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

    func testSharedQuotaHuesAcrossThresholds() {
        for scheme: ColorScheme in [.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            func tint(_ remaining: Double) -> Color.Resolved {
                SavedAccountQuota(title: "", remaining: remaining, warning: 65, critical: 87).tint.resolve(in: environment)
            }
            let blue = DS.accent.resolve(in: environment)
            XCTAssertEqual(SavedAccountQuota(title: "", remaining: 12, warning: 0.65, critical: 0.87).tint.resolve(in: environment), tint(12))
            XCTAssertEqual(SavedAccountQuota(title: "", remaining: 5, warning: 90, critical: 70).tint.resolve(in: environment), blue)
            XCTAssertEqual(tint(36), blue)
            XCTAssertEqual(tint(35), Verdict.attention.fill.resolve(in: environment))
            XCTAssertEqual(tint(14), Verdict.attention.fill.resolve(in: environment))
            XCTAssertEqual(tint(13), Verdict.problem.fill.resolve(in: environment))
            XCTAssertEqual(SavedAccountQuota(title: "", remaining: 12).tint.resolve(in: environment), blue)
            XCTAssertEqual(tint(101), blue)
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
        XCTAssertEqual(quota.resetText(at: now), String(format: L("%lld 天 %lld 小时后重置"), 2, 4), "days away: whole hours, rounded up")
        quota.resetsAt = now.addingTimeInterval(6 * 86_400 + 23 * 3_600 + 30 * 60)
        XCTAssertEqual(quota.resetText(at: now), String(format: L("%lld 天后重置"), 7))
        quota.resetsAt = now.addingTimeInterval(2 * 86_400 + 3 * 3_600 + 4 * 60)
        quota.resetsAt = now.addingTimeInterval(30)
        XCTAssertEqual(quota.resetText(at: now), String(format: L("%lld 分钟后重置"), 1), "under an hour: minutes alone, no \"0 小时\"")
        quota.resetsAt = now.addingTimeInterval(3 * 3_600 + 5 * 60)
        XCTAssertEqual(quota.resetText(at: now), String(format: L("%lld 小时 %lld 分钟后重置"), 3, 5), "under a day: no \"0 天\"")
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

    func testFreshFiveHourQuotaUsesRenderTimeRatherThanThePreviousMinuteBoundary() {
        let now = Date(timeIntervalSince1970: 1_800_000_037)
        let boundary = EveryMinuteTimelineSchedule().entries(from: now, mode: .normal).first { _ in true }!
        let quota = SavedAccountQuota(title: "", remaining: 100,
                                      resetsAt: now.addingTimeInterval(300 * 60), windowMinutes: 300)
        XCTAssertLessThan(boundary, now, "the every-minute schedule starts before the actual render time")
        XCTAssertEqual(quota.resetText(at: boundary), String(format: L("%lld 小时 %lld 分钟后重置"), 5, 1),
                       "using the tick's timestamp reproduces the extra minute")
        XCTAssertEqual(quota.resetText(at: now), String(format: L("%lld 小时 %lld 分钟后重置"), 5, 0))
        XCTAssertEqual(quota.resetText(at: now.addingTimeInterval(61)),
                       String(format: L("%lld 小时 %lld 分钟后重置"), 4, 59))
        let later = SavedAccountQuota(title: "", remaining: 100,
                                     resetsAt: now.addingTimeInterval(301 * 60), windowMinutes: 300)
        XCTAssertEqual(later.resetText(at: now), String(format: L("%lld 小时 %lld 分钟后重置"), 5, 1),
                       "a genuinely later server reset is kept, never clamped to five hours")
    }
}
