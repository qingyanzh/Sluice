import Foundation

/// The one place the network's conclusion is put into words (docs/design-notes.md,
/// “网络结论的归属”): the owner's verdict, its evidence and where it comes from. While the core
/// runs that is its `path` verdict; the app never combines layer states itself. Without a core
/// (or with a core older than the path) only the link is known, and the source says so.
///
/// Every page that states whether the network works reads this (stage 2b moves the pages
/// over; the list of places is in the design note's “阶段 2 实现记录”).
struct NetworkVerdictPresentation: Equatable {
    enum Conclusion: Equatable {
        /// Every layer is fine (an exit without samples is no problem).
        case normal
        /// The core is still proving this layer; failures above it are evidence only.
        case confirming(CoreNetworkPath.Layer?)
        /// Layer 1: no physical network.
        case disconnected
        /// Layer 2: the network wants a web login.
        case captive
        /// Layer 3: the physical network does not reach the internet.
        case internetDown
        /// Layer 4: the fallback route's node does not forward. Not a network problem.
        case exitFailed
        /// Only the link is known (no core, or an old one): connected, not proven further.
        case linkConnected
        /// Only the link is known, and nothing has been read yet.
        case linkUnknown
    }

    /// Where the conclusion comes from.
    enum Origin: Equatable {
        /// The running core's verdict over all layers.
        case core
        /// A running core older than the path: its `connectivity` gives the link only.
        case legacyCore
        /// The system's own link report (NWPath): Sluice is not running.
        case systemStopped
        /// The system's own link report while a core runs that sends no network reading.
        case systemCoreSilent
    }

    /// How much the conclusion asks of the user; 2b maps it to the design system's tones.
    enum Severity: Equatable {
        case normal
        case confirming
        /// Layers 1–3: waiting for the network (shown as a warning).
        case waiting
        /// Layer 4: the exit is broken (shown as an error, red).
        case exitProblem
    }

    struct Evidence: Equatable {
        let layer: CoreNetworkPath.Layer
        let state: CoreNetworkPath.State
        let text: String
        var source: CoreNetworkPath.Source? = nil
        var code: CoreNetworkPath.Code? = nil
        var node: String? = nil
    }

    let conclusion: Conclusion
    let origin: Origin
    let evidence: [Evidence]
    /// The failed exit's node and reason, when the conclusion is `exitFailed`.
    let exitNode: String?
    let exitReason: String?

    /// Every layer fine, by the core's verdict (a fixture's default; pages read `Core.networkVerdict`).
    static let allFine = Self(conclusion: .normal, origin: .core, evidence: [], exitNode: nil, exitReason: nil)

    // MARK: Inputs

    /// - Parameters:
    ///   - running: whether Sluice's core runs (`Core.state == .running`).
    ///   - path: the core's latest `path`, when it sends one.
    ///   - connectivity: the core's `connectivity`, for cores older than the path.
    ///   - link: the system's link report (NWPath), the fallback.
    static func make(running: Bool, path: CoreNetworkPath?, connectivity: CoreConnectivity?, link: Bool?) -> Self {
        if running, let path { return fromCore(path) }
        if running, let connectivity {
            let conclusion: Conclusion = switch connectivity.state {
            case "offline": .disconnected
            case "connected", "online": .linkConnected
            default: .linkUnknown
            }
            return Self(conclusion: conclusion, origin: .legacyCore, evidence: [], exitNode: nil, exitReason: nil)
        }
        let conclusion: Conclusion = switch link {
        case true?: .linkConnected
        case false?: .disconnected
        case nil: .linkUnknown
        }
        return Self(conclusion: conclusion, origin: running ? .systemCoreSilent : .systemStopped, evidence: [], exitNode: nil, exitReason: nil)
    }

