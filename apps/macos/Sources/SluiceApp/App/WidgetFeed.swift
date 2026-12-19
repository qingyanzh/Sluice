import SwiftUI
import AppKit
import SluiceWidgetShared
import WidgetKit

/// The desktop widgets' data: the system's WidgetKit widgets
/// (`SluiceWidget`, Contents/PlugIns/SluiceWidget.appex) replaced Sluice's own floating cards on
/// 12-15 (user: “桌面卡片能不能设计成系统原生的”). The system places, sizes, tints and backs
/// them; the app writes what they say (`WidgetSnapshotStore`) and asks the system to read it again
/// when it changed. Every word and judgement is the page's own presentation model
/// (`EgressGuardPresentation`, `Core.guardState`, `SavedAccountQuota`): the widget only lays it out.
@MainActor final class WidgetFeed {
    static let shared = WidgetFeed()
    private weak var core: Core?
    private var timer: Timer?
    /// Whether any Sluice widget is on a desktop or in Notification Center: nothing is read or
    /// written for widgets nobody added (checked each minute).
    private var inUse = false
    /// An account widget is on a desktop: the account in use refreshes faster (`AccountUsageRefresh`).
    private(set) var accountsShown = false
    private var checkedAt = Date.distantPast
    private var wroteOnce = false

    func install(core: Core) {
        guard E2ELaunch.current?.showsCards ?? true else { return }
        self.core = core
        timer?.invalidate()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }

    private func tick() {
        if Date().timeIntervalSince(checkedAt) > 60 {
            checkedAt = Date()
            WidgetCenter.shared.getCurrentConfigurations { result in
                // A failed query is not “no widgets”: keep writing (VM 12-15: a run never
                // rewrote the snapshot with two Sluice widgets on the desktop).
                guard let configurations = try? result.get() else {
                    Task { @MainActor in WidgetFeed.shared.inUse = true }
                    return
                }
                let kinds = configurations.map(\.kind)
                Task { @MainActor in
                    WidgetFeed.shared.inUse = kinds.contains { $0.hasPrefix("dev.sluice.widget.") }
                    WidgetFeed.shared.accountsShown = kinds.contains(WidgetSnapshotStore.kinds.accounts)
                }
            }
        }
        // Written once at launch whatever the query says, so a widget added before this run, or
        // one the query misses, shows this app's state and language.
        guard inUse || !wroteOnce, let core else { return }
        wroteOnce = true
        if core.state == .running { Task { await core.refreshGuardStatus() } }
        publish(Self.snapshot(core: core, guards: EgressGuardState.shared, defaults: core.preferences))
    }

    private func publish(_ snapshot: WidgetSnapshot) {
        guard (try? WidgetSnapshotStore.write(snapshot)) == true else { return }
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: What the widgets say

    static func snapshot(core: Core, guards: EgressGuardState, defaults: UserDefaults, now: Date = Date()) -> WidgetSnapshot {
        var words = WidgetSnapshot.Words()
        words.guardTitle = L("出口守护"); words.refusals = L("次拦截"); words.latest = L("最近拦截")
        words.noGuard = L("未设置出口守护"); words.noGuardDetail = L("在 Sluice 中选择服务并指定允许的出口")
        words.accountsTitle = L("账号额度"); words.noAccounts = L("未开启账号扩展"); words.notRunning = L("Sluice 未运行")
        words.noSavedAccounts = L("还没有保存的账号"); words.noSavedAccountsDetail = L("在 Sluice 的账号切换页保存账号后显示额度")
        words.more = L("另有 %d 个服务"); words.resets = L("%@ 重置"); words.left = L("剩余")
        words.locale = Localization.isEnglish ? "en" : "zh-Hans"
        return WidgetSnapshot(written: now, guardStatus: guardSnapshot(core: core, guards: guards),
                              accounts: OptionalFeature.accounts.isOn(defaults) ? accountsSnapshot(defaults: defaults) : nil,
                              words: words)
    }

    static func tone(_ verdict: Verdict) -> WidgetTone {
        switch verdict {
        case .ok: .ok
        case .attention: .attention
        case .problem: .problem
        case .neutral, .checking: .neutral
        }
    }

    /// The service's app icon at the size the widget draws it, kept per service: drawn once, not
    /// each time the snapshot is written.
    private static var icons: [String: Data] = [:]
    static func icon(_ entry: EgressGuardSettings.Entry) -> Data? {
        if let kept = icons[entry.name] { return kept }
        let renderer = ImageRenderer(content: GuardIcon(entry: entry, size: 32))
        renderer.scale = 2
        guard let image = renderer.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return nil }
        icons[entry.name] = png
        return png
    }

