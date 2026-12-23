import AppKit
import SwiftUI
import SluiceMenuKit

/// A subscription's details in the nodes page's inspector, laid out as the system's own detail
/// panes (Finder's Get Info, Settings' storage): who it is at the top, the plan as one reading and
/// a bar, the nodes by verdict, then the facts as labelled rows; the row in the table carries the
/// short line, this the whole of it.
struct SubscriptionInspector: View {
    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    let section: NodeTableSection
    let commands: CommandSet

    var body: some View {
        let status = section.status
        let health = SubscriptionHealth(status)
        let verdicts = NodeVerdicts(section.rows.map(\.latency))
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    NodeSourceIcon(section: section, header: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: privacy.subscriptionName(subscriptionNodeLabel(section.title), url: section.status?.url ?? "")).font(DS.display).foregroundStyle(DS.ink).lineLimit(1)
                        // The host masked while 订阅地址 is hidden, the eye beside it (`PrivacyDisplay`).
                        HStack(spacing: 4) {
                            Text(verbatim: status.map { L("订阅 · \(privacy.subscriptionHost($0.host))") } ?? L("订阅")).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                            if status != nil { PrivacyEyeButton(kind: .subscription).font(DS.footnote) }
                        }
                    }
                }
                .padding(.vertical, 4)
                // The verdict only when it asks for attention (a list stresses exceptions): a
                // failed update says why and what is still in use, as the conclusion does.
                if health.verdict == .attention || health.verdict == .problem {
                    let failure = core.subscriptionFailure(section.subscription ?? "")?.title
                    let count = status?.nodeCount ?? section.rows.count
                    Label {
                        Text(verbatim: failure.map { reason in
                            [reason, status?.lastFetchDate.flatMap { count == 0 ? nil : L("仍在用 \(DisplayFormat.date($0)) 获取的 \(DisplayFormat.count(count)) 个节点") }]
                                .compactMap { $0 }.joined(separator: L("，"))
                        } ?? health.word)
                        .fixedSize(horizontal: false, vertical: true)
                    } icon: { Image(systemName: Self.symbol(health.verdict)) }
                    .font(DS.bodyStrong).foregroundStyle(health.verdict.color)
                    .appHelp(status?.lastError ?? health.word)
                }
            }
            if let status, let used = status.used, let total = status.total, total > 0 {
                let fraction = min(1, Double(used) / Double(total))
                Section("流量") {
                    VStack(alignment: .leading, spacing: DS.inline) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(verbatim: DisplayFormat.bytes(unsigned: used)).font(DS.display).monospacedDigit().foregroundStyle(DS.ink)
                            Text(verbatim: L("共 \(DisplayFormat.bytes(unsigned: total))")).font(DS.body).foregroundStyle(DS.ink2)
                            Spacer()
                            Text(verbatim: L("剩余 \(status.remainingPercent)")).font(DS.body).monospacedDigit()
                                .foregroundStyle(SubscriptionHealth.isLow(remaining: 1 - fraction) ? Verdict.problem.color : DS.ink2)
                        }
                        QuotaBar(remaining: 1 - fraction, fillsUsed: true)
                    }
                    .padding(.vertical, 4)
                }
            }
            Section("节点") {
                LabeledContent("总数", value: L("\(DisplayFormat.count(status?.nodeCount ?? section.rows.count)) 个"))
                // Whether they answer, the status line's terms; only a timeout is marked.
                if verdicts.available > 0 { NodeCountRow(title: "可用", count: verdicts.available, verdict: nil) }
                if verdicts.failed > 0 { NodeCountRow(title: "失败", count: verdicts.failed, verdict: .problem) }
                if verdicts.untested > 0 { NodeCountRow(title: "未测试", count: verdicts.untested, verdict: nil) }
            }
            if let status, !status.skipped.isEmpty { SkippedNodesSection(status: status) }
            Section("订阅") {
                // A date that is close or past in its verdict's colour (the reading alone).
                if let date = status?.expiryDate {
                    LabeledContent("到期") {
                        Text(verbatim: DisplayFormat.date(date))
                            .foregroundStyle(SubscriptionHealth.expiry(date)?.color ?? DS.ink2)
                    }
                }
                LabeledContent("更新于", value: status?.lastFetchDate.map { DisplayFormat.moment($0) } ?? DisplayFormat.none)
            }
            Section {
                HStack {
                    if let edit = commands[.edit] {
                        Button(L("编辑…")) { edit.perform() }.disabled(!edit.enabled)
                    }
                    Spacer()
                    if let update = commands[.updateSubscription] {
                        Button(L(update.title ?? AppCommand.updateSubscription.title)) { update.perform() }.disabled(!update.enabled)
                    }
                }
            }
        }
        .formStyle(.cards)
    }

    static func symbol(_ verdict: Verdict) -> String {
        switch verdict {
        case .ok, .attention, .problem: verdict.mark
        case .neutral, .checking: "clock"
        }
    }
}