    private static func fromCore(_ path: CoreNetworkPath) -> Self {
        let evidence = path.layers.map { Evidence(layer: $0.layer, state: $0.state, text: evidenceText($0), source: $0.source, code: $0.code, node: $0.node) }
        let conclusion: Conclusion
        switch (path.verdict.state, path.verdict.layer) {
        case (.ok, _): conclusion = .normal
        case (.failed, .link?): conclusion = .disconnected
        case (.failed, .captive?): conclusion = .captive
        case (.failed, .internet?): conclusion = .internetDown
        case (.failed, .exit?): conclusion = .exitFailed
        case (.failed, nil), (.unknown, _): conclusion = .confirming(path.verdict.layer)
        }
        let exit = conclusion == .exitFailed ? path.report(.exit) : nil
        return Self(conclusion: conclusion, origin: .core, evidence: evidence,
                    exitNode: exit?.node, exitReason: exit?.code.map(reasonText))
    }

    // MARK: Outputs

    /// The exit layer is unknown while the network below works: what the activity page asks the
    /// core's exit check for (`Core.demandExitCheck`). Only from the core's own path.
    var wantsExitCheck: Bool {
        origin == .core && conclusion == .normal && evidence.first { $0.layer == .exit }?.state == .unknown
    }

    /// Layers 1–3 failed: the network itself is down. Only these announce a network notice,
    /// hold the guard's unverified connections as “等待联网”, and count as the network needing
    /// attention. A failed exit is a node problem, never a network one.
    var networkDown: Bool { [.disconnected, .captive, .internetDown].contains(conclusion) }

    /// The network itself works: every layer fine, only the exit failed (a node problem), or
    /// only the link is known and it is up. Not while the core is still confirming. A network
    /// notice is withdrawn with “网络已恢复” only on this.
    var networkWorks: Bool { [.normal, .exitFailed, .linkConnected].contains(conclusion) }

    var severity: Severity {
        switch conclusion {
        case .normal, .linkConnected: .normal
        case .confirming, .linkUnknown: .confirming
        case .disconnected, .captive, .internetDown: .waiting
        case .exitFailed: .exitProblem
        }
    }

    /// The conclusion in a few words (activity page, notices, sidebar).
    var title: String {
        switch conclusion {
        case .normal: L("网络正常")
        case .confirming: L("正在确认联网")
        case .disconnected: L("网络已断开")
        case .captive: L("需要网页认证")
        case .internetDown: L("外网不可达")
        case .exitFailed: L("出口异常")
        case .linkConnected: L("网络已连接")
        case .linkUnknown: L("正在确认网络")
        }
    }

    /// What the guard says while it holds unverified connections, and the sidebar's line:
    /// only for layers 1–3. A failed exit is shown as the exit's problem instead.
    var waitingTitle: String? {
        switch conclusion {
        case .disconnected: L("等待联网")
        case .captive: L("需要网页认证")
        case .internetDown: L("外网不可达")
        default: nil
        }
    }

    /// The line where Sluice's own state is shown too (the sidebar's profile line, the activity
    /// page's conclusion): one sentence for both, so they never disagree. Only layers 1–3; from
    /// the system's report (Sluice is not running, or its core sends no reading) Sluice's state
    /// leads, because that it is stopped is the first fact (user 2026-12-06).
    func waitingLine(coreState: String) -> String? {
        guard networkDown, let waitingTitle else { return nil }
        return origin == .core ? waitingTitle : coreState + " · " + waitingTitle
    }

    /// The layer that decides the conclusion, when one does.
    private var decidingLayer: CoreNetworkPath.Layer? {
        switch conclusion {
        case .confirming(let layer): layer
        case .disconnected: .link
        case .captive: .captive
        case .internetDown: .internet
        case .exitFailed: .exit
        default: nil
        }
    }