    static func guardSnapshot(core: Core, guards: EgressGuardState) -> GuardWidgetSnapshot? {
        let settings = core.guardSettings
        guard !settings.entries.isEmpty else { return nil }
        let overall = EgressGuardPresentation.overall(settings, core: core, state: guards)
        let held = Int(clamping: guards.status?.totalHeld ?? 0)
        let services = settings.entries.map { entry in
            let state = core.guardState(guards.status?.status(of: entry.name), entry: entry, guards: guards)
            return GuardWidgetSnapshot.Service(id: entry.name, name: L(entry.title), word: L(state.word), tone: tone(state.verdict), icon: icon(entry))
        }
        let latest = (guards.status?.guards ?? []).flatMap(\.recent)
            .filter { !$0.heldForConnectivity }
            .sorted { $0.timeMs > $1.timeMs }
            .prefix(3)
            .map { GuardWidgetSnapshot.Refusal(id: $0.id, host: $0.host, at: $0.date) }
        return GuardWidgetSnapshot(title: L(overall.title), subline: overall.sublineWithoutCount, symbol: overall.icon, tone: tone(overall.verdict),
                                   refusals: Int(clamping: guards.status?.totalRefusals ?? 0), services: services, latest: Array(latest),
                                   quietLine: GuardDesktopLines.quietLine(core.networkVerdict, held: held, total: Int(clamping: guards.status?.totalRefusals ?? 0)))
    }

    // MARK: Accounts

    static func quota(_ quota: SavedAccountQuota) -> AccountsWidgetSnapshot.Quota {
        let left = quota.remaining.flatMap { $0.isFinite ? $0 : nil }
        return .init(title: QuotaLine.shortTitle(quota), remaining: left, resetsAt: quota.resetsAt,
                     tone: left.map { SubscriptionHealth.isLow(remaining: $0 / 100) ? .problem : .accent } ?? .neutral)
    }

    static func accountsSnapshot(defaults: UserDefaults) -> AccountsWidgetSnapshot {
        let privacy = PrivacyDisplay(stored: defaults.string(forKey: PrivacyDisplay.key) ?? "")
        var services: [AccountsWidgetSnapshot.Service] = []
        let codex = CodexExtensionManager.shared
        if codex.installed && codex.enabled {
            let snapshot = codex.snapshot
            let current = snapshot?.accounts.first { $0.id == snapshot?.currentID }
            let quotas: [SavedAccountQuota] = current.map { account in
                account.usesAPIKey ? [] : account.usage.map {
                    SavedAccountQuota(title: CodexQuotaPresentation($0).title, remaining: $0.remainingPercent,
                                      resetsAt: $0.resetsAt, windowMinutes: $0.windowMinutes)
                }
            } ?? []
            services.append(.init(id: "chatgpt", name: "ChatGPT",
                                  // One line for a missing account, never a loading word on a widget
                                  // beside it (it read 正在读取… over 当前账号未保存, user 12-17).
                                  account: current.map { privacy.account($0.label) } ?? "",
                                  plan: current?.plan,
                                  status: codex.error.map { L($0) } ?? (current == nil ? L(snapshot == nil ? "打开 Sluice 后读取账号" : "当前账号未保存") : nil),
                                  quotas: quotas.prefix(3).map(quota)))
        }
        let claude = CodexExtensionManager.claude
        if claude.installed && claude.enabled {
            let profiles = DecodedJSON.value([ClaudeAccountProfile].self, from: defaults.data(forKey: "claudeDesktop.profiles") ?? Data(),
                                             slot: "claudeDesktop.profiles") ?? []
            let usage = DecodedJSON.value([String: ClaudeAccountUsageEntry].self, from: defaults.data(forKey: "claudeDesktop.directUsage") ?? Data(),
                                          slot: "claudeDesktop.directUsage") ?? [:]
            let saved = defaults.object(forKey: ClaudeDefaultAccount.savedKey) as? Bool ?? true
            let note = defaults.string(forKey: ClaudeDefaultAccount.noteKey) ?? ""
            let lastOpened = defaults.string(forKey: "claudeDesktop.lastOpened") ?? ""
            let key: String? = lastOpened.isEmpty ? (saved ? "default" : profiles.first?.id.uuidString) : lastOpened
            func label(_ key: String) -> String {
                let entry = usage[key]
                if entry?.usesCodeLogin != true, let email = entry?.email, !email.isEmpty { return privacy.account(email) }
                if entry?.authentication == "apiKey" { return "API Key" }
                if entry?.authentication == "console" { return "Claude API" }
                if key == "default" { return privacy.account(ClaudeDefaultAccount(saved: saved, note: note).label) }
                return privacy.account(profiles.first { $0.id.uuidString == key }?.label ?? L("未获取邮箱"))
            }
            var quotas: [SavedAccountQuota] = []
            if let key, let entry = usage[key], entry.usesCodeLogin != true, !entry.usesAPIBilling {
                let snapshot = entry.snapshot
                quotas = [SavedAccountQuota(title: L("五小时额度"), remaining: snapshot?.session?.remaining, resetsAt: snapshot?.session?.reset, windowMinutes: 300),
                          SavedAccountQuota(title: L("周额度"), remaining: snapshot?.week?.remaining, resetsAt: snapshot?.week?.reset, windowMinutes: 10_080)]
            }
            services.append(.init(id: "claude", name: "Claude", account: key.map(label) ?? L("还没有保存的账号"),
                                  plan: key.flatMap { usage[$0]?.plan }, status: key == nil ? L("还没有保存的账号") : nil,
                                  quotas: quotas.map(quota)))
        }
        return AccountsWidgetSnapshot(services: services)
    }
}
