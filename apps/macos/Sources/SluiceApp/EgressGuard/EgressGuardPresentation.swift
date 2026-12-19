import SwiftUI

/// What the egress guard page and the desktop card say about the guard, worked out once.
@MainActor enum EgressGuardPresentation {
    struct Overall: Equatable {
        let title: String
        let verdict: Verdict
        /// The verdict's colour, protecting in green (user 12-19: all in black and white the page
        /// did not say at a glance that it protects; the quiet ink of 12-18 is gone).
        var tone: Color { verdict.color }
        let icon: String
        let subline: String
        /// The same line without the refusal count, for a place that shows the count as its
        /// own figure (the desktop widget: it said the count three times, user 12-17).
        let sublineWithoutCount: String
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
        let blocked = state.status?.totalRefusals ?? 0
        // The page's word sums each guard's own (`Core.guardState`, what its row says): a wrong
        // exit anywhere is 出口异常, a check that could not run is that guard's word.
        let guards = settings.entries.map { core.guardState(state.status?.status(of: $0.name), entry: $0, guards: state, network: network) }
        let problem = guards.contains { $0.verdict == .problem }
        let unverified = guards.first { $0.verdict == .attention && !$0.waiting }
        let checking = guards.contains(where: \.checking) && !guards.contains { $0.verdict == .ok }
        let (title, verdict, icon): (String, Verdict, String) =
            settings.entries.isEmpty ? ("未设置守护", .neutral, "checkmark.shield.fill")
            : core.state != .running ? ("未运行", .neutral, "checkmark.shield.fill")
            : state.statusError != nil ? ("状态读取失败", .attention, "exclamationmark.shield.fill")
            : problem ? ("出口异常", .problem, "exclamationmark.shield.fill")
            : waiting != nil ? (waiting ?? "", .attention, "wifi.exclamationmark")
            : unverified.map { ($0.word, .attention, "exclamationmark.shield.fill") }
            // A check in progress says the guards' own word (`state`, “检测中”), as the guard rows,
            // the activity card and its inspector do (VM round 16: the desktop card read
            // 正在检测出口 beside the activity card's 检测中 for one state).
            ?? (checking ? (guards.first(where: \.checking)?.word ?? L("检测中"), .neutral, "arrow.clockwise")
            : core.guardCoverageGap != nil ? ("部分生效", .attention, "checkmark.shield.fill")
            : ("守护中", .ok, "checkmark.shield.fill"))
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
        let counted = subline.contains(L("已拦截 \(blocked) 次"))
        let withoutCount = counted ? [L("\(settings.entries.count) 个服务"), L(killSwitch)].joined(separator: " · ") : subline
        return Overall(title: title, verdict: verdict, icon: icon, subline: subline, sublineWithoutCount: withoutCount)
    }

    /// One guard's state in two words, and its colour.
    /// The guard's line while layers 1–3 fail: the verdict's short title and what the guard does
    /// meanwhile. The page's block feed and the desktop card both say it from here.
    static func pausedLine(_ waiting: String) -> String {
        String(format: L("%@，未验证的连接继续暂停"), waiting)
    }

    /// A guard's state in one word, the one owner every page reads (6.9 同源: the guard page's
    /// header and service table, the desktop card, the activity exit card's tag and its
    /// inspector; VM round 13 saw 外网不可达, 正在检测, 正在拦截 and 请求已拦截 for one guard while
    /// the activity page said 检测失败). It is the state of the exit check, never an event: how
    /// many requests were refused is the count beside it (`GuardStatus.Guard.refusals`).
    /// The word is the node's (`GuardNodeVerdict.short`) for the node the guard's group uses now
    /// (`current`), or the best any node reached when there is none; only layers 1–3 of the
    /// owner's network verdict hold unverified connections, and a wrong exit says so through it.
    struct State: Equatable {
        let word: String
        let verdict: Verdict
        /// What it means for the guarded requests, for help text.
        var consequence: String? = nil
        /// The network holds the guard (layers 1–3), or its check is still running.
        var waiting = false
        var checking = false
    }

    static func state(_ status: GuardStatus.Guard?, running: Bool, checking: Bool = false, error: String? = nil,
                      network: NetworkVerdictPresentation = .allFine, current: String? = nil) -> State {
        guard running else { return State(word: L("未运行"), verdict: .neutral) }
        if error != nil { return State(word: L("状态读取失败"), verdict: .attention) }
        let nodes = status?.nodes ?? []
        if status != nil, nodes.isEmpty { return State(word: L("暂无可检测节点"), verdict: .attention) }
        let node = current.flatMap { name in nodes.first { $0.node == name } }?.verdict ?? best(nodes.map(\.verdict))
        if network.networkDown, let waiting = network.waitingTitle, node?.isMismatch != true {
            return State(word: waiting, verdict: .attention, consequence: L("未验证的连接继续暂停"), waiting: true)
        }
        if checking, node?.kind != .passed { return State(word: L("检测中"), verdict: .neutral, checking: true) }
        guard let node else { return State(word: L("检测中"), verdict: .neutral, checking: true) }
        return State(word: node.short, verdict: node.verdict, consequence: node.consequence,
                     checking: [.checking, .unchecked].contains(node.kind))
    }

    /// The guard's state across its nodes when none is in use: passed by any, else the worst.
    private static func best(_ verdicts: [GuardNodeVerdict]) -> GuardNodeVerdict? {
        let order: [GuardNodeVerdict.Kind] = [.passed, .mismatch, .checking, .failed, .recheck, .unchecked]
        return order.lazy.compactMap { kind in verdicts.first { $0.kind == kind } }.first
    }

    /// `state` as (word, verdict), for the places that only colour a dot.
    static func badge(_ status: GuardStatus.Guard?, running: Bool, checking: Bool = false, error: String? = nil, now: Date = Date(),
                      network: NetworkVerdictPresentation = .allFine, current: String? = nil) -> (String, Verdict) {
        let state = state(status, running: running, checking: checking, error: error, network: network, current: current)
        return (state.word, state.verdict)
    }
}

extension Core {
    /// The node a guard's group uses now, through nested groups (the activity card's exit and the
    /// guard page's “当前”); nil for a guard with its own nodes or a group not resolved yet.
    func guardCurrentNode(policy: String) -> String? {
        guard !policy.isEmpty, let leaf = latencyLookup.leaf(policy), leaf != policy else { return nil }
        return leaf
    }

    /// A guard's state as every page says it (`EgressGuardPresentation.state`), with the core's
    /// running state, the guard page's read, the network verdict and the node in use filled in.
    func guardState(_ status: GuardStatus.Guard?, entry: EgressGuardSettings.Entry? = nil, guards: EgressGuardState,
                    network: NetworkVerdictPresentation? = nil) -> EgressGuardPresentation.State {
        let policy = entry.map { $0.route ? "" : $0.policy } ?? status?.policy ?? ""
        return EgressGuardPresentation.state(status, running: state == .running, checking: guards.checking, error: guards.statusError,
                                             network: network ?? networkVerdict, current: guardCurrentNode(policy: policy))
    }
}
