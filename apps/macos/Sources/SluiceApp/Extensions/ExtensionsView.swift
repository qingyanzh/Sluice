import SluiceMenuKit
import AppKit
import SwiftUI
import SluiceCodexShared

enum AccountTool: Hashable {
    case chatGPT, claude

    var title: LocalizedStringKey {
        switch self {
        case .chatGPT: "ChatGPT 账号管理"
        case .claude: "Claude 账号管理"
        }
    }

    private var bundleIdentifiers: [String] {
        switch self {
        case .chatGPT: ["com.openai.codex"]
        case .claude: ["com.anthropic.claudefordesktop"]
        }
    }

    @MainActor var applicationURL: URL? {
        return bundleIdentifiers.lazy.compactMap { AppLookup.url(for: $0) }.first
    }

    @MainActor var icon: some View { icon(size: 34) }

    @MainActor func icon(size: CGFloat) -> some View {
        Group {
            if let url = applicationURL {
                Image(nsImage: AppLookup.icon(url.path)).resizable().scaledToFit()
            } else {
                // An ordinary icon in secondary ink (white on a hero card): the accent is for
                // selection, switches and links.
                Image(systemName: "person.crop.rectangle.stack").font(.system(size: size * 0.65)).heroSecondary()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The desktop app an extension page shows (its toolbar choice).
enum ExtensionPage: String, Hashable { case chatGPT, claude }

/// Which optional extension a page is: each its own page in the main window's sidebar (扩展),
/// independent of the other.
enum ExtensionPart: String, Hashable {
    /// 账号切换: saved accounts, their quotas, switching, the extension's install.
    case accounts
    /// Token 用量: the local Codex and Claude Code logs, by day, week and month.
    case tokens
}

struct ExtensionsView: View {
    @ObservedObject var manager: CodexExtensionManager
    @ObservedObject private var tokens: TokenUsageStore
    @State private var switching: CodexAccount?
    @Environment(\.quotaClock) private var clock
    @PrivacySetting private var privacy
    @State private var removing: CodexAccount?
    @State private var renaming: CodexAccount?
    @State private var newLabel = ""
    @State private var showingSettings = false
    @State private var noteDraft = AccountNoteDraft(note: "", privacy: .init())
    @State private var page = ExtensionPage.chatGPT
    /// The extension this view is.
    var part: ExtensionPart = .accounts
    /// The app shown, chosen in the page's toolbar; nil shows the view's own switch (tests).
    var tool: ExtensionPage? = nil
    private var shown: ExtensionPage { tool ?? page }
    @AppStorage(OptionalFeature.accounts.key) private var accountsFeature = OptionalFeature.onByDefault
    @AppStorage(CodexQuotaAdvisor.thresholdKey) private var quotaThreshold = QuotaAlertLine.defaultThreshold

    /// The shared extension and token logs unless given others (the snapshot tests' fixed ones).
    @MainActor init(manager: CodexExtensionManager? = nil, tokens: TokenUsageStore? = nil,
                    part: ExtensionPart = .accounts, tool: ExtensionPage? = nil) {
        #if DEBUG
        _manager = ObservedObject(wrappedValue: manager ?? CodexExtensionManager.reviewCodex ?? .shared)
        #else
        _manager = ObservedObject(wrappedValue: manager ?? .shared)
        #endif
        _tokens = ObservedObject(wrappedValue: tokens ?? .shared)
        self.part = part; self.tool = tool
    }

    var body: some View {
        // One extension's page for one app as the system's grouped form, the app chosen in the
        // page's toolbar (or, without one, by the switch here).
        VStack(spacing: 0) {
            if tool == nil {
                Picker("账号工具", selection: $page) {
                    Text("ChatGPT").tag(ExtensionPage.chatGPT)
                    Text("Claude").tag(ExtensionPage.claude)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().neutralSegments()
                .appHelp("ChatGPT 或 Claude")
                .padding(.top, DS.inline)
            }
            pages
        }
        // The saved accounts: for the accounts page, and for the token page to tell whose the
        // tokens are while the accounts extension is on.
        .task(id: shown) {
            if accountsFeature && shown == .chatGPT && manager.enabled { await manager.perform(CodexExtensionRequest(.status)) }
        }
        // The token logs, kept current while the token page is open.
        .task(id: part) { if part == .tokens { await tokens.keepFresh() } }
        .alert(String(format: L("切换到 %@"), privacy.account(switching?.label ?? "")), isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } })) {
            Button("取消", role: .cancel) { switching = nil }
            Button("退出并切换") {
                if let account = switching { Task { await manager.perform(CodexExtensionRequest(.activate, accountID: account.id)) } }
                switching = nil
            }
        } message: {
            Text("先保存工作并结束独立的 Codex CLI 任务\nSluice 将重新打开 ChatGPT 并保留本地对话文件")
        }
        .alert("移除已保存账号", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("取消", role: .cancel) { removing = nil }
            Button("移除账号", role: .destructive) {
                if let account = removing { Task { await manager.perform(CodexExtensionRequest(.remove, accountID: account.id)) } }
                removing = nil
            }
        } message: { Text("仅移除 Sluice 保存的账号\n保留 ChatGPT 登录与对话") }
        .sheet(item: $renaming) { account in renameSheet(account) }
    }

    /// The tool's accounts and usage alone (layout tests and previews).
    var content: some View { pages }

    @ViewBuilder private var pages: some View {
        if shown == .claude {
            #if DEBUG
            ClaudeAccountsView(extensionManager: CodexExtensionManager.reviewClaude ?? .claude, part: part)
            #else
            ClaudeAccountsView(part: part)
            #endif
        } else {
            // The page's width is the window's (`WideForm`), not the grouped form's 630 pt.
            WideForm { codexContent }
        }
    }

    @ViewBuilder private var codexContent: some View {
        if part == .accounts {
            AccountExtensionCard(manager: manager, tool: .chatGPT)
            if let error = manager.error {
                Section {
                    FormNotice(verdict: .problem, icon: "exclamationmark.triangle.fill", title: L("扩展操作未完成"), detail: L(error)) {
                        Button("关闭") { manager.error = nil }
                    }
                }
            }
            if manager.waitingForDesktopLogin {
                Section {
                    FormNotice(verdict: .neutral, icon: "person.crop.circle", title: L("在 ChatGPT 中登录新账号"),
                               detail: L("可选择 ChatGPT 或 API Key，登录后自动保存")) {
                        Button("取消等待") { manager.cancel() }
                    }
                }
            }
            if manager.installed && manager.enabled { accountsSection }
        }
        // Read from Codex's own logs: shown with or without the accounts extension.
        if part == .tokens {
            TokenUsageSection(tool: .codex, report: codexTokens, loading: tokens.loading, loaded: tokens.updatedAt != nil, titled: false)
        }
    }

    private var savedAccounts: [CodexAccount] { manager.snapshot?.accounts ?? [] }

    /// The page's one line: the account open now and what its first quota has left.
    private var codexSummary: String? {
        guard let snapshot = manager.snapshot, let account = snapshot.accounts.first(where: { $0.id == snapshot.currentID }) else { return nil }
        let name = privacy.account(account.label)
        guard let first = quotas(account).first, first.remaining != nil, !account.usesAPIKey else { return String(format: L("当前 %@"), name) }
        return String(format: L("当前 %@，%@%@"), name, first.title, first.leftDescription)
    }
    /// The accounts the tokens are told apart by: the saved ones while the accounts extension is
    /// on (the token page's 账号 list), none while it is off (totals only).
    private var attributedAccounts: [CodexAccount] { accountsFeature ? savedAccounts : [] }

    /// What attributes the token logs to saved accounts; the figures are worked out again only
    /// when it (or the logs) changes, not on every redraw (a quota reading, a menu choice).
    private var attributionKey: String {
        var hasher = Hasher()
        for account in attributedAccounts {
            hasher.combine(account.id); hasher.combine(account.label); hasher.combine(account.email)
            hasher.combine(account.workspace); hasher.combine(account.usesAPIKey)
        }
        return String(hasher.finalize())
    }

    private var codexTokens: TokenReport {
        let accounts = attributedAccounts
        return tokens.report(.codex, key: attributionKey) { TokenUsageStore.codexAccount($0, accounts: accounts) }
    }

    /// The current account past the alert line, said as the page's line (one fact once: the
    /// account's own card shows the same quota).
    private var alertLine: String? {
        guard !manager.waitingForDesktopLogin,
              let advice = CodexQuotaAdvisor.advice(manager.snapshot, threshold: quotaThreshold, now: clock ?? .now) else { return nil }
        return advice.sentence(label: privacy.account(CodexQuotaAdvisor.label(advice.account, in: manager.snapshot)))
    }

    @ViewBuilder private var accountsSection: some View {
        if let snapshot = manager.snapshot, let account = snapshot.accounts.first(where: { $0.id == snapshot.currentID }),
           !account.usesAPIKey {
            currentCard(account, snapshot)
        }
        SavedAccountsHeader(openTitle: "打开 ChatGPT", addHelp: L("添加账号将重新打开 ChatGPT，先保存工作"),
                            refreshHelp: L("检查登录并刷新已保存账号的额度和重置卡"),
                            count: savedAccounts.count, summary: alertLine ?? codexSummary, alerting: alertLine != nil, compact: manager.snapshot?.currentID != nil,
                            capture: { Task { await manager.perform(CodexExtensionRequest(.capture)) } },
                            add: { Task { await manager.perform(CodexExtensionRequest(.login)) } },
                            refresh: { try await manager.refreshStatus(); return .refreshed },
                            open: { manager.openDesktop() },
                            extra: AnyView(QuotaAlertMenu(threshold: $quotaThreshold, storageKey: CodexQuotaAdvisor.thresholdKey) { manager.checkQuota() }),
                            checkUpdate: { Task { await manager.checkForUpdate() } },
                            settings: { showingSettings = true })
            .disabled(manager.blocksInput)
            .sheet(isPresented: $showingSettings) {
                AccountExtensionSettingsSheet(manager: manager, tool: .chatGPT) { showingSettings = false }
            }
        if let warning = manager.snapshot?.credentialWarning {
            Section {
                Label(L(warning), systemImage: "exclamationmark.triangle.fill").foregroundStyle(Verdict.attention.color).textSelection(.enabled)
            }
        }
        // All accounts in one list under its column titles (`SavedAccountsGrid`).
        if let snapshot = manager.snapshot, !snapshot.accounts.isEmpty {
            SavedAccountsGrid {
                ForEach(snapshot.accounts) { account in accountCard(account, snapshot: snapshot).disabled(manager.blocksInput) }
            }
        }
    }

    /// An account's quotas as the list shows them (none for API billing; the two usual windows,
    /// not read yet, before the first reading).
    private func quotas(_ account: CodexAccount) -> [SavedAccountQuota] {
        guard !account.usesAPIKey else { return [] }
        return [300, 10_080].map { minutes in
            guard let quota = account.usage.first(where: { $0.windowMinutes == minutes }) else {
                return SavedAccountQuota(title: L(minutes == 300 ? "五小时额度" : "周额度"), remaining: nil, windowMinutes: minutes)
            }
            return SavedAccountQuota(title: CodexQuotaPresentation(quota).title,
                              remaining: quota.remainingPercent,
                              resetsAt: quota.resetsAt, windowMinutes: quota.windowMinutes,
                              warning: quota.warning, critical: quota.critical)
        }
    }

    private func currentCard(_ account: CodexAccount, _ snapshot: CodexSnapshot) -> some View {
        let info = account.subscription
        let now = clock ?? .now
        let status = account.billingStatus(at: now)
        let advice = CodexQuotaAdvisor.advice(snapshot, threshold: quotaThreshold, now: clock ?? .now)
        let expiry = account.resetCredits?.cards?.compactMap(\.expiresAt).min()
        let fields: [(String, String?)] = [
            ("方案", info?.plan ?? account.plan),
            ("计费周期", CurrentAccountCard.join(CurrentAccountCard.period(info?.period), info?.currency)),
            ("订阅状态", CurrentAccountCard.join(status.title, status != .free && info?.delinquent == false ? L("无欠费") : nil)),
            ("本期到期", info?.expires.map { DisplayFormat.billingDate($0, year: true, time: true) }),
            ("工作区", CurrentAccountCard.join(info?.structure == "personal" ? L("个人") : info?.structure,
                                             info?.role == "owner" ? L("所有者") : info?.role)),
            ("额度重置卡", CurrentAccountCard.credits(account.resetCredits?.availableCount, expiry: expiry)),
            ("登录方式", "Codex · ChatGPT"),
            ("账号创建", info?.created.map { DisplayFormat.billingDate($0, year: true) })
        ]
        let cancelled = status == .ending ? account : snapshot.accounts.first { $0.billingStatus(at: now) == .ending }
        return CurrentAccountCard(email: privacy.account(account.email), plan: account.plan ?? info?.plan,
            checked: account.checkedAt, quotas: quotas(account), subscription: info,
            cancellation: cancelled.map { (privacy.account($0.email), $0.subscription?.renewalDate(.ending)) },
            fields: fields, advice: advice, target: advice?.target.map { privacy.account(CodexQuotaAdvisor.label($0, in: snapshot)) })
    }

    private func accountCard(_ account: CodexAccount, snapshot: CodexSnapshot) -> some View {
        let detail = account.label == account.email ? "" : account.email
        let quotas = self.quotas(account)
        let status = account.billingStatus(at: clock ?? .now)
        return SavedAccountCard(label: account.label, detail: detail, plan: account.plan,
                                currentBadge: account.id == snapshot.currentID ? "当前登录" : nil,
                                quotas: quotas, usageNote: account.usesAPIKey ? "API 按量计费，无五小时或周额度" : nil,
                                usageError: account.usesAPIKey ? nil : account.usageError, checkedAt: account.checkedAt,
                                renewal: account.subscription?.renewalText(status) ?? status.title, renewalAttention: status.attention,
                                canSwitch: CodexAccountSwitching.canSwitch(to: account.id, in: snapshot),
                                resetCards: account.resetCredits?.cards?.map {
                                    .init(type: $0.type == "codexRateLimits" ? "Codex 额度重置" : "其他重置卡",
                                          expiresAt: $0.expiresAt, noExpiry: $0.noExpiry == true)
                                }, resetCardCount: account.resetCredits?.availableCount,
                                tone: .green,
                                refresh: { try await manager.refreshUsage(for: account.id) },
                                rename: { noteDraft = AccountNoteDraft(note: account.label, privacy: privacy); newLabel = noteDraft.text; renaming = account },
                                remove: { removing = account },
                                activate: { switching = account })
    }

    private func renameSheet(_ account: CodexAccount) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "pencil", title: "修改账号备注", detail: "仅在 Sluice 中显示，用于区分账号")
            SheetField(label: "账号备注", prompt: noteDraft.prompt(privacy), text: $newLabel)
            // Clearing is its own action: an empty field keeps a hidden note (`AccountNoteDraft`).
            // A cleared ChatGPT note goes back to the extension's default, the account's email.
            Button("清除备注") {
                renaming = nil
                guard account.label != account.email else { return }
                Task { await manager.perform(CodexExtensionRequest(.rename, accountID: account.id, label: account.email)) }
            }
            .inlineLink().disabled(account.label == account.email)
            SheetFooter(error: nil, primary: "保存", enabled: noteDraft.keepsOnEmpty || !newLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        cancel: { renaming = nil }) {
                renaming = nil
                // An empty field over a masked note keeps the note; the choice read now.
                let label = noteDraft.saved(newLabel, privacy: privacy)
                guard label != account.label else { return }
                Task { await manager.perform(CodexExtensionRequest(.rename, accountID: account.id, label: label)) }
            }
        }.fittedSheet(width: 440)
    }
}

/// 设置 → 扩展: a switch for each optional extension. What they show is each its own page in the
/// main window's sidebar (扩展), there while it is on.
struct ExtensionsSettings: View {
    var body: some View {
        OptionalFeatureSettings()
    }
}
