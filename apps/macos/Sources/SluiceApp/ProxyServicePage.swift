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
        ScrollView {
            VStack(alignment: .leading, spacing: DS.sectionGap) {
                hero
                if let error { ErrorText(raw: error) }
                SettingsGroup(title: L("本机代理")) {
                    listenRow(title: "HTTP 代理", icon: "globe", scheme: "http", listen: core.summary.httpListen,
                              detail: "浏览器、命令行和系统代理使用，支持 HTTPS 隧道", port: $httpPort)
                    listenRow(title: "SOCKS5 代理", icon: "arrow.left.arrow.right", scheme: "socks5", listen: core.summary.socksListen,
                              detail: "TCP 与 UDP，适合游戏、终端和不支持 HTTP 代理的程序", port: $socksPort)
                    SettingsRow(icon: "terminal", title: L("控制 API"), detail: L("Sluice 应用经它切换策略、读取流量，只监听本机")) {
                        Text(core.summary.apiPort.map { "127.0.0.1:\($0)" } ?? L("未配置")).font(DS.codeSecondary).foregroundStyle(DS.ink2)
                            .textSelection(.enabled)
                    }
                }
                SettingsGroup(title: L("局域网共享")) {
                    SettingsRow(icon: "wifi", title: L("允许局域网设备连接"),
                                detail: L("同一网络的手机、电脑、电视可以把本机设为代理")) {
                        Toggle(L("允许局域网设备连接"), isOn: Binding(get: { lan.allowLan }, set: { on in
                            lan.allowLan = on
                            if !on { lan.gatewayMode = false }
                            save()
                        })).labelsHidden().toggleStyle(.switch).tint(DS.accent)
                    }
                    if lan.allowLan {
                        SettingsRow(icon: "network", title: L("连接地址"), detail: L("在其他设备的代理设置里填写")) {
                            VStack(alignment: .trailing, spacing: 8) {
                                if addresses.isEmpty {
                                    Text("没有局域网地址").font(DS.small).foregroundStyle(DS.ink3)
                                }
                                ForEach(addresses, id: \.self) { address in
                                    HStack(spacing: 8) {
                                        ForEach(ports, id: \.0) { scheme, port in
                                            Button { copyText("\(address):\(port)") } label: {
                                                Label("\(scheme) \(address):\(port)", systemImage: "doc.on.doc").monospacedDigit()
                                            }.glassButton().appHelp("复制地址")
                                        }
                                    }
                                }
                            }
                        }
                        SettingsRow(icon: "key", title: L("认证"), detail: L("留空则不需要认证，本机连接始终无需认证")) {
                            HStack(spacing: 8) {
                                TextField(L("用户名"), text: $lan.user).textFieldStyle(.sheet).frame(width: 130)
                                SecureField(L("密码"), text: $lan.password).textFieldStyle(.sheet).frame(width: 130)
                            }
                        }
                        SettingsRow(icon: "checklist", title: L("允许的地址"),
                                    detail: L("留空时只接受私有地址（10/8、172.16/12、192.168/16、100.64/10），拒绝公网")) {
                            TextField("192.168.1.0/24, 10.0.0.0/8", text: $lan.allowedIPs).textFieldStyle(.sheet).frame(width: 268)
                        }
                        SettingsRow(icon: "point.3.connected.trianglepath.dotted", title: L("网关模式"),
                                    detail: L("其他设备把路由器和 DNS 设为本机地址即可，需要由辅助程序接管的增强模式")) {
                            Toggle(L("网关模式"), isOn: Binding(get: { lan.gatewayMode }, set: { lan.gatewayMode = $0; save() }))
                                .labelsHidden().toggleStyle(.switch).tint(DS.accent)
                        }
                    }
                }
                if lan.allowLan { LANDevicesSection() }
                PageFootnote(text: String(format: L("这些设置属于配置「%@」，切换配置时一起切换"), profileName))
                if #available(macOS 26.1, *), dirty {
                    HStack {
                        Spacer()
                        Button(L("还原")) { load() }.glassButton().disabled(busy)
                        Button(busy ? L("正在保存…") : L("保存")) { save() }.glassButton(prominent: true)
                            .disabled(busy || lan.problem != nil || portProblem != nil)
                    }
                }
            }
            .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
            .pageScrollContent()
        }
        .paneHeader {
            if #available(macOS 26.1, *) {
                PaneHeader(title: Pane.service.title, inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems, advanced: true))
            } else {
                PaneHeader(title: Pane.service.title, subtitle: Pane.service.subtitle) {
                    EmptyView()
                } trailing: {
                    if dirty {
                        Button(L("还原")) { load() }.glassButton().disabled(busy)
                        Button(busy ? L("正在保存…") : L("保存")) { save() }.glassButton(prominent: true)
                            .disabled(busy || lan.problem != nil || portProblem != nil)
                    }
                    Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) } label: {
                        Label(L("显示配置文件"), systemImage: "doc.text.magnifyingglass")
                    }.glassButton().appHelp(core.configPath)
                }
            }
        }
        .disabled(!core.canChangeProfile && !busy)
        .onAppear(perform: load)
        .onChange(of: core.configPath) { load() }
        .onChange(of: core.summary.httpListen) { if !dirty { load() } }
    }

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageItem("service.reveal") {
            Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) } label: {
                Label("显示配置文件", systemImage: "doc.text.magnifyingglass")
            }
            .actionHelp("显示配置文件", detail: "在访达中显示当前配置文件")
        }
    }

    // MARK: parts

    private var hero: some View {
        let on = running && (core.summary.httpListen != nil || core.summary.socksListen != nil)
        return HStack(alignment: .center, spacing: 16) {
            IconTile(symbol: lan.allowLan ? "wifi" : "laptopcomputer", on: on, size: 44)
            VStack(alignment: .leading, spacing: 8) {
                Text(on ? (lan.allowLan ? L("本机与局域网设备可以连接") : L("只接受本机连接")) : L("代理服务未运行"))
                    .font(DS.title).heroPrimary()
                Text(on ? summaryLine : L("开启系统代理或增强模式后，本机代理开始监听"))
                    .font(DS.small).heroSecondary()
            }
            Spacer(minLength: 12)
            if lan.allowLan, lan.gatewayMode { StatusBadge(text: L("网关模式"), tone: DS.accent) }
            if lan.allowLan, !lan.user.isEmpty { StatusBadge(text: L("需要认证"), tone: DS.ok) }
        }
        .heroCard(on ? .blue : .graphite)
    }

    private var summaryLine: String {
        var parts = ports.map { "\($0.0) :\($0.1)" }
        if lan.allowLan, let first = addresses.first { parts.append(String(format: L("局域网地址 %@"), first)) }
        return parts.joined(separator: " · ")
    }

    private var ports: [(String, String)] {
        [("HTTP", core.summary.httpListen), ("SOCKS5", core.summary.socksListen)].compactMap { name, listen in
            listen.flatMap(SystemProxy.split).map { (name, String($0.1)) }
        }
    }

    private func listenRow(title: String, icon: String, scheme: String, listen: String?, detail: String, port: Binding<String>) -> some View {
        SettingsRow(icon: icon, title: L(title), detail: L(detail)) {
            HStack(spacing: 8) {
                if let listen, let (host, value) = SystemProxy.split(listen) {
                    Button { copyText("\(scheme)://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(value)") } label: {
                        Image(systemName: "doc.on.doc")
                    }.glassButton().actionHelp("复制代理地址", detail: "")
                    Text(host).font(DS.codeSecondary).foregroundStyle(DS.ink3)
                    TextField(L("端口"), text: port).textFieldStyle(.sheet).frame(width: 76).monospacedDigit()
                        .onSubmit { if dirty { save() } }
                } else {
                    Text("未开启").font(DS.small).foregroundStyle(DS.ink3)
                }
            }
        }
    }

    // MARK: state

    private var currentPorts: (String, String) {
        (core.summary.httpListen.flatMap(SystemProxy.split).map { String($0.1) } ?? "",
         core.summary.socksListen.flatMap(SystemProxy.split).map { String($0.1) } ?? "")
    }

    private var dirty: Bool { lan != saved || (httpPort, socksPort) != currentPorts }

    private var portProblem: String? {
        for (text, listen) in [(httpPort, core.summary.httpListen), (socksPort, core.summary.socksListen)] where listen != nil {
            guard let value = Int(text), (1...65535).contains(value) else { return L("端口应为 1–65535 的数字") }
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
            if error == nil { saved = next }
        }
    }
}

extension Core {
    /// Writes the LAN keys and any changed listen addresses in one save of the current profile.
    func saveProxyService(_ settings: LanSettings, listens: [(String, String)]) async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，请稍后再试") }
        if let problem = settings.problem { return problem }
        let text = readConfig()
        var updated = settings.writing(into: text)
        for (key, value) in listens { updated = ConfigText.setGeneral(key, value, in: updated) }
        guard updated != text else { return nil }
        return Core.explain(await saveConfig(updated, expected: text), as: "代理服务设置没有保存，配置没有改动")
    }
}
