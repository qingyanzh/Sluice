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
    }

    let conclusion: Conclusion
    let origin: Origin
    let evidence: [Evidence]
    /// The failed exit's node and reason, when the conclusion is `exitFailed`.
    let exitNode: String?
    let exitReason: String?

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
        let evidence = path.layers.map { Evidence(layer: $0.layer, state: $0.state, text: evidenceText($0)) }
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

    /// Layers 1–3 failed: the network itself is down. Only these announce a network notice,
    /// hold the guard's unverified connections as “等待联网”, and count as the network needing
    /// attention. A failed exit is a node problem, never a network one.
    var networkDown: Bool { [.disconnected, .captive, .internetDown].contains(conclusion) }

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
        case .internetDown: L("外网不通")
        case .exitFailed: L("出口异常")
        case .linkConnected: L("网络已连接")
        case .linkUnknown: L("正在确认网络")
        }
    }

    /// The failed exit's node and reason (“HK 01 · 连接超时”); nil for anything else.
    var exitDetail: String? {
        guard conclusion == .exitFailed else { return nil }
        let parts = [exitNode, exitReason].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What the guard says while it holds unverified connections, and the sidebar's line:
    /// only for layers 1–3. A failed exit is shown as the exit's problem instead.
    var waitingTitle: String? {
        switch conclusion {
        case .disconnected: L("等待联网")
        case .captive: L("需要网页认证")
        case .internetDown: L("外网不通")
        default: nil
        }
    }

    /// The activity page's signal block, one or two words.
    var signal: String {
        switch conclusion {
        case .normal: L("可用")
        case .confirming, .linkUnknown: L("确认中")
        case .disconnected: L("已断开")
        case .captive: L("需要认证")
        case .internetDown: L("外网不通")
        case .exitFailed: L("出口异常")
        case .linkConnected: L("已连接")
        }
    }

    /// The basis under the conclusion: the evidence of the deciding layer. “已联网” only when
    /// every layer is fine.
    var basis: String {
        switch conclusion {
        case .normal: return L("已联网，没有待处理的问题")
        case .linkConnected, .linkUnknown, .disconnected where origin != .core: return originText
        default:
            let layer: CoreNetworkPath.Layer? = switch conclusion {
            case .confirming(let layer): layer
            case .disconnected: .link
            case .captive: .captive
            case .internetDown: .internet
            case .exitFailed: .exit
            default: nil
            }
            return evidence.first { $0.layer == layer }?.text ?? originText
        }
    }

    /// Where the conclusion comes from, as the page shows it.
    var originText: String {
        switch origin {
        case .core: L("Sluice 内核判断")
        case .legacyCore: L("内核版本较旧，只报告链路")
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
        case .noRouter: L("没有路由器")
        case .captiveRedirect: L("检测请求被跳转到登录页")
        case .captiveRewrite: L("检测页面被改写")
        case .internetSilent: L("公网地址没有回应")
        case .failed: L("连接失败")
        case .connect: L("连不上节点")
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

    /// “外网：异常 · 公网地址没有回应（直连检测）”, “出口：异常 · HK 01 · 连接超时（经出口的连接）”.
    static func evidenceText(_ report: CoreNetworkPath.Report) -> String {
        var text = layerName(report.layer) + "：" + stateName(report.state)
        let detail = [report.node, report.code.map(reasonText)].compactMap { $0 }
        if !detail.isEmpty { text += " · " + detail.joined(separator: " · ") }
        if let source = report.source { text += "（" + sourceName(source) + "）" }
        return text
    }
}
