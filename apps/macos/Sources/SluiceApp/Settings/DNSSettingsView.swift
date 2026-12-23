import SwiftUI

struct DNSSettingsView: View {
    @Environment(Core.self) private var core
    @State private var text = ""
    @State private var saving = false
    @State private var error: String?
    /// The field the core refused, and why, said under it until it is edited.
    @State private var refused: (field: String, reason: String)?
    @FocusState private var focused: String?

    /// `refused`: a field drawn as the core refused it (visual review).
    init(refused: (field: String, reason: String)? = nil) { _refused = State(initialValue: refused) }

    /// Each address setting, its label and its placeholder: what the core uses when it is left
    /// empty (`src/config.rs`, `src/dns.rs`), so an empty field reads as the value in effect.
    static let fields: [(String, String, String)] = [
        ("dns-server", "普通 DNS 服务器", "系统 DNS"),
        ("encrypted-dns-server", "加密 DNS 服务器", "未使用"),
        ("dns-bootstrap-server", "引导 DNS 服务器", "系统 DNS"),
        ("fake-ip-range", "Fake IP 地址段", "198.18.0.0/15"),
    ]
    static let fieldHelp: [String: String] = [
        "dns-server": "多台服务器用逗号分隔",
        "encrypted-dns-server": "https://、h3://、tls:// 或 quic://，多台用逗号分隔",
        "dns-bootstrap-server": "解析代理节点和 DNS 服务器的域名",
        "fake-ip-range": "增强模式下分配给域名的虚拟地址段",
    ]

