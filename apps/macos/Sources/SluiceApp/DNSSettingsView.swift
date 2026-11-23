import SwiftUI

struct DNSPageSwitch: View {
    @Binding var page: String
    var body: some View {
        GlassSegmented(options: [("cache", L("缓存"), nil), ("settings", L("设置"), nil)], selection: $page).frame(width: 140)
    }
}

struct DNSSettingsView: View {
    @EnvironmentObject private var core: Core
    @Binding var page: String
    let compact: Bool
    @State private var text = ""
    @State private var editing: ProfilePageEdit?

    static let fields: [(String, String, String)] = [
        ("dns-server", "普通 DNS 服务器", "留空使用系统 DNS，多台服务器用逗号分隔"),
        ("encrypted-dns-server", "加密 DNS 服务器", "https://、tls:// 或 quic://，多台用逗号分隔"),
        ("dns-bootstrap-server", "引导 DNS 服务器", "解析代理节点和 DNS 服务器的域名"),
        ("fake-ip-range", "Fake IP 地址段", "默认 198.18.0.0/15")
    ]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.gap) {
                GuideStrip(icon: "network", text: L("DNS 设置属于当前配置，检查通过后保存并应用；缓存记录可在“缓存”标签查看"))
                general
                ProfileConfigSection(section: "Host", title: L("静态域名与分域解析"), text: text, reloaded: reload)
                ProfileConfigSection(section: "DNS Rule", title: L("DNS 规则"), text: text, reloaded: reload)
            }.padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter).pageScrollContent()
        }
        .paneHeader {
            PaneHeader(title: Pane.dns.title, subtitle: L("编辑当前配置的 DNS、静态域名和解析规则"), compact: compact) { DNSPageSwitch(page: $page) } trailing: { EmptyView() }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { if !core.reloading { reload() } }
        .sheet(item: $editing) { request in DNSGeneralSheet(request: request, reloaded: reload) }
    }
    private var general: some View {
        let settings = DNSGeneralSettings(text)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("DNS 设置")).font(DS.heading)
                Spacer()
                Button(L("编辑")) { editing = .init(section: "General", line: nil, snapshot: text, path: core.configPath) }
                    .glassButton().disabled(!core.canChangeProfile)
            }
            ForEach(Self.fields, id: \.0) { key, label, _ in
                LabeledContent(L(label)) { Text(settings[key].isEmpty ? L("使用默认值") : settings[key]).textSelection(.enabled) }
            }
            LabeledContent(L("引导失败时回退系统 DNS"), value: L(["true", "1"].contains(settings["dns-bootstrap-system-fallback"]) ? "开启" : "关闭"))
            LabeledContent(L("加密 DNS 跟随出站规则"), value: L(["true", "1"].contains(settings["encrypted-dns-follow-outbound-mode"]) ? "开启" : "关闭"))
            LabeledContent(L("DNS IPv6 查询"), value: settings["dns-ipv6"].isEmpty ? L("继承 IPv6 设置") : L(["true", "1"].contains(settings["dns-ipv6"]) ? "开启" : "关闭"))
        }.font(DS.small).foregroundStyle(DS.ink2).padding(DS.cardPadding).glass()
    }
    private func reload() { text = core.readConfig() }
}

private struct DNSGeneralSheet: View {
    @EnvironmentObject private var core: Core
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
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "network", title: "DNS 设置", detail: "留空使用默认值，多台服务器用逗号分隔")
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(DNSSettingsView.fields, id: \.0) { key, label, prompt in
                        SheetField(label: label, prompt: prompt, text: binding(key))
                    }
                    Toggle(L("引导失败时回退系统 DNS"), isOn: flag("dns-bootstrap-system-fallback"))
                    Toggle(L("加密 DNS 跟随出站规则"), isOn: flag("encrypted-dns-follow-outbound-mode"))
                    SheetPicker(label: "DNS IPv6 查询", selection: Binding(get: {
                        let value = settings["dns-ipv6"]
                        return value == "1" ? "true" : value == "0" ? "false" : value
                    }, set: { settings["dns-ipv6"] = $0 }), choices: [.init(value: "", title: "继承 IPv6 设置"), .init(value: "true", title: "开启"), .init(value: "false", title: "关闭")])
                    Text(L("加密 DNS 被规则拒绝时可能无法解析；DoQ 只能直连，需要代理请用 DoH 或 DoT"))
                        .font(DS.caption).foregroundStyle(DS.ink2)
                }.padding(.vertical, 2).disabled(busy)
            }
            SheetFooter(error: error, primary: busy ? L("保存中…") : L("保存"), enabled: !busy && core.canChangeProfile,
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
        }.padding(DS.sheetInset).resizableSheet(width: 620, minWidth: 480, minHeight: 430, idealHeight: 680).interactiveDismissDisabled(busy)
    }
    private func binding(_ key: String) -> Binding<String> { Binding(get: { settings[key] }, set: { settings[key] = $0 }) }
    private func flag(_ key: String) -> Binding<Bool> { Binding(get: { ["true", "1"].contains(settings[key]) }, set: { settings[key] = $0 ? "true" : "false" }) }
}
