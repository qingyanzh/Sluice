import AppKit
import SwiftUI
import SluiceCodexShared

enum AccountTool: Hashable {
    case chatGPT, claude

    var title: LocalizedStringKey {
        switch self {
        case .chatGPT: "ChatGPT账号管理"
        case .claude: "Claude账号管理"
        }
    }

    private var bundleIdentifiers: [String] {
        switch self {
        case .chatGPT: ["com.openai.codex"]
        case .claude: ["com.anthropic.claudefordesktop"]
        }
    }

    @MainActor var applicationURL: URL? {
        let workspace = NSWorkspace.shared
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
    @ObservedObject var manager: CodexExtensionManager = .shared
    @State private var switching: CodexAccount?
    @State private var removing: CodexAccount?
    @State private var renaming: CodexAccount?
    @State private var newLabel = ""
    @State private var page = ExtensionPage.chatGPT
    private var accountTool: AccountTool { page == .claude ? .claude : .chatGPT }

    var body: some View {
        ScrollView { content }
        .fadeScrollTop()
        .paneHeader {
            VStack(alignment: .leading, spacing: 0) {
                PaneHeader(title: Pane.extensions.title, subtitle: Pane.extensions.subtitle) { DesktopCardToggle(kind: .accounts) }
                HStack {
                    GlassSegmented(options: [(ExtensionPage.chatGPT, "ChatGPT", nil), (.claude, "Claude", nil)],
                                   selection: $page)
                        .frame(width: 248).accessibilityLabel("账号工具")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DS.gutter).padding(.top, 4).padding(.bottom, DS.gap)
            }
        }
        .task {
            if page == .chatGPT && manager.enabled { await manager.perform(CodexExtensionRequest(.status)) }
        }
        .alert(String(format: L("切换到 %@？"), switching?.label ?? ""), isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } })) {
            Button("取消", role: .cancel) { switching = nil }
            Button("退出并切换") {
                if let account = switching { Task { await manager.perform(CodexExtensionRequest(.activate, accountID: account.id)) } }
                switching = nil
            }
        } message: {
            Text("请先保存工作并结束独立的 Codex CLI 任务\nSluice 会重开 ChatGPT 并保留本地对话文件")
        }
        .alert("移除已保存账号？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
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
        Group {
            if page == .claude {
                ClaudeAccountsView()
            } else {
                codexContent
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
        .pageScrollContent()
    }

    private var codexContent: some View {
        VStack(alignment: .leading, spacing: DS.sectionGap) {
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
            if manager.installed && manager.enabled { accountsSection }
        }
    }

    private var accountsSection: some View {
        VStack(alignment: .leading, spacing: DS.gap) {
            SavedAccountsHeader(openTitle: "打开 ChatGPT", addHelp: L("添加账号会重开 ChatGPT，请先保存工作"),
                                refreshHelp: L("检查登录并刷新已保存账号的额度和重置卡"),
                                capture: { Task { await manager.perform(CodexExtensionRequest(.capture)) } },
                                add: { Task { await manager.perform(CodexExtensionRequest(.login)) } },
                                refresh: { try await manager.refreshStatus(); return .refreshed },
                                open: { manager.openDesktop() })
            if let warning = manager.snapshot?.credentialWarning {
                Text(L(warning)).font(DS.small).foregroundStyle(DS.warn).textSelection(.enabled)
            }
            if let snapshot = manager.snapshot {
                if snapshot.accounts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("还没有保存账号").font(DS.label)
                        Text("保存当前账号，或登录其他账号").font(DS.small).foregroundStyle(DS.ink2)
                    }.padding(14).frame(maxWidth: .infinity, alignment: .leading).glass()
                }
                SavedAccountsGrid {
                    ForEach(snapshot.accounts) { account in accountCard(account, snapshot: snapshot) }
                }
            }
        }.disabled(manager.busy)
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
                                refresh: { try await manager.refreshUsage(for: account.id) },
                                rename: { newLabel = account.label; renaming = account },
                                remove: { removing = account },
                                activate: { switching = account })
    }

    private func renameSheet(_ account: CodexAccount) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("修改账号备注").font(DS.heading)
            TextField("账号备注", text: $newLabel).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") { renaming = nil }.glassButton().keyboardShortcut(.cancelAction)
                Button("保存") {
                    renaming = nil
                    Task { await manager.perform(CodexExtensionRequest(.rename, accountID: account.id, label: newLabel)) }
                }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
                    .disabled(newLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(DS.gutter).frame(width: 420)
    }
}
