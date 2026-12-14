import SluiceMenuKit
import SwiftUI

/// The one vocabulary of judgements (`docs/design-system.md` 4.2): every verdict a page shows is
/// one of these, and its colour comes only from here.
enum Verdict: Equatable {
    case ok, attention, problem, neutral, checking

    var color: Color {
        switch self {
        case .ok: DS.ok
        case .attention: DS.warn
        case .problem: DS.fail
        case .neutral, .checking: DS.ink3
        }
    }
}

extension Verdict {
    /// A latency as a judgement, by the shared classes (`LatencyClassification`): its verdict
    /// (the colour a reading is drawn in) and a word only for a timeout, the one latency word the
    /// interface shows (2026-12-11: speed is said by the colour alone, never "偏慢"/"过慢", not even
    /// in counts); nil when it was never measured.
    static func latency(_ milliseconds: Int?) -> (word: String?, verdict: Verdict)? {
        switch LatencyClassification(milliseconds: milliseconds) {
        case .untested: nil
        // Passed without a figure: nothing to judge, no dot or colour (6.4).
        case .noRoundTrip: nil
        case .good: (nil, .ok)
        case .ok: (nil, .attention)
        case .slow: (nil, .problem)
        case .timeout: (L("失败"), .problem)
        }
    }
}

/// The activity page's conclusion: one sentence answering "is it working?", the line it rests
/// on, and the one thing to do when something needs the user (`design-system.md` 4.1).
/// A pure reading of facts other owners decide (core state, takeover, the core's network
/// verdict as `NetworkVerdictPresentation`, the core's problem board); it adds no judgement of
/// its own.
struct ActivitySummary: Equatable {
    enum Action: Equatable { case startCore, turnOnProxy, addSubscription, showSubscriptions }

    struct Facts: Equatable {
        var state: Core.State
        var proxyWithoutCore = false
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
        /// What needs an eye but is no problem yet, each one sentence (a subscription near its
        /// end, `SubscriptionHealth.attentionLine`).
        var attention: [String] = []

        static func == (a: Facts, b: Facts) -> Bool {
            a.state == b.state && a.proxyWithoutCore == b.proxyWithoutCore && a.takingOver == b.takingOver
                && a.takeoverTitle == b.takeoverTitle && a.hasNodes == b.hasNodes && a.network == b.network
                && a.problems.map(\.title) == b.problems.map(\.title) && a.problems.map(\.error) == b.problems.map(\.error)
                && a.mode == b.mode && a.exit == b.exit && a.profile == b.profile && a.listening == b.listening
                && a.attention == b.attention && a.problemReason == b.problemReason && a.hiddenProblems == b.hiddenProblems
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
        // silence (VM round 13: the waiting and problem conclusions returned before the note).
        guard f.hiddenProblems > 0 else { return summary }
        let hidden = String(format: L("另有 %lld 个已隐藏的问题"), f.hiddenProblems)
        summary.basis = summary.basis.isEmpty ? hidden : summary.basis + " · " + hidden
        if summary.verdict == .ok { summary.verdict = .attention }
        return summary
    }

