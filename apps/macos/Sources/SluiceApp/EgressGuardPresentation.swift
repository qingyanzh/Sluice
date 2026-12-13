import SwiftUI

/// What the egress guard page and the desktop card say about the guard, worked out once.
@MainActor enum EgressGuardPresentation {
    struct Overall: Equatable {
        let title: String
        let verdict: Verdict
        var tone: Color { verdict.color }
        let icon: String
        let subline: String
        /// Working: the state mark pulses.
        var protecting: Bool { verdict == .ok }
    }

    static func overall(_ settings: EgressGuardSettings, core: Core, state: EgressGuardState) -> Overall {
        overall(settings, core: core, state: state, network: core.networkVerdict)
    }

    /// The network part comes from the owner's verdict (`Core.networkVerdict`): only layers 1–3
    /// hold the guard, and the verdict names which one (“等待联网”, “需要网页认证”, “外网不通”).
    /// A failed exit layer or a verdict still being confirmed leaves the guard's own state.
    static func overall(_ settings: EgressGuardSettings, core: Core, state: EgressGuardState,
                        network: NetworkVerdictPresentation) -> Overall {
        let waiting = network.networkDown ? network.waitingTitle : nil
        let guards = state.status?.guards ?? []
        let blocked = state.status?.totalRefusals ?? 0
        let problem = guards.contains { g in !g.nodes.contains(where: \.allowed) && g.nodes.contains { $0.isProblem || ($0.state == "failed" && waiting == nil) } }
        let checking = guards.contains { $0.nodes.contains(where: \.checking) } || state.checking
        let (title, verdict, icon): (String, Verdict, String) =
            settings.entries.isEmpty ? ("未设置守护", .neutral, "lock.shield")
            : core.state != .running ? ("未运行", .neutral, "lock.shield")
            : state.statusError != nil ? ("状态读取失败", .attention, "exclamationmark.shield")
            : problem ? ("出口异常", .problem, "exclamationmark.shield.fill")
            : waiting != nil ? (waiting ?? "", .attention, "wifi.exclamationmark")
            : checking && !guards.contains(where: { $0.nodes.contains(where: \.allowed) }) ? ("正在检测出口", .neutral, "arrow.clockwise")
            : core.guardCoverageGap != nil ? ("部分生效", .attention, "lock.shield")
            : ("守护中", .ok, "lock.shield.fill")
        let killSwitch = state.killSwitchOn ? "断网保护已开启"
            : !settings.strict || !settings.killSwitch ? "断网保护已关闭"
            : core.summary.networkExtension && core.summary.enhancedMode ? "断网保护由系统隧道提供"
            : "断网保护未开启"
        let subline = settings.entries.isEmpty ? L("选择服务并指定允许的出口 IP")
            : waiting != nil ? [L("未验证的连接继续暂停"), L(killSwitch)].joined(separator: " · ")
            // Still says the kill switch's state: a rule left on in the system is never hidden.
            : core.state == .running && core.guardCoverageGap != nil && !core.summary.enhancedMode
                ? [L("\(settings.entries.count) 个服务"), L("仅经系统代理"), L(killSwitch)].joined(separator: " · ")
            : [L("\(settings.entries.count) 个服务"), L("已拦截 \(blocked) 次"), L(killSwitch)].joined(separator: " · ")
        return Overall(title: title, verdict: verdict, icon: icon, subline: subline)
    }

    /// One guard's state in two words, and its colour.
    /// The guard's line while layers 1–3 fail: the verdict's short title and what the guard does
    /// meanwhile. The page's block feed and the desktop card both say it from here.
    static func pausedLine(_ waiting: String) -> String {
        String(format: L("%@，未验证的连接继续暂停"), waiting)
    }

    /// `network` is the owner's verdict; only layers 1–3 hold unverified connections.
    static func badge(_ status: GuardStatus.Guard?, running: Bool, checking: Bool = false, error: String? = nil, now: Date = Date(), network: NetworkVerdictPresentation = .allFine) -> (String, Verdict) {
        let waiting = network.networkDown ? network.waitingTitle : nil
        let networkUnavailable = waiting != nil
        let nodes = status?.nodes ?? []
        let nowMs = now.timeIntervalSince1970 * 1000
        let latest = status?.recent.first(where: { !networkUnavailable || !$0.heldForConnectivity })
        // A request refused only because the first exit check was still running (just after a
        // launch, or a new network) is not a block once the exit is verified: it is not
        // "正在拦截". The refusal stays in the recent list, where it happened.
        let waitedForCheck = latest?.waitedForCheck == true && nodes.contains(where: \.allowed)
        let refusing: Bool = !waitedForCheck && (latest.map { (0..<60_000).contains(nowMs - Double($0.timeMs)) } ?? false)
        let (title, verdict): (String, Verdict) = !running ? ("未运行", .neutral)
            : error != nil ? ("状态读取失败", .attention)
            : networkUnavailable && !nodes.contains(where: \.isProblem)
                && !refusing ? (waiting ?? "", .attention)
            : checking || nodes.contains(where: \.checking) ? ("正在检测", .neutral)
            : refusing ? ("正在拦截", .attention)
            : nodes.contains(where: \.allowed) ? ("出口已验证", .ok)
            : nodes.contains(where: { $0.isProblem || $0.state == "failed" }) ? ("请求已拦截", .problem)
            : status != nil && nodes.isEmpty ? ("暂无可检测节点", .attention)
            : ("等待检测", .neutral)
        return (title, verdict)
    }
}