/// What the subscription holds that is not in the list, or not as written: nodes left out with the
/// reason, then options left off nodes in use. The names are in each line's help and in the copy.
struct SkippedNodesSection: View {
    let status: SubscriptionStatus

    var body: some View {
        let leftOut = status.leftOut
        let adjusted = SkippedNode.reasons(status.skipped.filter(\.kept))
        Section(L("未使用的内容")) {
            if !leftOut.isEmpty {
                LabeledContent("已跳过的节点", value: L("\(DisplayFormat.count(leftOut.count)) 个"))
                ForEach(SkippedNode.reasons(leftOut)) { line($0) }
            }
            if !adjusted.isEmpty {
                LabeledContent("已忽略的参数", value: L("\(DisplayFormat.count(adjusted.count)) 个"))
                    .appHelp(L("这些参数仅影响性能或不适用，节点可正常使用"))
                ForEach(adjusted) { line($0) }
            }
            Button(L("拷贝详情")) { copyText(status.skipped.map { "\($0.name): \($0.reason)" }.joined(separator: "\n")) }
                .appHelp(L("拷贝每个节点的名称和原因"))
        }
    }

    private func line(_ reason: SkippedNode.Reason) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: reason.text).font(DS.body).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: reason.names.joined(separator: L("、"))).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).truncationMode(.tail)
        }
        .appHelp(reason.names.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }
}

/// The window inspector's content on the nodes page, one view for as long as the page shows: a
/// subscription's details, a node's, several nodes' summary, or the empty view. It reads the
/// subscription, the nodes and their latencies from the core itself, so it stays current.
struct NodesInspectorPane: View {
    @Environment(Core.self) private var core
    let model: NodesInspection

    var body: some View {
        if let subscription = model.subscription, let commands = model.subscriptionCommands {
            let rows = core.catalogNodes.map(NodeRecord.init(subscription:)).filter { $0.source == subscription }.map { record in
                NodeRow(record: record, latency: latency(record), testing: core.isTesting(node: record.reference), region: "")
            }
            SubscriptionInspector(section: NodeTableSection(id: "sub:" + subscription, title: subscription, subscription: subscription,
                                                            status: core.subscriptions.first { $0.group == subscription }, rows: rows),
                                  commands: commands)
        } else if let node = model.node, let commands = model.nodeCommands?() {
            NodeInspector(node: node, latency: latency(node), commands: commands)
        } else if !model.nodes.isEmpty, let commands = model.nodeCommands?() {
            NodesSelectionInspector(nodes: model.nodes, latencies: model.nodes.map(latency), commands: commands)
        } else {
            NodesOverviewInspector(overview: model.overview) { model.open($0) }
        }
    }

    private func latency(_ record: NodeRecord) -> Int? { core.nodeLatency(record.reference) }
}

