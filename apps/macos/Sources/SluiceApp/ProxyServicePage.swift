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
    private var addresses: [String] { LanSettings.localAddresses() }
    private var profileName: String {
        core.activeProfileName ?? URL(fileURLWithPath: core.configPath).deletingPathExtension().lastPathComponent
    }

    var body: some View {
        // The window's width (`WideForm`): who can connect across the top, the two kinds of
        // access side by side, the devices and the save row across the bottom.
        WideForm {
                Section {
                    hero
                    if let error { ErrorText(raw: error) }
                }
                .wideSection()
                SettingsGroup(title: L("本机代理")) {
                    listenRow(title: "HTTP 代理", scheme: "http", listen: core.summary.httpListen,
                              detail: "浏览器、命令行和系统代理使用，支持 HTTPS 隧道", port: $httpPort)
                    listenRow(title: "SOCKS5 代理", scheme: "socks5", listen: core.summary.socksListen,
                              detail: "TCP 与 UDP，适合游戏、终端和不支持 HTTP 代理的程序", port: $socksPort)
                    SettingsRow(title: L("控制 API"), detail: L("Sluice 应用通过此接口切换策略、读取流量，仅监听本机")) {
                        // One unbroken address (it wrapped into fragments at 1180, VM 12-15).
                        Text(core.summary.apiPort.map { "127.0.0.1:\($0)" } ?? L("未配置")).font(DS.codeStrong).foregroundStyle(DS.ink2)
                            .lineLimit(1).fixedSize().textSelection(.enabled)
                    }
                }
                SettingsGroup(title: L("局域网共享")) {
                    SettingsRow(title: L("允许局域网设备连接"),
                                detail: L("同一网络中的手机、电脑、电视可将本机设为代理")) {
                        Toggle(L("允许局域网设备连接"), isOn: Binding(get: { lan.allowLan }, set: { on in
                            lan.allowLan = on
                            if !on { lan.gatewayMode = false }
                        })).labelsHidden().toggleStyle(.switch)
                    }
                    if lan.allowLan {
                        SettingsRow(title: L("连接地址"), detail: L("在其他设备的代理设置中填写")) {
                            VStack(alignment: .trailing, spacing: 8) {
                                if addresses.isEmpty {
                                    Text("无局域网地址").font(DS.body).foregroundStyle(DS.ink3)
                                }
                                ForEach(addresses, id: \.self) { address in
                                    HStack(spacing: 8) {
                                        ForEach(ports, id: \.0) { scheme, port in
                                            Text(verbatim: "\(scheme) \(address):\(port)").font(DS.code).monospacedDigit().textSelection(.enabled)
                                            Button { copyText("\(address):\(port)") } label: {
                                                Label(L("拷贝地址"), systemImage: "doc.on.doc").labelStyle(.iconOnly)
                                            }
                                            .buttonStyle(.borderless).actionHelp("拷贝地址", detail: "\(address):\(port)")
                                        }
                                    }
                                }
                            }
                        }
                        SettingsRow(title: L("认证"), detail: L("留空则无需认证，本机连接始终无需认证")) {
                            HStack(spacing: 8) {
                                TextField(L("用户名"), text: $lan.user, prompt: Text(L("用户名"))).labelsHidden().textFieldStyle(.sheet).frame(width: 130)
                                SecureField(L("密码"), text: $lan.password, prompt: Text(L("密码"))).labelsHidden().textFieldStyle(.sheet).frame(width: 130)
                            }
                        }
                        SettingsRow(title: L("允许的地址"),
                                    detail: L("留空时仅接受私有地址（10/8、172.16/12、192.168/16、100.64/10），拒绝公网地址")) {
                            TextField(L("允许的地址"), text: $lan.allowedIPs, prompt: Text(verbatim: "192.168.1.0/24, 10.0.0.0/8"))
                                .labelsHidden().textFieldStyle(.sheet).frame(width: 268)
                        }
                        SettingsRow(title: L("网关模式"),
                                    detail: L("其他设备将路由器和 DNS 设为本机地址，需开启增强模式")) {
                            Toggle(L("网关模式"), isOn: $lan.gatewayMode)
                                .labelsHidden().toggleStyle(.switch)
                        }
                    }
                }
                if lan.allowLan { LANDevicesSection().wideSection() }
                Section {
                    if changes > 0 {
                        FormSaveRow(changes: changes, saving: busy, problem: lan.problem ?? portProblem, running: running,
                                    revert: load, save: save)
                    }
                } footer: {
                    Text(String(format: L("这些设置属于配置「%@」，切换配置时随之切换"), profileName))
                }
                .wideSection()
        }
        .paneHeader {
            PaneHeader(title: Pane.service.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
        .disabled(!core.canChangeProfile && !busy)
        .onAppear(perform: load)
        .onChange(of: core.configPath) { load() }
        .onChange(of: core.summary.httpListen) { if !dirty { load() } }
    }

    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageItem("service.reveal") {
            Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) } label: {
                Label("显示配置文件", systemImage: "doc.text.magnifyingglass")
            }
            .actionHelp("显示配置文件", detail: "在访达中显示当前配置文件")
        }
    }

    // MARK: parts

    /// Who can connect, in one row: the state, then the ports and the address to use.
    private var hero: some View {
        let on = running && (core.summary.httpListen != nil || core.summary.socksListen != nil)
        return HStack(alignment: .center, spacing: DS.inline) {
            // What is in effect: the saved settings, not the unsaved edits below (VM 12-12).
            Image(systemName: saved.allowLan ? "wifi" : "laptopcomputer").font(DS.heading)
                .foregroundStyle(on ? Verdict.ok.color : DS.ink3).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(on ? (saved.allowLan ? L("允许本机与局域网设备连接") : L("仅允许本机连接")) : L("代理服务未运行"))
                    .font(DS.heading)
                Text(on ? summaryLine : L("开启系统代理或增强模式后，本机代理开始监听"))
                    .font(DS.footnote).foregroundStyle(DS.ink2)
            }
            Spacer(minLength: DS.inline)
            if saved.allowLan, saved.gatewayMode { Text(L("网关模式")).foregroundStyle(DS.ink2) }
            if saved.allowLan, !saved.user.isEmpty { Text(L("需要认证")).foregroundStyle(DS.ink2) }
        }
        .padding(.vertical, 4)
    }

    private var summaryLine: String {
        var parts = ports.map { "\($0.0) :\($0.1)" }
        if saved.allowLan, let first = addresses.first { parts.append(String(format: L("局域网地址 %@"), first)) }
        return parts.joined(separator: " · ")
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
                    // An address never wraps (VM round 26 stacked "127.0.0.1" a character per line).
                    Text(host).font(DS.code).foregroundStyle(DS.ink2).lineLimit(1).fixedSize()
                    TextField(L("端口"), text: port, prompt: Text(L("端口"))).labelsHidden().textFieldStyle(.sheet).frame(width: 76).monospacedDigit()
                    Button { copyText("\(scheme)://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(value)") } label: {
                        Label(L("拷贝代理地址"), systemImage: "doc.on.doc").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless).actionHelp("拷贝代理地址", detail: "\(scheme)://\(host):\(value)")
                } else {
                    Text(running ? L("未开启") : L("内核运行后可修改")).font(DS.body).foregroundStyle(DS.ink2)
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
    }

    private func save() {
        if let problem = lan.problem ?? portProblem { error = problem; return }
        let ports = [("http-listen", core.summary.httpListen, httpPort), ("socks5-listen", core.summary.socksListen, socksPort)]
        let next = lan
        busy = true
        Task {
            defer { busy = false }
            error = await core.saveProxyService(next, listens: ports.compactMap { key, listen, port in
                guard let listen, let (host, old) = SystemProxy.split(listen), String(old) != port else { return nil }
                return (key, "\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(port)")
            })
            if error == nil { saved = next; (httpPort, socksPort) = currentPorts }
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
