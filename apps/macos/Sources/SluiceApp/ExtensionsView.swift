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
                Image(systemName: "person.crop.rectangle.stack").font(.system(size: size * 0.65)).foregroundStyle(DS.accent)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The Extensions page's sections: the two account tools.
enum ExtensionPage: Hashable { case chatGPT, claude }

struct ExtensionsView: View {
    @ObservedObject var manager: CodexExtensionManager
    @ObservedObject private var tokens: TokenUsageStore
    @State private var switching: CodexAccount?
    @State private var removing: CodexAccount?
    @State private var renaming: CodexAccount?
    @State private var newLabel = ""
    @State private var page = ExtensionPage.chatGPT
    @AppStorage(OptionalFeature.accounts.key) private var accountsFeature = OptionalFeature.onByDefault
    @AppStorage(OptionalFeature.tokenUsage.key) private var tokenFeature = OptionalFeature.onByDefault
    @AppStorage(CodexQuotaAdvisor.thresholdKey) private var quotaThreshold = QuotaAlertLine.defaultThreshold

    /// The shared extension and token logs unless given others (the snapshot tests' fixed ones).
    @MainActor init(manager: CodexExtensionManager? = nil, tokens: TokenUsageStore? = nil) {
        _manager = ObservedObject(wrappedValue: manager ?? .shared)
        _tokens = ObservedObject(wrappedValue: tokens ?? .shared)
    }

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageChoice(id: "accounts.tool", title: "账号工具", options: [(ExtensionPage.chatGPT, "ChatGPT"), (.claude, "Claude")],
                   selection: $page, expanded: true, help: "ChatGPT 或 Claude 的账号与用量", symbol: "person.2")
        if accountsFeature {
            PageItem("accounts.card") { DesktopCardToolbarToggle(kind: .accounts) }
        }
    }

    var body: some View {
        ScrollView { content }
        .paneHeader {
            if #available(macOS 26.1, *) {
                // The title alone; which tool and the desktop card are toolbar items, as
                // Finder's (docs/design-system.md 9.3).
                PaneHeader(title: OptionalFeature.pageTitle(accounts: accountsFeature), inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems))
            } else {
            // One row: which tool on the left, the desktop card on the right.
            PaneHeader(title: OptionalFeature.pageTitle(accounts: accountsFeature),
                       subtitle: OptionalFeature.pageSubtitle(accounts: accountsFeature, tokens: tokenFeature)) {
                GlassSegmented(options: [(ExtensionPage.chatGPT, "ChatGPT", nil), (.claude, "Claude", nil)],
                               selection: $page)
                    .frame(width: 220).accessibilityLabel("账号工具")
            } trailing: { if accountsFeature { DesktopCardToggle(kind: .accounts) } }
            }
        }
        .task {
            if accountsFeature && page == .chatGPT && manager.enabled { await manager.perform(CodexExtensionRequest(.status)) }
        }
        // The token logs are read whichever tool is shown, and kept current while the page is open.
        .task(id: tokenFeature) { if tokenFeature { await tokens.keepFresh() } }
        .alert(String(format: L("切换到 %@"), switching?.label ?? ""), isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } })) {
            Button("取消", role: .cancel) { switching = nil }
            Button("退出并切换") {
                if let account = switching { Task { await manager.perform(CodexExtensionRequest(.activate, accountID: account.id)) } }
                switching = nil
            }
        } message: {
            Text("请先保存工作并结束独立的 Codex CLI 任务\nSluice 会重开 ChatGPT 并保留本地对话文件")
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

    /// Kept separate from the native scroll container for deterministic visual previews.
    var content: some View {
        // The pages sit side by side as the switch reads, ChatGPT left of Claude, and slide
        // with its thumb (`DS.slide`), the same way in both directions.
        ZStack(alignment: .topLeading) {
            if page == .claude {
                ClaudeAccountsView().transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                codexContent.transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
        .pageScrollContent()
    }

    private var codexContent: some View {
        VStack(alignment: .leading, spacing: DS.sectionGap) {
            if accountsFeature {
                AccountExtensionCard(manager: manager, tool: .chatGPT)
                if let error = manager.error {
                    Notice(tone: DS.fail, icon: "exclamationmark.triangle", title: L("扩展操作未完成"), detail: L(error)) {
                        Button("关闭") { manager.error = nil }.glassButton()
                    }
                }
                if manager.waitingForDesktopLogin {
                    Notice(tone: DS.info, icon: "person.crop.circle", title: L("请在 ChatGPT 登录新账号"),
                           detail: L("可选择 ChatGPT 或 API Key，登录后自动保存")) {
                        Button("取消等待") { manager.cancel() }.glassButton()
                    }
                }
                if manager.installed && manager.enabled, !manager.waitingForDesktopLogin,
                   let advice = CodexQuotaAdvisor.advice(manager.snapshot, threshold: quotaThreshold) {
                    QuotaAlertNotice(advice: advice, label: { CodexQuotaAdvisor.label($0, in: manager.snapshot) },
                                     switchAccount: switchTarget(advice).map { account in { switching = account } })
                }
                if manager.installed && manager.enabled { accountsSection }
            }
            // Read from Codex's own logs: shown with or without the extension.
            if tokenFeature {
                TokenUsageSection(tool: .codex, report: codexTokens, loading: tokens.loading, loaded: tokens.updatedAt != nil)
            }
        }
    }

    private var savedAccounts: [CodexAccount] { manager.snapshot?.accounts ?? [] }

    /// The suggested account, when the page can switch to it now.
    private func switchTarget(_ advice: QuotaAdvice) -> CodexAccount? {
        guard let id = advice.target, let snapshot = manager.snapshot,
              CodexAccountSwitching.canSwitch(to: id, in: snapshot) else { return nil }
        return snapshot.accounts.first { $0.id == id }
    }

    /// What attributes the token logs to saved accounts; the figures are worked out again only
    /// when it (or the logs) changes, not on every redraw (a quota reading, a menu choice).
    private var attributionKey: String {
        var hasher = Hasher()
        for account in savedAccounts {
            hasher.combine(account.id); hasher.combine(account.label); hasher.combine(account.email)
            hasher.combine(account.workspace); hasher.combine(account.usesAPIKey)
        }
        return String(hasher.finalize())
    }

    private var codexTokens: TokenReport {
        let accounts = savedAccounts
        return tokens.report(.codex, key: attributionKey) { TokenUsageStore.codexAccount($0, accounts: accounts) }
    }

    /// This account's tokens, when its sessions can be told from the other saved accounts'.
    private func codexTokenNote(_ account: CodexAccount) -> String? {
        guard tokenFeature, tokens.updatedAt != nil, !account.usesAPIKey else { return nil }
        let accounts = savedAccounts
        return TokenReport.tokens(tokens.weekTotal(.codex, key: account.id + "|" + attributionKey) {
            TokenUsageStore.isCodexAccount($0, account, among: accounts)
        })
    }

    private var accountsSection: some View {
        VStack(alignment: .leading, spacing: DS.gap) {
            SavedAccountsHeader(openTitle: "打开 ChatGPT", addHelp: L("添加账号会重开 ChatGPT，请先保存工作"),
                                refreshHelp: L("检查登录并刷新已保存账号的额度和重置卡"),
                                capture: { Task { await manager.perform(CodexExtensionRequest(.capture)) } },
                                add: { Task { await manager.perform(CodexExtensionRequest(.login)) } },
                                refresh: { try await manager.refreshStatus(); return .refreshed },
                                open: { manager.openDesktop() },
                                extra: AnyView(QuotaAlertMenu(threshold: $quotaThreshold, storageKey: CodexQuotaAdvisor.thresholdKey) { manager.checkQuota() }))
            if let warning = manager.snapshot?.credentialWarning {
                Text(L(warning)).font(DS.small).foregroundStyle(DS.warn).textSelection(.enabled)
            }
            if let snapshot = manager.snapshot {
                if snapshot.accounts.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("暂无已保存账号").font(DS.label)
                        Text("保存当前账号，或登录其他账号").font(DS.small).foregroundStyle(DS.ink2)
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).glass()
                }
                SavedAccountsGrid {
                    ForEach(snapshot.accounts) { account in accountCard(account, snapshot: snapshot) }
                }
            }
        }.disabled(manager.blocksInput)
    }

    private func accountCard(_ account: CodexAccount, snapshot: CodexSnapshot) -> some View {
        let detail = account.label == account.email ? "" : account.email
        let quotas = account.usesAPIKey ? [] : account.usage.isEmpty ? [
            SavedAccountQuota(title: L("五小时额度"), remaining: nil),
            SavedAccountQuota(title: L("周额度"), remaining: nil),
        ] : account.usage.map { quota in
            SavedAccountQuota(title: CodexQuotaPresentation(quota).title,
                              remaining: quota.remainingPercent,
                              resetsAt: quota.resetsAt, windowMinutes: quota.windowMinutes)
        }
        return SavedAccountCard(label: account.label, detail: detail, plan: account.plan,
                                currentBadge: account.id == snapshot.currentID ? "本地登录" : nil,
                                quotas: quotas, usageNote: account.usesAPIKey ? "API 按量计费，无五小时或周额度" : nil,
                                usageError: account.usesAPIKey ? nil : account.usageError, checkedAt: account.checkedAt,
                                canSwitch: CodexAccountSwitching.canSwitch(to: account.id, in: snapshot),
                                resetCards: account.resetCredits?.cards?.map {
                                    .init(type: $0.type == "codexRateLimits" ? "Codex 额度重置" : "其他重置卡",
                                          expiresAt: $0.expiresAt, noExpiry: $0.noExpiry == true)
                                }, resetCardCount: account.resetCredits?.availableCount,
                                tokenNote: codexTokenNote(account), tone: .green,
                                refresh: { try await manager.refreshUsage(for: account.id) },
                                rename: { newLabel = account.label; renaming = account },
                                remove: { removing = account },
                                activate: { switching = account })
    }

    private func renameSheet(_ account: CodexAccount) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "pencil", title: "修改账号备注", detail: "仅在 Sluice 中显示，用于区分账号")
            SheetField(label: "账号备注", prompt: "例如 工作", text: $newLabel)
            SheetFooter(error: nil, primary: "保存", enabled: !newLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        cancel: { renaming = nil }) {
                renaming = nil
                Task { await manager.perform(CodexExtensionRequest(.rename, accountID: account.id, label: newLabel)) }
            }
        }.fittedSheet(width: 440)
    }
}