/// Several nodes selected, as Finder's Get Info sums up several items: how many, whether they
/// answer (the same terms as the status line), where they come from, and what can be done to
/// all of them at once.
struct NodesSelectionInspector: View {
    let nodes: [NodeRecord]
    let latencies: [Int?]
    let commands: CommandSet

    /// Each source and how many of the nodes come from it, most first.
    static func sources(_ nodes: [NodeRecord]) -> [(String, Int)] {
        var counts: [String: Int] = [:]
        for node in nodes { counts[NodeInspector.source(of: node), default: 0] += 1 }
        let pairs: [(String, Int)] = counts.map { ($0.key, $0.value) }
        return pairs.sorted { a, b in a.1 != b.1 ? a.1 > b.1 : a.0.localizedStandardCompare(b.0) == .orderedAscending }
    }

    var body: some View {
        let counts = NodeVerdicts(zip(nodes, latencies).filter { PolicyRows.isMeasurable($0.0.reference) }.map(\.1))
        let sources = Self.sources(nodes)
        Form {
            Section {
                Text(verbatim: Localization.count("已选择 %lld 个节点", nodes.count)).font(DS.display).foregroundStyle(DS.ink)
                    .padding(.vertical, 4)
            }
            Section("延迟") {
                if counts.available > 0 { NodeCountRow(title: "可用", count: counts.available, verdict: nil) }
                if counts.failed > 0 { NodeCountRow(title: "失败", count: counts.failed, verdict: .problem) }
                if counts.untested > 0 { NodeCountRow(title: "未测试", count: counts.untested, verdict: nil) }
            }
            Section("来源") {
                ForEach(sources, id: \.0) { source in
                    LabeledContent(source.0, value: L("\(DisplayFormat.count(source.1)) 个"))
                }
            }
            Section {
                HStack {
                    if let copy = commands[.copyName] { Button(L("拷贝名称")) { copy.perform() }.disabled(!copy.enabled) }
                    Spacer()
                    if let test = commands[.testLatency] { Button(L("测试延迟")) { test.perform() }.disabled(!test.enabled) }
                }
            }
        }
        .formStyle(.cards)
    }
}

/// A node's details in the window's inspector (the nodes page and the policy page's members), in
/// the same grouped layout as a subscription's: who it is; its latency now and hour by hour over
/// a day; the app's last test of it; how it connects; the policy groups it belongs to, each a
/// link to the policy page. Everything the details sheet had is here; the sheet is gone.
struct NodeInspector: View {
    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    @ObservedObject private var history = NodeTestHistory.shared
    let node: NodeRecord
    let latency: Int?
    let commands: CommandSet
    @State private var showingDays = false

