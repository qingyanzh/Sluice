import SluiceMenuKit
import SwiftUI

struct ExitInspector: View {
    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    @ObservedObject private var guardState = EgressGuardState.shared
    @ObservedObject private var quality = NodeTestHistory.shared
    @State private var lookups = ExitLookups.shared
    @State private var groupRules: [RuleRow] = []
    /// A hand-added node (the profile's [Proxy] or the node library), from Core's one lookup.
    private var manual: NodeRecord? { node == nil ? core.nodeRecords[exit.node] : nil }
    let exit: ExitFlowModel.Exit
    let model: ExitFlowModel
    let connections: [ActiveConnection]
    let stats: TrafficStats?
    @Binding var pane: Pane?

    private var isNode: Bool { exit.id != ExitFlowModel.directID && exit.id != ExitFlowModel.foldedExitsID }
    /// The catalog keys a subscription's node by its reference (`@source/name`), as the core does.
    private var node: SubscriptionNode? { core.catalogNodes.first { $0.id == exit.node || $0.name == exit.node } }
    private var isFolded: Bool { exit.id == ExitFlowModel.foldedExitsID }
    /// The connections this card stands for: the folded card's are those of every exit in it.
    private func mine() -> [ActiveConnection] {
        isFolded ? connections.filter { exit.foldedIDs.contains($0.outbound) } : connections.filter { $0.outbound == exit.id }
    }
    private var policy: PolicyGroup? { exit.group.flatMap { group in core.policyGroups.first { $0.group == group } } }
    private var guarded: GuardStatus.Guard? {
        guard case .guarded(let name, _) = exit.kind else { return nil }
        return guardState.status?.guards.first { $0.name == name }
    }

    var body: some View {
        let mine = mine()
        header(mine)
        if isFolded { foldedSection(mine) } else { exitAddresses }
        if let guarded { guardSection(guarded) }
        appsSection
        // K3: the services whose last check went through this node.
        if isNode { ServicesSection(node: exit.node) }
        if isNode {
            nodeSection
                .task(id: "\(exit.node)\u{1F}\(core.latencyRevision)\u{1F}\(core.state == .running)") { await quality.load(exit.node, core: core) }
        }
        if let policy { groupSection(policy) }
        if isNode, let node, let subscription = core.subscriptions.first(where: { $0.group == node.source }) {
            Section(String(format: L("来源订阅 %@"), subscriptionShortLabel(subscription.group))) { GlanceSubscription(status: subscription, titled: false) }
        }
    }

