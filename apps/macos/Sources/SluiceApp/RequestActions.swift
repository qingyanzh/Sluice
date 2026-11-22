import AppKit
import Network
import SwiftUI

/// What every request list knows about one request, recent or still open. The lists
/// (main window, active connections, dashboard) show and act on it the same way.
struct RequestFacts: Equatable {
    var target: String
    var network: String
    var rule: String
    var policyChain: String
    var outbound: String
    var process: String?
    var source: String?
    var time: String
    var up: UInt64?
    var down: UInt64?
    /// Set while the connection is open and can be closed.
    var activeID: UInt64?
    /// The request URL, when the core could read it (plain HTTP or decrypted HTTPS).
    var url: String?
    /// The recent-request id whose HTTP details the core kept.
    var httpID: Int?

    init(_ c: Connection) {
        target = c.target; network = c.proto; rule = c.rule; policyChain = c.policyChain; outbound = c.outbound
        process = c.process; source = c.src; time = c.time; up = c.up; down = c.down
        url = c.url; httpID = c.hasHTTP ? c.id : nil
    }
    init(_ c: ActiveConnection) {
        target = c.target; network = c.network; rule = c.rule; policyChain = c.policyChain; outbound = c.outbound
        process = c.process; source = c.src
        time = Date(timeIntervalSince1970: Double(c.startMs) / 1000).formatted(date: .omitted, time: .standard)
        up = c.up; down = c.down; activeID = c.id
    }
    init(_ r: DashboardRequest, active: Bool) {
        target = r.target; network = r.network; rule = r.rule; policyChain = r.policy; outbound = r.outbound
        process = r.process; source = r.source == "—" ? nil : r.source; time = r.time; up = r.up; down = r.down
        activeID = active ? r.number : nil
    }

    /// The target without its port; IPv6 literals lose their brackets.
    var host: String { Self.split(target).host }
    var port: String? { Self.split(target).port }
    var isIPAddress: Bool { IPv4Address(host) != nil || IPv6Address(host) != nil }
    var application: String { ApplicationRequestFilter.key(process) }
    /// The application as people know it ("Safari"), for display; `application` stays the filter key.
    var applicationName: String { processName.map(AppNames.display) ?? application }
    /// The process name a PROCESS-NAME rule matches: the executable's last path component.
    var processName: String? {
        guard !AppNames.isInternal(process), AppNames.device(process) == nil, process != AppNames.systemClient, let name = process?.split(separator: "/").last.map(String.init), !name.isEmpty else { return nil }
        return name
    }

    /// The executable a PROCESS-NAME rule matches: for a script (`node⁣script:@google/gemini-cli`)
    /// that is the interpreter, which is all the core sees, not the script's own name.
    var executableName: String? {
        guard processName != nil, let process else { return nil }
        let name = AppNames.executable(process).split(separator: "/").last.map(String.init) ?? ""
        return name.isEmpty ? nil : name
    }

    static func split(_ target: String) -> (host: String, port: String?) {
        if target.hasPrefix("["), let close = target.firstIndex(of: "]") {
            let host = String(target[target.index(after: target.startIndex)..<close])
            let rest = target[target.index(after: close)...]
            return (host, rest.hasPrefix(":") ? String(rest.dropFirst()) : nil)
        }
        // A bare IPv6 address has several colons and no port.
        guard target.filter({ $0 == ":" }).count == 1, let colon = target.lastIndex(of: ":") else { return (target, nil) }
        let port = String(target[target.index(after: colon)...])
        return port.allSatisfy(\.isNumber) && !port.isEmpty ? (String(target[..<colon]), port) : (target, nil)
    }

    /// The domain a DOMAIN-SUFFIX rule should name: the last two labels, or three when the
    /// second-level label is a generic one under a country code (`example.co.uk`).
    var domainSuffix: String? {
        guard !isIPAddress else { return nil }
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return nil }
        let generic: Set<String> = ["com", "net", "org", "gov", "edu", "co", "ac", "or", "ne"]
        let take = labels.count >= 3 && labels[labels.count - 1].count == 2 && generic.contains(labels[labels.count - 2]) ? 3 : 2
        return labels.suffix(take).joined(separator: ".")
    }

    /// Everything about the request as text, for pasting into a message or a note.
    var summary: String {
        var lines = (url.map { ["URL：\($0)"] } ?? []) + ["目标：\(target)", "协议：\(network.uppercased())", "规则：\(rule)", "策略链：\(policyChain)",
                     "出站：\(subscriptionNodeLabel(outbound))", "应用：\(applicationName)"]
        if let process { lines.append("进程：\(process)") }
        if let source { lines.append("来源：\(source)") }
        lines.append("时间：\(time)")
        if let up { lines.append("上传：\(formatBytes(Double(up)))") }
        if let down { lines.append("下载：\(formatBytes(Double(down)))") }
        return lines.joined(separator: "\n")
    }
}

