import SluiceMenuKit
import SwiftUI

/// The one vocabulary of judgements: every verdict a page shows is
/// one of these, and its colour comes only from here.
enum Verdict: Equatable {
    case ok, attention, problem, neutral, checking

    var color: Color {
        switch self {
        case .ok: DS.ok
        case .attention: DS.warn
        case .problem: DS.fail
        case .neutral, .checking: DS.ink2
        }
    }
    /// The colour as a fill, where no words are read in it: a dot, a bar.
    var fill: Color {
        switch self {
        case .ok: DS.okFill
        case .attention: DS.warnFill
        case .problem: DS.failFill
        case .neutral, .checking: DS.ink2
        }
    }
    /// The judgement's sign, beside its words.
    var mark: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .attention: "exclamationmark.triangle.fill"
        case .problem: "xmark.octagon.fill"
        case .neutral, .checking: "circle.dashed"
        }
    }
    /// Its sign alone, on a tile (`LeadMark`).
    var glyph: String {
        switch self {
        case .ok: "checkmark"
        case .attention: "exclamationmark"
        case .problem: "xmark"
        case .neutral: "pause.fill"
        case .checking: "ellipsis"
        }
    }
    /// Worst first.
    var weight: Int {
        switch self {
        case .problem: 0
        case .attention: 1
        case .neutral, .checking, .ok: 2
        }
    }
}

extension Verdict {
    /// A latency as a judgement, by the shared classes (`LatencyClassification`): its verdict
    /// (the colour a reading is drawn in) and a word only for a timeout, the one latency word the
    /// interface shows (speed is said by the colour alone, never "偏慢"/"过慢", not even
    /// in counts); nil when it was never measured.
    static func latency(_ milliseconds: Int?) -> (word: String?, verdict: Verdict)? {
        switch LatencyClassification(milliseconds: milliseconds) {
        case .untested: nil
        // Passed without a figure: nothing to judge, no dot or colour.
        case .noRoundTrip: nil
        case .good, .ok: (nil, .ok)
        case .slow: (nil, .attention)
        case .timeout: (L("失败"), .problem)
        }
    }
}

/// The activity page's conclusion: one sentence answering "is it working?", the line it rests
/// on, and the one thing to do when something needs the user.
/// A pure reading of facts other owners decide (core state, takeover, the core's network
/// verdict as `NetworkVerdictPresentation`, the core's problem board); it adds no judgement of
/// its own.
struct ActivitySummary: Equatable {
    enum Action: Equatable { case startCore, turnOnProxy, addSubscription, endHold }

    struct Facts: Equatable {
        var state: Core.State
        var proxyWithoutCore = false
        /// The kill switch is on and no core runs: nothing on this Mac gets out.
        var heldOffline = false
        var takingOver = false
        var takeoverTitle = ""
        var hasNodes = true
        /// The network's conclusion, worded once (`NetworkVerdictPresentation`): the page reads
        /// its words, colour and evidence and never judges the network itself.
        var network: NetworkVerdictPresentation = .allFine
        /// The core's standing problems, worst first: (title, is an error).
        var problems: [(title: String, error: Bool)] = []
        /// Why the worst problem holds, in one sentence (its notice's reason or detail).
        var problemReason: String?
        /// Problems people closed that still hold: not listed, still said (closing quiets).
        var hiddenProblems = 0
        var mode = ""
        var exit = ""
        var profile = ""
        var listening = ""
        /// Why the takeover cannot be turned on now (`Core.takeoverObstacle`).
        var obstacle: String?
        /// What needs an eye but is no problem yet, each one sentence (a subscription near its
        /// end, `SubscriptionHealth.attentionLine`).
        var attention: [String] = []
        /// Targets that keep failing while the rest works, each a row under the conclusion.
        var failing = 0

        static func == (a: Facts, b: Facts) -> Bool {
            a.state == b.state && a.proxyWithoutCore == b.proxyWithoutCore && a.heldOffline == b.heldOffline && a.takingOver == b.takingOver
                && a.takeoverTitle == b.takeoverTitle && a.hasNodes == b.hasNodes && a.network == b.network
                && a.problems.map(\.title) == b.problems.map(\.title) && a.problems.map(\.error) == b.problems.map(\.error)
                && a.mode == b.mode && a.exit == b.exit && a.profile == b.profile && a.listening == b.listening
                && a.obstacle == b.obstacle && a.attention == b.attention && a.failing == b.failing && a.problemReason == b.problemReason && a.hiddenProblems == b.hiddenProblems
        }
    }

