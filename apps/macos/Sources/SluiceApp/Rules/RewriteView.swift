import AppKit
import SwiftUI

struct RewriteView: View {
    var certificateState: () -> MitmCertificate.State = MitmCertificate.state
    @Environment(Core.self) private var core
    @State private var text = ""
    var body: some View {
        // A grouped form, as System Settings lays out a pane: decryption first, then each kind of
        // rewrite as its own group.
        WideForm {
            PageLead(text: core.profileScope)
            RewriteMitmSection(text: text, reloaded: reload, certificateState: certificateState)
            ForEach(RewriteEntry.Kind.allCases) { kind in
                ProfileConfigSection(section: kind.rawValue, title: kind.title, text: text, reloaded: reload)
            }
        }
        .paneHeader {
            // ToolbarContentBuilder cannot build an empty set of page items.
            PaneHeader(title: Pane.rewrite.title, inToolbar: true, column: DS.formMaxWidth) {} trailing: {}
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
    @State private var certificate = MitmCertificate.State.missing
    @State private var busy = false
    @State private var saving = false
    @State private var error: String?
    @State private var newHost = ""

    private var saved: MitmSettings { RewriteMitmConfig.settings(in: text) }
    /// The settings as edited: the saved ones with the page's draft over them (`Core.formDraft`).
    private var edited: MitmSettings {
        var settings = saved
        guard let draft = core.formDraft("mitm") else { return settings }
        if let on = draft["enable"] { settings.enabled = on == "true" }
        if let capture = draft["http-capture"] { settings.httpCapture = capture == "true" }
        if let hosts = draft["hostname"] { settings.hostnames = hosts.split(separator: ",").map { StructuredConfig.trim(String($0)) }.filter { !$0.isEmpty } }
        return settings
    }
    private var changes: Int {
        let (a, b) = (saved, edited)
        return [a.enabled != b.enabled, a.httpCapture != b.httpCapture, a.hostnames != b.hostnames].filter { $0 }.count
    }

    private func change(_ update: (inout MitmSettings) -> Void) {
        var next = edited
        update(&next)
        next.excludeCommonAPIs(ifBroadenedFrom: edited.hostnames)
        let base = saved
        guard next != base else { core.setFormDraft("mitm", nil); return }
        core.setFormDraft("mitm", ["enable": next.enabled ? "true" : "false", "http-capture": next.httpCapture ? "true" : "false",
                                   "hostname": next.hostnames.joined(separator: ", ")])
    }

    /// Decryption in place, as the panel's MITM popover edits it: the switch, the certificate with
    /// only the step it needs now, the hosts (each removable, added inline), plain-HTTP capture;
    /// saved with the page's other changes in one 保存并应用 (`FormSaveRow`).
    var body: some View {
        let settings = edited
        Section {
            Toggle(isOn: Binding(get: { settings.enabled }, set: { on in change { $0.enabled = on } })) {
                Text(L("HTTPS 解密"))
                Text(L("仅解密下面列出的主机，客户端须信任证书"))
            }
            certificateRow(settings)
            VStack(alignment: .leading, spacing: 8) {
                Text(L("解密的主机"))
                if settings.hostnames.isEmpty {
                    Text(L("暂无主机，添加后，访问该主机的 HTTPS 请求将被解密")).font(DS.footnote).foregroundStyle(DS.ink2)
                } else {
                    let apis = settings.listedAPIExclusions
                    HostChips(items: settings.hostnames.filter { !apis.contains($0) }) { host in change { $0.hostnames.removeAll { $0 == host } } }
                        // Chips draw their own surface, which does not grey with the row.
                        .opacity(settings.enabled ? 1 : 0.5)
                    if !apis.isEmpty {
                        HStack(spacing: 8) {
                            Text(L("已排除 \(apis.count) 个常见 API 域名")).font(DS.footnote).foregroundStyle(DS.ink2)
                                .appHelp(apis.joined(separator: ", "))
                            Button(L("全部移除")) { change { $0.hostnames.removeAll { apis.contains($0) } } }.inlineLink()
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField(L("添加主机"), text: $newHost, prompt: Text(L("例如 *.example.com、-skip.example.com、host:8443")).foregroundStyle(DS.ink2))
                        .labelsHidden().accessibilityLabel(L("解密的主机")).textFieldStyle(FormCardFieldStyle()).codeInput(newHost).onSubmit(addTyped)
                    Button(L("添加"), action: addTyped).glassButton()
                        .disabled(newHost.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            // Off, the controls grey as the system draws them; the words stay readable (the whole
            // block at half opacity read as broken).
            .disabled(!settings.enabled)
            Toggle(isOn: Binding(get: { settings.httpCapture }, set: { on in change { $0.httpCapture = on } })) {
                Text(L("HTTP 抓包"))
                Text(L("记录所有明文 HTTP 请求的头和正文，无需证书"))
            }
            if let error { ErrorText(raw: error) }
            if changes > 0 {
                FormSaveRow(changes: changes, saving: saving, running: core.state == .running,
                            revert: { core.setFormDraft("mitm", nil); error = nil }, save: save)
            }
        } header: {
            Text(L("HTTPS 解密（MITM）"))
        } footer: {
            Text(L("HTTPS 重写和本地映射需启用 MITM、将主机加入解密列表并信任证书。主机前加 - 表示排除，非 443 端口写作 host:port"))
        }
        .disabled(!core.canChangeProfile && !saving)
        .animation(DS.spring, value: changes > 0)
        .task(id: core.configPath) { certificate = certificateState() }
    }

    /// The certificate, with only the button it needs now: none for a profile's own certificate.
    @ViewBuilder private func certificateRow(_ settings: MitmSettings) -> some View {
        let trusted = certificate == .trusted || settings.customCA
        LabeledContent {
            HStack(spacing: 8) {
                if !settings.customCA {
                    switch certificate {
                    case .missing:
                        Button(L("生成证书")) {
                            busy = true
                            Task { error = await core.generateMitmCertificate(); certificate = certificateState(); busy = false }
                        }.disabled(busy)
                    case .untrusted:
                        Button(L("信任证书…")) { NSWorkspace.shared.open(MitmCertificate.certificate) }
                            .appHelp(L("在“钥匙串访问”中打开证书，将“信任”中的 SSL 设为“始终信任”"))
                        Button(L("重新检查")) { certificate = certificateState() }.disabled(busy)
                    case .trusted:
                        EmptyView()
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: trusted ? "checkmark.seal" : certificate == .missing ? "seal" : "exclamationmark.triangle.fill")
                    .foregroundStyle(trusted || certificate == .missing ? DS.ink2 : Verdict.attention.color)
                Text(certificateText(settings))
            }
        }
    }

    private func certificateText(_ settings: MitmSettings) -> String {
        if settings.customCA { return L("使用配置中指定的证书") }
        switch certificate {
        case .missing: return L("暂无证书")
        case .untrusted: return L("证书未受信任，HTTPS 请求将出现证书错误")
        case .trusted: return L("证书已生成并受信任")
        }
    }

    private func addTyped() {
        let host = newHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !host.contains(","), !host.contains(" ") else { return }
        newHost = ""
        change { $0.include(host) }
    }

    private func save() {
        // The profile as it is on disk now, never a copy this view read earlier.
        let snapshot = core.readConfig()
        let next = edited
        saving = true; error = nil
        Task {
            error = await core.saveConfig(RewriteMitmConfig.applying(next, to: snapshot), expected: snapshot, undo: .named("修改 HTTPS 解密"))
            saving = false
            if error == nil { core.setFormDraft("mitm", nil) }
            reloaded()
        }
    }
}
