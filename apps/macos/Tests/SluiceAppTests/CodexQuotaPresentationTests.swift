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

    func testSharedQuotaHuesAndBrightnessAcrossThresholds() {
        for scheme: ColorScheme in [.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            func tint(_ remaining: Double) -> Color.Resolved {
                SavedAccountQuota(title: "", remaining: remaining).tint.resolve(in: environment)
            }
            func luminance(_ color: Color.Resolved) -> Float {
                0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
            }

            let blue = tint(50.01)
            XCTAssertGreaterThan(blue.linearBlue, blue.linearGreen)
            XCTAssertGreaterThan(blue.linearGreen, blue.linearRed)
            for yellow in [tint(50), tint(20)] {
                XCTAssertGreaterThan(yellow.linearRed, yellow.linearGreen)
                XCTAssertGreaterThan(yellow.linearGreen, yellow.linearBlue)
            }
            let red = tint(19.99)
            XCTAssertGreaterThan(red.linearRed, red.linearBlue)
            XCTAssertGreaterThan(red.linearBlue, red.linearGreen)

            let brightness = [100.0, 75, 50.01, 50, 35, 20, 19.99, 10, 0].map { luminance(tint($0)) }
            for (higherQuota, lowerQuota) in zip(brightness, brightness.dropFirst()) {
                XCTAssertGreaterThan(higherQuota, lowerQuota)
            }
            XCTAssertEqual(luminance(blue), luminance(tint(50)), accuracy: 0.003)
            XCTAssertEqual(luminance(tint(20)), luminance(red), accuracy: 0.003)
            XCTAssertEqual(tint(100), DS.accent.resolve(in: environment))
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