    var title: String
    var basis: String
    var verdict: Verdict
    var action: Action?
    /// The "next step" line, only when the user has something to do: what the buttons cannot
    /// say themselves (why, or what else there is), never their own words again.
    var next: String?
    /// The basis's hover text and VoiceOver detail: where a network conclusion comes from
    /// (`NetworkVerdictPresentation.basisHelp`).
    var help: String? = nil
    /// The one standing problem is the conclusion itself (title, reason, its button), so its row
    /// is not repeated under it.
    var problemLed = false

    /// In order of what the user must know first: the core failing, the system left pointing at
    /// nothing, no network (layers 1–3), a broken exit, the core's problems, then the ordinary
    /// states. A network still being confirmed is no conclusion: only the basis says so.
    static func make(_ f: Facts) -> ActivitySummary {
        var summary = conclusion(f)
        // Problems people closed still hold: said once in every conclusion, never “all fine” in
        // silence (the waiting and problem conclusions returned before the note).
        guard f.hiddenProblems > 0 else { return summary }
        let hidden = String(format: L("另有 %lld 个已隐藏的问题"), f.hiddenProblems)
        summary.basis = summary.basis.isEmpty ? hidden : summary.basis + " · " + hidden
        if summary.verdict == .ok { summary.verdict = .attention }
        return summary
    }

    private static func conclusion(_ f: Facts) -> ActivitySummary {
        if f.heldOffline {
            var why = L("增强模式未运行，本机应用无法联网")
            if case .failed(let reason) = f.state { why += " · " + reason }
            return .init(title: L("断网保护已阻止联网"), basis: why, verdict: .problem, action: .endHold,
                         next: L("解除后所有应用恢复直连，受守护的应用也会以真实 IP 连接"))
        }
        if case .failed(let why) = f.state {
            return .init(title: L("内核出错"), basis: why, verdict: .problem, action: .startCore, next: L("详细原因见日志页"))
        }
        if f.proxyWithoutCore {
            return .init(title: L("Sluice 未运行"), basis: L("系统代理仍处于开启，但 Sluice 未运行，读取系统代理的应用无法联网"),
                         verdict: .problem, action: .startCore, next: L("任选一项以恢复联网"))
        }
        // Design decision 4: layers 1–3 wait (a warning), in the sidebar's words; a broken exit
        // is red and is never called a network outage. The basis is the deciding layer's evidence.
        if let waiting = f.network.waitingLine(coreState: L(f.state.label)) {
            return .init(title: waiting, basis: f.network.basis, verdict: .attention, action: nil, help: f.network.basisHelp)
        }
        if f.network.severity == .exitProblem {
            return .init(title: f.network.title, basis: f.network.basis, verdict: .problem, action: nil, help: f.network.basisHelp)
        }
        if !f.problems.isEmpty {
            // One problem is the conclusion itself, with its reason and its button; several are
            // counted, the worst first as the reason, each its own row below.
            let verdict: Verdict = f.problems.contains { $0.error } ? .problem : .attention
            if f.problems.count == 1, f.failing + f.attention.count == 0, let only = f.problems.first {
                return .init(title: Localization.sentence(only.title), basis: f.problemReason ?? "", verdict: verdict, action: nil, problemLed: true)
            }
            if verdict == .problem {
                return .init(title: String(format: L("%d 个问题需要处理"), f.problems.count + f.failing + f.attention.count),
                             basis: Localization.sentence(f.problems[0].title), verdict: verdict, action: nil)
            }
            return watch(f)
        }
        if f.state == .starting {
            return .init(title: L("正在启动"), basis: f.profile, verdict: .checking, action: nil)
        }
        if !f.hasNodes {
            return .init(title: L("暂无代理节点"), basis: L("所有流量直连"), verdict: .attention, action: .addSubscription,
                         next: L("订阅可批量导入节点"))
        }
        if f.state != .running || !f.takingOver {
            // The ports are the 本机网络 card's.
            // Not running: the sentence alone (the profile's name after it read as a second reason).
            let basis = f.state == .running && !f.listening.isEmpty
                ? L("系统代理与增强模式均未开启，应用可手动设置代理") : ""
            return .init(title: L("未接管流量"), basis: basis, verdict: .neutral, action: .turnOnProxy,
                         next: f.obstacle ?? L("开启后，流量经 Sluice 分流"))
        }
        // While the core is still proving the network there is no conclusion to state, so
        // the page says that it is confirming, in grey, instead of “运行正常”.
        if f.network.severity == .confirming {
            return .init(title: f.network.title, basis: f.network.basis, verdict: .checking, action: nil, help: f.network.basisHelp)
        }
        // Targets failing now are said by the conclusion, with what else needs an eye (the
        // approved design: “3 件事需要注意”).
        if f.failing > 0 { return watch(f) }
        // Only a subscription to watch: the network is fine and the conclusion says so in its own
        // colour, the subscription is the row under it with its button (“运行正常，1 项需要
        // 注意” over “无待处理的问题” said two things at once, so the basis is the network alone).
        // “已联网” only when every layer is fine (a link-only report names its source instead).
        return .init(title: L("运行正常"), basis: f.attention.isEmpty ? f.network.basis : f.network.basisBesideATask, verdict: .ok, action: nil)
    }

