import AppKit
import SwiftUI

/// How other programs and devices reach Sluice: the local HTTP and SOCKS5 proxies, the
/// control API, and sharing them with the local network (with authentication, an address
/// allowlist and gateway mode). All of it lives in the current profile's `[General]`, so it is a
/// page beside the profile's other pages, not an app setting: switching profiles switches it.
struct ProxyServicePage: View {
    @Environment(Core.self) var core
    @State private var lan = LanSettings()
    @State private var saved = LanSettings()
    @State private var httpPort = ""
    @State private var socksPort = ""
    @State private var error: String?
    @State private var busy = false

    private var running: Bool { core.state == .running }
    /// This Mac's IPv4 addresses other devices can reach, from the one source the app reads
    /// interfaces through (`Core.localAddresses`, injectable; a second reader here showed this
    /// Mac's real address in the review renders).
    private var addresses: [String] {
        var out: [String] = []
        for entry in core.localAddresses() where entry.family == .ipv4 && !entry.address.hasPrefix("169.254.") && !out.contains(entry.address) {
            out.append(entry.address)
        }
        return out
    }

    var body: some View {
        // Duet's row rules in one column: the page says what is in effect in one
        // line under the title, each group is rows of title + description at the left and one
        // value or control at the right, and each fact is said once (the old summary card
        // repeated the ports and the address shown below it).
        WideForm {
                PageLead(text: lead)
                SettingsGroup(title: L("本机代理")) {
                    listenRow(title: "HTTP 代理", scheme: "http", listen: core.summary.httpListen,
                              detail: "浏览器、命令行和系统代理使用", port: $httpPort)
                    listenRow(title: "SOCKS5 代理", scheme: "socks5", listen: core.summary.socksListen,
                              detail: "支持 TCP 与 UDP，适合游戏和终端", port: $socksPort)
                    SettingsRow(title: L("控制 API"), detail: L("供 Sluice 应用控制内核，仅限本机")) {
                        // One unbroken address (it wrapped into fragments at 1180).
                        if let port = core.summary.apiPort {
                            HStack(spacing: 8) {
                                HStack(spacing: Self.portGap) {
                                    AddressText(text: "127.0.0.1:")
                                    // In the fields' measures, so the three ports start on one line.
                                    AddressText(text: String(port)).padding(.horizontal, FormCardField.inset)
                                        .frame(width: Self.portWidth, alignment: .leading)
                                }
                                CopyValueButton(help: "拷贝地址", value: "127.0.0.1:\(port)")
                            }
                        } else {
                            Text(L("未配置")).foregroundStyle(DS.ink2)
                        }
                    }
                }
                SettingsGroup(title: L("局域网共享")) {
                    SettingsRow(title: L("允许局域网设备连接"),
                                detail: lan.allowLan ? L("同一网络的手机、电脑在代理设置中填写下面的地址")
                                    : L("开启后显示地址，供同一网络的手机、电脑在代理设置中填写")) {
                        Toggle(L("允许局域网设备连接"), isOn: Binding(get: { lan.allowLan }, set: { on in
                            lan.allowLan = on
                            if !on { lan.gatewayMode = false }
                        })).labelsHidden().sluiceSwitch()
                    }
                    if lan.allowLan {
                        // One kind of address per row, the address and its copy button as the
                        // row's one value (the two used to share a row and squeeze its words).
                        ForEach(ports, id: \.0) { entry in
                            SettingsRow(title: String(format: L("%@ 地址"), entry.0), detail: "") {
                                lanAddresses(port: entry.1)
                            }
                        }
                    }
                }
                if lan.allowLan {
                    SettingsGroup(title: L("访问控制")) {
                        SettingsRow(title: L("认证"), detail: L("留空则不认证；本机连接从不需要认证")) {
                            HStack(spacing: 8) {
                                TextField(L("用户名"), text: $lan.user, prompt: Text(L("用户名")).foregroundStyle(DS.ink2)).labelsHidden().accessibilityLabel(L("用户名")).textFieldStyle(.sheet).multilineTextAlignment(.leading).frame(width: 120)
                                SecureField(L("密码"), text: $lan.password, prompt: Text(L("密码")).foregroundStyle(DS.ink2)).labelsHidden().accessibilityLabel(L("密码")).textFieldStyle(.sheet).multilineTextAlignment(.leading).frame(width: 120)
                            }
                        }
                        SettingsRow(title: L("允许的地址"),
                                    detail: L("留空时只接受局域网私有地址")) {
                            TextField(L("允许的地址"), text: $lan.allowedIPs, prompt: Text(L("例如 192.168.1.0/24")).foregroundStyle(DS.ink2)).accessibilityLabel(L("允许的地址"))
                                .labelsHidden().textFieldStyle(.sheet).multilineTextAlignment(.leading).frame(width: 248)
                        }
                        // Takes effect only with enhanced mode (`Core.enhancedModeOn` is the one
                        // judgement): the row says so in its words when it is on but not in effect.
                        SettingsRow(title: L("网关模式"),
                                    detail: lan.gatewayMode && !core.enhancedModeOn
                                        ? L("开启增强模式后生效")
                                        : L("其他设备将路由器和 DNS 设为本机地址"),
                                    status: lan.gatewayMode && !core.enhancedModeOn ? ("未生效", Verdict.attention.color) : nil) {
                            Toggle(L("网关模式"), isOn: $lan.gatewayMode)
                                .labelsHidden().sluiceSwitch()
                        }
                    }
                    LANDevicesSection()
                }
                if changes > 0 || error != nil {
                    Section {
                        if let error { ErrorText(raw: error) }
                        if changes > 0 {
                            FormSaveRow(changes: changes, saving: busy, problem: lan.problem ?? portProblem, running: running,
                                        revert: revert, save: save)
                        }
                    }
                }
        }
        .paneHeader {
            PaneHeader(title: Pane.service.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
        .disabled(!core.canChangeProfile && !busy)
        .onAppear(perform: load)
        .onChange(of: core.configPath) { load() }
        .onChange(of: core.summary.httpListen) { if !dirty { load() } }
        .onChange(of: lan) { keepDraft() }
        .onChange(of: [httpPort, socksPort]) { keepDraft() }
    }

    @ViewBuilder private var toolbarItems: some View {
        PageItem("service.reveal") {
            Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) } label: {
                Label("显示配置文件", systemImage: "doc.text.magnifyingglass")
            }
            .actionHelp("显示配置文件", detail: "在访达中显示当前配置文件")
        }
    }