    private static func conclusion(_ f: Facts) -> ActivitySummary {
        if case .failed(let why) = f.state {
            return .init(title: L("内核出错"), basis: why, verdict: .problem, action: .startCore, next: L("详细原因见日志页"))
        }
        if f.proxyWithoutCore {
            return .init(title: L("代理未运行"), basis: L("系统代理仍指向 Sluice，但内核未运行，读取系统代理的应用无法联网"),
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
            // counted, the worst first as the reason, each its own row below (7.4, 12-12).
            let verdict: Verdict = f.problems.contains { $0.error } ? .problem : .attention
            if f.problems.count == 1, let only = f.problems.first {
                return .init(title: Localization.sentence(only.title), basis: f.problemReason ?? "", verdict: verdict, action: nil, problemLed: true)
            }
            return .init(title: String(format: L("%d 个问题需要处理"), f.problems.count),
                         basis: Localization.sentence(f.problems[0].title), verdict: verdict, action: nil)
        }
        if f.state == .starting {
            return .init(title: L("正在启动"), basis: f.profile, verdict: .checking, action: nil)
        }
        if !f.hasNodes {
            return .init(title: L("暂无代理节点"), basis: L("所有流量直连"), verdict: .attention, action: .addSubscription,
                         next: L("订阅可批量导入节点"))
        }
        if f.state != .running || !f.takingOver {
            // The ports are the 本机网络 card's (7.4 一个事实只出现一次).
            let basis = f.state == .running && !f.listening.isEmpty
                ? L("系统代理与增强模式均未开启，应用可手动设置代理") : f.profile
            return .init(title: L("未接管流量"), basis: basis, verdict: .neutral, action: .turnOnProxy,
                         next: L("开启侧栏或工具栏的“系统代理”后，流量经 Sluice 分流"))
        }
        // 9.4: while the core is still proving the network there is no conclusion to state, so
        // the page says that it is confirming, in grey, instead of “运行正常”.
        if f.network.severity == .confirming {
            return .init(title: f.network.title, basis: f.network.basis, verdict: .checking, action: nil, help: f.network.basisHelp)
        }
        // “已联网” only when every layer is fine (a link-only report names its source instead).
        let basis = f.network.basis
        if let first = f.attention.first {
            let title = f.attention.count == 1 ? L("运行正常，1 项需要注意") : String(format: L("运行正常，%d 项需要注意"), f.attention.count)
            return .init(title: title, basis: basis, verdict: .attention, action: .showSubscriptions, next: first)
        }
        return .init(title: L("运行正常"), basis: basis, verdict: .ok, action: nil)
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

/// How traffic leaves, left to right, each link opening where it is set (`design-system.md` 4.4).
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
            .font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink3)
            // Under the links' icons when stacked (8 pt inset + half the 16 pt icon).
            .frame(width: vertical ? 32 : 22, height: vertical ? 12 : nil)
    }