    /// Several things to watch and nothing broken: counted, each its own row below.
    private static func watch(_ f: Facts) -> ActivitySummary {
        .init(title: Localization.count("%lld 件事需要注意", f.problems.count + f.failing + f.attention.count),
              basis: L("网络正常，以下事项不影响其他流量"), verdict: .attention, action: nil)
    }
}

/// One link of a route: what it is, its value and a line under it.
struct RouteStep: Identifiable {
    var id: String { label }
    let label: String
    let value: String
    var detail: String?
    var icon: String
    var dimmed = false
    var open: (() -> Void)?
    /// A link changed in place (a manual policy group): its choices, the current one checked.
    var choices: [String] = []
    var chosen: String?
    var choose: ((String) -> Void)?
    /// The chosen value as shown (a node's short label).
    var choiceLabel: (String) -> String = { $0 }
    /// A judgement on the value (a node's latency, the network): a dot before it in its colour;
    /// the value itself turns that colour only when it is an exception.
    var verdict: Verdict? = nil
    /// The block's key reading (the exit IP): larger, digits aligned.
    var prominent = false
    /// Text a copy button next to the value puts on the clipboard.
    var copy: String? = nil
    /// A second line under the detail (the IPv6 exit under the IPv4 one).
    var extra: String? = nil
    /// The link's help: the raw value behind a reading (a rule as the core wrote it).
    var help: String? = nil
}

/// How traffic leaves, left to right, each link opening where it is set.
/// The request inspector's decision chain uses the same part.
struct RouteChain: View {
    let steps: [RouteStep]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    if index > 0 { connector(vertical: false) }
                    link(step).frame(minWidth: 120, maxWidth: .infinity)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    if index > 0 { connector(vertical: true) }
                    link(step).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func connector(vertical: Bool) -> some View {
        Image(systemName: vertical ? "chevron.down" : "chevron.right")
            .font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink2)
            // Under the links' icons when stacked (8 pt inset + half the 16 pt icon).
            .frame(width: vertical ? 32 : 22, height: vertical ? 12 : nil)
    }

    @ViewBuilder private func link(_ step: RouteStep) -> some View {
        let content = HStack(alignment: .top, spacing: 8) {
            Image(systemName: step.icon).font(DS.body).foregroundStyle(DS.ink2).frame(width: 16).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.label).font(DS.footnote).foregroundStyle(DS.ink2)
                HStack(spacing: 4) {
                    if let verdict = step.verdict, step.value != "—" { Circle().fill(verdict.fill).frame(width: 7, height: 7) }
                    Text(step.value)
                        .font(step.prominent ? DS.display.monospacedDigit() : DS.bodyStrong)
                        .foregroundStyle(step.dimmed ? DS.ink2 : step.verdict == .problem || step.verdict == .attention ? step.verdict!.color : DS.ink)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    if let copy = step.copy {
                        Button { copyText(copy) } label: { Image(systemName: "doc.on.doc").font(DS.footnote).foregroundStyle(DS.ink2) }
                            .buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("拷贝", detail: copy)
                    }
                }
                if let detail = step.detail {
                    Text(detail).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).textSelection(.enabled)
                }
                if let extra = step.extra {
                    Text(extra).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
        .contentShape(Rectangle())
        .appHelp(step.help ?? "")
        if step.choose != nil, !step.choices.isEmpty {
            RouteChoiceLink(step: step) { content }
        } else if let open = step.open {
            Button(action: open) { content }.buttonStyle(.plain)
        } else {
            content
        }
    }
}