    // MARK: parts

    /// Between an address and its port, and the port's own width, field or not.
    private static let portGap: CGFloat = 2
    private static let portWidth: CGFloat = 64

    /// The page's one line under the title: who can connect now, and whose settings these are.
    private var lead: String {
        let on = running && (core.summary.httpListen != nil || core.summary.socksListen != nil)
        // What is in effect: the saved settings, not the unsaved edits below.
        let state = !on ? L("代理服务未运行，开启系统代理或增强模式后开始监听。")
            : saved.allowLan ? L("本机和局域网设备可以连接。") : L("只有本机可以连接。")
        return state + core.profileScope
    }

    /// This Mac's LAN addresses with one port, each with its copy button.
    @ViewBuilder private func lanAddresses(port: String) -> some View {
        if addresses.isEmpty {
            Text(L("无局域网地址")).foregroundStyle(DS.ink2)
        } else {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(addresses, id: \.self) { address in
                    HStack(spacing: 8) {
                        AddressText(text: "\(address):\(port)")
                        CopyValueButton(help: "拷贝地址", value: "\(address):\(port)")
                    }
                }
            }
        }
    }

    private var ports: [(String, String)] {
        [("HTTP", core.summary.httpListen), ("SOCKS5", core.summary.socksListen)].compactMap { name, listen in
            listen.flatMap(SystemProxy.split).map { (name, String($0.1)) }
        }
    }

    private func listenRow(title: String, scheme: String, listen: String?, detail: String, port: Binding<String>) -> some View {
        SettingsRow(title: L(title), detail: L(detail)) {
            HStack(spacing: 8) {
                if let listen, let (host, value) = SystemProxy.split(listen) {
                    // The host and the port read as one address: the prefix right against the
                    // field (it never wraps; it stacked "127.0.0.1" a character per line).
                    HStack(spacing: Self.portGap) {
                        AddressText(text: host + ":")
                        TextField(L("端口"), text: port, prompt: Text(L("端口")).foregroundStyle(DS.ink2)).labelsHidden().accessibilityLabel(L(title) + " " + L("端口")).textFieldStyle(.sheet)
                            .multilineTextAlignment(.leading).frame(width: Self.portWidth).monospacedDigit()
                    }
                    CopyValueButton(help: "拷贝代理地址", value: "\(scheme)://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(value)")
                } else {
                    Text(running ? L("未开启") : L("此配置未设置")).font(DS.body).foregroundStyle(DS.ink2)
                }
            }
        }
    }

    // MARK: state

    private var currentPorts: (String, String) {
        (core.summary.httpListen.flatMap(SystemProxy.split).map { String($0.1) } ?? "",
         core.summary.socksListen.flatMap(SystemProxy.split).map { String($0.1) } ?? "")
    }

    private var dirty: Bool { changes > 0 }
    /// How many settings differ from the saved ones (`FormSaveRow`).
    private var changes: Int {
        [lan.allowLan != saved.allowLan, lan.gatewayMode != saved.gatewayMode, lan.user != saved.user || lan.password != saved.password,
         lan.allowedIPs != saved.allowedIPs, httpPort != currentPorts.0, socksPort != currentPorts.1].filter { $0 }.count
    }

    private var portProblem: String? {
        for (text, listen) in [(httpPort, core.summary.httpListen), (socksPort, core.summary.socksListen)] where listen != nil {
            guard let value = Int(text), (1...65535).contains(value) else { return L("端口须为 1–65535 的数字") }
        }
        if !httpPort.isEmpty, httpPort == socksPort { return L("HTTP 与 SOCKS5 不能使用同一个端口") }
        return nil
    }

    private func load() {
        saved = LanSettings(text: core.readConfig())
        lan = saved
        (httpPort, socksPort) = currentPorts
        error = nil
        // What was typed and not saved, kept while people visit other pages (`Core.formDraft`).
        guard let draft = core.formDraft(Self.draftPage) else { return }
        lan = LanSettings(draft: draft, over: saved)
        if let port = draft["http-port"] { httpPort = port }
        if let port = draft["socks-port"] { socksPort = port }
    }

    static let draftPage = "service"
    private var draft: [String: String] {
        Self.typedSince(lan, ports: [httpPort, socksPort], saved: saved, savedPorts: [currentPorts.0, currentPorts.1])
    }
    /// The settings on the page that differ from the saved ones, as its draft keeps them.
    static func typedSince(_ lan: LanSettings, ports: [String], saved: LanSettings, savedPorts: [String]) -> [String: String] {
        var draft = lan.draft(over: saved)
        for (key, port, saved) in [("http-port", ports[0], savedPorts[0]), ("socks-port", ports[1], savedPorts[1])] where port != saved { draft[key] = port }
        return draft
    }
    private func keepDraft() { core.setFormDraft(Self.draftPage, changes > 0 ? draft : nil) }
    private func revert() { core.setFormDraft(Self.draftPage, nil); load() }

    private func save() {
        if let problem = lan.problem ?? portProblem { error = problem; return }
        let path = core.configPath, sentPorts = [httpPort, socksPort], sent = draft
        let ports = [("http-listen", core.summary.httpListen, httpPort), ("socks5-listen", core.summary.socksListen, socksPort)]
        let next = lan
        busy = true
        Task {
            defer { busy = false }
            error = await core.saveProxyService(next, listens: ports.compactMap { key, listen, port in
                guard let listen, let (host, old) = SystemProxy.split(listen), String(old) != port else { return nil }
                return (key, "\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(port)")
            })
            guard error == nil else { return }
            guard core.configPath == path else { core.formSaved(Self.draftPage, path: path) { sent[$0] }; return }
            let left = Self.typedSince(lan, ports: [httpPort, socksPort], saved: next, savedPorts: sentPorts)
            core.setFormDraft(Self.draftPage, left.isEmpty ? nil : left)
            load()
        }
    }
}

