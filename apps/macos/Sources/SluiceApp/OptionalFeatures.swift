import SwiftUI

/// Parts of Sluice beside the proxy, on unless turned off in 设置 → 扩展. While one is off it
/// has no page, no desktop card and no background work.
///
/// - `accounts`: saving and switching ChatGPT and Claude desktop accounts, their quotas, the
///   accounts desktop card, quota alerts and keeping Claude on the last chosen account.
/// - `tokenUsage`: reading Codex and Claude Code logs for token usage.
///
/// Each is a page in the main window's sidebar (扩展) while it is on; 设置 → 扩展 has the switches.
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
        // One group of the settings form, a row per extension (the form draws the separators),
        // where turned-on extensions appear said under it.
        Section {
            ForEach(OptionalFeature.allCases) { feature in
                SettingsRow(icon: feature.icon, title: feature.title, detail: feature.detail) {
                    Toggle(L(feature.title), isOn: binding(feature)).labelsHidden().toggleStyle(.switch)
                }
            }
        } footer: {
            Text("已开启的扩展显示在主窗口侧栏的“扩展”中")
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