/// A link whose value is picked in place: a popover list of its choices (many nodes read
/// better in a list than in a menu).
private struct RouteChoiceLink<Label: View>: View {
    let step: RouteStep
    @ViewBuilder let label: () -> Label
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: { label() }
            .buttonStyle(.plain)
            .actionHelp(step.label, detail: L("点按选择"))
            .solidPopover(isPresented: $shown, arrowEdge: .leading) {
                VStack(alignment: .leading, spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(step.choices, id: \.self) { choice in
                                Button {
                                    step.choose?(choice); shown = false
                                } label: {
                                    HStack(spacing: 8) {
                                        // The choice in use: a selection mark, in the accent through the
                                        // system tint, as the policy page's.
                                        Image(systemName: "checkmark").font(DS.footnote.weight(.semibold))
                                            .foregroundStyle(.tint).opacity(step.chosen == choice ? 1 : 0)
                                        Text(step.choiceLabel(choice)).font(DS.body).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 8).frame(height: 26).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).focusEffectDisabled()
                            }
                        }.padding(8)
                    }
                    .frame(maxHeight: 320)
                    if let open = step.open {
                        Divider()
                        Button(L("在策略页查看")) { shown = false; open() }.inlineLink().padding(12)
                    }
                }
                .frame(width: 260)
                .fixedSize(horizontal: false, vertical: true)
            }
    }
}

extension Core {
    /// Where traffic no rule claims goes, as it resolves now (the final rule's policy, down to its node).
    var activityExit: String {
        if mode == "direct" { return L("直连") }
        if !hasNodes { return L("无 · 直连") }
        guard state == .running else { return "—" }
        if defaultRouteEndsDirect { return L("直连") }
        let label = subscriptionNodeLabel(currentOutboundReference)
        return label.components(separatedBy: " / ").last ?? label
    }

    /// Whether the traffic no rule claims leaves without a node: direct mode, or the final
    /// rule's policy resolving to DIRECT (a group set to it, too). The one place this is
    /// decided: the route's last link and the exit lookups' wording both read it.
    var defaultRouteEndsDirect: Bool {
        mode == "direct" || Outbound.isDirect(currentOutboundReference)
    }

