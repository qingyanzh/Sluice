import AppKit

/// `sluice://` links, for Shortcuts ("Open URLs"), scripts and other apps:
///
/// - `sluice://open/<page>`: show a page (`policy`, `egressGuard`, `dns`, `tokenUsage`, `accounts`,
///   …); `extensions` opens 设置 → 扩展, the extensions' switches (docs/design-system.md 2)
/// - `sluice://open/requests?view=recent|active|dns|clients|traffic|logs`: the panel on that view
///   (without `view` it keeps the view it shows); `open/logs` its log, `open/dashboard` its 最近
/// - `sluice://system-proxy/on|off|toggle`, `sluice://enhanced-mode/on|off|toggle`
/// - `sluice://mode/rule|global|direct`
/// - `sluice://profile?name=<profile>`, `sluice://select?group=<group>&node=<option>`
/// - `sluice://reload`, `sluice://test`, `sluice://update-subscriptions`
///
/// Any web page can open a link, so everything except showing a page asks first, unless the
/// user has let links control Sluice (`URLCommand.allowKey`). Parsing is pure and tested.
enum URLCommand: Equatable {
    case open(Pane?)
    /// The panel window, on a view (nil keeps the one it shows).
    case panel(RequestsViewKind?)
    case settings(SettingsWindowPane)
    case systemProxy(Bool?)
    case enhancedMode(Bool?)
    case mode(OutboundMode)
    case profile(String)
    case select(group: String, option: String)
    case reload
    case testAll
    case updateSubscriptions

    static let scheme = "sluice"
    /// Links may change settings without asking each time.
    static let allowKey = "urlControl.allowed"

    static func parse(_ url: URL) -> URLCommand? {
        guard url.scheme?.lowercased() == scheme, let command = url.host(percentEncoded: false)?.lowercased() else { return nil }
        let argument = url.pathComponents.dropFirst().first?.lowercased()
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? {
            query.first { $0.name.lowercased() == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        func onOff() -> Bool?? {
            switch argument {
            case "on", "true", "1": .some(true)
            case "off", "false", "0": .some(false)
            case nil, "toggle": .some(nil)
            default: nil
            }
        }
        switch command {
        case "open":
            guard let argument else { return .open(nil) }
            // Requests and the log were main-window pages, the dashboard the old panel: their
            // links open the panel (design-system.md 2).
            if argument == "dashboard" { return .panel(.recent) }
            if argument == "logs" { return .panel(.logs) }
            if argument == "requests" {
                guard let view = value("view")?.lowercased() else { return .panel(nil) }
                return RequestsViewKind(rawValue: view).map { .panel($0) }
            }
            if argument == "extensions" { return .settings(.features) }
            return Pane.allCases.first { $0.rawValue.lowercased() == argument }.map { .open($0) }
        case "system-proxy": return onOff().map { .systemProxy($0) }
        case "enhanced-mode": return onOff().map { .enhancedMode($0) }
        case "mode": return argument.flatMap(OutboundMode.init(rawValue:)).map { .mode($0) }
        case "profile": return value("name").map { .profile($0) }
        case "select":
            guard let group = value("group"), let option = value("node") ?? value("option") else { return nil }
            return .select(group: group, option: option)
        case "reload": return .reload
        case "test": return .testAll
        case "update-subscriptions": return .updateSubscriptions
        default: return nil
        }
    }

    /// Showing a page changes nothing; everything else does.
    var changesSomething: Bool {
        switch self { case .open, .panel, .settings: false; default: true }
    }

    /// Whether running it now would take protection away: turning the system proxy or enhanced
    /// mode off (a toggle counts by what it would do) or sending everything direct, which
    /// leaves egress guard and the kill switch with nothing to hold. These always ask, even
    /// when links may control Sluice: one web page must not be able to switch protection off.
    func lowersProtection(systemProxyOn: Bool, enhancedModeOn: Bool) -> Bool {
        switch self {
        case .systemProxy(let on): (on ?? !systemProxyOn) == false && systemProxyOn
        case .enhancedMode(let on): (on ?? !enhancedModeOn) == false && enhancedModeOn
        case .mode(let mode): mode == .direct
        default: false
        }
    }

    /// What the confirmation asks about.
    var summary: String {
        func onOff(_ on: Bool?, _ what: String) -> String {
            String(format: L(on == true ? "开启%@" : on == false ? "关闭%@" : "切换%@"), L(what))
        }
        switch self {
        case .open(let pane): return String(format: L("打开%@"), pane.map { L($0.title) } ?? "Sluice")
        case .panel(let view):
            return String(format: L("打开%@"), L("面板") + (view.map { " → " + L($0.title) } ?? ""))
        case .settings(let section): return String(format: L("打开%@"), L("设置") + " → " + L(section.title))
        case .systemProxy(let on): return onOff(on, "系统代理")
        case .enhancedMode(let on): return onOff(on, "增强模式")
        case .mode(let mode): return String(format: L("出站模式改为%@"), L(mode.title))
        case .profile(let name): return String(format: L("切换到配置「%@」"), name)
        case .select(let group, let option): return String(format: L("策略组「%@」选择「%@」"), group, option)
        case .reload: return L("重载配置")
        case .testAll: return L("测试全部节点延迟")
        case .updateSubscriptions: return L("更新全部订阅")
        }
    }

    @MainActor func run(core: Core) {
        switch self {
        case .open(let pane): AppWindows.showPane?(pane)
        case .panel(let view): core.showPanel(view)
        case .settings(let section): AppWindows.showSettings?(section)
        case .systemProxy(let on): core.setSystemProxy(on ?? !core.displayedSystemProxyOn)
        case .enhancedMode(let on):
            let target = on ?? !core.displayedEnhancedModeOn
            Task { if let error = await core.setEnhancedMode(target) { core.fail(L("切换增强模式"), message: error) } }
        case .mode(let mode): core.setMode(mode.rawValue)
        case .profile(let name):
            Task {
                do { try await core.switchProfile(to: name) }
                catch { core.fail(L("切换配置"), error) }
            }
        case .select(let group, let option): core.select(group: group, option: option)
        case .reload: core.reload()
        case .testAll: core.testAll()
        case .updateSubscriptions: Task { if let error = await core.updateSubscriptions() { core.fail(L("更新订阅"), message: error) } }
        }
    }

    /// Runs `url`, asking first when it would change something and links are not allowed to.
    @MainActor static func handle(_ url: URL, core: Core) {
        guard let command = parse(url) else {
            core.fail(L("打开链接"), message: L("无法识别的链接：") + url.absoluteString)
            return
        }
        let risky = command.lowersProtection(systemProxyOn: core.displayedSystemProxyOn, enhancedModeOn: core.displayedEnhancedModeOn)
        if risky || (command.changesSomething && !core.preferences.bool(forKey: allowKey)) {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = L(risky ? "允许链接关闭保护" : "允许链接控制 Sluice")
            alert.informativeText = String(format: L("一个链接（可能来自快捷指令、脚本或网页）请求：%@"), command.summary)
                + (risky ? "\n\n" + L("此操作将使流量不再经过 Sluice，出口守护和断网保护可能失效。此类操作每次均需确认") : "")
            if risky { alert.alertStyle = .critical }
            alert.addButton(withTitle: L("允许"))
            alert.addButton(withTitle: L("取消"))
            if !risky { alert.addButton(withTitle: L("始终允许")) }
            switch alert.runModal() {
            case .alertFirstButtonReturn: break
            case .alertThirdButtonReturn: core.preferences.set(true, forKey: allowKey)
            default: return
            }
        }
        command.run(core: core)
    }
}