    @ViewBuilder private func link(_ step: RouteStep) -> some View {
        let content = HStack(alignment: .top, spacing: 8) {
            Image(systemName: step.icon).font(DS.body).foregroundStyle(DS.ink2).frame(width: 16).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.label).font(DS.footnote).foregroundStyle(DS.ink3)
                HStack(spacing: 4) {
                    if let verdict = step.verdict, step.value != "—" { Circle().fill(verdict.color).frame(width: 7, height: 7) }
                    Text(step.value)
                        .font(step.prominent ? DS.display.monospacedDigit() : DS.bodyStrong)
                        .foregroundStyle(step.dimmed ? DS.ink3 : step.verdict == .problem || step.verdict == .attention ? step.verdict!.color : Color.primary)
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
/// better in a list than in a menu, `design-system.md` 6.1).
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
                                        // system tint (design-system.md 6.4), as the policy page's.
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
    func activityFacts(problems: [AppEvent], privacy: PrivacyDisplay) -> ActivitySummary.Facts {
        ActivitySummary.Facts(
            state: state, proxyWithoutCore: proxyWithoutCore,
            takingOver: displayedSystemProxyOn || displayedEnhancedModeOn, takeoverTitle: takeoverDescription.title,
            hasNodes: hasNodes, network: networkVerdict,
            problems: problems.map { ($0.title(privacy), $0.level != .warning) },
            problemReason: problems.first.flatMap { $0.hint(privacy) ?? $0.detail(privacy) },
            hiddenProblems: events.hiddenProblemCount,
            mode: OutboundMode(rawValue: mode)?.title ?? mode, exit: activityExit,
            profile: URL(fileURLWithPath: configPath).deletingPathExtension().lastPathComponent,
            listening: activityListening, attention: subscriptionAttention())
    }

    /// Subscriptions that need attention the core does not report itself, one sentence each
    /// (`SubscriptionHealth.attentionLine`). Failed updates, expired and used-up plans are the
    /// core's problems already.
    func subscriptionAttention(now: Date = Date()) -> [String] {
        realSubscriptions.compactMap { SubscriptionHealth.attentionLine($0, now: now) }
    }
}

/// The activity page's first section (`design-system.md` 7.4): the conclusion; each standing
/// problem with its own action; the targets that keep failing; the setup steps while they are
/// unfinished. When everything is fine it is one row.
struct ActivityConclusion: View {
    @Environment(Core.self) private var core
    @ObservedObject var events: AppEvents
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?
    /// The targets that keep failing, held as rows by the page (`ActivityFacts.FailingHold`).
    var failing = ActivityFacts.FailingHold.Shown()
    /// Which groups to draw: two columns put the status and the setup steps side by side;
    /// `card` is the activity page's status band (7.4, 2026-12-09).
    enum Part { case status, setup, both, card }
    var part: Part = .both
    /// The band's readings at the right (`card` only).
    var readings: ActivityReadings?
    @AppStorage(GettingStartedStep.hiddenKey) private var setupHidden = false
    @AppStorage(GettingStartedStep.customKey) private var customChosen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @PrivacySetting private var privacy

    var body: some View {
        let problems = events.standingProblems
        let summary = ActivitySummary.make(core.activityFacts(problems: problems, privacy: privacy))
        let steps = GettingStartedStep.current(core, customChosen: customChosen)
        let setup = !setupHidden && steps.contains { !$0.done }
        if part == .card {
            card(summary: summary, problems: problems, steps: steps, setup: setup)
        } else {
            sections(summary: summary, problems: problems, steps: steps, setup: setup)
        }
    }

    /// The activity page's status band (design-system.md 7.4): the verdict, its basis and the
    /// next step at the left, the readings at the right; the problems, the failing targets and
    /// the setup steps under them in the same card, each only when there is something to show.
    private func card(summary: ActivitySummary, problems: [AppEvent], steps: [GettingStartedStep], setup: Bool) -> some View {
        // While the setup steps show, the next step is theirs: the conclusion's own next-step row
        // (add a node, turn on the proxy) would say it twice.
        let showsNext = !(setup && summary.action == .turnOnProxy)
        let verdict = VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: ConclusionHeader<EmptyView>.symbol(summary.verdict))
                    .font(DS.display).imageScale(.large).foregroundStyle(summary.verdict.color)
                    .contentTransition(.symbolEffect(.replace)).accessibilityHidden(true)
                    .frame(width: Self.markWidth)
                VStack(alignment: .leading, spacing: 2) {
                    Text(summary.title).font(DS.display)
                        .contentTransition(.opacity).animation(DS.spring, value: summary.title)
                    if !summary.basis.isEmpty {
                        Text(summary.basis).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).textSelection(.enabled)
                            .help(summary.help ?? "").accessibilityHint(summary.help ?? "")
                    }
                }
            }
            if showsNext, let next = summary.next {
                HStack(spacing: 8) {
                    Text(next).font(DS.body).foregroundStyle(DS.ink2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    actions(summary.action)
                }
            }
            if summary.problemLed, let only = problems.first {
                HStack(spacing: 8) { problemButton(only) }.padding(.leading, Self.markWidth + 12)
            }
        }
        .padding(20)
        return VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 0) {
                    verdict.frame(minWidth: 320, alignment: .leading)
                    Spacer(minLength: 16)
                    if let readings { ActivityReadingsRow(readings: readings) }
                }
                VStack(alignment: .leading, spacing: 0) {
                    verdict
                    if let readings { Divider().padding(.horizontal, 20); ActivityReadingsRow(readings: readings) }
                }
            }
            let listed = Array(problems.dropFirst(summary.problemLed ? 1 : 0))
            if !listed.isEmpty || !failing.isEmpty || untakenRow(summary) {
                Divider().padding(.horizontal, 20)
                VStack(alignment: .leading, spacing: 12) {
                    if untakenRow(summary) { untakenProblemRow }
                    ForEach(listed.prefix(3)) { problem in problemRow(problem) }
                    if listed.count > 3 {
                        Button { core.requestedEvents = true } label: {
                            rowLink(String(format: L("另有 %lld 项"), listed.count - 3))
                        }
                        .buttonStyle(.plain)
                    }
                    failingRows
                }
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            if setup, let next = steps.firstIndex(where: { !$0.done }) {
                // One line, not a list: the guide holds the steps; the page says where you are. When
                // the conclusion above already gives this step with its buttons, only the progress.
                let saidAbove = showsNext && summary.next != nil
                Divider().padding(.horizontal, 20)
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "checklist").font(DS.body).imageScale(.large).foregroundStyle(DS.ink2)
                        .frame(width: Self.markWidth).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: L("开始使用 · 第 %lld 步，共 %lld 步"), next + 1, steps.count))
                            .font(saidAbove ? DS.body : DS.footnote).foregroundStyle(saidAbove ? DS.ink2 : DS.ink3)
                        if !saidAbove { Text(L(steps[next].title)).font(DS.body).foregroundStyle(DS.ink) }
                    }
                    Spacer(minLength: 8)
                    Button("打开引导") { AppWindows.showGuide?() }.controlSize(.small).focusEffectDisabled()
                    Button { setupHidden = true } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).foregroundStyle(DS.ink2)
                        .actionHelp("不再显示", detail: L("隐藏“开始使用”；仍可从帮助菜单打开引导"))
                }
                .padding(.horizontal, 20).padding(.vertical, 12)
                .accessibilityElement(children: .contain)
            }
        }
        // A row coming or going moves what is below smoothly, not in one jump (9.2).
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: failing.rows.map(\.host))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: failing.more > 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: problems.count)
        .activityCard()
    }

    /// The verdict's mark and the setup row's mark share one width, so their texts start together.
    static let markWidth: CGFloat = 28

    @ViewBuilder private func sections(summary: ActivitySummary, problems: [AppEvent], steps: [GettingStartedStep], setup: Bool) -> some View {
        if part != .setup { statusSection(summary: summary, problems: problems, setup: setup) }
        // The setup steps right under the conclusion, in a group of their own so its title names
        // only them (a title over the status group would name the conclusion "开始使用").
        if part != .status, setup {
            Section {
                GettingStartedRows(steps: steps)
            } header: {
                HStack {
                    Text("开始使用")
                    Spacer(minLength: 8)
                    Button("不再显示") { setupHidden = true }.glassButton().focusEffectDisabled()
                }
            }
        }
    }

    private func statusSection(summary: ActivitySummary, problems: [AppEvent], setup: Bool) -> some View {
        Section {
            // While the setup steps show, their "开启系统代理" step is the next step: the
            // conclusion's own next-step row would say it twice (6.7 rule 5).
            ConclusionHeader(summary: summary, showsNext: !(setup && summary.action == .turnOnProxy)) {
                actions(summary.action)
                if summary.problemLed, let only = problems.first { problemButton(only) }
            }
            let listed = Array(problems.dropFirst(summary.problemLed ? 1 : 0))
            if untakenRow(summary) { untakenProblemRow }
            ForEach(listed.prefix(3)) { problem in problemRow(problem) }
            if listed.count > 3 {
                Button { core.requestedEvents = true } label: {
                    rowLink(String(format: L("另有 %lld 项"), listed.count - 3))
                }
                .buttonStyle(.plain)
            }
            failingRows
        }
    }

    /// The failing rows, then one line counting the targets failing besides them (in the
    /// problems' overflow style), in the same place whenever there are any.
    @ViewBuilder private var failingRows: some View {
        ForEach(failing.rows, id: \.host) { row in failingRow(row) }
        if failing.more > 0 {
            Button {
                core.requestFocus = RequestFocus(requestID: nil, host: "", failedOnly: true)
                core.showPanel(.recent)
            } label: {
                rowLink(Localization.count("另有 %lld 个正在失败的目标", failing.more))
            }
            .buttonStyle(.plain)
            .actionHelp("查看", detail: L("在面板中列出被拒绝或失败的请求"))
        }
    }

    /// A host that keeps failing, with the one action that shows its requests.
    /// A held row whose host has stopped failing is drawn in hint grey: recent, not live.
    private func failingRow(_ row: ActivityFacts.FailingHold.Row) -> some View {
                let target = row.target
                return HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(row.live ? Verdict.attention.color : DS.ink3).accessibilityHidden(true)
                    // The host may be a node's server (a node that fails): masked as one while 节点服务器 is hidden.
                    Text(verbatim: privacy.redact(target.host)).font(DS.code).foregroundStyle(row.live ? DS.ink : DS.ink3).lineLimit(1).truncationMode(.head)
                        .textSelection(.enabled)
                    Text(verbatim: Self.failingDetail(target)).font(DS.footnote.monospacedDigit()).foregroundStyle(row.live ? DS.ink2 : DS.ink3).lineLimit(1)
                    Spacer(minLength: 8)
                    // The same standard button as the problems above it: one look per group (10.8).
                    Button("查看") {
                        core.requestFocus = RequestFocus(requestID: nil, host: target.host, failedOnly: true)
                        core.showPanel(.recent)
                    }
                    .glassButton()
                    .actionHelp("查看", detail: L("在面板中列出此主机被拒绝或失败的请求"))
                }
    }

    /// "5 次失败 · 节点连接超时 · 经 香港 01" (7.4): the reason, not a verdict word. The reason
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

    /// A standing problem: its mark, its title from `NoticeCatalog`, and its one action.
    @ViewBuilder private func problemRow(_ problem: AppEvent) -> some View {
        let error = problem.level == .error || problem.level == .critical
        HStack(spacing: 8) {
            Image(systemName: error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle((error ? Verdict.problem : Verdict.attention).color).accessibilityHidden(true)
            // Two lines before it truncates (a narrow window cut a long error to one), the whole
            // title and its hint in the title's help, not the row's: the buttons have their own.
            let title = Localization.sentence(problem.title(privacy))
            Text(title).font(DS.body).lineLimit(2).truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                .help([title, problem.hint(privacy)].compactMap { $0 }.joined(separator: "\n"))
            Spacer(minLength: 8)
            // Buttons keep their words: the title's priority must not squeeze them (VM round 20
            // drew empty capsules); the title wraps instead.
            problemButton(problem).fixedSize()
            // A row can be closed (not a critical one); the conclusion still counts it.
            if events.canClose(problem) { closeButton(problem).fixedSize() }
        }
    }

    /// Closes a problem: it leaves the page and the list until it clears (`AppEvents.remove`).
    private func closeButton(_ problem: AppEvent) -> some View {
        Button { withAnimation(reduceMotion ? nil : DS.spring) { events.remove(problem.id) } } label: {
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

    /// Traffic not taken over is said even when other problems lead (12-12): the conclusion only
    /// says it when nothing else is wrong, which hid it behind any problem.
    private func untakenRow(_ summary: ActivitySummary) -> Bool {
        summary.action != .turnOnProxy && summary.action != .startCore && core.state == .running
            && !(core.displayedSystemProxyOn || core.displayedEnhancedModeOn) && !core.proxyWithoutCore
    }

    private var untakenProblemRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "circle.dashed").foregroundStyle(DS.ink2).accessibilityHidden(true)
            Text(L("未接管流量")).font(DS.body)
            Text(L("开启侧栏或工具栏的“系统代理”后，流量经 Sluice 分流")).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
            Spacer(minLength: 8)
        }
    }

    private func rowLink(_ title: String) -> some View {
        HStack {
            Text(title).font(DS.body)
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink3)
        }
        .contentShape(Rectangle())
    }

    /// Standard buttons only: the one solid accent on the screen is the toolbar's takeover switch.
    @ViewBuilder private func actions(_ action: ActivitySummary.Action?) -> some View {
        switch action {
        case .startCore:
            if core.proxyWithoutCore {
                Button("关闭系统代理") { core.setSystemProxy(false) }.glassButton().disabled(!core.canRequestTakeover)
            }
            Button("启动内核") { core.restart() }.glassButton()
        case .turnOnProxy:
            // The switch is the toolbar's 系统代理 (docs/design-system.md 3).
            EmptyView()
        case .addSubscription:
            Button("添加订阅") { nodesIntent = .subscription; pane = .nodes }.glassButton()
            Button("添加节点") { nodesIntent = .node; pane = .nodes }.glassButton()
        case .showSubscriptions:
            Button("查看订阅") { pane = .nodes }.glassButton()
        case nil:
            EmptyView()
        }
    }
}