/// Text edits behind "new rule from this request".
enum RequestRules {
    /// The rule types a request can become; an AND joins two of them in parentheses.
    static let requestTypes = ["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "IP-CIDR", "IP-CIDR6", "DEST-PORT", "PROCESS-NAME", "PROCESS-BUNDLE", "AND"]

    static func adding(type: String, value: String, policy: String, to text: String) throws -> String {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only AND carries commas, inside its parentheses.
        let commasAllowed = type == "AND" && value.hasPrefix("((") && value.hasSuffix("))")
        guard requestTypes.contains(type), !value.isEmpty, !value.contains(where: { $0.isNewline || "\r\n".contains($0) }),
              commasAllowed || !value.contains(","), !policy.isEmpty, !policy.contains(where: { $0.isNewline || ",\r\n".contains($0) }) else {
            throw APIError(message: "无法用这个请求生成规则")
        }
        var document = StructuredConfig(text)
        // The same condition again would only shadow the older line; replace its policy instead.
        if let existing = document.rules.first(where: { $0.value.type.uppercased() == type && $0.value.value.lowercased() == value.lowercased() }) {
            var rule = existing.value
            guard rule.policy != policy else { throw APIError(message: "已有相同的规则") }
            rule.policy = policy
            document.setRule(rule, at: existing.id)
        } else {
            var rule = StructuredConfig.Rule()
            rule.type = type; rule.value = value; rule.policy = policy
            // An address rule never resolves a domain to test itself.
            if type.hasPrefix("IP-CIDR") { rule.options = "no-resolve" }
            document.prependRule(rule)
        }
        return dropLegacyMarkers(document.serialise())
    }

    /// The marker comments of the former app routing page; its rules stay as ordinary rules.
    static let legacyMarkers = ["# >>> Sluice 应用分流（由 Sluice 管理，在“应用分流”页修改）", "# <<< Sluice 应用分流"]
    static func dropLegacyMarkers(_ text: String) -> String {
        guard legacyMarkers.contains(where: text.contains) else { return text }
        return text.components(separatedBy: "\n").filter { !legacyMarkers.contains($0.trimmingCharacters(in: .whitespaces)) }.joined(separator: "\n")
    }
}

/// One thing a request's menu can do.
enum RequestIntent: Equatable {
    case copy(String)
    case filterHost(String)
    case filterApplication(String)
    case addRule(type: String, value: String, policy: String)
    case close(UInt64)
    case decrypt(String)
    /// Adds the host (domain) or the process's app to an egress guard.
    case guardHost(String, guard: String)
    case guardApp(String, guard: String)
    /// Opens the rules page at the rule that decided the request.
    case showRule(String)
}

/// An egress guard a request can be handed to.
struct RequestGuardTarget: Equatable {
    let name: String
    let title: String
}

/// A request's menu as data, so the AppKit context menu, the SwiftUI context menu and the
/// inspector's buttons all offer exactly the same actions.
indirect enum RequestMenuEntry: Equatable {
    case action(String, enabled: Bool, RequestIntent)
    case submenu(String, [RequestMenuEntry])
    case separator
}

enum RequestMenu {
    /// `policies` are the policy groups a new rule can point at; DIRECT and REJECT are always offered.
    static func entries(for facts: RequestFacts, policies: [String], canEditRules: Bool, canClose: Bool,
                        filters: Bool = true, guards: [RequestGuardTarget] = []) -> [RequestMenuEntry] {
        var out: [RequestMenuEntry] = [.submenu("复制", copyEntries(for: facts))]
        if filters {
            out.append(.separator)
            out.append(.action("只看此主机的请求", enabled: true, .filterHost(facts.host)))
            out.append(.action("只看此应用的请求", enabled: true, .filterApplication(facts.application)))
        }
        let rules = ruleEntries(for: facts, policies: policies, enabled: canEditRules)
        if !facts.rule.isEmpty {
            out.append(.separator)
            out.append(.action("在规则中查看", enabled: true, .showRule(facts.rule)))
        }
        if !rules.isEmpty {
            out.append(.separator)
            out.append(.submenu("新建规则", rules))
        }
        // Offered for HTTPS to a named host that is not decrypted yet.
        if facts.network.uppercased() == "HTTPS" || facts.port == "443", !facts.isIPAddress, facts.httpID == nil {
            out.append(.separator)
            out.append(.action("解密此主机的 HTTPS（MITM）", enabled: canEditRules, .decrypt(facts.host)))
        }
        let guarding = guardEntries(for: facts, guards: guards, enabled: canEditRules)
        if !guarding.isEmpty {
            out.append(.separator)
            out.append(.submenu("加入出口守护", guarding))
        }
        if let id = facts.activeID {
            out.append(.separator)
            out.append(.action("断开连接", enabled: canClose, .close(id)))
        }
        return out
    }