    /// The listeners an app can be pointed at by hand.
    var activityListening: String {
        func port(_ listen: String) -> String { String(listen.split(separator: ":").last ?? "") }
        return [summary.httpListen.map { "HTTP \(port($0))" }, summary.socksListen.map { "SOCKS5 \(port($0))" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// `privacy` masks the problems' words as drawn (`PrivacyDisplay.redact`).
    /// `failing`: the targets the page lists as failing.
    func activityFacts(problems: [AppEvent], failing: Int = 0, privacy: PrivacyDisplay) -> ActivitySummary.Facts {
        ActivitySummary.Facts(
            state: state, proxyWithoutCore: proxyWithoutCore,
            heldOffline: EgressGuardState.shared.killSwitchOn && !isActive && pendingTakeover == nil,
            takingOver: displayedSystemProxyOn || displayedEnhancedModeOn, takeoverTitle: takeoverDescription.title,
            hasNodes: hasNodes, network: networkVerdict,
            problems: problems.map { ($0.title(privacy), $0.level != .warning) },
            problemReason: problems.first.flatMap { $0.hint(privacy) ?? $0.detail(privacy) },
            hiddenProblems: events.hiddenProblemCount,
            mode: OutboundMode(rawValue: mode)?.title ?? mode, exit: activityExit,
            profile: URL(fileURLWithPath: configPath).deletingPathExtension().lastPathComponent,
            listening: activityListening, obstacle: takeoverObstacle, attention: subscriptionAttention().map(\.line), failing: failing)
    }

    /// Subscriptions that need attention the core does not report itself, one sentence each
    /// (`SubscriptionHealth.attentionLine`). Failed updates, expired and used-up plans are the
    /// core's problems already.
    /// `used`: “46 GB / 50 GB”, where the subscription says.
    func subscriptionAttention(now: Date = Date()) -> [(line: String, used: String?)] {
        SubscriptionHealth.byUrgency(realSubscriptions, now: now).compactMap { status in
            SubscriptionHealth.attentionLine(status, now: now).map { line in
                (line, status.total.map { String(format: L("已用 %@ / %@"), DisplayFormat.bytes(unsigned: status.used ?? 0), DisplayFormat.bytes(unsigned: $0)) })
            }
        }
    }
}

/// The activity page's first line, the conclusion, and under it a card of what needs the user:
/// each standing problem with its own action, the targets that keep failing, the subscriptions
/// near their end. When everything is fine it is the line alone.
struct ActivityConclusion: View {
    @Environment(Core.self) private var core
    /// The kill switch is being released.
    @State private var releasing = false
    @ObservedObject var events: AppEvents
    @ObservedObject private var guardState = EgressGuardState.shared
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?
    /// The targets that keep failing, held as rows by the page (`ActivityFacts.FailingHold`).
    var failing = ActivityFacts.FailingHold.Shown()
    /// How traffic is taken over, when it is.
    var takeover: String?
    @PrivacySetting private var privacy

    /// At most this many problems, and as many subscriptions, are listed; the rest are counted.
    static let rows = 3

    var body: some View {
        let problems = events.standingProblems
        let summary = ActivitySummary.make(core.activityFacts(problems: problems, failing: failing.rows.count + failing.more, privacy: privacy))
        let listed = Array(problems.dropFirst(summary.problemLed ? 1 : 0))
        let subscriptions = core.state == .running ? core.subscriptionAttention() : []
        let untaken = untakenRow(summary)
        VStack(alignment: .leading, spacing: 12) {
            verdict(summary, problems: problems)
            if untaken || !listed.isEmpty || !failing.isEmpty || !subscriptions.isEmpty {
                IssueList {
                    if untaken { untakenProblemRow }
                    ForEach(listed.prefix(Self.rows)) { problem in problemRow(problem) }
                    if listed.count > Self.rows {
                        moreRow(String(format: L("另有 %lld 项"), listed.count - Self.rows)) { core.requestedEvents = true }
                    }
                    ForEach(failing.rows, id: \.host) { row in failingRow(row) }
                    if failing.more > 0 {
                        moreRow(Localization.count("另有 %lld 个正在失败的目标", failing.more)) { showFailed("") }
                            .actionHelp("查看", detail: L("在面板中列出被拒绝或失败的请求"))
                    }
                    ForEach(Array(subscriptions.prefix(Self.rows).enumerated()), id: \.offset) { _, item in
                        IssueRow(verdict: .attention, title: Localization.sentence(item.line), detail: item.used) {
                            Button("查看订阅") { pane = .nodes }.glassButton()
                        }
                    }
                }
            }
        }
        .themeButtons()
        .motion(DS.highlight, value: problems.count)
    }

    private func verdict(_ summary: ActivitySummary, problems: [AppEvent]) -> some View {
        // Several problems are listed under the count: the first is not said over itself.
        let counted = problems.count > 1 && summary.verdict == .problem && !summary.problemLed
        return ActivityLead(summary: summary, basis: !counted, takeover: takeover) {
            if summary.action != nil || summary.problemLed {
                HStack(spacing: 8) {
                    actions(summary.action)
                    if summary.problemLed, let only = problems.first { problemButton(only) }
                }
            }
        }
    }

    private func showFailed(_ host: String) {
        core.requestFocus = RequestFocus(requestID: nil, host: host, failedOnly: true)
        core.showPanel(.recent)
    }

    /// A host that keeps failing, with the one action that shows its requests.
    /// A held row whose host has stopped failing is drawn in hint grey: recent, not live.
    private func failingRow(_ row: ActivityFacts.FailingHold.Row) -> some View {
        let target = row.target
        // The host may be a node's server (a node that fails): masked as one while 节点服务器 is hidden.
        return IssueRow(verdict: row.live ? .attention : .neutral, title: privacy.redact(target.host), detail: Self.failingDetail(target), quiet: !row.live) {
            // The same standard button as the problems above it: one look per group (10.8).
            Button("查看请求") { showFailed(target.host) }
                .glassButton()
                .actionHelp("查看请求", detail: L("在面板中列出此主机被拒绝或失败的请求"))
        }
    }

    /// "5 次失败 · 节点连接超时 · 经 香港 01": the reason, not a verdict word. The reason
    /// is the core's code and stage (K4) in `NetworkVerdictPresentation`'s words; a core older
    /// than K4 tells only a timeout from a failure.
    static func failingDetail(_ target: ActivityFacts.FailingTarget) -> String {
        let viaNode = target.outbound.map { !Outbound.isDirect($0) } ?? false
        let via = target.outbound.map { Outbound.isDirect($0) ? Outbound.title($0) : String(format: L("经 %@"), ExitInspector.withoutFlag(subscriptionShortLabel($0))) }
        let reason = switch target.reason {
        case .code(let failure): NetworkVerdictPresentation.connectionFailureText(failure, viaNode: viaNode)
        case .timedOut: NetworkVerdictPresentation.reasonText(.timeout)
        case .failed: NetworkVerdictPresentation.reasonText(.failed)
        }
        return [String(format: L("%lld 次失败"), target.count), reason, via].compactMap { $0 }.joined(separator: " · ")
    }

    /// A standing problem: its title and reason from `NoticeCatalog`, and its one action.
    private func problemRow(_ problem: AppEvent) -> some View {
        let error = problem.level == .error || problem.level == .critical
        return IssueRow(verdict: error ? .problem : .attention, title: Localization.sentence(problem.title(privacy)), detail: problem.hint(privacy)) {
            problemButton(problem)
            // A row can be closed (not a critical one); the conclusion still counts it.
            if events.canClose(problem) { closeButton(problem) }
        }
    }

    /// Closes a problem: it leaves the page and the list until it clears (`AppEvents.remove`).
    private func closeButton(_ problem: AppEvent) -> some View {
        Button { withMotion(DS.spring) { events.remove(problem.id) } } label: {
            Image(systemName: "xmark").font(DS.footnote).fontWeight(.semibold)
        }
        .buttonStyle(.borderless).foregroundStyle(DS.ink2)
        .actionHelp("关闭", detail: "问题解决前不再显示")
    }

    /// A problem's one action: its own, its notice's, or the event list.
    @ViewBuilder private func problemButton(_ problem: AppEvent) -> some View {
        if let custom = problem.custom {
            Button(custom.title) { custom.perform() }.glassButton()
        } else if let action = problem.notice.action {
            Button(action.title) { events.perform?(action) }.glassButton()
        } else {
            Button("查看") { core.requestedEvents = true }.glassButton()
        }
    }

    /// Traffic not taken over is said even when other problems lead: the conclusion only
    /// says it when nothing else is wrong, which hid it behind any problem.
    private func untakenRow(_ summary: ActivitySummary) -> Bool {
        summary.action != .turnOnProxy && summary.action != .startCore && summary.action != .endHold && core.state == .running
            && !(core.displayedSystemProxyOn || core.displayedEnhancedModeOn) && !core.proxyWithoutCore
    }

    private var untakenProblemRow: some View {
        IssueRow(verdict: .neutral, title: L("未接管流量"), detail: core.takeoverObstacle ?? L("开启系统代理后，流量经 Sluice 分流")) {
            Button("开启系统代理") { core.setSystemProxy(true) }.glassButton().disabled(!core.canRequestTakeover)
        }
    }

    private func moreRow(_ title: String, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack {
                Text(verbatim: title).font(DS.body)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink2)
            }
            .padding(.horizontal, DS.cardPadding).frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The page's one solid button is the one thing to do now.
    @ViewBuilder private func actions(_ action: ActivitySummary.Action?) -> some View {
        switch action {
        case .startCore:
            if core.proxyWithoutCore {
                Button("关闭系统代理") { core.setSystemProxy(false) }.glassButton().disabled(!core.canRequestTakeover)
            }
            Button("启动 Sluice") { core.restart() }.glassButton(prominent: true)
        case .turnOnProxy:
            // The page says it and offers it; the switch itself is the sidebar's (the
            // activity bar no longer repeats the takeover switches).
            Button("开启系统代理") { core.setSystemProxy(true) }.glassButton(prominent: true).disabled(!core.canRequestTakeover)
        case .addSubscription:
            // One button (4: at most one in the lead); a single node is added from the nodes page.
            Button("添加订阅…") { nodesIntent = .subscription; pane = .nodes }.glassButton(prominent: true)
        case .endHold:
            Button("解除断网保护") {
                releasing = true
                Task {
                    if let failure = await core.releaseKillSwitch() { core.fail(L("解除断网保护"), message: failure) }
                    releasing = false
                }
            }.glassButton().disabled(releasing)
            Button("开启增强模式") { core.requestEnhancedMode(true) }.glassButton(prominent: true).disabled(!core.canRequestTakeover)
        case nil:
            EmptyView()
        }
    }
}

/// The card of what needs the user, its rows apart by hairlines.
struct IssueList<Rows: View>: View {
    @ViewBuilder var rows: Rows
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group(subviews: rows) { rows in
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { CardLine() }
                    rows[index]
                }
            }
        }
        .activityCard()
    }
}

