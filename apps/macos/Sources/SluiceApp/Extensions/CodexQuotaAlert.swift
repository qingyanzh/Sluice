import Foundation
import SluiceCodexShared

/// The ChatGPT account in use is close to a quota limit, and which saved account to move to.
/// Pure logic over the extension's snapshot; the same rules as `ClaudeQuotaAdvisor`.
enum CodexQuotaAdvisor {
    static let thresholdKey = "codexQuota.threshold"

    /// 0 means the alerts are off.
    static func threshold(_ defaults: UserDefaults = .standard) -> Int { QuotaAlertLine.threshold(thresholdKey, defaults) }

    /// Subscription accounts with a reading; API keys have no windows to run out of.
    private static func windows(_ account: CodexAccount, now: Date) -> [(quota: CodexQuota, left: Double)] {
        guard !account.usesAPIKey else { return [] }
        return account.usage.compactMap { quota in
            QuotaAlertLine.remaining(quota.remainingPercent, resetsAt: quota.resetsAt, now: now).map { (quota, $0) }
        }
    }

    static func advice(_ snapshot: CodexSnapshot?, threshold: Int, now: Date = .now) -> QuotaAdvice? {
        guard threshold > 0, let snapshot, let active = snapshot.currentID,
              let account = snapshot.accounts.first(where: { $0.id == active }) else { return nil }
        let line = Double(threshold)
        // The window that is most used decides; a used-up window comes first.
        guard let over = windows(account, now: now).filter({ 100 - $0.left >= line }).max(by: { $0.left > $1.left }) else { return nil }
        let target = best(excluding: active, in: snapshot, threshold: threshold, now: now)
        return QuotaAdvice(account: active, window: over.quota.name, title: CodexQuotaPresentation(over.quota).title,
                           windowMinutes: over.quota.windowMinutes, used: 100 - over.left, resetsAt: over.quota.resetsAt,
                           target: target?.id, targetRemaining: target?.remaining)
    }

    /// The other account with the most left in its tightest window, among those under the line
    /// in every window. Ties go to the one checked most recently.
    static func best(excluding active: String, in snapshot: CodexSnapshot, threshold: Int,
                     now: Date = .now) -> (id: String, remaining: Double)? {
        let line = 100 - Double(threshold)
        return snapshot.accounts.filter { $0.id != active }.compactMap { account -> (String, Double, Date)? in
            guard account.usageError == nil, QuotaAlertLine.fresh(account.checkedAt, now: now),
                  ![.unpaid, .expired].contains(account.billingStatus(at: now)) else { return nil }
            let left = windows(account, now: now).map(\.left)
            guard let tight = left.min(), tight > line else { return nil }
            return (account.id, tight, account.checkedAt ?? .distantPast)
        }.max { ($0.1, $0.2) < ($1.1, $1.2) }.map { ($0.0, $0.1) }
    }

    static func label(_ id: String, in snapshot: CodexSnapshot?) -> String {
        snapshot?.accounts.first { $0.id == id }?.label ?? L("已保存账号")
    }
}

/// Turns the advice into an event on the notice strip and a system notification, once per
/// window period and stage. Called whenever the extension's snapshot changes (a reading, a
/// switch, a sign-in) and when the line changes.
@MainActor final class CodexQuotaWatch {
    static let shared = CodexQuotaWatch()
    private let defaults: UserDefaults
    private let deliver: (_ title: String, _ body: String, _ target: String?) -> Void

    init(defaults: UserDefaults = .standard, deliver: ((String, String, String?) -> Void)? = nil) {
        self.defaults = defaults
        self.deliver = deliver ?? { title, body, target in
            ScriptNotificationPresenter.shared.deliverQuota(service: .chatGPT, title: title, body: body, target: target)
        }
    }

    static func text(_ advice: QuotaAdvice, snapshot: CodexSnapshot?, privacy: PrivacyDisplay, now: Date = .now) -> (title: String, hint: String) {
        QuotaAlertText.text(advice, service: "ChatGPT", label: { privacy.account(CodexQuotaAdvisor.label($0, in: snapshot)) }, now: now)
    }

    func evaluate(_ snapshot: CodexSnapshot?, accountsOn: Bool = OptionalFeature.accounts.isOn(), now: Date = .now) {
        guard accountsOn, let advice = CodexQuotaAdvisor.advice(snapshot, threshold: CodexQuotaAdvisor.threshold(defaults), now: now) else {
            // Switched away, reset, turned off, or the extension gone: the old alerts no longer hold.
            AppEvents.shared.remove([.codexQuota])
            return
        }
        // Another alert than the one shown (another account, window or stage) replaces it.
        if AppEvents.shared.items.contains(where: { $0.notice.code == .codexQuota && $0.notice.subject != advice.identity }) {
            AppEvents.shared.remove([.codexQuota])
        }
        guard QuotaAlertRecord(defaults: defaults, key: "codexQuota.alerted").firstTime(advice) else { return }
        // The event keeps the real name (the list masks it as drawn); the system notification,
        // delivered once, is masked now (`PrivacyDisplay`).
        let text = Self.text(advice, snapshot: snapshot, privacy: PrivacyDisplay(), now: now)
        let privacy = PrivacyDisplay.current(defaults)
        AppEvents.shared.post(NoticeCatalog.codexQuota(title: text.title, reason: text.hint, exhausted: advice.exhausted, key: advice.identity),
                              action: advice.target.map { target in
                                  AppEventAction(title: L("切换账号")) { CodexDesktopSwitch.confirmAndSwitch(to: target) }
                              })
        deliver(privacy.redact(text.title), privacy.redact(text.hint), advice.target)
    }
}

/// Switches the ChatGPT desktop account from outside its page (the quota alert, its system
/// notification): asks first, since ChatGPT quits and reopens.
@MainActor enum CodexDesktopSwitch {
    static func confirmAndSwitch(to id: String, manager: CodexExtensionManager? = nil) {
        let manager = manager ?? .shared
        guard manager.installed, manager.enabled, !manager.busy, let snapshot = manager.snapshot,
              CodexAccountSwitching.canSwitch(to: id, in: snapshot) else { return }
        guard confirmDesktopSwitch(to: PrivacyDisplay.current().account(CodexQuotaAdvisor.label(id, in: snapshot)),
                                   message: "先保存工作并结束独立的 Codex CLI 任务\nSluice 将重新打开 ChatGPT 并保留本地对话文件") else { return }
        Task { await manager.perform(CodexExtensionRequest(.activate, accountID: id)) }
    }
}