    /// The exits the folded card stands for, each with its rate and connections.
    @ViewBuilder private func foldedSection(_ mine: [ActiveConnection]) -> some View {
        Section(L("合并的出口")) {
            ForEach(exit.foldedIDs, id: \.self) { id in
                let theirs = mine.filter { $0.outbound == id }
                // Two lines: the name whole, then its rate and connections.
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: core.catalogNodes.first { $0.id == id }?.name ?? subscriptionShortLabel(id))
                        .fixedSize(horizontal: false, vertical: true)
                    // Each reading whole: a narrow column breaks only at the dot, never inside
                    // “12 connections”.
                    Text(verbatim: readingLine([flowReading(theirs.reduce(0) { $0 &+ $1.rateDown }, theirs.reduce(0) { $0 &+ $1.rateUp }),
                                                Localization.count("%lld 个连接", theirs.count)]))
                        .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                }
            }
        }
    }

    @ViewBuilder private func header(_ mine: [ActiveConnection]) -> some View {
        // The node by name (the list says its region), under it the group that chose it and where
        // it comes from: "AI 策略组 · 来自订阅“魔戒”".
        let source = [exit.group.map { String(format: L("%@ 策略组"), subscriptionShortLabel($0)) },
                      node.map { String(format: L("来自订阅“%@”"), subscriptionShortLabel($0.source)) }]
            .compactMap { $0 }.joined(separator: " · ")
        let total = RunTraffic.bytes(ExitReading.nodes(exit), in: stats)
        Section {
            InspectorHeader(flag: ExitReading.flag(exit), symbol: ExitReading.symbol(exit), title: isNode ? ExitReading.nodeName(exit) : ExitReading.title(exit),
                            detail: isNode ? source : ExitReading.line(exit), tag: ExitReading.tag(exit))
            HStack(spacing: 8) {
                InspectorFigure(label: L("下载"), value: DisplayFormat.rate(Double(exit.rateDown)))
                InspectorFigure(label: L("上传"), value: DisplayFormat.rate(Double(exit.rateUp)))
                InspectorFigure(label: L("本次"), value: total == 0 ? DisplayFormat.none : DisplayFormat.bytes(unsigned: total, precision: .detail))
            }
        }
    }

    /// A node's name without the flag it starts with ("🇺🇸 美国 02" → "美国 02").
    static func withoutFlag(_ name: String) -> String {
        let scalars = name.unicodeScalars.drop { (0x1F1E6...0x1F1FF).contains($0.value) }
        return String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
    }

    /// The default exit reads the page's own lookups; any other is looked up through its node
    /// when selected. The guard's checked addresses stand in until then.
    @ViewBuilder private var exitAddresses: some View {
        let lookupPolicy = exit.id == ExitFlowModel.directID ? "DIRECT" : exit.node
        // The guard's checked addresses stand in until the lookup answers (the card shows those).
        let guardNode = guarded?.nodes.first { $0.node == exit.node }
        let checked = guardNode?.ips
        let fallback = checked ?? exit.ip.map { [$0] } ?? []
        let fallbackSource = checked?.isEmpty == false ? L("出口守护的检测") : nil
        let fallbackAt = checked?.isEmpty == false ? guardNode?.checkedMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } : nil
        if exit.isDefault {
            PublicExitSection(title: L("出口"), v4: core.publicIPAddresses[.ipv4], v6: core.publicIPAddresses[.ipv6], fallback: fallback,
                              fallbackSource: fallbackSource, fallbackAt: fallbackAt,
                              unchecked: exit.problem != nil ? L("节点不可达，未检测") : nil,
                              v4Error: core.ipInfoErrors[.ipv4], v6Error: core.ipInfoErrors[.ipv6],
                              at: core.ipInfoLoadedAt[.ipv4], loading: core.loadingIPInfo) {
                Task { await core.refreshIPInfo(force: true) }
            }
        } else {
            let entry = lookups.entries[lookupPolicy]
            PublicExitSection(title: L("出口"), v4: entry?.v4, v6: entry?.v6, fallback: fallback, fallbackSource: fallbackSource, fallbackAt: fallbackAt,
                              unchecked: exit.problem != nil ? L("节点不可达，未检测") : nil, v4Error: entry?.v4Error, v6Error: entry?.v6Error,
                              at: entry?.at, loading: entry?.loading ?? false) {
                Task { await lookups.load(lookupPolicy, core: core, force: true) }
            }
            .task(id: lookupPolicy) { await lookups.load(lookupPolicy, core: core) }
        }
    }

    @ViewBuilder private func guardSection(_ guarded: GuardStatus.Guard) -> some View {
        let checked = guarded.nodes.first { $0.node == exit.node }
        let entry = core.guardSettings.entries.first { $0.name == guarded.name }
        Section(L("出口守护")) {
            LabeledContent(L("状态")) {
                if exit.checkFailed {
                    // The check itself failed: no address was read, so nothing says the exit is wrong.
                    Text(verbatim: exit.checkError.map { String(format: L("检测失败：%@"), CoreErrorSummary.text($0)) } ?? L("检测失败"))
                        .foregroundStyle(Verdict.attention.color).appHelp(exit.checkError ?? "")
                } else {
                    // The header tag's word for the state and its colour (`Exit.guardWord`).
                    let state = exit.guardWord
                    Text(verbatim: state?.word ?? L("检测中"))
                        .foregroundStyle(state.map { $0.verdict == .problem || $0.verdict == .attention ? $0.verdict.color : DS.ink2 } ?? DS.ink2)
                        .appHelp(state?.consequence ?? "")
                }
            }
            LabeledContent(L("允许的出口")) {
                Text(verbatim: guarded.expect.joined(separator: "\n")).font(DS.code).multilineTextAlignment(.trailing)
            }
            if let entry { GuardEntryRows(entry: entry) }
            if checked?.dualStack == true {
                LabeledContent(L("双栈")) { Text(L("服务器有 IPv4 与 IPv6 两个出口")).foregroundStyle(Verdict.attention.color) }
            }
            if let at = checked?.checkedMs {
                LabeledContent(L("检测于"), value: DisplayFormat.moment(Date(timeIntervalSince1970: Double(at) / 1000)))
            }
            // Refused and held since the core started: the card's figure, the same count.
            LabeledContent(L("本次拦截")) { Text(String(format: L("%lld 次"), Int(clamping: guarded.refusals))).monospacedDigit() }
                .appHelp(GuardStatus.heldDetail(guarded.held) ?? "")
            ForEach(guarded.recent.prefix(3)) { block in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: block.host).font(DS.code).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: [block.time, block.appName, L(block.short)].compactMap { $0 }.joined(separator: " · "))
                        .font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
        }
    }

    @ViewBuilder private var nodeSection: some View {
        let day = quality.ledger.summary(exit.node, hours: 24, now: Date())
        let test = core.nodeTests[exit.node]
        // One node: "Node" in English (the key 节点 is the page's name, "Nodes").
        let latency = core.latencyLookup.latency(exit.node)
        Section {
            LabeledContent(L("延迟")) {
                HStack(spacing: 4) {
                    if let verdict = Verdict.latency(latency)?.verdict { Circle().fill(verdict.latencyFill).frame(width: 6, height: 6) }
                    Text(verbatim: LatencyReading(milliseconds: latency).text).monospacedDigit()
                }
            }
            if let node {
                if let server = node.server {
                    LabeledContent(L("服务器")) {
                        Text(verbatim: privacy.server(server + (node.port.map { ":\($0)" } ?? ""))).font(DS.code).lineLimit(1).truncationMode(.head).textSelection(.enabled)
                    }
                }
                if let kind = node.kind { LabeledContent(L("协议"), value: NodeProtocolName.display(kind)) }
                LabeledContent(L("来源"), value: subscriptionShortLabel(node.source))
            }
            // K1: this node's real connections, beside the node tests' availability (kept apart).
            if let quality = stats?.quality?[exit.node] {
                ConnectionQualityRow(reading: ConnectionQualityReading(quality: quality, judged: core.networkVerdict.networkWorks))
            }
            if let availability = day.availability {
                LabeledContent(L("近 24 小时可用")) {
                    Text(verbatim: DisplayFormat.percent(availability, rounding: .down) + " · " + String(format: L("测试 %lld 次"), day.samples))
                        .foregroundStyle(day.verdict == .neutral ? DS.ink2 : day.verdict.color).monospacedDigit()
                }
                .appHelp(L("节点测试的结果，与真实连接分开统计"))
            }
            if let test { NodeTestRow(test: test) }
            if node == nil, let manual {
                LabeledContent(L("服务器")) {
                    Text(verbatim: privacy.server(manual.endpoint)).font(DS.code).lineLimit(1).truncationMode(.head).textSelection(.enabled)
                }
                LabeledContent(L("协议"), value: NodeProtocolName.display(manual.kind))
                // The nodes page's words for the same fact (手动添加 = in the library, 仅此配置 =
                // only in this profile's text); it said 手动添加 for a profile's own node.
                LabeledContent(L("来源"), value: manual.inLibrary ? L("手动添加") : L("仅此配置"))
            }
            if node == nil && manual == nil && test == nil && day.availability == nil {
                Text(L("节点不在当前节点库中")).foregroundStyle(DS.ink2)
            }
        } header: {
            // The node's one action beside its title, where it acts (a row of buttons
            // at the inspector's foot, far from what they act on).
            InspectorSectionHeader(title: Localization.isEnglish ? "Node" : "节点") {
                if isNode { Button(L("测试延迟")) { core.test(node: exit.node) }.disabled(!core.canTestNodes) }
            }
        }
    }

    /// The exit's group, from its facts (`PolicyGroupFacts`): its choice and its members read as
    /// on the policy page (the members by verdict are that page's own section).
    @ViewBuilder private func groupSection(_ group: PolicyGroup) -> some View {
        let facts = core.groupContext().facts(group)
        let hits = groupRules.filter { $0.policy == group.group }
        Section {
            LabeledContent(L("方式"), value: facts.kind)
            if facts.isSelectable && core.state == .running {
                let lookup = core.latencyLookup
                ThemePicker(title: L("当前"), label: true,
                            selection: Binding(get: { group.selected }, set: { core.select(group: group.group, option: $0) }),
                            choices: group.options.map { ThemeChoice(value: $0.name, title: PolicyGroupFacts.choice($0.name, lookup: lookup, labels: core.groupLabels)) },
                            placeholder: PolicyGroupFacts.choice(group.selected, lookup: lookup, labels: core.groupLabels))
            } else {
                LabeledContent(L("当前"), value: facts.current)
            }
            if let first = hits.first {
                LabeledContent(L("命中的规则")) {
                    let title = RuleReading(rule: first.matchKey, position: nil, guardTitles: RuleReading.guardTitles(core)).title
                    Text(verbatim: hits.count > 1 ? String(format: L("%@ 等 %lld 条"), title, hits.count) : title)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        } header: {
            InspectorSectionHeader(title: String(format: L("策略组 %@"), facts.title)) {
                Button(L("在策略页打开")) { pane = .policy }
            }
        }
        .task(id: group.group) {
            groupRules = (try? await core.loadedRulesAndGroups(path: core.configPath).rules) ?? []
        }
        PolicyGroupMembersSection(facts: facts)
    }

    @ViewBuilder private var appsSection: some View {
        // Every app that used the exit lately, by name (an app folded on the page too), from the
        // tracker the diagram is drawn from: the same rates, and a list that does not change with
        // what the page folds. By rate; the refused after, the idle last.
        let uses = model.uses[exit.id] ?? []
        let refused = model.flows.filter { $0.exit == exit.id && $0.blocked }.map(\.app).filter { app in !uses.contains { $0.app == app } }
        let sum = uses.reduce(UInt64(0)) { $0 &+ $1.rate }
        Section(L("经此出口的应用")) {
            if uses.isEmpty && refused.isEmpty { Text(L("暂无")).foregroundStyle(DS.ink2) }
            // In the tracker's steady order (by rate, with hysteresis).
            ForEach(uses, id: \.app) { use in
                LabeledContent {
                    Text(verbatim: use.rate == 0 ? L("无流量") : readingLine([flowReading(use.rateDown, use.rateUp),
                         sum > 0 ? DisplayFormat.percent(Double(use.rate) / Double(sum), rounding: .down) : nil]))
                        .monospacedDigit().foregroundStyle(use.rate == 0 ? DS.ink2 : DS.ink)
                } label: {
                    InspectorApp(id: use.app)
                }
            }
            ForEach(refused, id: \.self) { app in
                LabeledContent { Text(L("已拦截")).foregroundStyle(Verdict.problem.color) } label: { InspectorApp(id: app) }
            }
        }
    }

}
