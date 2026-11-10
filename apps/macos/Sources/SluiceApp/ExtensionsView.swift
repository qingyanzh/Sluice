import SwiftUI
import SluiceCodexShared

struct ExtensionsView: View {
    @ObservedObject var manager: CodexExtensionManager = .shared
    @State private var switching: CodexAccount?
    @State private var removing: CodexAccount?
    @State private var renaming: CodexAccount?
    @State private var newLabel = ""
    @State private var uninstalling = false
    @State private var eraseAccounts = false
    @State private var showingExtensionSettings = false

    var body: some View {
        ScrollView { content }
        .fadeScrollTop()
        .paneHeader { PaneHeader(title: Pane.extensions.title, subtitle: Pane.extensions.subtitle) }
        .task {
            if manager.enabled { await manager.perform(CodexExtensionRequest(.status)) }
        }
        .alert(String(format: L("切换到 %@？"), switching?.label ?? ""), isPresented: Binding(get: { switching != nil }, set: { if !$0 { switching = nil } })) {
            Button("取消", role: .cancel) { switching = nil }
            Button("退出并切换") {
                if let account = switching { Task { await manager.perform(CodexExtensionRequest(.activate, accountID: account.id)) } }
                switching = nil
            }
        } message: {
            Text("先保存工作，结束独立 CLI 任务\n将退出并重开 Codex，保留本地对话文件")
        }
        .alert("移除已保存账号？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("取消", role: .cancel) { removing = nil }
            Button("移除账号", role: .destructive) {
                if let account = removing { Task { await manager.perform(CodexExtensionRequest(.remove, accountID: account.id)) } }
                removing = nil
            }
        } message: { Text("仅移除 Sluice 保存的账号\n保留 Codex 登录与对话") }
        .sheet(isPresented: $uninstalling) { uninstallSheet }
        .sheet(item: $renaming) { account in renameSheet(account) }
    }