    var body: some View {
        WideForm {
            PageLead(text: core.profileScope)
            general
            ProfileConfigSection(section: "Host", title: L("静态域名与分域解析"), text: text, reloaded: reload)
            ProfileConfigSection(section: "DNS Rule", title: L("DNS 规则"), text: text, reloaded: reload)
        }
        .paneHeader {
            PaneHeader(title: Pane.dns.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)|\(core.configRevision)") { if !core.reloading { reload() } }
    }
    /// The cache is the panel's DNS view; its button is a toolbar item.
    @ViewBuilder private var toolbarItems: some View {
        PageItem("dns.cache") {
            Button { showCache() } label: { Label(LocalizedStringKey(AppCommand.panelView(.dns).title), systemImage: "list.bullet.rectangle") }
                .actionHelp(AppCommand.panelView(.dns).title, detail: "在面板的 DNS 视图中查看和清空内核的 DNS 缓存")
        }
    }

    private func showCache() { core.showPanel(.dns) }

    /// The settings as saved, and as edited (the draft, kept while people visit other pages).
    private var saved: DNSGeneralSettings { DNSGeneralSettings(text) }
    private var edited: DNSGeneralSettings {
        var settings = saved
        for (key, value) in core.formDraft("dns") ?? [:] { settings[key] = value }
        return settings
    }
    private var changes: Int { DNSGeneralSettings.keys.filter { saved[$0] != edited[$0] }.count }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { edited[key] }, set: { value in
            var draft = core.formDraft("dns") ?? [:]
            draft[key] = value
            if refused?.field == key { refused = nil }
            // Back to what is saved: no longer a change. Not while a save is under way, which is
            // about to replace what is saved.
            if !saving, DNSGeneralSettings.keys.allSatisfy({ (draft[$0] ?? saved[$0]) == saved[$0] }) { core.setFormDraft("dns", nil) }
            else { core.setFormDraft("dns", draft) }
        })
    }
    private func flag(_ key: String) -> Binding<Bool> {
        let value = binding(key)
        return Binding(get: { ["true", "1"].contains(value.wrappedValue) }, set: { value.wrappedValue = $0 ? "true" : "false" })
    }

    /// The resolver's settings in place: addresses in fields (empty shows what is used then), two
    /// switches, the IPv6 choice; changes are kept until 保存并应用 or 还原 (`FormSaveRow`).
    private var general: some View {
        Section {
            ForEach(Self.fields, id: \.0) { key, label, placeholder in
                // The label in the body face, the address in the code face.
                let reason = refused?.field == key ? refused?.reason : nil
                LabeledContent {
                    VStack(alignment: .leading, spacing: 4) {
                        // The prompt is words (“系统 DNS”) in the body face; the address typed is code. Both start
                        // at the leading edge, so the prompt never reads as a value.
                        TextField(L(label), text: binding(key), prompt: Text(L(placeholder)).foregroundStyle(DS.ink2)).accessibilityLabel(L(label))
                            .labelsHidden().codeInput(binding(key).wrappedValue)
                            // One width for every address field, at the row's trailing edge: the
                            // fields grew to the column (about 540 pt) and started wherever their
                            // label ended, so Fake IP stood out of line.
                            // One fixed width: flexible, each took what its label left (Fake IP wider).
                            .frame(width: 240)
                            .focused($focused, equals: key).sheetInvalid(reason != nil)
                        if let reason {
                            Text(verbatim: reason).font(DS.footnote).foregroundStyle(Verdict.problem.color)
                                .frame(width: 240, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } label: {
                    Text(L(label))
                }
                .appHelp(L(Self.fieldHelp[key] ?? ""))
            }
            Toggle(isOn: flag("dns-bootstrap-system-fallback")) {
                Text(L("引导失败时回退系统 DNS"))
                Text(L("所有引导服务器均不可用时，使用系统 DNS 解析节点域名"))
            }
            Toggle(isOn: flag("encrypted-dns-follow-outbound-mode")) {
                Text(L("加密 DNS 跟随出站规则"))
                Text(L("加密 DNS 的连接按规则选择出站，而非始终直连"))
            }
            let ipv6 = { () -> String in
                let value = edited["dns-ipv6"]
                return value == "1" ? "true" : value == "0" ? "false" : value
            }()
            let ipv6Choices = [("", L("继承 IPv6 设置")), ("true", L("开启")), ("false", L("关闭"))]
            ThemePicker(title: L("DNS IPv6 查询"), label: true,
                        selection: Binding(get: { ipv6 }, set: { binding("dns-ipv6").wrappedValue = $0 }),
                        choices: ipv6Choices.map { ThemeChoice(value: $0.0, title: $0.1) }, placeholder: ipv6)
            if let error { ErrorText(raw: error) }
            if changes > 0 {
                FormSaveRow(changes: changes, saving: saving, problem: edited.problem, running: core.state == .running,
                            revert: { core.setFormDraft("dns", nil); error = nil; refused = nil }, save: save)
            }
        } header: {
            Text(L("解析"))
        } footer: {
            Text(L("加密 DNS 被规则拒绝时可能无法解析；DoQ 仅支持直连，需经代理时使用 DoH 或 DoT"))
        }
        .disabled(!core.canChangeProfile && !saving)
        .motion(DS.spring, value: changes > 0)
    }

    private func save() {
        // The profile as it is on disk now, never a copy this view read earlier.
        let snapshot = core.readConfig(), path = core.configPath
        let next = edited
        if let problem = next.problem { error = problem; return }
        saving = true; error = nil; refused = nil
        Task {
            error = await core.saveConfig(next.applied(to: snapshot), expected: snapshot, undo: .named("修改 DNS 设置"))
            saving = false
            if error == nil { core.formSaved("dns", path: path) { next[$0] } }
            // Not written: beside the field at fault, which takes the keyboard.
            if let raw = error, core.readConfig() == snapshot, let field = next.field(refusedBy: raw), Self.fields.contains(where: { $0.0 == field }) {
                let notice = NoticeCatalog.explain(raw)
                refused = (field, notice.reason ?? notice.title)
                error = nil
                focused = field
            }
            reload()
        }
    }

    private func reload() { text = core.readConfig() }
}