    /// One submenu per guard: this host, and this request's app.
    static func guardEntries(for facts: RequestFacts, guards: [RequestGuardTarget], enabled: Bool) -> [RequestMenuEntry] {
        guards.map { target in
            var items: [RequestMenuEntry] = []
            if !facts.isIPAddress { items.append(.action("此主机 \(facts.host)", enabled: enabled, .guardHost(facts.host, guard: target.name))) }
            if let path = AppNames.path(facts.process) ?? facts.process, path.contains(".app/") {
                items.append(.action("此应用 \(facts.applicationName)", enabled: enabled, .guardApp(path, guard: target.name)))
            }
            return .submenu(target.title, items)
        }.filter { if case .submenu(_, let items) = $0 { return !items.isEmpty }; return true }
    }

    static func copyEntries(for facts: RequestFacts) -> [RequestMenuEntry] {
        var out: [RequestMenuEntry] = [.action("目标", enabled: true, .copy(facts.target))]
        if let url = facts.url { out.append(.action("URL", enabled: true, .copy(url))) }
        if facts.host != facts.target { out.append(.action("主机名", enabled: true, .copy(facts.host))) }
        out.append(.action("匹配的规则", enabled: true, .copy(facts.rule)))
        out.append(.action("策略链", enabled: true, .copy(facts.policyChain)))
        // The executable's path as reported by the core; the client key ("Safari", or one
        // with script metadata after an invisible separator) only when no path is known.
        if let process = facts.process { out.append(.action("进程路径", enabled: true, .copy(AppNames.path(process) ?? AppNames.executable(process)))) }
        out.append(.separator)
        out.append(.action("全部信息", enabled: true, .copy(facts.summary)))
        return out
    }

    /// "New rule": one submenu per condition the request can be matched by, each listing the
    /// policies. Named hosts by domain, exact host and keyword; addresses by the address and
    /// its /24; uncommon ports by port; the app; and the app going to this very target.
    static func ruleEntries(for facts: RequestFacts, policies: [String], enabled: Bool) -> [RequestMenuEntry] {
        func targets(_ type: String, _ value: String) -> [RequestMenuEntry] {
            policies.map { RequestMenuEntry.action(subscriptionNodeLabel($0), enabled: enabled, .addRule(type: type, value: value, policy: $0)) }
                + (policies.isEmpty ? [] : [.separator])
                + [.action("直接连接", enabled: enabled, .addRule(type: type, value: value, policy: "DIRECT")),
                   .action("拒绝", enabled: enabled, .addRule(type: type, value: value, policy: "REJECT"))]
        }
        var target: [RequestMenuEntry] = []
        var targetCondition: (type: String, value: String)?
        if let suffix = facts.domainSuffix {
            let host = facts.host.lowercased()
            target.append(.submenu("域名 \(suffix) 及子域名", targets("DOMAIN-SUFFIX", suffix)))
            if host != suffix { target.append(.submenu("仅主机 \(host)", targets("DOMAIN", host))) }
            // The service's own name inside other hosts (chatgpt in chatgpt.com, ab.chatgpt.com…).
            if let keyword = suffix.split(separator: ".").first.map(String.init), keyword.count >= 4 {
                target.append(.submenu("包含关键词 \(keyword)", targets("DOMAIN-KEYWORD", keyword)))
            }
            targetCondition = ("DOMAIN", host)
        } else if facts.isIPAddress {
            let v6 = facts.host.contains(":")
            let single = facts.host + (v6 ? "/128" : "/32")
            target.append(.submenu("IP \(facts.host)", targets(v6 ? "IP-CIDR6" : "IP-CIDR", single)))
            if !v6, let net = Self.network24(facts.host) { target.append(.submenu("IP 段 \(net)", targets("IP-CIDR", net))) }
            targetCondition = (v6 ? "IP-CIDR6" : "IP-CIDR", single)
        }
        // A port says something only off the web's own two.
        if let port = facts.port, !["80", "443"].contains(port) {
            target.append(.submenu("端口 \(port)", targets("DEST-PORT", port)))
        }
        var app: [RequestMenuEntry] = []
        var appCondition: (type: String, value: String)?
        // The whole app (helpers included) when its bundle is known; else the executable's name.
        if let path = AppNames.path(facts.process), path.contains(".app/"), let bundle = GuardableApp.bundleID(forExecutable: path) {
            app.append(.submenu("应用 \(facts.applicationName)", targets("PROCESS-BUNDLE", bundle)))
            appCondition = ("PROCESS-BUNDLE", bundle)
        } else if let name = facts.processName, let executable = facts.executableName {
            app.append(.submenu("应用 \(AppNames.display(name))", targets("PROCESS-NAME", executable)))
            appCondition = ("PROCESS-NAME", executable)
        }
        if let a = appCondition, let t = targetCondition {
            let name = facts.processName.map(AppNames.display) ?? facts.applicationName
            app.append(.submenu("仅 \(name) 访问 \(facts.host)", targets("AND", "((\(a.type),\(a.value)),(\(t.type),\(t.value)))")))
        }
        return target + (target.isEmpty || app.isEmpty ? [] : [.separator]) + app
    }