    /// The basis under the conclusion: one sentence, the symptom and then its key evidence, no
    /// subject and no full stop (`design-system.md` 7.4 “依据用语”). The layer's name and the
    /// check that saw it are in `basisHelp`. “已联网” only when every layer is fine.
    var basis: String {
        switch conclusion {
        case .normal: return L("已联网，无待处理的问题")
        case .confirming(let layer):
            return layer == .exit ? L("正在检测出口节点") : L("正在检测链路、网页认证与外网")
        case .linkUnknown: return L("正在读取系统网络状态")
        case .linkConnected: return originText
        case .disconnected where origin != .core:
            switch origin {
            case .legacyCore: return L("内核报告无可用网络，内核版本较旧")
            case .systemCoreSilent: return L("系统报告无可用网络，内核未提供网络状态")
            default: return L("系统报告无可用网络，Sluice 未运行")
            }
        default:
            guard let layer = decidingLayer, let report = evidence.first(where: { $0.layer == layer }) else { return originText }
            return Self.failureText(layer: layer, code: report.code, node: report.node)
        }
    }

    /// The hover text and VoiceOver detail of the basis: which layer decided and which check saw
    /// it (“链路层 · 系统网络服务与路由器”); nil when every layer is fine.
    /// The basis without “no tasks”: on the activity page a line under it names one (a subscription ending).
    var basisBesideATask: String {
        if case .normal = conclusion { return L("已联网") }
        return basis
    }

    var basisHelp: String? {
        switch conclusion {
        case .normal: return nil
        case .linkConnected, .linkUnknown: return originText
        case .disconnected where origin != .core: return Self.layerTitle(.link) + " · " + originText
        default:
            guard let layer = decidingLayer else { return originText }
            let source = evidence.first { $0.layer == layer }?.source
            return ([Self.layerTitle(layer)] + [source.map(Self.sourceName)].compactMap { $0 }).joined(separator: " · ")
        }
    }

    /// The table in `design-system.md` 7.4 (“依据用语”): each code the core sends for a failed
    /// layer, as the basis says it. A code or layer the table does not name falls back to the
    /// layer's own sentence, never to the core's name.
    static func failureText(layer: CoreNetworkPath.Layer, code: CoreNetworkPath.Code?, node: String?) -> String {
        switch (layer, code) {
        case (.link, .noRouter?): return L("未连接到路由器（无默认网关）")
        case (.link, _): return L("链路不可用")
        case (.captive, .captiveRedirect?): return L("联网检测被重定向至登录页")
        case (.captive, .captiveRewrite?): return L("联网检测页面被替换")
        case (.captive, _): return L("联网检测被拦截")
        case (.internet, .internetSilent?): return L("公网探测无响应")
        case (.internet, _): return L("公网不可达")
        case (.exit, let code):
            let key: String = switch code {
            case .timeout?: "节点 %@ 连接超时"
            case .refused?: "节点 %@ 拒绝连接"
            case .tls?: "节点 %@ TLS 握手失败"
            case .authentication?: "节点 %@ 认证失败"
            case .connect?: "无法连接节点 %@"
            case .handshake?: "节点 %@ 代理握手失败"
            case .denied?: "节点 %@ 拒绝转发"
            case .unreachable?: "节点 %@ 地址不可达"
            case .dns?: "节点 %@ 域名解析失败"
            case .failed?: "节点 %@ 连接失败"
            default: "节点 %@ 不可用"
            }
            // Without the node's name the sentence names the exit's node instead.
            guard let node else { return L(key.replacingOccurrences(of: "节点 %@ ", with: "出口节点").replacingOccurrences(of: "节点 %@", with: "出口节点")) }
            // The node by its name for people, never the core's reference (VM round 14: “节点
            // @六十/日本%2001 拒绝连接” as the activity headline).
            return String(format: L(key), subscriptionNodeLabel(node))
        }
    }

    /// Where the conclusion comes from, as the page shows it.
    var originText: String {
        switch origin {
        case .core: L("Sluice 内核判定")
        case .legacyCore: L("内核版本较旧，仅报告链路层")
        case .systemStopped: L("系统报告，Sluice 未运行")
        case .systemCoreSilent: L("系统报告，内核未提供网络状态")
        }
    }