extension Core {
    /// Writes the LAN keys and any changed listen addresses in one save of the current profile.
    func saveProxyService(_ settings: LanSettings, listens: [(String, String)]) async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，稍后重试") }
        if let problem = settings.problem { return problem }
        let text = readConfig()
        var updated = settings.writing(into: text)
        for (key, value) in listens { updated = ConfigText.setGeneral(key, value, in: updated) }
        guard updated != text else { return nil }
        return Core.explain(await saveConfig(updated, expected: text), as: "代理服务设置未保存，配置未修改")
    }
}

/// An address as a value: the body face with even digits (not the code face, whose wide letter
/// spacing broke "127.0.0.1" into loose characters), selectable, never wrapped. The value the
/// row is about, so the title ink; a prefix before a field passes ink2.
private struct AddressText: View {
    let text: String
    var tone: Color = DS.ink
    var body: some View {
        Text(verbatim: text).monospacedDigit().foregroundStyle(tone).lineLimit(1).fixedSize().textSelection(.enabled)
    }
}

/// A small copy button after a value: quiet until the pointer is on it.
struct CopyValueButton: View {
    let help: String
    let value: String
    @State private var hover = false
    /// A tick for a moment after a click: a copy that says nothing looked broken.
    @State private var copied = false
    var body: some View {
        Button {
            copyText(value)
            withMotion(DS.highlight) { copied = true }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc").font(DS.footnote.weight(copied ? .semibold : .regular))
                .foregroundStyle(copied ? Verdict.ok.color : hover ? DS.ink : DS.ink2)
                .accessibilityLabel(L(help))
                // One width for the symbol and its tick: the value beside it stays put on a copy.
                .frame(width: 16)
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .actionHelp(help, detail: value)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            withMotion(DS.highlight) { copied = false }
        }
    }
}