    /// The /24 network an IPv4 address is in (`206.187.208.0/24`).
    static func network24(_ address: String) -> String? {
        let parts = address.split(separator: ".")
        guard parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) else { return nil }
        return "\(parts[0]).\(parts[1]).\(parts[2]).0/24"
    }

    private static func fill(_ menu: RowContextMenu.Menu, _ entries: [RequestMenuEntry], _ perform: @escaping (RequestIntent) -> Void) {
        for entry in entries {
            switch entry {
            case .action(let title, let enabled, let intent): menu.addAction(title, isEnabled: enabled) { perform(intent) }
            case .submenu(let title, let children): menu.addSubmenu(title) { fill($0, children, perform) }
            case .separator: menu.addItem(.separator())
            }
        }
    }
}

/// The same entries as SwiftUI menu content (context menus on tables, the inspector's menus).
struct RequestMenuItems: View {
    let entries: [RequestMenuEntry]
    let perform: (RequestIntent) -> Void
    var body: some View {
        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
            switch entry {
            case .action(let title, let enabled, let intent):
                Button(L(title)) { perform(intent) }.disabled(!enabled)
            case .submenu(let title, let children):
                Menu(L(title)) { RequestMenuItems(entries: children, perform: perform) }
            case .separator:
                Divider()
            }
        }
    }
}

extension Core {
    /// Policy groups a rule made from a request can point at.
    var requestRulePolicies: [String] { strategyGroups.map(\.group) }

    /// Carries out a request action. Filters belong to the list that shows the menu, so
    /// they are handed back through `filter`.
    func perform(_ intent: RequestIntent, filter: (RequestIntent) -> Void = { _ in }) {
        switch intent {
        case .copy(let text): copyText(text)
        case .filterHost, .filterApplication: filter(intent)
        case .close(let id): closeConnection(id)
        case .guardHost, .guardApp: handToGuard(intent)
        case .showRule(let rule):
            UserDefaults.standard.set(RulesPage.rules.rawValue, forKey: RulesPage.key)
            focusedRule = rule
            requestedPane = .rule
        case .decrypt(let host):
            Task {
                if let error = await updateMitm({ $0.include(host); $0.enabled = true }) { lastActionError = L("没有加入解密列表：\(error)") }
                else if MitmCertificate.state() != .trusted && !mitmSettings.customCA { lastActionError = L("已加入解密列表，还需要在面板的 MITM 设置里生成并信任证书，解密才会生效") }
            }
        case .addRule(let type, let value, let policy):
            Task {
                if let error = await addRequestRule(type: type, value: value, policy: policy) { lastActionError = "新建规则失败：\(error)" }
            }
        }
    }
}

