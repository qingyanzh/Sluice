import SwiftUI

struct DNSSettingsView: View {
    @Environment(Core.self) private var core
    @State private var text = ""
    @State private var editing: ProfilePageEdit?

    static let fields: [(String, String, String)] = [
        ("dns-server", "普通 DNS 服务器", "留空使用系统 DNS，多台服务器用逗号分隔"),
        ("encrypted-dns-server", "加密 DNS 服务器", "https://、h3://、tls:// 或 quic://，多台用逗号分隔"),
        ("dns-bootstrap-server", "引导 DNS 服务器", "解析代理节点和 DNS 服务器的域名"),
        ("fake-ip-range", "Fake IP 地址段", "默认 198.18.0.0/15")
    ]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.gap) {
                general
                ProfileConfigSection(section: "Host", title: L("静态域名与分域解析"), text: text, reloaded: reload)
                ProfileConfigSection(section: "DNS Rule", title: L("DNS 规则"), text: text, reloaded: reload)
                PageFootnote(text: "DNS 设置属于当前配置，检查通过后保存并应用。解析缓存在面板的“DNS 缓存”里查看")
            }.padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter).pageScrollContent()
        }
        .paneHeader {
            if #available(macOS 26.1, *) {
                PaneHeader(title: Pane.dns.title, inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems, advanced: true))
            } else {
            PaneHeader(title: Pane.dns.title, subtitle: Pane.dns.subtitle) {
                EmptyView()
            } trailing: {
                Button {
                    core.dashboardTab = "dns"
                    AppWindows.showDashboard?()
                } label: { Label(L("DNS 缓存"), systemImage: "rectangle.split.3x1") }
                    .glassButton().appHelp(L("在面板中查看和清空内核的 DNS 缓存"))
            }
            }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)|\(core.configRevision)") { if !core.reloading { reload() } }
        .sheet(item: $editing) { request in DNSGeneralSheet(request: request, reloaded: reload) }
    }
    /// The cache lives in the panel window; its button is a toolbar item (docs/design-system.md 9.3).
    @available(macOS 26.1, *)
    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageItem("dns.cache") {
            Button {
                core.dashboardTab = "dns"
                AppWindows.showDashboard?()
            } label: { Label("DNS 缓存", systemImage: "rectangle.split.3x1") }
            .actionHelp("DNS 缓存", detail: "在面板中查看和清空内核的 DNS 缓存")
        }
    }

    private var general: some View {
        let settings = DNSGeneralSettings(text)
        let flag = { (key: String) in L(["true", "1"].contains(settings[key]) ? "开启" : "关闭") }
        let rows: [(String, String, Bool)] = Self.fields.map { key, label, _ in
            (L(label), settings[key].isEmpty ? L("使用默认值") : settings[key], settings[key].isEmpty)
        } + [
            (L("引导失败时回退系统 DNS"), flag("dns-bootstrap-system-fallback"), false),
            (L("加密 DNS 跟随出站规则"), flag("encrypted-dns-follow-outbound-mode"), false),
            (L("DNS IPv6 查询"), settings["dns-ipv6"].isEmpty ? L("继承 IPv6 设置") : flag("dns-ipv6"), settings["dns-ipv6"].isEmpty),
        ]
        // A grouped list: the setting on the left, its value on the right (defaults in grey).
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("DNS 设置")).font(DS.heading)
                Spacer()
                Button(L("编辑")) { editing = .init(section: "General", line: nil, snapshot: text, path: core.configPath) }
                    .glassButton().disabled(!core.canChangeProfile)
            }
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Rectangle().fill(DS.hairline).frame(height: 1) }
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(row.0).font(DS.label).foregroundStyle(DS.ink)
                        Spacer(minLength: 16)
                        // Addresses read as code; words (开启, 关闭, defaults) as text.
                        let address = row.1.contains(where: \.isNumber) || row.1.contains(".") || row.1.contains("://")
                        Text(row.1).font(address && !row.2 ? DS.code : DS.label).foregroundStyle(row.2 ? DS.ink3 : DS.ink2)
                            .multilineTextAlignment(.trailing).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    }
                    .padding(.vertical, 12)
                }
            }
        }.padding(DS.cardPadding).glass()
    }
    private func reload() { text = core.readConfig() }
}

struct DNSGeneralSheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    let request: ProfilePageEdit
    let reloaded: () -> Void
    @State private var settings: DNSGeneralSettings
    @State private var busy = false
    @State private var error: String?
    init(request: ProfilePageEdit, reloaded: @escaping () -> Void) {
        self.request = request; self.reloaded = reloaded
        _settings = State(initialValue: DNSGeneralSettings(request.snapshot))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "network", title: "DNS 设置", detail: "留空使用默认值，多台服务器用逗号分隔")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(DNSSettingsView.fields, id: \.0) { key, label, prompt in
                        SheetField(label: label, prompt: prompt, text: binding(key))
                    }
                    SheetRowGroup(label: "行为") {
                        SheetSwitchRow(title: "引导失败时回退系统 DNS", detail: "引导服务器都不可用时，用系统 DNS 解析节点域名",
                                       isOn: flag("dns-bootstrap-system-fallback"))
                        SheetSwitchRow(title: "加密 DNS 跟随出站规则", detail: "加密 DNS 的连接按规则选择出站，而不是总是直连",
                                       isOn: flag("encrypted-dns-follow-outbound-mode"))
                    }
                    SheetPicker(label: "DNS IPv6 查询", selection: Binding(get: {
                        let value = settings["dns-ipv6"]
                        return value == "1" ? "true" : value == "0" ? "false" : value
                    }, set: { settings["dns-ipv6"] = $0 }), choices: [.init(value: "", title: "继承 IPv6 设置"), .init(value: "true", title: "开启"), .init(value: "false", title: "关闭")])
                    Text(L("加密 DNS 被规则拒绝时可能无法解析。DoQ 仅支持直连，需经代理时请使用 DoH 或 DoT"))
                        .font(DS.caption).foregroundStyle(DS.ink2)
                }.padding(.vertical, 2).disabled(busy)
            }
            SheetFooter(error: error, primary: busy ? L("正在保存…") : L("保存"), enabled: !busy && core.canChangeProfile,
                        cancelEnabled: !busy, cancel: { dismiss() }) {
                if let problem = settings.problem { error = problem; return }
                guard core.configPath == request.path, core.readConfig() == request.snapshot, core.canChangeProfile else { error = L("配置已切换、更新或正在应用，请关闭后重新编辑"); return }
                busy = true
                Task {
                    error = await core.saveConfig(settings.applied(to: request.snapshot), expected: request.snapshot)
                    busy = false
                    if core.configPath == request.path { reloaded() }
                    if error == nil { dismiss() }
                }
            }
        }.resizableSheet(width: 620, minWidth: 480, minHeight: 430, idealHeight: 680).interactiveDismissDisabled(busy)
    }
    private func binding(_ key: String) -> Binding<String> { Binding(get: { settings[key] }, set: { settings[key] = $0 }) }
    private func flag(_ key: String) -> Binding<Bool> { Binding(get: { ["true", "1"].contains(settings[key]) }, set: { settings[key] = $0 ? "true" : "false" }) }
}
