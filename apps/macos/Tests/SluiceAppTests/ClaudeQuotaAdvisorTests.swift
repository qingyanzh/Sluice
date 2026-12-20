import XCTest
import SluiceCodexShared
import SluiceClaudeShared
@testable import SluiceApp

final class ClaudeQuotaAdvisorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(session: Double?, week: Double?, sessionReset: TimeInterval = 3600,
                       checked: TimeInterval = 0, authentication: String? = nil) -> ClaudeAccountUsageEntry {
        let snapshot = ClaudeUsage.Snapshot(
            session: session.map { .init(remaining: $0, reset: now.addingTimeInterval(sessionReset)) },
            week: week.map { .init(remaining: $0, reset: now.addingTimeInterval(86_400)) },
            checkedAt: now.addingTimeInterval(checked))
        return .init(snapshot: snapshot, email: nil, plan: nil, authentication: authentication)
    }

    func testStaleBackupCannotWinOverFreshReading() {
        let usage = ["a": entry(session: 3, week: 4), "b": entry(session: 99, week: 99, checked: -1801),
                     "c": entry(session: 42, week: 41, checked: -1800)]
        let advice = ClaudeQuotaAdvisor.advice(active: "a", keys: ["a", "b", "c"], usage: usage, threshold: 90, now: now)
        XCTAssertEqual(advice?.target, "c")
    }

    func testObservedTimeExcludesSleepAndResetsOnCloseAndSwitch() {
        var session = ClaudeSession()
        session.observe("a", paused: false, at: now)
        session.observe("a", paused: true, at: now.addingTimeInterval(60))
        session.observe("a", paused: true, at: now.addingTimeInterval(70))
        session.observe("a", paused: false, at: now.addingTimeInterval(600))
        XCTAssertEqual(session.elapsed(at: now.addingTimeInterval(610)), 70)
        session.observe("b", paused: false, at: now.addingTimeInterval(620))
        XCTAssertEqual(session.elapsed(at: now.addingTimeInterval(630)), 10)
        session.observe(nil, paused: false, at: now.addingTimeInterval(650))
        session.observe("b", paused: false, at: now.addingTimeInterval(700))
        XCTAssertEqual(session.elapsed(at: now.addingTimeInterval(705)), 5)
    }

    func testUnderTheLineGivesNoAdvice() {
        let usage = ["default": entry(session: 50, week: 80)]
        XCTAssertNil(ClaudeQuotaAdvisor.advice(active: "default", keys: ["default"], usage: usage, threshold: 90, now: now))
    }

    func testTheMostUsedWindowDecidesAndTheBestAccountIsSuggested() throws {
        let usage = ["default": entry(session: 30, week: 8),
                     "a": entry(session: 60, week: 90),
                     "b": entry(session: 95, week: 70),
                     "c": entry(session: 5, week: 99)]
        let advice = try XCTUnwrap(ClaudeQuotaAdvisor.advice(active: "default", keys: ["default", "a", "b", "c"],
                                                             usage: usage, threshold: 90, now: now))
        XCTAssertEqual(advice.window, .week)
        XCTAssertEqual(advice.used, 92)
        XCTAssertFalse(advice.exhausted)
        // a's tighter window has 60 left, b's 70; c is itself past the line.
        XCTAssertEqual(advice.target, "b")
        XCTAssertEqual(advice.targetRemaining, 70)
    }

    func testAPassedResetCountsAsFull() {
        let usage = ["default": entry(session: 0, week: 50, sessionReset: -60),
                     "a": entry(session: 0, week: 80, sessionReset: -60)]
        // The account in use reset already: nothing to warn about.
        XCTAssertNil(ClaudeQuotaAdvisor.advice(active: "default", keys: ["default", "a"], usage: usage, threshold: 90, now: now))
        let best = ClaudeQuotaAdvisor.best(excluding: "default", keys: ["default", "a"], usage: usage, threshold: 90, now: now)
        XCTAssertEqual(best?.key, "a")
        XCTAssertEqual(best?.remaining, 80)
    }

    func testUsedUpWithoutAnyTarget() throws {
        let usage = ["default": entry(session: 0, week: 40),
                     "a": entry(session: 5, week: 40),
                     "api": entry(session: nil, week: nil, authentication: "apiKey")]
        let advice = try XCTUnwrap(ClaudeQuotaAdvisor.advice(active: "default", keys: ["default", "a", "api"],
                                                             usage: usage, threshold: 90, now: now))
        XCTAssertTrue(advice.exhausted)
        XCTAssertNil(advice.target)
        XCTAssertNotEqual(advice.identity, ClaudeQuotaAdvice(account: "default", window: .session, used: 92,
                                                              resetsAt: advice.resetsAt, target: nil, targetRemaining: nil).identity)
    }

    func testOffAndAPIBillingGiveNoAdvice() {
        XCTAssertNil(ClaudeQuotaAdvisor.advice(active: "default", keys: ["default"],
                                               usage: ["default": entry(session: 0, week: 0)], threshold: 0, now: now))
        XCTAssertNil(ClaudeQuotaAdvisor.advice(active: "default", keys: ["default"],
                                               usage: ["default": entry(session: 0, week: 0, authentication: "console")], threshold: 90, now: now))
    }

    func testThresholdDefaultsToNinety() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ClaudeQuotaAdvisorTests"))
        defaults.removePersistentDomain(forName: "ClaudeQuotaAdvisorTests")
        XCTAssertEqual(ClaudeQuotaAdvisor.threshold(defaults), 90)
        defaults.set(0, forKey: ClaudeQuotaAdvisor.thresholdKey)
        XCTAssertEqual(ClaudeQuotaAdvisor.threshold(defaults), 0)
    }

    @MainActor func testTheWatchAlertsOncePerWindowPeriod() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ClaudeQuotaWatchTests"))
        defaults.removePersistentDomain(forName: "ClaudeQuotaWatchTests")
        var delivered: [(String, String?)] = []
        let watch = ClaudeQuotaWatch(defaults: defaults) { title, _, target in delivered.append((title, target)) }
        let usage = ["default": entry(session: 5, week: 50), "a": entry(session: 100, week: 100)]
        watch.evaluate(active: "default", keys: ["default", "a"], usage: usage, now: now)
        watch.evaluate(active: "default", keys: ["default", "a"], usage: usage, now: now)
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.1, "a")
        // Used up is a second stage of the same window.
        watch.evaluate(active: "default", keys: ["default", "a"], usage: ["default": entry(session: 0, week: 50), "a": usage["a"]!], now: now)
        XCTAssertEqual(delivered.count, 2)
        AppEvents.shared.remove([.claudeQuota])
    }
}

