import SwiftUI

struct AccountExtensionCard: View {
    @ObservedObject var manager: CodexExtensionManager
    let tool: AccountTool
    var feedback: String? = nil
    var operationInProgress = false
    @State private var showingExtensionSettings = false
    @State private var uninstalling = false
    @State private var eraseAccounts = false

    var body: some View {
        AccountManagementCard(tool: tool, subtitle: manager.version.map(L) ?? L("账号切换与额度")) {
            if manager.installed {
                Toggle("启用扩展", isOn: Binding(get: { manager.enabled }, set: { manager.setEnabled($0) }))
                    .toggleStyle(.switch).tint(DS.accent).disabled(manager.busy || operationInProgress)
                Button("扩展设置") { showingExtensionSettings.toggle() }.glassButton()
            } else { StatusBadge(text: "未安装", tone: DS.ink3) }
        } details: {
            if !manager.installed || showingExtensionSettings {
                Text("权限：登录文件、钥匙串、官方账号服务").font(DS.small).foregroundStyle(DS.ink2)
                HStack(spacing: 10) {
                    Button(L(manager.installed ? "检查扩展更新" : "下载扩展")) { Task { await manager.download() } }
                        .glassButton(prominent: !manager.installed).disabled(manager.busy || operationInProgress)
                    Button("从文件安装…") { Task { await manager.installFromFile() } }.glassButton().disabled(manager.busy || operationInProgress)
                    if manager.installed {
                        Button("卸载…", role: .destructive) { eraseAccounts = false; uninstalling = true }.glassButton().disabled(manager.busy || operationInProgress)
                    }
                    Spacer()
                }
                installationLocation
            }
            if let feedback = feedback ?? manager.feedback {
                Label(L(feedback), systemImage: "checkmark.circle").font(DS.caption).foregroundStyle(DS.ok).textSelection(.enabled)
            }
            if (manager.busy && !manager.isRefreshing) || operationInProgress {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L(manager.busy ? manager.progressMessage : "处理中…")).font(DS.small).foregroundStyle(DS.ink2)
                    Spacer()
                    if manager.busy && manager.canCancel { Button("取消操作") { manager.cancel() }.glassButton() }
                }
            } else if manager.installed && !manager.enabled {
                Text("已停用，暂停账号操作与额度刷新").font(DS.small).foregroundStyle(DS.ink3)
            }
        }
        .sheet(isPresented: $uninstalling) { uninstallSheet }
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
        }.disabled(manager.busy || operationInProgress)
    }

    private var uninstallSheet: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(L(manager.kind == .codex ? "卸载 ChatGPT账号管理" : "卸载 Claude账号管理")).font(DS.sheetTitle)
            Text("删除扩展，默认保留账号").font(DS.small).foregroundStyle(DS.ink2)
            if manager.kind == .codex { Toggle("同时清除账号与凭据", isOn: $eraseAccounts) }
            Text(L(manager.kind == .codex ? "保留 ChatGPT 登录与对话" : "保留 Claude 登录与对话")).font(DS.small).foregroundStyle(DS.ink3)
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

}