    // MARK: Words for the core's names

    static func layerName(_ layer: CoreNetworkPath.Layer) -> String {
        switch layer {
        case .link: L("链路")
        case .captive: L("网页认证")
        case .internet: L("外网")
        case .exit: L("出口")
        }
    }

    /// The layer as the help names it (“链路层”), a whole word in each language.
    static func layerTitle(_ layer: CoreNetworkPath.Layer) -> String {
        switch layer {
        case .link: L("链路层")
        case .captive: L("网页认证层")
        case .internet: L("外网层")
        case .exit: L("出口层")
        }
    }

    static func stateName(_ state: CoreNetworkPath.State) -> String {
        switch state {
        case .ok: L("正常")
        case .failed: L("异常")
        case .unknown: L("未确认")
        }
    }

    static func sourceName(_ source: CoreNetworkPath.Source) -> String {
        switch source {
        case .dynamicStore: L("系统网络服务与路由器")
        case .directHTTP: L("直连认证检测")
        case .ownConnection: L("Sluice 的连接")
        case .directProbe: L("直连检测")
        case .quality: L("经出口的连接")
        case .exitCheck: L("出口检测")
        }
    }

    static func reasonText(_ code: CoreNetworkPath.Code) -> String {
        switch code {
        case .noRouter: L("未连接到路由器")
        case .captiveRedirect: L("检测请求被跳转到登录页")
        case .captiveRewrite: L("检测页面被改写")
        case .internetSilent: L("公网地址无响应")
        case .failed: L("连接失败")
        case .connect: L("无法连接节点")
        case .handshake: L("代理握手失败")
        case .authentication: L("节点认证失败")
        case .denied: L("节点拒绝转发")
        case .refused: L("连接被拒绝")
        case .unreachable: L("地址不可达")
        case .timeout: L("连接超时")
        case .dns: L("域名解析失败")
        case .tls: L("TLS 握手失败")
        }
    }

    /// One connection's failure (K4) in a few words, by where it failed: at the node the words
    /// name the node (“节点连接超时”); at the target they have no subject (“连接被拒绝”), except
    /// where the plain words would read as the node's (`reasonText` of connect, handshake, denied)
    /// or, through a node, as the node refusing (“目标拒绝连接”). `viaNode`: the connection went
    /// through a proxy node, not DIRECT. K3's service results use the same words.
    static func connectionFailureText(_ failure: ConnectionFailure, viaNode: Bool) -> String {
        switch failure.stage {
        case .node:
            switch failure.code {
            case .timeout: return L("节点连接超时")
            case .refused: return L("节点拒绝连接")
            case .unreachable: return L("节点地址不可达")
            case .dns: return L("节点域名解析失败")
            case .tls: return L("节点 TLS 握手失败")
            case .failed: return L("节点连接失败")
            default: return reasonText(failure.code)
            }
        case .target:
            switch failure.code {
            case .connect: return L("无法连接目标")
            case .handshake: return L("目标握手失败")
            case .denied: return L("目标拒绝访问")
            case .authentication: return L("认证失败")
            case .refused where viaNode: return L("目标拒绝连接")
            case .unreachable where viaNode: return L("目标地址不可达")
            default: return reasonText(failure.code)
            }
        }
    }

    /// “外网：异常 · 公网地址没有回应（直连检测）”, “出口：异常 · HK 01 · 连接超时（经出口的连接）”.
    static func evidenceText(_ report: CoreNetworkPath.Report) -> String {
        var text = layerName(report.layer) + "：" + stateName(report.state)
        let detail = [report.node.map(subscriptionNodeLabel), report.code.map(reasonText)].compactMap { $0 }
        if !detail.isEmpty { text += " · " + detail.joined(separator: " · ") }
        if let source = report.source { text += "（" + sourceName(source) + "）" }
        return text
    }
}