    /// Kept separate from the native scroll container for deterministic visual previews.
    var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            extensionCard
            if let error = manager.error {
                Notice(tone: DS.fail, icon: "exclamationmark.triangle", title: L("扩展操作未完成"), detail: L(error)) {
                    Button("关闭") { manager.error = nil }.glassButton()
                }
            }
            if manager.installed && manager.enabled { accountsSection }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
        .pageScrollContent()
    }

    private var extensionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.rectangle.stack").font(.system(size: 22)).foregroundStyle(DS.accent)
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Codex 账号管理").font(DS.heading)
                    Text(manager.version.map(L) ?? L("账号切换与额度")).font(DS.caption).foregroundStyle(DS.ink3)
                }
                Spacer(minLength: 8)
                if manager.installed {
                    Toggle("启用扩展", isOn: Binding(get: { manager.enabled }, set: { manager.setEnabled($0) }))
                        .toggleStyle(.switch).tint(DS.accent).disabled(manager.busy)
                    Button("扩展设置") { showingExtensionSettings.toggle() }.glassButton()
                } else { StatusBadge(text: "未安装", tone: DS.ink3) }
            }
            if !manager.installed || showingExtensionSettings {
                Text("权限：登录文件、钥匙串、官方账号服务").font(DS.small).foregroundStyle(DS.ink2)
                HStack(spacing: 10) {
                    Button(L(manager.installed ? "检查扩展更新" : "下载扩展")) { Task { await manager.download() } }
                        .glassButton(prominent: !manager.installed).disabled(manager.busy)
                    Button("从文件安装…") { Task { await manager.installFromFile() } }.glassButton().disabled(manager.busy)
                    if manager.installed {
                        Button("卸载…", role: .destructive) { eraseAccounts = false; uninstalling = true }.glassButton().disabled(manager.busy)
                    }
                    Spacer()
                }
                installationLocation
            }
            if let feedback = manager.feedback {
                Label(L(feedback), systemImage: "checkmark.circle").font(DS.caption).foregroundStyle(DS.ok).textSelection(.enabled)
            }
            if manager.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L(manager.progressMessage)).font(DS.small).foregroundStyle(DS.ink2)
                    Spacer()
                    if manager.canCancel { Button("取消操作") { manager.cancel() }.glassButton() }
                }
            } else if manager.installed && !manager.enabled {
                Text("已停用，暂停账号操作与额度刷新").font(DS.small).foregroundStyle(DS.ink3)
            }
        }.padding(14).glass()
    }

    private var installationLocation: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder").foregroundStyle(DS.ink3)
            VStack(alignment: .leading, spacing: 3) {
                Text("安装位置").font(DS.caption).foregroundStyle(DS.ink3)
                Text(manager.installationDirectory.path).font(DS.small).foregroundStyle(DS.ink2)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    .help(manager.installationDirectory.path)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button("更改…") { Task { await manager.chooseInstallationDirectory() } }.glassButton()
            if !manager.usesDefaultDirectory {
                Button("恢复默认") { manager.restoreDefaultDirectory() }.glassButton()
            }
        }.disabled(manager.busy)
    }

    private var accountsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("已保存账号").font(DS.heading).fixedSize()
                    Spacer(minLength: 8)
                    accountToolbar
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("已保存账号").font(DS.heading)
                    accountToolbar
                }
            }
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
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12, alignment: .top),
                                    GridItem(.flexible(), alignment: .top)], spacing: 12) {
                    ForEach(snapshot.accounts) { account in accountCard(account, snapshot: snapshot) }
                }
            }
        }.disabled(manager.busy)
    }

    private var accountToolbar: some View {
        HStack(spacing: 8) {
            Button("保存当前账户") { Task { await manager.perform(CodexExtensionRequest(.capture)) } }.glassButton()
            Button("添加账号…") { Task { await manager.perform(CodexExtensionRequest(.login)) } }.glassButton(prominent: true)
            Button("刷新状态") { Task { await manager.perform(CodexExtensionRequest(.status)) } }.glassButton()
            Button("打开 Codex") { manager.openDesktop() }.glassButton()
        }
    }

    private func accountCard(_ account: CodexAccount, snapshot: CodexSnapshot) -> some View {
        let isCurrent = account.id == snapshot.currentID
        let detail = [account.label == account.email ? nil : account.email, account.plan].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(account.label).font(DS.labelStrong).lineLimit(1).truncationMode(.middle).help(account.label)
                    Spacer(minLength: 0)
                    if isCurrent { StatusBadge(text: "本地登录", tone: DS.ok).fixedSize() }
                }
                .frame(minHeight: 22)
                if !detail.isEmpty {
                    Text(detail).font(DS.caption).foregroundStyle(DS.ink2)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(detail)
                }
            }
            quotaList(account.usage)
            VStack(alignment: .leading, spacing: 4) {
                if let error = account.usageError { Text(L(error)).foregroundStyle(DS.warn) }
                if let date = account.checkedAt {
                    Text(L("更新于：") + compactDate(date)).foregroundStyle(DS.ink3)
                        .help(date.formatted(date: .complete, time: .shortened))
                } else { Text("用量尚未获取").foregroundStyle(DS.ink3) }
            }.font(DS.caption)
            HStack(spacing: 8) {
                Button("刷新用量") { Task { await manager.perform(CodexExtensionRequest(.refresh, accountID: account.id)) } }
                    .glassButton()
                Spacer(minLength: 0)
                Menu("更多") {
                    Button("修改备注…") { newLabel = account.label; renaming = account }
                    Button("移除账号…", role: .destructive) { removing = account }
                }.menuStyle(.borderlessButton).fixedSize().help("账号操作")
                if !isCurrent {
                    Button("切换") { switching = account }
                        .glassButton(prominent: true)
                        .disabled(!CodexAccountSwitching.canSwitch(to: account.id, in: snapshot))
                        .help("退出并切换账号")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
    }

    private func quotaList(_ quotas: [CodexQuota]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(quotas.enumerated()), id: \.offset) { _, quota in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(CodexQuotaPresentation(quota).title)
                        Spacer(minLength: 4)
                        Text(String(format: L("剩余 %.0f%%"), quota.remainingPercent)).monospacedDigit()
                    }.font(DS.small)
                    ProgressView(value: quota.remainingPercent, total: 100).tint(quota.remainingPercent < 15 ? DS.warn : DS.accent)
                    if let reset = quota.resetsAt {
                        Text(L("重置：") + compactDate(reset)).font(DS.caption).foregroundStyle(DS.ink3)
                            .help(reset.formatted(date: .complete, time: .shortened))
                    }
                }
            }
        }
    }

    private func compactDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
    }

    private var uninstallSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("卸载 Codex 账号管理").font(DS.heading)
            Text("删除扩展，默认保留账号").font(DS.small).foregroundStyle(DS.ink2)
            Toggle("同时清除账号与凭据", isOn: $eraseAccounts)
            Text("保留 Codex 登录与对话").font(DS.small).foregroundStyle(DS.ink3)
            HStack {
                Spacer()
                Button("取消") { uninstalling = false }.glassButton().keyboardShortcut(.cancelAction)
                Button("卸载扩展", role: .destructive) {
                    uninstalling = false
                    Task { await manager.uninstall(eraseAccounts: eraseAccounts) }
                }.glassButton(prominent: true)
            }
        }.padding(DS.gutter).frame(width: 470)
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
