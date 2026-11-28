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
    var exhausted: Bool { used >= 100 }
    /// The window as the account cards show it (what is left, when it resets).
    var quota: SavedAccountQuota {
        SavedAccountQuota(title: window == .session ? "五小时额度" : "周额度", remaining: max(0, 100 - used),
                          resetsAt: resetsAt, windowMinutes: window == .session ? 300 : 10_080)
    }
    /// One alert per account, window, window period and stage (near the line, then used up).
    var identity: String {
        "\(account)|\(window.rawValue)|\(resetsAt.map { Int($0.timeIntervalSince1970 / 60) } ?? 0)|\(exhausted ? "out" : "near")"
    }
}

enum ClaudeQuotaAdvisor {
    static let thresholdKey = "claudeQuota.threshold"
    static let defaultThreshold = 90
    static let choices = [80, 90, 95]

    /// 0 means the alerts are off.
    static func threshold(_ defaults: UserDefaults = .standard) -> Int {
        defaults.object(forKey: thresholdKey) == nil ? defaultThreshold : defaults.integer(forKey: thresholdKey)
    }

    /// Percent left of a window. A window whose reset time has passed is full again: accounts
    /// not in use are not refreshed, so their cached reading predates that reset.
    static func remaining(_ window: ClaudeUsage.Window?, now: Date) -> Double? {
        guard let window, window.remaining.isFinite else { return nil }
        if let reset = window.reset, reset <= now { return 100 }
        return min(100, max(0, window.remaining))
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
            guard let snapshot = reading(usage[key]) else { return nil }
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
        UserDefaults.standard.set(key, forKey: "claudeDesktop.lastOpened")
    }

    /// Asks first (Claude quits and reopens), then switches; failures go to the events list.
    func confirmAndSwitch(to key: String) {
        let manager = CodexExtensionManager.claude
        guard manager.installed, manager.enabled, !manager.busy, !inProgress else { return }
        let running = ClaudeDesktopSession.runningPID != nil
        if running, !confirmDesktopSwitch(to: ClaudeAccountNames.label(key), message: "请先保存工作，Sluice 会退出并重开 Claude") { return }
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

/// What a saved Claude account is called outside its page: the email, else the note.
enum ClaudeAccountNames {
    static func label(_ key: String, defaults: UserDefaults = .standard) -> String {
        let usage = defaults.data(forKey: "claudeDesktop.directUsage").flatMap {
            try? JSONDecoder().decode([String: ClaudeAccountUsageEntry].self, from: $0)
        }?[key]
        if let email = usage?.email, !email.isEmpty, usage?.usesCodeLogin != true { return email }
        if key == "default" {
            let label = defaults.string(forKey: "claudeDesktop.defaultLabel") ?? ""
            return label.isEmpty ? L("默认账号") : L(label)
        }
        let profiles = defaults.data(forKey: "claudeDesktop.profiles").flatMap {
            try? JSONDecoder().decode([ClaudeAccountProfile].self, from: $0)
        } ?? []
        let label = profiles.first { $0.id.uuidString == key }?.label ?? ""
        return label.isEmpty ? L("待获取邮箱") : label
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
        let window = L(advice.window == .session ? "五小时额度" : "周额度")
        let title = String(format: L(advice.exhausted ? "Claude %@已用完" : "Claude %@即将用完"), window)
        let left = Int(max(0, 100 - advice.used).rounded(.down))
        var facts = [label(advice.account), String(format: L("剩余 %lld%%"), left)]
        if let reset = advice.quota.resetText(at: now) { facts.append(reset) }
        let suggestion: String
        if let target = advice.target, let remaining = advice.targetRemaining {
            suggestion = String(format: L("可切换到 %@（剩余 %lld%%）"), label(target), Int(remaining.rounded(.down)))
        } else {
            suggestion = L("其他已保存账号的额度也不足")
        }
        return (title, facts.joined(separator: " · ") + "\n" + suggestion)
    }

    func evaluate(active: String?, keys: [String], usage: [String: ClaudeAccountUsageEntry], now: Date = .now) {
        let threshold = ClaudeQuotaAdvisor.threshold(defaults)
        guard let active, let advice = ClaudeQuotaAdvisor.advice(active: active, keys: keys, usage: usage,
                                                                threshold: threshold, now: now) else {
            // Switched away, reset, or turned off: the old alerts no longer hold.
            AppEvents.shared.remove([.claudeQuota])
            return
        }
        var seen = defaults.stringArray(forKey: seenKey) ?? []
        guard !seen.contains(advice.identity) else { return }
        seen.append(advice.identity)
        defaults.set(Array(seen.suffix(50)), forKey: seenKey)
        let text = Self.text(advice) { ClaudeAccountNames.label($0, defaults: defaults) }
        AppEvents.shared.remove([.claudeQuota])
        AppEvents.shared.post(NoticeCatalog.claudeQuota(title: text.title, reason: text.hint, exhausted: advice.exhausted, key: advice.identity),
                              action: advice.target.map { target in
                                  AppEventAction(title: L("切换账号")) {
                                      ClaudeDesktopSwitch.shared.confirmAndSwitch(to: target)
                                  }
                              })
        deliver(text.title, text.hint, advice.target)
    }
}

/// The quota alert on the accounts page: a measured quantity shown as one, not a sentence. The
/// window and whose it is, a bar of what is left with the figure and the reset time, then where
/// to go; one short action ("切换账号") whose target the line above names.
struct ClaudeQuotaNotice: View {
    let advice: ClaudeQuotaAdvice
    let label: (String) -> String
    var switchAccount: (() -> Void)?
    var now = Date()

    var body: some View {
        let tone = advice.exhausted ? DS.fail : DS.warn
        let quota = advice.quota
        let left = quota.remaining ?? 0
        HStack(alignment: .center, spacing: 12) {
            AlertBadge(tone: tone, icon: "gauge.with.dots.needle.67percent")
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(String(format: L(advice.exhausted ? "%@已用完" : "%@即将用完"), L(quota.title)))
                        .font(DS.labelStrong).foregroundStyle(DS.ink)
                    Text(label(advice.account)).font(DS.small).foregroundStyle(DS.ink3)
                        .lineLimit(1).truncationMode(.middle)
                }
                HStack(spacing: 10) {
                    QuotaBar(remaining: left, label: L(quota.title)).frame(width: 150)
                    Text(String(format: L("剩余 %lld%%"), Int(left.rounded(.down))))
                        .font(DS.smallStrong.monospacedDigit()).foregroundStyle(tone)
                    if let reset = quota.resetText(at: now) {
                        Text(reset).font(DS.small.monospacedDigit()).foregroundStyle(DS.ink3).lineLimit(1)
                    }
                }
                Group {
                    if let target = advice.target, let remaining = advice.targetRemaining {
                        Text(String(format: L("%@ 剩余 %lld%%，可切换使用"), label(target), Int(remaining.rounded(.down))))
                    } else {
                        Text(L("其他已保存账号的额度也不足"))
                    }
                }
                .font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if let switchAccount, advice.target != nil {
                Button("切换账号", action: switchAccount).glassButton(prominent: true).environment(\.onCard, false)
            }
        }
        .padding(.vertical, 12).padding(.leading, 16).padding(.trailing, 14)
        .modifier(AlertSurface(tone: tone))
        .accessibilityElement(children: .contain)
    }
}
