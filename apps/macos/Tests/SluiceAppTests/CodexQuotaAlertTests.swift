import XCTest
import SluiceCodexShared
@testable import SluiceApp

final class CodexQuotaAlertTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func account(_ id: String, session: Double?, week: Double?, apiKey: Bool = false, checked: TimeInterval = 0) -> CodexAccount {
        var account = CodexAccount(id: id, label: "\(id)@example.com", email: "\(id)@example.com", workspace: "w")
        if apiKey { account.authentication = "apiKey" }
        account.usage = [
            session.map { CodexQuota(name: "primary", usedPercent: $0, windowMinutes: 300, resetsAt: now.addingTimeInterval(3_600)) },
            week.map { CodexQuota(name: "secondary", usedPercent: $0, windowMinutes: 10_080, resetsAt: now.addingTimeInterval(200_000)) },
        ].compactMap { $0 }
        account.checkedAt = now.addingTimeInterval(checked)
        return account
    }

    private func snapshot(_ accounts: [CodexAccount], current: String = "a") -> CodexSnapshot {
        CodexSnapshot(accounts: accounts, currentID: current, desktopRunning: true, credentialWarning: nil)
    }

    func testUnusableAlternativesAreSkipped() {
        var failed = account("failed", session: 0, week: 0)
        failed.usageError = "expired"
        var unpaid = account("unpaid", session: 0, week: 0)
        unpaid.subscription = ChatGPTSubscription()
        unpaid.subscription?.delinquent = true
        let options = snapshot([account("a", session: 96, week: 30), failed, unpaid,
                                account("stale", session: 0, week: 0, checked: -1801),
                                account("fresh", session: 32, week: 35, checked: -1800)])
        XCTAssertEqual(CodexQuotaAdvisor.advice(options, threshold: 90, now: now)?.target, "fresh")
    }

    func testBillingStatusDistinguishesFreeEndingExpiredAndUnpaid() {
        var value = ChatGPTSubscription()
        value.willRenew = false
        value.expires = now.addingTimeInterval(30)
        XCTAssertEqual(value.status(at: now, fallbackPlan: "free"), .free)
        XCTAssertEqual(value.status(at: now, fallbackPlan: "plus"), .ending)
        XCTAssertEqual(value.status(at: now.addingTimeInterval(30), fallbackPlan: "plus"), .expired)
        value.delinquent = true
        XCTAssertEqual(value.status(at: now, fallbackPlan: "plus"), .unpaid)
    }

    func testTheMostUsedWindowOverTheLineDecidesAndTheRoomiestAccountIsSuggested() throws {
        let advice = try XCTUnwrap(CodexQuotaAdvisor.advice(snapshot([
            account("a", session: 92, week: 96),
            account("b", session: 10, week: 50),
            account("c", session: 30, week: 20),
            account("api", session: nil, week: nil, apiKey: true),
        ]), threshold: 90, now: now))
        XCTAssertEqual(advice.window, "secondary")
        XCTAssertEqual(advice.title, "周额度")
        XCTAssertEqual(advice.used, 96, accuracy: 0.001)
        XCTAssertEqual(advice.target, "c")
        XCTAssertEqual(advice.targetRemaining ?? 0, 70, accuracy: 0.001)
        XCTAssertFalse(advice.exhausted)
    }

    func testNoAlertUnderTheLineWhenOffOrWithoutAReading() {
        XCTAssertNil(CodexQuotaAdvisor.advice(snapshot([account("a", session: 50, week: 80)]), threshold: 90, now: now))
        XCTAssertNil(CodexQuotaAdvisor.advice(snapshot([account("a", session: 99, week: 99)]), threshold: 0, now: now))
        XCTAssertNil(CodexQuotaAdvisor.advice(snapshot([account("a", session: nil, week: nil)]), threshold: 90, now: now))
        XCTAssertNil(CodexQuotaAdvisor.advice(snapshot([account("a", session: 99, week: 99, apiKey: true)]), threshold: 90, now: now))
        XCTAssertNil(CodexQuotaAdvisor.advice(nil, threshold: 90, now: now))
    }

    func testAPassedResetCountsAsFullAndAccountsOverTheLineAreNotSuggested() throws {
        var stale = account("b", session: 100, week: 10)
        stale.usage[0].resetsAt = now.addingTimeInterval(-60)
        let advice = try XCTUnwrap(CodexQuotaAdvisor.advice(snapshot([
            account("a", session: 100, week: 40), stale, account("c", session: 95, week: 0),
        ]), threshold: 90, now: now))
        XCTAssertTrue(advice.exhausted)
        XCTAssertEqual(advice.target, "b")
        XCTAssertNil(CodexQuotaAdvisor.advice(snapshot([account("a", session: 100, week: 40), account("c", session: 95, week: 0)]),
                                              threshold: 90, now: now)?.target)
    }

    @MainActor func testTheWordsNameTheServiceTheAccountAndWhereToGo() throws {
        let snapshot = snapshot([account("a", session: 92, week: 10), account("b", session: 0, week: 0)])
        let advice = try XCTUnwrap(CodexQuotaAdvisor.advice(snapshot, threshold: 90, now: now))
        let text = CodexQuotaWatch.text(advice, snapshot: snapshot, privacy: PrivacyDisplay(), now: now)
        XCTAssertEqual(text.title, "ChatGPT 五小时额度即将用完")
        XCTAssertTrue(text.hint.hasPrefix("a@example.com · 剩余 8%"))
        XCTAssertTrue(text.hint.hasSuffix("可切换到 b@example.com（剩余 100%）"))
    }

    @MainActor func testTheWatchAlertsOncePerStageAndClearsWhenItNoLongerHolds() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "CodexQuotaWatchTests"))
        defaults.removePersistentDomain(forName: "CodexQuotaWatchTests")
        AppEvents.shared.remove([.codexQuota])
        var delivered: [String?] = []
        let watch = CodexQuotaWatch(defaults: defaults) { _, _, target in delivered.append(target) }
        let near = snapshot([account("a", session: 92, week: 10), account("b", session: 0, week: 0)])
        watch.evaluate(near, accountsOn: true, now: now)
        watch.evaluate(near, accountsOn: true, now: now)
        XCTAssertEqual(delivered, ["b"])
        XCTAssertEqual(AppEvents.shared.items.filter { $0.notice.code == .codexQuota }.count, 1)
        watch.evaluate(snapshot([account("a", session: 100, week: 10), account("b", session: 0, week: 0)]), accountsOn: true, now: now)
        XCTAssertEqual(delivered.count, 2)
        XCTAssertEqual(AppEvents.shared.items.filter { $0.notice.code == .codexQuota }.count, 1)
        // Switched to the roomy account: the alert goes.
        watch.evaluate(snapshot([account("a", session: 100, week: 10), account("b", session: 0, week: 0)], current: "b"), accountsOn: true, now: now)
        XCTAssertTrue(AppEvents.shared.items.filter { $0.notice.code == .codexQuota }.isEmpty)
        watch.evaluate(near, accountsOn: false, now: now)
        XCTAssertEqual(delivered.count, 2)
    }

    @MainActor func testRemovingNothingLeavesTheEventListUntouched() {
        let events = AppEvents()
        _ = events.post(NoticeCatalog.codexQuota(title: "t", reason: nil, exhausted: false, key: "k"))
        var changes = 0
        let watch = events.objectWillChange.sink { changes += 1 }
        events.remove([.claudeQuota])
        XCTAssertEqual(changes, 0)
        events.remove([.codexQuota])
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(events.items.isEmpty)
        watch.cancel()
    }
}
