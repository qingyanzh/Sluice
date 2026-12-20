import AppKit
import Foundation
import SwiftUI
import SluiceClaudeShared

/// The Claude account in use is close to a quota limit, and which saved account to move to.
/// Pure logic: the cached readings in, the advice out.
struct ClaudeQuotaAdvice: Equatable {
    enum Window: String { case session, week }
    let account: String
    let window: Window
    /// Percent used of that window, 0–100.
    let used: Double
    let resetsAt: Date?
    /// The saved account with the most quota left that is itself under the line, if any.
    let target: String?
    /// The smaller of the target's two windows, percent left.
    let targetRemaining: Double?
    /// The same advice in the form both services' alerts share.
    var general: QuotaAdvice {
        QuotaAdvice(account: account, window: window.rawValue, title: window == .session ? "五小时额度" : "周额度",
                    windowMinutes: window == .session ? 300 : 10_080, used: used, resetsAt: resetsAt,
                    target: target, targetRemaining: targetRemaining)
    }
    var exhausted: Bool { general.exhausted }
    var quota: SavedAccountQuota { general.quota }
    var identity: String { general.identity }
}

enum ClaudeQuotaAdvisor {
    static let thresholdKey = "claudeQuota.threshold"
    static let defaultThreshold = QuotaAlertLine.defaultThreshold

    /// 0 means the alerts are off.
    static func threshold(_ defaults: UserDefaults = .standard) -> Int { QuotaAlertLine.threshold(thresholdKey, defaults) }

    /// Percent left of a window (`QuotaAlertLine.remaining`).
    static func remaining(_ window: ClaudeUsage.Window?, now: Date) -> Double? {
        QuotaAlertLine.remaining(window?.remaining, resetsAt: window?.reset, now: now)
    }

    /// Subscription accounts with a reading; API billing has no windows to run out of.
    private static func reading(_ entry: ClaudeAccountUsageEntry?) -> ClaudeUsage.Snapshot? {
        guard let entry, entry.usesCodeLogin != true, !entry.usesAPIBilling else { return nil }
        return entry.snapshot
    }

    static func advice(active: String, keys: [String], usage: [String: ClaudeAccountUsageEntry],
                       threshold: Int, now: Date = .now) -> ClaudeQuotaAdvice? {
        guard threshold > 0, let snapshot = reading(usage[active]) else { return nil }
        let line = Double(threshold)
        let windows: [(ClaudeQuotaAdvice.Window, ClaudeUsage.Window?)] = [(.session, snapshot.session), (.week, snapshot.week)]
        // The window that is most used decides; a used-up window comes first.
        let over = windows.compactMap { kind, window -> (ClaudeQuotaAdvice.Window, Double, Date?)? in
            guard let left = remaining(window, now: now), 100 - left >= line else { return nil }
            return (kind, 100 - left, window?.reset)
        }.max { $0.1 < $1.1 }
        guard let over else { return nil }
        let target = best(excluding: active, keys: keys, usage: usage, threshold: threshold, now: now)
        return .init(account: active, window: over.0, used: over.1, resetsAt: over.2,
                     target: target?.key, targetRemaining: target?.remaining)
    }

    /// The other account with the most left in its tighter window, among those under the line
    /// in both windows. Ties go to the one checked most recently.
    static func best(excluding active: String, keys: [String], usage: [String: ClaudeAccountUsageEntry],
                     threshold: Int, now: Date = .now) -> (key: String, remaining: Double)? {
        let line = 100 - Double(threshold)
        return keys.filter { $0 != active }.compactMap { key -> (String, Double, Date)? in
            guard let snapshot = reading(usage[key]), QuotaAlertLine.fresh(snapshot.checkedAt, now: now),
                  (usage[key]?.details?.billing?.ending ?? .distantFuture) > now else { return nil }
            let left = [snapshot.session, snapshot.week].compactMap { remaining($0, now: now) }
            guard !left.isEmpty, let tight = left.min(), tight > line else { return nil }
            return (key, tight, snapshot.checkedAt)
        }.max { ($0.1, $0.2) < ($1.1, $1.2) }.map { ($0.0, $0.1) }
    }
}

/// Opens a saved Claude desktop account, quitting the one open now. Shared by the account
/// page, the desktop account card and the quota alert.
@MainActor final class ClaudeDesktopSwitch: ObservableObject {
    static let shared = ClaudeDesktopSwitch()
    @Published private(set) var inProgress = false

    /// "default" or a profile id.
    func open(_ key: String, replacingCurrent: Bool) async throws {
        guard !inProgress else { throw ClaudeDesktopSession.Failure(message: "正在切换 Claude 账号") }
        inProgress = true
        // No usage reading while account folders move.
        let refresher = AccountUsageRefresh.shared, paused = refresher.claudeSuspended
        refresher.claudeSuspended = true
        defer { inProgress = false; refresher.claudeSuspended = paused }
        try await ClaudeDesktopSession.open(profile: key == "default" ? nil : UUID(uuidString: key), replacingCurrent: replacingCurrent)
        try Task.checkCancellation()
        UserDefaults.standard.set(key, forKey: "claudeDesktop.lastOpened")
    }