/// A page's conclusion (design-system.md 4.1) as form rows, the way System Settings opens a
/// status page: the verdict's symbol, the sentence and the line it rests on; then, only when
/// the user has something to do, a row saying what the buttons cannot, with the buttons.
struct ConclusionHeader<Actions: View>: View {
    let summary: ActivitySummary
    var showsNext = true
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(DS.display).foregroundStyle(summary.verdict.color)
                .contentTransition(.symbolEffect(.replace)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                // The page's one headline reading (6.6 `display`): heavier than the toolbar title.
                Text(summary.title).font(DS.display)
                    .contentTransition(.opacity).animation(DS.spring, value: summary.title)
                if !summary.basis.isEmpty {
                    Text(summary.basis).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).textSelection(.enabled)
                        .help(summary.help ?? "").accessibilityHint(summary.help ?? "")
                }
            }
            Spacer(minLength: 0)
            // A problem that is the conclusion carries its own button here (12-12).
            if summary.problemLed { actions }
        }
        .padding(.vertical, 4)
        if showsNext, let next = summary.next {
            HStack(spacing: 8) {
                Text(next).font(DS.body).foregroundStyle(DS.ink2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                actions
            }
        }
    }

    private var symbol: String { Self.symbol(summary.verdict) }

    static func symbol(_ verdict: Verdict) -> String {
        switch verdict {
        case .ok: "checkmark.circle.fill"
        case .attention: "exclamationmark.triangle.fill"
        case .problem: "xmark.octagon.fill"
        case .neutral, .checking: "circle.dashed"
        }
    }
}