/// The inspector beside every request list: what the request was, how it was routed and
/// what it carried, with the request's actions along the top.
struct RequestInspector: View {
    @EnvironmentObject private var core: Core
    let facts: RequestFacts
    /// Live rates for an open connection, e.g. "12 KB/s".
    var rates: (up: String, down: String)?
    var filter: ((RequestIntent) -> Void)?

    var body: some View {
        let canEdit = core.canChangeProfile
        let canClose = core.state == .running && facts.activeID.map { id in core.activeConnections.contains { $0.id == id } } == true
        let rules = RequestMenu.ruleEntries(for: facts, policies: core.requestRulePolicies, enabled: canEdit)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    Image(nsImage: AppNames.icon(facts.process)).resizable().frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 3) {
                        (Text(facts.host).font(DS.heading).foregroundStyle(DS.ink)
                         + Text(facts.port.map { ":\($0)" } ?? "").font(DS.heading).foregroundStyle(DS.ink3))
                            .lineLimit(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Text(verbatim: facts.applicationName).lineLimit(1)
                            Text("·"); Text(facts.network.uppercased()); Text("·"); Text(facts.time).monospacedDigit()
                        }.font(DS.caption).foregroundStyle(DS.ink2)
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    Menu {
                        RequestMenuItems(entries: RequestMenu.copyEntries(for: facts)) { core.perform($0) }
                    } label: { Label("复制", systemImage: "doc.on.doc") }
                    if !rules.isEmpty {
                        Menu {
                            RequestMenuItems(entries: rules) { core.perform($0) }
                        } label: { Label("新建规则", systemImage: "plus.rectangle.on.rectangle") }
                            .appHelp(canEdit ? "用这个请求的域名、IP、端口或应用新建一条规则，放在规则列表最前面" : "内核正在启动或应用配置，暂时不能修改规则")
                    }
                    if let filter {
                        Menu {
                            Button("只看此主机的请求") { filter(.filterHost(facts.host)) }
                            Button("只看此应用的请求") { filter(.filterApplication(facts.application)) }
                        } label: { Label("筛选", systemImage: "line.3.horizontal.decrease") }
                    }
                    Spacer(minLength: 0)
                }
                .menuStyle(.button).glassButton().menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)

                section("路由", tint: nil, icon: "arrow.triangle.branch") {
                    row("出站") { OutboundTag(name: facts.outbound) }
                    row("策略链") { Text(facts.policyChain).textSelection(.enabled) }
                    row("规则") {
                        RuleCell(type: facts.rule.split(separator: ",", maxSplits: 1).first.map(String.init) ?? facts.rule,
                                 value: facts.rule.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? "")
                            .textSelection(.enabled)
                    }
                }
                if let id = facts.httpID { HTTPExchangeSection(connectionID: id, url: facts.url) }
                section("流量", tint: nil, icon: "arrow.up.arrow.down") {
                    row("上传") { Text(traffic(facts.up, rates?.up)).monospacedDigit() }
                    row("下载") { Text(traffic(facts.down, rates?.down)).monospacedDigit() }
                }
                section("来源", tint: nil, icon: "app.badge") {
                    row("应用") { Text(verbatim: facts.applicationName).textSelection(.enabled) }
                    if let process = facts.process { row("进程") { Text(process).font(DS.code).textSelection(.enabled) } }
                    row("地址") { Text(facts.source ?? "—").font(DS.code).textSelection(.enabled) }
                }
                if let id = facts.activeID {
                    Button("断开连接", role: .destructive) { core.closeConnection(id) }
                        .glassButton().disabled(!canClose)
                        .appHelp(canClose ? "立即关闭这条连接" : "连接已结束")
                }
            }
            .padding(DS.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func traffic(_ bytes: UInt64?, _ rate: String?) -> String {
        guard let bytes else { return "—" }
        return rate.map { "\(formatBytes(Double(bytes))) · \($0)" } ?? formatBytes(Double(bytes))
    }

    private func section<Content: View>(_ title: String, tint: Color?, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CardTitle(text: title, icon: icon, tint: tint)
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, 12).padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        }
    }

    /// Label in a fixed column, value beside it and left-aligned, so long values wrap
    /// under their own start instead of ragged against the right edge.
    private func row<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(DS.small).foregroundStyle(DS.ink3).frame(width: 44, alignment: .leading)
            value().font(DS.small).foregroundStyle(DS.ink)
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
    }
}