/// One thing that needs the user: what it is, why, and its one action at the right.
struct IssueRow<Actions: View>: View {
    let verdict: Verdict
    let title: String
    var detail: String?
    /// No longer true, still shown a while.
    var quiet = false
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(verdict.fill).frame(width: 7, height: 7).accessibilityHidden(true)
            // Two lines before the title truncates (a narrow window cut a long error to one), the
            // whole of it and its reason in the help.
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: title).font(DS.body).foregroundStyle(quiet ? DS.ink2 : DS.ink).lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let detail, !detail.isEmpty {
                    Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit().lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
            .appHelp([title, detail].compactMap { $0 }.joined(separator: "\n"))
            // Buttons keep their words: the title's priority must not squeeze them (
            // drew empty capsules); the title wraps instead.
            HStack(spacing: 8) { actions }.fixedSize()
        }
        .padding(.horizontal, DS.cardPadding).padding(.vertical, 8)
        .frame(minHeight: 48)
    }
}

/// The conclusion itself: its mark, the sentence, the line it rests on, what to do next.
struct ActivityLead<Actions: View>: View {
    let summary: ActivitySummary
    /// Off where the line is already a row under it.
    var basis = true
    /// How traffic is taken over, when it is.
    var takeover: String?
    @ViewBuilder var actions: Actions

