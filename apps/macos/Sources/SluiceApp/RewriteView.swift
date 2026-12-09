import AppKit
import SwiftUI

struct RewriteView: View {
    var certificateState: () -> MitmCertificate.State = MitmCertificate.state
    @Environment(Core.self) private var core
    @State private var text = ""
    var body: some View {
        // A grouped form, as System Settings lays out a pane: decryption first, then each kind of
        // rewrite as its own group.
        Form {
            RewriteMitmSection(text: text, reloaded: reload, certificateState: certificateState)
            ForEach(RewriteEntry.Kind.allCases) { kind in
                ProfileConfigSection(section: kind.rawValue, title: kind.title, text: text, reloaded: reload)
            }
        }
        .formStyle(.grouped)
        .paneHeader {
            // ToolbarContentBuilder cannot build an empty set of page items.
            PaneHeader(title: Pane.rewrite.title, inToolbar: true) {} trailing: {}
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)|\(core.configRevision)") { if !core.reloading { reload() } }
    }

    private func reload() { text = core.readConfig() }
}

private struct RewriteMitmSection: View {
    @Environment(Core.self) private var core
    let text: String
    let reloaded: () -> Void
    let certificateState: () -> MitmCertificate.State
    @State private var editing: ProfilePageEdit?
    @State private var certificate = MitmCertificate.State.missing
    @State private var busy = false
    @State private var error: String?
    private var settings: MitmSettings { RewriteMitmConfig.settings(in: text) }

    /// Decryption as a group of the form: the two switches' states, the hosts, the certificate and
    /// its fix, then the editor.
    var body: some View {
        let trusted = certificate == .trusted || settings.customCA
        Section {
            LabeledContent(L("HTTPS 解密")) { Text(L(settings.enabled ? "开启" : "关闭")) }
            LabeledContent(L("HTTP 抓包")) { Text(L(settings.httpCapture ? "开启" : "关闭")) }
            LabeledContent(L("解密的主机")) {
                Text(settings.hostnames.isEmpty ? L("未添加") : settings.hostnames.joined(separator: ", "))
                    .font(settings.hostnames.isEmpty ? DS.body : DS.code).lineLimit(2).truncationMode(.middle)
            }
            HStack(spacing: 8) {
                Image(systemName: trusted ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle((trusted ? Verdict.ok : Verdict.attention).color)
                Text(certificateText).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !settings.customCA {
                    if certificate == .missing {
                        Button(L("生成证书")) {
                            busy = true
                            Task { error = await core.generateMitmCertificate(); certificate = certificateState(); busy = false }
                        }.disabled(busy)
                    } else if certificate == .untrusted {
                        Button(L("信任证书…")) { NSWorkspace.shared.open(MitmCertificate.certificate) }
                            .appHelp(L("在“钥匙串访问”中打开证书，把“信任”里的 SSL 设为“始终信任”"))
                    }
                    Button(L("重新检查")) { certificate = certificateState() }.disabled(busy)
                }
            }
            if let error { ErrorText(raw: error) }
            HStack {
                Spacer()
                Button(L("编辑…")) { editing = .init(section: "MITM", line: nil, snapshot: text, path: core.configPath) }
                    .disabled(busy || !core.canChangeProfile)
            }
        } header: {
            Text(L("HTTPS 解密（MITM）"))
        } footer: {
            Text(L("HTTPS 重写和本地映射需启用 MITM、将主机加入解密列表并信任证书。明文 HTTP 无需证书"))
        }
        .task(id: core.configPath) { certificate = certificateState() }
        .sheet(item: $editing) { request in RewriteMitmSheet(request: request, reloaded: reloaded) }
    }

    private var certificateText: String {
        if settings.customCA { return L("使用配置中指定的证书") }
        switch certificate {
        case .missing: return L("暂无证书")
        case .untrusted: return L("证书尚未受信任，HTTPS 应用会报证书错误")
        case .trusted: return L("证书已生成并受信任")
        }
    }
}

struct RewriteMitmSheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    let request: ProfilePageEdit
    let reloaded: () -> Void
    @State private var settings: MitmSettings
    @State private var hosts: String
    @State private var busy = false
    @State private var error: String?
    init(request: ProfilePageEdit, reloaded: @escaping () -> Void) {
        self.request = request; self.reloaded = reloaded
        let settings = RewriteMitmConfig.settings(in: request.snapshot)
        _settings = State(initialValue: settings)
        _hosts = State(initialValue: settings.hostnames.joined(separator: ", "))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "lock.shield", title: "HTTPS 解密（MITM）", detail: "只解密列表中的主机，客户端需要信任证书")
            SheetRowGroup {
                SheetSwitchRow(title: "HTTPS 解密", detail: "只解密下面列出的主机", isOn: $settings.enabled)
                SheetSwitchRow(title: "HTTP 抓包", detail: "记录所有明文 HTTP 请求的头和正文，不需要证书", isOn: $settings.httpCapture)
            }
            .disabled(busy)
            VStack(alignment: .leading, spacing: 8) {
                SheetField(label: "解密的主机", prompt: "例如 example.com, *.example.com, -skip.example.com", text: $hosts)
                Text(L("主机以逗号分隔，前缀 - 表示排除，非 443 端口写作 host:port。列表为空时不解密"))
                    .font(DS.footnote).foregroundStyle(DS.ink2)
            }
            .disabled(busy || !settings.enabled)
            .opacity(settings.enabled ? 1 : 0.55)
            .animation(DS.spring, value: settings.enabled)
            SheetFooter(error: error, primary: busy ? L("正在保存…") : L("保存"), enabled: !busy && core.canChangeProfile,
                        cancelEnabled: !busy, cancel: { dismiss() }) {
                guard ProfilePageConfig.singleLine(hosts) else { error = L("主机列表只能填写一行，多台主机用逗号分隔"); return }
                guard core.configPath == request.path, core.readConfig() == request.snapshot, core.canChangeProfile else { error = L("配置已切换、更新或正在应用，请关闭后重新编辑"); return }
                settings.hostnames = hosts.split(separator: ",").map { StructuredConfig.trim(String($0)) }.filter { !$0.isEmpty }
                settings.excludeCommonAPIs(ifBroadenedFrom: RewriteMitmConfig.settings(in: request.snapshot).hostnames)
                busy = true
                Task {
                    error = await core.saveConfig(RewriteMitmConfig.applying(settings, to: request.snapshot), expected: request.snapshot)
                    busy = false
                    if core.configPath == request.path { reloaded() }
                    if error == nil { dismiss() }
                }
            }
        }.fittedSheet(width: 600).interactiveDismissDisabled(busy)
    }
}
