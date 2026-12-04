import SwiftUI

/// Parts of Sluice beside the proxy, on unless turned off in 设置 → 扩展. While one is off it
/// has no page, no desktop card and no background work.
///
/// - `accounts`: saving and switching ChatGPT and Claude desktop accounts, their quotas, the
///   accounts desktop card, quota alerts and keeping Claude on the last chosen account.
/// - `tokenUsage`: reading Codex and Claude Code logs for token usage.
///
/// The 扩展 sidebar page (`Pane.extensions`) shows whichever is on.
enum OptionalFeature: String, CaseIterable, Identifiable {
    case accounts, tokenUsage

    var id: String { rawValue }
    var key: String { "feature.\(rawValue).enabled" }
    var title: String {
        switch self {
        case .accounts: "账号切换"
        case .tokenUsage: "Token 用量"
        }
    }
    var detail: String {
        switch self {
        case .accounts: "保存并切换 ChatGPT 与 Claude 桌面端的账号，显示额度、额度提醒与账号桌面卡片"
        case .tokenUsage: "读取 Codex 与 Claude Code 的本机日志，按日、周、月统计 Token 用量"
        }
    }
    var icon: String {
        switch self {
        case .accounts: "person.2.circle"
        case .tokenUsage: "chart.bar.xaxis"
        }
    }

    /// Every feature is on until the person turns it off; `@AppStorage` defaults use this too.
    static let onByDefault = true
    func isOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: key) as? Bool ?? Self.onByDefault }

    /// The 扩展 page's title and subtitle for the features on.
    static func pageTitle(accounts: Bool) -> String { accounts ? "账号切换" : "Token 用量" }
    static func pageSubtitle(accounts: Bool, tokens: Bool) -> String {
        switch (accounts, tokens) {
        case (true, true): "ChatGPT 与 Claude 的账号、额度和 Token 用量"
        case (true, false): "ChatGPT 与 Claude 的账号与额度"
        default: "Codex 与 Claude Code 的 Token 用量"
        }
    }
    static func anyOn(_ defaults: UserDefaults = .standard) -> Bool { allCases.contains { $0.isOn(defaults) } }
}

@MainActor enum OptionalFeatures {
    /// Starts what the features turned on need and stops what the others started. Called at
    /// launch and whenever a feature is switched.
    static func apply(defaults: UserDefaults = .standard) {
        guard E2ELaunch.current == nil else { return }
        if OptionalFeature.accounts.isOn(defaults) {
            AccountUsageRefresh.shared.start()
            ClaudeDesktopRestore.shared.start()
        } else {
            AccountUsageRefresh.shared.stop()
            ClaudeDesktopRestore.shared.stop()
        }
        if OptionalFeature.tokenUsage.isOn(defaults) { TokenUsageStore.shared.startRecording() }
        else { TokenUsageStore.shared.stopRecording() }
        DesktopCards.shared.apply()
    }
}

/// 设置 → 扩展: one switch per optional feature.
struct OptionalFeatureSettings: View {
    @AppStorage(OptionalFeature.accounts.key) private var accounts = OptionalFeature.onByDefault
    @AppStorage(OptionalFeature.tokenUsage.key) private var tokenUsage = OptionalFeature.onByDefault

    var body: some View {
        SettingsGroup(title: "") {
            ForEach(OptionalFeature.allCases) { feature in
                if feature != OptionalFeature.allCases.first { Divider().padding(.leading, 32) }
                SettingsRow(icon: feature.icon, title: feature.title, detail: feature.detail) {
                    Toggle(L(feature.title), isOn: binding(feature)).labelsHidden().toggleStyle(.switch)
                }
            }
        }
        .onChange(of: accounts) { OptionalFeatures.apply() }
        .onChange(of: tokenUsage) { OptionalFeatures.apply() }
    }

    private func binding(_ feature: OptionalFeature) -> Binding<Bool> {
        switch feature {
        case .accounts: $accounts
        case .tokenUsage: $tokenUsage
        }
    }
}