    var body: some View {
        let rests = [basis ? summary.basis : "", takeover.map { String(format: L("经%@"), $0) } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        HStack(alignment: .center, spacing: 16) {
            LeadMark(symbol: summary.verdict.glyph, verdict: summary.verdict)
            // Two lines, the verdict and what it rests on, and its action at their right, as System
            // Settings places a pane's one button (four stacked lines and a button row
            // read as cluttered).
            // The verdict with how it stands beside it, then the one thing to know or do: two lines
            // at any width (both on the second line wrapped to three at 1300 pt).
            VStack(alignment: .leading, spacing: 4) {
                let title = Text(verbatim: summary.title).font(DS.display).foregroundStyle(DS.ink)
                    .lineLimit(1).fixedSize().appHelp(summary.help ?? "")
                    .contentTransition(.opacity).motion(DS.spring, value: summary.title)
                if !rests.isEmpty, summary.next != nil {
                    let words = Text(verbatim: rests).font(DS.body).foregroundStyle(DS.ink2)
                    // Beside the title where all of it fits, else on lines of its own: cut short, it
                    // lost what people can do about it (a narrow window, English).
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) { title; words.lineLimit(1).fixedSize() }
                        VStack(alignment: .leading, spacing: 4) { title; words.fixedSize(horizontal: false, vertical: true) }
                    }
                } else { title }
                let line = summary.next ?? rests
                if !line.isEmpty {
                    Text(verbatim: line).font(DS.body).foregroundStyle(DS.ink2)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: LeadMark.width, alignment: .leading)
            actions.fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The page's readings: what the whole Mac moves now and moved this run, how many connections
/// are open, and how Sluice takes the traffic over. Each fact is said once on the page.
struct ActivityReadings: Equatable {
    var down: Double
    var up: Double
    /// Both ways since the core started.
    var total: UInt64
    /// Open at this moment; the rates also hold those closed in the last three seconds.
    var connections: Int
    /// nil when nothing is taken over: the conclusion says that, and no reading repeats it.
    var takeover: String?
}
