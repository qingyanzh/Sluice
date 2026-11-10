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
}