final class QuotaAlertLineTests: XCTestCase {
    func testTheLineIsAnyWholePercentInRangeOrOff() throws {
        XCTAssertEqual(QuotaAlertLine.clamped(0), 0)
        XCTAssertEqual(QuotaAlertLine.clamped(-5), 0)
        XCTAssertEqual(QuotaAlertLine.clamped(12), 50)
        XCTAssertEqual(QuotaAlertLine.clamped(87), 87)
        XCTAssertEqual(QuotaAlertLine.clamped(100), 99)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "QuotaAlertLineTests"))
        defaults.removePersistentDomain(forName: "QuotaAlertLineTests")
        XCTAssertEqual(QuotaAlertLine.threshold("k", defaults), 90)
        defaults.set(87, forKey: "k")
        XCTAssertEqual(QuotaAlertLine.threshold("k", defaults), 87)
        defaults.set(140, forKey: "k")
        XCTAssertEqual(QuotaAlertLine.threshold("k", defaults), 99)
        defaults.set(0, forKey: "k")
        XCTAssertEqual(QuotaAlertLine.threshold("k", defaults), 0)
    }

    /// A custom line (not one of the common ones) decides as the common ones do.
    func testACustomLineDecides() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var account = CodexAccount(id: "a", label: "a", email: "a", workspace: "w")
        account.usage = [CodexQuota(name: "primary", usedPercent: 87, windowMinutes: 300, resetsAt: now.addingTimeInterval(600))]
        let snapshot = CodexSnapshot(accounts: [account], currentID: "a", desktopRunning: true, credentialWarning: nil)
        XCTAssertNotNil(CodexQuotaAdvisor.advice(snapshot, threshold: 87, now: now))
        XCTAssertNil(CodexQuotaAdvisor.advice(snapshot, threshold: 88, now: now))
    }
}

/// The default Claude account's note is a note or nothing, never the words shown for nothing
/// (review 12-14: saved unedited in English, "Default Account" became a remark).
final class ClaudeDefaultAccountTests: XCTestCase {
    private func store(_ name: String) throws -> UserDefaults {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func testNoStoredValueIsListedWithoutANote() throws {
        let defaults = try store("ClaudeDefaultAccountTests.empty")
        XCTAssertEqual(ClaudeDefaultAccount(defaults), .init(saved: true, note: ""))
        XCTAssertEqual(ClaudeDefaultAccount(defaults).label, L("默认账号"))
    }

    func testTheOldDefaultWordsInEitherLanguageMoveToNoNote() throws {
        for words in ["默认账号", "Default Account", " Default Account "] {
            let defaults = try store("ClaudeDefaultAccountTests.legacy")
            defaults.set(words, forKey: ClaudeDefaultAccount.legacyKey)
            XCTAssertEqual(ClaudeDefaultAccount(defaults), .init(saved: true, note: ""), words)
            ClaudeDefaultAccount.migrate(defaults)
            XCTAssertNil(defaults.object(forKey: ClaudeDefaultAccount.legacyKey))
            XCTAssertEqual(defaults.object(forKey: ClaudeDefaultAccount.savedKey) as? Bool, true)
            XCTAssertEqual(defaults.string(forKey: ClaudeDefaultAccount.noteKey), "", words)
        }
    }

    func testAnOldNoteAndAnOldRemovalMoveAsTheyWere() throws {
        let defaults = try store("ClaudeDefaultAccountTests.note")
        defaults.set("工作", forKey: ClaudeDefaultAccount.legacyKey)
        ClaudeDefaultAccount.migrate(defaults)
        XCTAssertEqual(ClaudeDefaultAccount(defaults), .init(saved: true, note: "工作"))
        XCTAssertEqual(ClaudeDefaultAccount(defaults).label, "工作")

        defaults.removePersistentDomain(forName: "ClaudeDefaultAccountTests.note")
        defaults.set("", forKey: ClaudeDefaultAccount.legacyKey)
        ClaudeDefaultAccount.migrate(defaults)
        XCTAssertEqual(ClaudeDefaultAccount(defaults), .init(saved: false, note: ""))
    }

    func testMigratingTwiceKeepsTheNewKeys() throws {
        let defaults = try store("ClaudeDefaultAccountTests.twice")
        ClaudeDefaultAccount(saved: true, note: "家里").save(to: defaults)
        ClaudeDefaultAccount.migrate(defaults)
        XCTAssertEqual(ClaudeDefaultAccount(defaults), .init(saved: true, note: "家里"))
    }

    /// The rename sheet starts empty over no note; saving it unedited keeps no note.
    func testSavingTheEmptyFieldUneditedKeepsNoNote() {
        let draft = AccountNoteDraft(note: ClaudeDefaultAccount().note, privacy: .init())
        XCTAssertEqual(draft.text, "")
        XCTAssertEqual(draft.saved(draft.text, privacy: .init()), "")
    }
}