    var body: some View {
        let reading = LatencyReading(milliseconds: latency, testing: core.isTesting(node: node.reference))
        let now = Date()
        // Until this node's two weeks are read, the day the table already has.
        let own = NodeDay(history.ledger, node: node.reference, now: now)
        let day = own.total.samples > 0 ? own : NodeDayHistory.shared.days[node.reference] ?? own
        let result = core.nodeTests[node.reference]
        Form {
            Section {} header: {
                InspectorTitle(title: NodeRow.parts(of: node.displayName).name,
                               detail: [NodeProtocolName.display(node.kind), Self.source(of: node)].joined(separator: " · "), flag: node.displayName)
                    .appHelp(node.displayName)
            }
            Section {
                HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
                    Text(verbatim: reading.text).font(DS.cardFigure).foregroundStyle(reading.state == .none ? DS.inkFaint : reading.verdict == .problem ? Verdict.problem.color : DS.ink)
                        .lineLimit(1).latencyRefreshing(reading).accessibilityLabel(reading.spoken)
                    Spacer(minLength: DS.inline)
                    if let mean = day.total.averageMs {
                        Text(verbatim: String(format: L("平均 %@"), DisplayFormat.latency(milliseconds: mean))).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
                    }
                }
                // A failed reading says only 失败; why is this row, right under it (6.4).
                NodeFailureReasonRow(reference: node.reference)
                NodeRoundTripReasonRow(reference: node.reference)
                // The last two weeks day by day, on a click of the hours (the pointer reads one hour).
                NodeHourlyBars(day: day, coreRunning: core.state == .running)
                    .contentShape(Rectangle())
                    .onTapGesture { showingDays = true }
                    .accessibilityAddTraits(.isButton)
                    .solidPopover(isPresented: $showingDays, arrowEdge: .leading) { NodeQualityDetail(node: node.reference, ledger: history.ledger) }
            }
            // The app's own last test of this node: when, the test's other two readings, where it
            // really went out and how the test site answered. The latency above is the round trip;
            // these are the time until the node took the request and until the first response.
            if let result {
                Section("最近测试") {
                    if let at = core.automaticMeasuredAt[node.reference], at > .distantPast {
                        LabeledContent("测试时间", value: DisplayFormat.moment(at))
                    }
                    if result.ok, let connect = result.connectMs {
                        LabeledContent("建连耗时", value: DisplayFormat.latency(milliseconds: Int(clamping: connect)))
                            .appHelp(L("从开始到节点接下请求：DNS、TCP 和与节点的握手。节点连目标那一段是否在内因协议而异，所以只显示、不用于比较"))
                    }
                    if result.ok, let first = result.firstResponseMs ?? result.latencyMs {
                        LabeledContent("首次响应", value: DisplayFormat.latency(milliseconds: first))
                            .appHelp(L("从开始到第一个请求的回应：含建连、测试地址的 TLS 握手和一次请求"))
                    }
                    if let outbound = result.outbound, outbound != node.reference, outbound != node.name { LabeledContent("实际出站") { OutboundTag(name: outbound) } }
                    if let status = result.status { LabeledContent("HTTP 状态", value: String(status)) }
                    // One line, cut at its start, never the middle: a middle cut (“https://www…/…”) read
                    // as a mask, and two lines let it wrap whole instead of cutting. The end says
                    // what is tested; the whole address is in the help.
                    if let url = result.testURL { LabeledContent("测试地址") { Text(verbatim: url).lineLimit(1).truncationMode(.head).appHelp(url) } }
                    // Why it did not answer is the 延迟 group's 原因 row (one fact once).
                }
            }
            Section("连接") {
                if let program = node.external {
                    LabeledContent("程序") { Text(verbatim: program.exec).lineLimit(2).truncationMode(.head).textSelection(.enabled) }
                    if !program.args.isEmpty { LabeledContent("参数") { Text(verbatim: program.args).font(DS.code).lineLimit(3).textSelection(.enabled) } }
                    LabeledContent("SOCKS5 端口", value: "127.0.0.1:\(program.port)")
                } else if !node.hops.isEmpty {
                    // A chain has no server of its own: the nodes it goes through.
                    LabeledContent("经过") { Text(verbatim: node.hops.joined(separator: " → ")).lineLimit(3).truncationMode(.tail) }
                } else if !node.endpoint.isEmpty {
                    // Masked while 节点服务器 is hidden; the eye beside it shows or hides it everywhere.
                    LabeledContent("服务器") {
                        HStack(spacing: 4) {
                            Text(verbatim: node.shownEndpoint(privacy)).font(DS.code).textSelection(.enabled).lineLimit(1).truncationMode(.head)
                            PrivacyEyeButton(kind: node.isSubscription ? .subscription : .server).font(DS.footnote)
                        }
                    }
                }
                LabeledContent("来源") { Text(verbatim: Self.source(of: node)) }
                    .appHelp(Self.ownership(of: node))
                if node.source == nil, !node.transport.isEmpty { LabeledContent("传输方式", value: node.transport) }
                if node.external != nil {
                    Text(core.networkExtensionUsed ? L("当前通过系统扩展接管网络，系统扩展无法启动程序；外部程序节点需使用辅助程序方式")
                         : L("使用此节点时 Sluice 启动程序，删除节点或 Sluice 退出时结束程序；程序输出记录在日志中"))
                        .font(DS.footnote).foregroundStyle(core.networkExtensionUsed ? Verdict.attention.color : DS.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            NodePolicyGroupsSection(reference: node.reference)
            if node.copyableEndpoint != nil || commands[.testLatency] != nil {
                Section {
                    HStack {
                        // Disabled with its note while 节点服务器 is hidden (`PrivacyCopyControl`).
                        if let endpoint = node.copyableEndpoint {
                            PrivacyCopyControl(kind: .server, value: endpoint) { Text(L("拷贝服务器")) }
                        }
                        Spacer()
                        if let test = commands[.testLatency] {
                            Button(L("测试延迟")) { test.perform() }.disabled(!test.enabled)
                        }
                    }
                }
            }
        }
        .formStyle(.cards)
        // The core's records for this node, again after each result the app sees.
        .task(id: "\(node.reference)\u{1F}\(core.latencyRevision)\u{1F}\(core.state == .running)") { await history.load(node.reference, core: core) }
    }

    /// "12 次": how many tests a figure rests on.
    static func tests(_ count: Int) -> String {
        count == 1 ? L("1 次") : L("\(DisplayFormat.count(count)) 次")
    }

    /// Where the node comes from: its subscription, the node library, a profile's own text.
    static func source(of node: NodeRecord) -> String {
        if let source = node.source { return subscriptionNodeLabel(source) }
        if node.isChain { return node.inLibrary ? L("链路") : L("仅此配置") }
        return node.inLibrary ? L("手动添加") : L("仅此配置")
    }

    /// What owning it means, on the source's hover (the details sheet's sentence).
    static func ownership(of node: NodeRecord) -> String {
        node.inLibrary ? L("节点库中的节点由所有配置共用，重命名和删除将同步到所有配置")
            : node.canDelete ? L("此配置自带的节点，升级迁移时将移入节点库")
            : String(format: L("此节点由订阅「%@」管理，随订阅自动更新"), subscriptionNodeLabel(node.source ?? ""))
    }
}

/// "所属策略组": the policy groups that list a node, each name a link that opens the policy page
/// with that group selected (`Core.reveal(policyGroup:)`), "当前" only where the group uses the
/// node now (the policy table's column word). One section for every inspector that shows a node.
struct NodePolicyGroupsSection: View {
    @Environment(Core.self) private var core
    let reference: String

    var body: some View {
        let groups = NodeUses.of(reference, in: core.strategyGroups)
        let labels = core.groupLabels
        Section("所属策略组") {
            if groups.isEmpty {
                Text(L("不属于任何策略组")).foregroundStyle(DS.ink2)
            }
            ForEach(groups, id: \.group) { use in
                LabeledContent {
                    if use.current {
                        Label { Text(L("正在使用")).foregroundStyle(DS.ink2) } icon: { Image(systemName: "checkmark").foregroundStyle(AccentRole.current.color).fontWeight(.semibold) }
                            .labelStyle(.titleAndIcon)
                    } else if core.groups.first(where: { $0.group == use.group })?.isSelectable == true {
                        // The row menu's 用于策略组, a click away.
                        Button(L("改用此节点")) { core.select(group: use.group, option: reference) }
                            .inlineLink().disabled(!core.canChangeRouting)
                    }
                } label: {
                    InspectorLink(title: labels[use.group] ?? subscriptionShortLabel(use.group), help: L("在策略页查看"), quiet: true) {
                        core.reveal(policyGroup: use.group)
                    }
                }
            }
        }
    }
}

/// A day of a node's tests, an hour a cell, oldest at the left (the quality ledger's hourly
/// record), every cell the same height: an hour whose tests answered is filled in the secondary
/// colour, an hour whose tests mostly failed in the verdict red, an hour without tests is an
/// outline only, so untested and answered never look alike. Only pass or fail is drawn, never a
/// value by height; system colours and the one verdict colour only.
struct NodeHourlyBars: View {
    let day: NodeDay
    var coreRunning = true
    @State private var pointed: Int?
    static let height: CGFloat = 22

    var body: some View {
        VStack(alignment: .leading, spacing: DS.inline) {
            HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
                Text(verbatim: pointed.map(Self.when) ?? L("24 小时可用率")).foregroundStyle(DS.ink)
                Spacer(minLength: DS.inline)
                Text(verbatim: pointed.map { Self.reading(day.hours[$0]) } ?? figure).monospacedDigit()
                    .foregroundStyle(pointed != nil || day.total.verdict == .ok || day.total.verdict == .neutral ? DS.ink2 : day.total.verdict.color)
            }
            .lineLimit(1)
            GeometryReader { geometry in
                HStack(spacing: 2) {
                    ForEach(day.hours.indices, id: \.self) { cell(day.hours[$0]).opacity(pointed == nil || pointed == $0 ? 1 : 0.4) }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase {
                        pointed = min(day.hours.count - 1, max(0, Int(point.x / (geometry.size.width + 2) * CGFloat(day.hours.count))))
                    } else { pointed = nil }
                }
            }
            .frame(height: Self.height)
            HStack {
                Text(L("24 小时前"))
                Spacer()
                Text(L("现在"))
            }
            .font(DS.footnote).foregroundStyle(DS.ink2)
        }
        .motion(DS.highlight, value: pointed)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("24 小时可用率"))
        .accessibilityValue(figure + L("，") + Self.words(day, coreRunning: coreRunning))
    }