    /// Asks first (Claude quits and reopens), then switches; failures go to the events list.
    func confirmAndSwitch(to key: String) {
        let manager = CodexExtensionManager.claude
        guard manager.installed, manager.enabled, !manager.busy, !inProgress else { return }
        let running = ClaudeDesktopSession.runningPID != nil
        if running, !confirmDesktopSwitch(to: ClaudeAccountNames.label(key, defaults: PrivacyDisplay.store), message: "先保存工作，Sluice 将退出并重新打开 Claude") { return }
        let refresher = AccountUsageRefresh.shared
        refresher.claudeSuspended = true
        Task {
            defer { refresher.claudeSuspended = false }
            do { try await open(key, replacingCurrent: running) }
            catch {
                AppEvents.shared.post(NoticeCatalog.claudeSwitchFailed((error as? ClaudeDesktopSession.Failure)?.message ?? L("无法打开 Claude 账号目录")))
            }
        }
    }
}

/// Asks before a switch that quits and reopens the desktop app.
@MainActor func confirmDesktopSwitch(to label: String, message: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = String(format: L("切换到 %@"), label)
    alert.informativeText = L(message)
    alert.addButton(withTitle: L("退出并切换"))
    alert.addButton(withTitle: L("取消"))
    NSApp.activate(ignoringOtherApps: true)
    return alert.runModal() == .alertFirstButtonReturn
}

/// What a saved Claude account is called outside its page: the email, else the note; the email
/// masked while 账号 is hidden (`PrivacyDisplay`), as the notifications and dialogs show it.
enum ClaudeAccountNames {
    static func label(_ key: String, defaults: UserDefaults) -> String {
        PrivacyDisplay.current(defaults).account(unmasked(key, defaults: defaults))
    }

    /// The name itself, for words stored as events (masked when drawn, `PrivacyDisplay.redact`).
    static func unmasked(_ key: String, defaults: UserDefaults) -> String {
        let usage = defaults.data(forKey: "claudeDesktop.directUsage").flatMap {
            try? JSONDecoder().decode([String: ClaudeAccountUsageEntry].self, from: $0)
        }?[key]
        if let email = usage?.email, !email.isEmpty, usage?.usesCodeLogin != true { return email }
        if key == "default" {
            return ClaudeDefaultAccount(defaults).label
        }
        let profiles = defaults.data(forKey: "claudeDesktop.profiles").flatMap {
            try? JSONDecoder().decode([ClaudeAccountProfile].self, from: $0)
        } ?? []
        let label = profiles.first { $0.id.uuidString == key }?.label ?? ""
        // A name, not a state: “切换到 未获取邮箱” read as if that were the account (VM 12-15).
        return label.isEmpty ? L("未命名账号") : label
    }
}

/// Turns the advice into an event on the notice strip and a system notification, once per
/// window period and stage. Called after each reading of the account in use.
@MainActor final class ClaudeQuotaWatch {
    static let shared = ClaudeQuotaWatch()
    private let defaults: UserDefaults
    private let seenKey = "claudeQuota.alerted"
    private let deliver: (_ title: String, _ body: String, _ target: String?) -> Void

    init(defaults: UserDefaults = .standard,
         deliver: ((String, String, String?) -> Void)? = nil) {
        self.defaults = defaults
        self.deliver = deliver ?? { title, body, target in
            ScriptNotificationPresenter.shared.deliverClaudeQuota(title: title, body: body, target: target)
        }
    }

    /// The words of a quota alert, the same in the system notification, the event list and the
    /// accounts page: what (which window, near its end or used up), whose, how much is left and
    /// when it resets, and where to go. Counted as what is left, as the account cards count it.
    static func text(_ advice: ClaudeQuotaAdvice, label: (String) -> String, now: Date = .now) -> (title: String, hint: String) {
        QuotaAlertText.text(advice.general, service: "Claude", label: label, now: now)
    }

    func evaluate(active: String?, keys: [String], usage: [String: ClaudeAccountUsageEntry], now: Date = .now) {
        let threshold = ClaudeQuotaAdvisor.threshold(defaults)
        guard let active, let advice = ClaudeQuotaAdvisor.advice(active: active, keys: keys, usage: usage,
                                                                threshold: threshold, now: now) else {
            // Switched away, reset, or turned off: the old alerts no longer hold.
            AppEvents.shared.remove([.claudeQuota])
            return
        }
        guard QuotaAlertRecord(defaults: defaults, key: seenKey).firstTime(advice.general) else { return }
        // The event keeps the real name (the list masks it as drawn); the system notification,
        // delivered once, is masked now (`PrivacyDisplay`).
        let text = Self.text(advice) { ClaudeAccountNames.unmasked($0, defaults: defaults) }
        let privacy = PrivacyDisplay.current(defaults)
        AppEvents.shared.remove([.claudeQuota])
        AppEvents.shared.post(NoticeCatalog.claudeQuota(title: text.title, reason: text.hint, exhausted: advice.exhausted, key: advice.identity),
                              action: advice.target.map { target in
                                  AppEventAction(title: L("切换账号")) {
                                      ClaudeDesktopSwitch.shared.confirmAndSwitch(to: target)
                                  }
                              })
        deliver(privacy.redact(text.title), privacy.redact(text.hint), advice.target)
    }
}

/// The Claude accounts page's quota alert (`QuotaAlertNotice`).
struct ClaudeQuotaNotice: View {
    let advice: ClaudeQuotaAdvice
    let label: (String) -> String
    var now = Date()

    var body: some View {
        QuotaAlertNotice(advice: advice.general, label: label, now: now)
    }
}
