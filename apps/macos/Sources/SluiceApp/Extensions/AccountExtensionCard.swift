import SwiftUI

struct AccountExtensionCard: View {
    @ObservedObject var manager: CodexExtensionManager
    let tool: AccountTool
    var feedback: String? = nil
    var operationInProgress = false
    /// In its own sheet (扩展设置…): the whole card. On the page, once installed and on, only
    /// what is happening (progress, the last result): the switch, version and location sat above
    /// the accounts every time.
    var inSheet = false
    @State private var showingExtensionSettings = false
    @State private var uninstalling = false
    @State private var eraseAccounts = false
    /// The install waiting for the user to accept what the extension reads.
    @State private var pendingInstall: (@MainActor () async -> Void)?

    /// The extension as the first group of its page: what it is and
    /// its switch; under it its state, and its install, update and location rows (folded once it
    /// is installed, as they are seldom needed).
    var body: some View {
        if inSheet || !manager.installed || !manager.enabled { card } else { activity }
    }

    /// Progress and the last result, while there are any.
    @ViewBuilder private var activity: some View {
        let busy = (manager.busy && !manager.isRefreshing) || operationInProgress
        let said = feedback ?? manager.feedback
        if busy || said != nil {
            Section {
                if busy {
                    HStack(spacing: DS.inline) {
                        ProgressView().controlSize(.small)
                        Text(L(manager.busy ? manager.progressMessage : "正在处理…")).foregroundStyle(DS.ink2)
                        Spacer(minLength: DS.inline)
                        if manager.busy && manager.canCancel { Button("取消操作") { manager.cancel() } }
                    }
                }
                if let said {
                    Label(L(said), systemImage: "checkmark.circle").foregroundStyle(Verdict.ok.color).textSelection(.enabled)
                }
            }
        }
    }

    private var card: some View {
        Section {
            LabeledContent {
                if manager.installed {
                    Toggle("启用扩展", isOn: Binding(get: { manager.enabled }, set: { manager.setEnabled($0) }))
                        .labelsHidden().sluiceSwitch().disabled(manager.blocksInput || operationInProgress)
                } else {
                    Text("未安装").foregroundStyle(DS.ink2)
                }
            } label: {
                HStack(spacing: DS.gap) {
                    tool.icon(size: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tool.title).font(DS.bodyStrong)
                        Text(subtitleText).font(DS.footnote).foregroundStyle(DS.ink2)
                    }
                }
            }
            if (manager.busy && !manager.isRefreshing) || operationInProgress {
                HStack(spacing: DS.inline) {
                    ProgressView().controlSize(.small)
                    Text(L(manager.busy ? manager.progressMessage : "正在处理…")).foregroundStyle(DS.ink2)
                    Spacer(minLength: DS.inline)
                    if manager.busy && manager.canCancel { Button("取消操作") { manager.cancel() } }
                }
            }
            if let feedback = feedback ?? manager.feedback {
                Label(L(feedback), systemImage: "checkmark.circle").foregroundStyle(Verdict.ok.color).textSelection(.enabled)
            }
            if manager.installed && !inSheet {
                DisclosureGroup("扩展设置", isExpanded: $showingExtensionSettings) {
                    VStack(alignment: .leading, spacing: 12) { settingsRows }.padding(.top, 12)
                }
                .disclosureGroupStyle(.words)
            } else {
                settingsRows
            }
        }
        .sheet(isPresented: $uninstalling) { uninstallSheet }
        .alert(Text(L(manager.kind.consentTitle)),
                            isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } })) {
            Button("继续安装") {
                manager.recordCredentialConsent()
                if let action = pendingInstall { pendingInstall = nil; Task { await action() } }
            }
            Button("取消", role: .cancel) { pendingInstall = nil }
        } message: {
            Text(L(manager.kind.consentDetail))
        }
    }

    /// Installs at once once the user has accepted what the extension reads; asks first otherwise.
    private func install(_ action: @escaping @MainActor () async -> Void) {
        if manager.credentialConsentGiven { Task { await action() } } else { pendingInstall = action }
    }

    private var subtitleText: String {
        let version = manager.version.map(L) ?? L("账号切换与额度")
        return manager.installed && !manager.enabled ? version + " · " + L("已停用，暂停账号操作与额度刷新") : version
    }

    @ViewBuilder private var settingsRows: some View {
        LabeledContent("权限", value: L("登录文件、钥匙串、官方账号服务"))
        installationLocation
        HStack(spacing: DS.inline) {
            // Until it is installed this is the page's one main action.
            Button(L(manager.installed ? "检查扩展更新" : "下载扩展")) { install { await manager.download() } }
                .buttonStyle(ThemeButtonStyle(prominent: !manager.installed))
            Button("从文件安装…") { install { await manager.installFromFile() } }
            Spacer(minLength: DS.inline)
            if manager.installed {
                Button("卸载…", role: .destructive) { eraseAccounts = false; uninstalling = true }
            }
        }
        .disabled(manager.blocksInput || operationInProgress)
    }

    private var installationLocation: some View {
        LabeledContent("安装位置") {
            HStack(spacing: DS.inline) {
                Text(verbatim: (manager.installationDirectory.path as NSString).abbreviatingWithTildeInPath).foregroundStyle(DS.ink2)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    .appHelp(manager.installationDirectory.path)
                Button("更改…") { Task { await manager.chooseInstallationDirectory() } }
                if !manager.usesDefaultDirectory {
                    Button("恢复默认") { manager.restoreDefaultDirectory() }
                }
            }
        }
        .disabled(manager.blocksInput || operationInProgress)
    }

    private var uninstallSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "trash", title: manager.kind == .codex ? "卸载 ChatGPT 账号管理" : "卸载 Claude 账号管理", detail: "删除扩展，默认保留账号")
            if manager.kind == .codex { Toggle("同时清除账号与凭据", isOn: $eraseAccounts) }
            Text(L(manager.kind == .codex ? "保留 ChatGPT 登录与对话" : "保留 Claude 登录与对话")).font(DS.body).foregroundStyle(DS.ink2)
            // No Return for a deletion, as in every question that deletes (`Confirmation.ask`).
            SheetButtons {} buttons: {
                SheetCancelButton { uninstalling = false }
                Button("卸载扩展", role: .destructive) {
                    uninstalling = false
                    Task { await manager.uninstall(eraseAccounts: eraseAccounts) }
                }.glassButton()
            }
        }.fittedSheet(width: 480)
    }

}

/// 账号切换 → ⋯ → 扩展设置…: the extension's switch, version, permissions, location and updates.
struct AccountExtensionSettingsSheet: View {
    @ObservedObject var manager: CodexExtensionManager
    let tool: AccountTool
    let done: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form { AccountExtensionCard(manager: manager, tool: tool, inSheet: true) }
                .formStyle(.cards).themeButtons()
            SheetDoneFooter(done: done).sheetFooterEdges()
        }
        .frame(width: 560)
        .background(PageSurface())
    }
}