    private var figure: String {
        guard let availability = day.total.availability else { return DisplayFormat.none }
        // Down, so a day with a failure never reads 100%; with how many tests it rests on.
        return DisplayFormat.percent(availability, rounding: .down) + L("，")
            + (day.total.failures == 0 ? NodeInspector.tests(day.total.samples) : String(format: L("失败 %@ 次"), DisplayFormat.count(day.total.failures)))
    }

    @ViewBuilder private func cell(_ hour: NodeQualityLedger.Summary) -> some View {
        let shape = RoundedRectangle(cornerRadius: 2.5, style: .continuous)
        shape.fill(hour.samples == 0 ? DS.barTrack : Self.failed(hour) ? Verdict.problem.fill : DS.okFill)
            .overlay(alignment: .bottom) {
                if hour.failures > 0, !Self.failed(hour) {
                    Rectangle().fill(Verdict.problem.fill)
                        .frame(height: max(5, Self.height * CGFloat(hour.failures) / CGFloat(max(1, hour.samples))))
                }
            }
            .clipShape(shape)
    }

    /// Every test of the hour failed.
    static func failed(_ hour: NodeQualityLedger.Summary) -> Bool { hour.samples > 0 && hour.failures == hour.samples }
    static func when(_ index: Int) -> String {
        let back = NodeDay.hours - 1 - index
        return back == 0 ? L("这一小时") : Localization.count("%lld 小时前", back)
    }
    static func reading(_ hour: NodeQualityLedger.Summary) -> String {
        if hour.samples == 0 { return L("没有测试") }
        let tests = hour.failures == 0 ? String(format: L("%@ 次都通过"), DisplayFormat.count(hour.samples))
            : String(format: L("%@ 次中失败 %@ 次"), DisplayFormat.count(hour.samples), DisplayFormat.count(hour.failures))
        return tests + (hour.averageMs.map { L("，") + DisplayFormat.latency(milliseconds: $0) } ?? "")
    }
    /// The day in words, for a help.
    static func words(_ day: NodeDay, coreRunning: Bool) -> String {
        guard day.total.samples > 0 else { return NodeTestHistory.noRecordHelp(coreRunning: coreRunning) }
        return String(format: L("近 24 小时测试 %@ 次，失败 %@ 次"), DisplayFormat.count(day.total.samples), DisplayFormat.count(day.total.failures))
    }
}