/// The status band's readings (7.4): what the whole Mac sends now, how many apps, and how
/// Sluice takes the traffic over. Each fact is said once on the page.
struct ActivityReadings: Equatable {
    var down: Double
    var up: Double
    var apps: Int
    var connections: Int
    /// nil when nothing is taken over: the conclusion says that, and no reading repeats it.
    var takeover: String?
    var coverage: String
}

struct ActivityReadingsRow: View {
    let readings: ActivityReadings
    var body: some View {
        HStack(spacing: 0) {
            reading(L("总速率"), "↓ " + DisplayFormat.rate(readings.down), "↑ " + DisplayFormat.rate(readings.up),
                    spoken: "\(L("下载")) \(DisplayFormat.rate(readings.down))，\(L("上传")) \(DisplayFormat.rate(readings.up))", first: true)
            Divider().frame(height: 44)
            reading(L("活跃应用"), DisplayFormat.count(readings.apps), Localization.count("%lld 个连接", readings.connections))
            if let takeover = readings.takeover {
                Divider().frame(height: 44)
                reading(L("接管"), takeover, readings.coverage)
            }
        }
        .padding(.vertical, 16).padding(.trailing, 4)
    }

    /// The first reading starts where the conclusion starts (the card's 20 pt inset).
    private func reading(_ label: String, _ value: String, _ detail: String, spoken: String? = nil, first: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(DS.footnote).foregroundStyle(DS.ink3)
            Text(verbatim: value).font(DS.bodyStrong.monospacedDigit()).foregroundStyle(DS.ink).lineLimit(1)
            Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1)
        }
        .frame(minWidth: 104, alignment: .leading)
        .padding(.leading, first ? 20 : 16).padding(.trailing, 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label)，\(spoken ?? value + "，" + detail)")
    }
}
