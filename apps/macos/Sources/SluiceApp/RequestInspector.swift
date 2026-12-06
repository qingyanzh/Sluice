import AppKit
import SwiftUI

/// How one request was decided, link by link, from what the core recorded for it (the rule,
/// the policies by name, the outbound, the server it reached) and the groups as they are now.
/// The inspector only draws this (`docs/design-system.md` 4.8).
struct RequestDecision: Equatable {
    struct Group: Equatable {
        let name: String
        /// "select", "url-test"…; empty when the name is not a group now (a removed group).
        let type: String
        /// The hop the request took from this group.
        let took: String
        /// The group's choice now, when it differs from what the request took.
        let nowSelected: String?
        /// Members a manual group can switch to now.
        let choices: [String]
    }
    enum Ending: Equatable { case node(String), direct, reject }

    let ruleType: String
    let ruleValue: String
    let groups: [Group]
    let ending: Ending
    /// The address the connection reached: the node's server, or the target itself when direct.
    let server: String?
    let place: String?

    enum Verdict: Equatable { case refused, failed, httpError(Int), open, done }

    static func make(_ row: DashboardRequest, groups current: [PolicyGroup], httpStatus: Int? = nil, httpFailed: Bool = false) -> RequestDecision {
        let hops = expanded(row.hops.isEmpty ? DashboardRequest.hops([row.outbound]) : row.hops, groups: current)
        let outbound = hops.last ?? row.outbound
        var groups: [Group] = []
        for (index, name) in hops.dropLast().enumerated() {
            let group = current.first { $0.group == name }
            let took = hops[index + 1]
            let now = group.map(\.selected).flatMap { $0 == took || $0.isEmpty ? nil : $0 }
            groups.append(Group(name: name, type: group?.type ?? "", took: took, nowSelected: now,
                                choices: group?.isSelectable == true ? group!.options.map(\.name) : []))
        }
        let ending: Ending = outbound == "REJECT" || outbound.hasPrefix("REJECT") ? .reject : outbound == "DIRECT" ? .direct : .node(outbound)
        var place: String?
        if let code = row.country, code.count == 2 {
            let flag = code.uppercased().unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }.map(String.init).joined()
            let name = Locale(identifier: Localization.isEnglish ? "en" : "zh-Hans").localizedString(forRegionCode: code) ?? code
            place = "\(flag) \(name)" + (row.asn.map { " · AS\($0)" } ?? "")
        } else if let asn = row.asn { place = "AS\(asn)" }
        return RequestDecision(ruleType: row.ruleType, ruleValue: row.ruleValue, groups: groups, ending: ending,
                               server: ending == .reject ? nil : row.remote, place: place)
    }

    /// A recent request records only the rule's policy and the outbound. Where a group's current
    /// choice leads through nested groups to exactly that outbound, the groups in between are
    /// filled in; otherwise the chain stays as recorded (and the group shows what it picks now).
    static func expanded(_ hops: [String], groups: [PolicyGroup]) -> [String] {
        guard hops.count >= 2 else { return hops }
        var out = [hops[0]]
        for index in 1..<hops.count {
            let from = out.last!, to = hops[index]
            var walk: [String] = []
            var current = groups.first { $0.group == from }?.selected
            while let name = current, name != to, walk.count < 8, !walk.contains(name), let group = groups.first(where: { $0.group == name }) {
                walk.append(name)
                current = group.selected
            }
            if current == to { out += walk }
            out.append(to)
        }
        return out
    }

    static func verdict(_ row: DashboardRequest, httpStatus: Int?, httpFailed: Bool) -> Verdict {
        if row.outbound == "REJECT" || row.outbound.hasPrefix("REJECT") { return .refused }
        if httpFailed || row.notes.contains(where: { $0.tone == "fail" }) { return .failed }
        if let httpStatus, httpStatus >= 400 { return .httpError(httpStatus) }
        return row.open ? .open : .done
    }

    /// The rule as people read it: the final rule by name, others by their value.
    var ruleTitle: String {
        if ["FINAL", "MATCH"].contains(ruleType.uppercased()) { return L("最终规则") }
        return ruleValue.isEmpty ? ruleType : ruleValue
    }
    var ruleDetail: String? {
        if ["FINAL", "MATCH"].contains(ruleType.uppercased()) { return L("没有其他规则命中") }
        return ruleValue.isEmpty ? nil : ruleType
    }
}

/// The request page's inspector: what the request is, the decision chain that answers "how did it
/// go and where do I change it" (`docs/design-system.md` 1, 4.4), then its details.
struct RequestInspector: View {
    @Environment(\.pageActive) private var pageActive
    enum Tab: String, CaseIterable, Identifiable {
        case general, timing, http
        var id: Self { self }
        var title: String {
            switch self {
            case .general: "概要"
            case .timing: "处理过程"
            case .http: "HTTP"
            }
        }
    }

    @Environment(Core.self) private var core
    let row: DashboardRequest
    let active: Bool
    var filter: ((RequestIntent) -> Void)?
    @State private var tab: Tab
    @State private var exchange: HTTPExchange?
    @State private var exchangeError: String?
    /// What a replay answered.
    @State private var replayNote: String?

    init(row: DashboardRequest, active: Bool, filter: ((RequestIntent) -> Void)? = nil, initialTab: Tab = .general, initialExchange: HTTPExchange? = nil) {
        self.row = row; self.active = active; self.filter = filter
        _tab = State(initialValue: initialTab)
        _exchange = State(initialValue: initialExchange)
    }

    var body: some View {
        let facts = RequestFacts(dashboard: row)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(facts).padding(.bottom, 16)
                chain.padding(.bottom, 12)
                actions(facts).padding(.bottom, 16)
                Divider()
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases) { item in Text(L(item.title)).tag(item) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .tint(Color(nsColor: .controlColor))
                .padding(.vertical, 12)
                Group {
                    switch tab {
                    case .general: general(facts)
                    case .timing: timing
                    case .http: http
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: "\(row.id)|\(row.httpID ?? -1)|\(row.open)|\(pageActive)|\(core.controlGeneration)") {
            guard pageActive else { return }
            exchange = nil; exchangeError = nil
            guard let id = row.httpID else { return }
            await HTTPExchangeRefresh.run(fetch: { try await core.httpExchange(connection: id) },
                                          keepRefreshing: { row.open }, receive: { exchange = $0; exchangeError = nil },
                                          failed: { exchangeError = ($0 as? APIError)?.status == 404 ? L("内核已不再保留这个请求的 HTTP 详情") : $0.localizedDescription })
        }
        // The same two in the main menu's 请求 while this request is selected.
        .focusedSceneValue(\.exchangeCommands, exchangeCommands)
    }

    /// cURL and replay, when the core kept the request's HTTP content.
    private var exchangeCommands: CommandSet {
        var set = CommandSet()
        if let exchange, exchange.canReplay {
            set.set(.copyCurl) { copyText(exchange.curlCommand) }
            set.set(.replay) { Task { replayNote = await core.replay(exchange) } }
        }
        return set
    }

    // MARK: Header: what it is and how it ended

    private func header(_ facts: RequestFacts) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(nsImage: AppNames.icon(row.process)).resizable().interpolation(.high).frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                let parts = RequestFacts.split(row.target)
                (Text(parts.host).foregroundStyle(DS.ink) + Text(parts.port.map { ":\($0)" } ?? "").foregroundStyle(DS.ink3))
                    .font(DS.heading).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                verdictLine.padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
    }

    /// How it ended, with when and how long: one line, the colour only on the dot.
    private var verdictLine: some View {
        let verdict = RequestDecision.verdict(row, httpStatus: exchange?.status, httpFailed: exchange?.error != nil)
        let (text, tone): (String, Color?) = switch verdict {
        case .refused: (L("已拒绝"), DS.fail)
        case .failed: (L("失败"), DS.fail)
        case .httpError(let status): ("HTTP \(status)", DS.warn)
        case .open: (L("进行中"), nil)
        case .done: (L("已完成"), nil)
        }
        return HStack(spacing: 8) {
            if let tone { Circle().fill(tone).frame(width: 7, height: 7) }
            Text(verbatim: text).foregroundStyle(DS.ink)
            Text(verbatim: "·").foregroundStyle(DS.ink3)
            Text(verbatim: row.time).monospacedDigit()
            Text(verbatim: "·").foregroundStyle(DS.ink3)
            Text(verbatim: DashboardRequest.durationText(row.duration())).monospacedDigit()
        }
        .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
    }

    // MARK: The decision chain

    private var chain: some View {
        let decision = RequestDecision.make(row, groups: core.policyGroups)
        var steps: [RouteStep] = []
        steps.append(RouteStep(label: L("规则"), value: decision.ruleTitle, detail: decision.ruleDetail,
                               icon: "list.bullet.rectangle") {
            core.perform(.showRule(row.rule))
            AppWindows.showPane?(.rule)
        })
        for group in decision.groups {
            let kind = group.type.isEmpty ? L("已不在当前配置中") : L(GroupSection.kindLabel(group.type))
            let detail = group.nowSelected.map { String(format: L("%@ · 现在选 %@"), kind, subscriptionShortLabel($0)) } ?? kind
            var step = RouteStep(label: L("策略组"), value: subscriptionNodeLabel(group.name), detail: detail,
                                 icon: group.type.isEmpty ? "square.stack" : GroupSection.kindIcon(group.type),
                                 dimmed: group.type.isEmpty) { AppWindows.showPane?(.policy) }
            if !group.choices.isEmpty, core.state == .running {
                step.choices = group.choices
                step.chosen = group.nowSelected ?? group.took
                step.choiceLabel = subscriptionNodeLabel
                step.choose = { core.select(group: group.name, option: $0) }
            }
            steps.append(step)
        }
        switch decision.ending {
        case .node(let name):
            steps.append(RouteStep(label: L("节点"), value: subscriptionNodeLabel(name), icon: "server.rack") { AppWindows.showPane?(.nodes) })
        case .direct:
            steps.append(RouteStep(label: L("出站"), value: L("直接连接"), icon: "arrow.right"))
        case .reject:
            steps.append(RouteStep(label: L("出站"), value: L("拒绝"), detail: L("没有建立连接"), icon: "nosign"))
        }
        if decision.ending != .reject {
            steps.append(RouteStep(label: decision.ending == .direct ? L("目标服务器") : L("节点服务器"),
                                   value: decision.server ?? "—",
                                   detail: decision.server == nil ? (row.id.hasPrefix("active:") ? L("在“最近”里可看到") : nil) : decision.place,
                                   icon: "mappin.and.ellipse"))
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(L("决定链")).font(DS.bodyStrong).foregroundStyle(DS.ink)
            RouteChain(steps: steps).padding(.horizontal, -8)
        }
    }

    // MARK: Actions

    /// The fix first (a new rule), the rest in one menu, the same entries as the row's menu.
    private func actions(_ facts: RequestFacts) -> some View {
        let rules = RequestMenu.ruleEntries(for: facts, policies: core.requestRulePolicies, enabled: core.canChangeProfile)
        let canClose = core.state == .running
        var more = RequestMenu.entries(for: facts, policies: core.requestRulePolicies, canEditRules: core.canChangeProfile,
                                       canClose: canClose, filters: filter != nil, guards: core.guardMenuTargets)
        // The new-rule menu has its own button; the rule is the chain's first link.
        more.removeAll { entry in
            if case .submenu(AppCommand.newRuleFromRequest.title, _) = entry { return true }
            if case .action(AppCommand.showRule.title, _, _) = entry { return true }
            return false
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !rules.isEmpty {
                    Menu { RequestMenuItems(entries: rules) { core.perform($0) } } label: { Text(L(AppCommand.newRuleFromRequest.title)) }
                        .glassMenu().fixedSize()
                        .appHelp(L("用这个请求的域名、IP、端口或应用新建规则，排在规则开头"))
                }
                Menu {
                    RequestMenuItems(entries: collapsed(more)) { core.perform($0, filter: filter ?? { _ in }) }
                    ContextCommands([.separator, .command(.copyCurl), .command(.replay)], exchangeCommands)
                } label: { Image(systemName: "ellipsis") }
                    .roundMenu().actionHelp("更多", detail: "复制、筛选、路由追踪、解密与出口守护")
                Spacer(minLength: 0)
            }
            if let replayNote { Text(replayNote).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2) }
        }
    }

    /// No separator at either end or twice in a row.
    private func collapsed(_ entries: [RequestMenuEntry]) -> [RequestMenuEntry] {
        var out: [RequestMenuEntry] = []
        for entry in entries {
            if entry == .separator, out.isEmpty || out.last == .separator { continue }
            out.append(entry)
        }
        if out.last == .separator { out.removeLast() }
        return out
    }

    // MARK: General

    private func general(_ facts: RequestFacts) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            section("连接") { fields {
                field("目标") { Text(row.target).font(DS.code) }
                if let url = row.url ?? exchange.map({ _ in row.displayURL }) { field("URL") { URLText(text: url).lineLimit(4) } }
                field("协议") { Text(row.network.uppercased()) }
                if row.httpID != nil {
                    field("HTTP") { HStack(spacing: 8) { Text(exchange?.method ?? "…"); httpStatus; Text(exchange?.durationMs.map { "\($0) ms" } ?? "").foregroundStyle(DS.ink2) } }
                }
            } }
            Divider()
            section("来源") { fields {
                field("应用") { Text(verbatim: facts.applicationName) }
                field("进程") { Text((row.process?.split(separator: "/").last.map(String.init) ?? "—") + (row.pid.map { " · PID \($0)" } ?? "")).monospacedDigit() }
                if let path = row.processPath { field("路径") { Text(path).font(DS.code).foregroundStyle(DS.ink2) } }
                field("本机") { Text(row.source).font(DS.code) }
            } }
            Divider()
            section("流量") { fields {
                field("上传") { Text(DashboardRequest.bytesText(row.up, of: row)).monospacedDigit() }
                field("下载") { Text(DashboardRequest.bytesText(row.down, of: row)).monospacedDigit() }
                field("峰值") { Text(peakText).monospacedDigit() }
                if row.open {
                    field("当前") { Text("↑ \(formatBytes(Double(row.rateUp)))/s · ↓ \(formatBytes(Double(row.rateDown)))/s").monospacedDigit() }
                }
                field("开始") { Text(startText).monospacedDigit() }
                field("时长") { Text(DashboardRequest.durationText(row.duration())).monospacedDigit() }
            } }
        }
    }

    private var peakText: String {
        guard row.peakUp > 0 || row.peakDown > 0 else { return "—" }
        return "↑ \(formatBytes(Double(row.peakUp)))/s · ↓ \(formatBytes(Double(row.peakDown)))/s"
    }

    @ViewBuilder private var httpStatus: some View {
        if let status = exchange?.status {
            // Only failures take a colour; success is the normal case.
            Text("\(status)").monospacedDigit().foregroundStyle(status >= 400 ? DS.fail : DS.ink)
        } else if exchange?.error != nil {
            Text(L("失败")).foregroundStyle(DS.fail)
        } else { Text(verbatim: "—") }
    }

    /// A titled group on the page itself: a small title, then its rows (no well, `design-system.md` 4.7).
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L(title)).font(DS.bodyStrong).foregroundStyle(DS.ink).padding(.bottom, 4)
            content()
        }
    }

    /// Name and value rows as Finder's Get Info lays them out: names right-aligned in a column
    /// as wide as the longest, values left-aligned on the same baseline (design-system.md 6.6, 6.7).
    private func fields<Content: View>(@ViewBuilder _ rows: () -> Content) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DS.gap, verticalSpacing: DS.inline) { rows() }
    }

    private func field<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        GridRow {
            Text(L(label)).font(DS.body).foregroundStyle(DS.ink2).gridColumnAlignment(.trailing)
            value().font(DS.body).foregroundStyle(DS.ink).textSelection(.enabled)
                .lineLimit(4).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var startText: String {
        guard row.startMs > 0 else { return row.time }
        return Date(timeIntervalSince1970: Double(row.startMs) / 1000).formatted(date: .abbreviated, time: .standard)
    }

    // MARK: Timing and notes

    private var timing: some View {
        let steps: [(String, Int?)] = [("规则匹配（含 DNS）", row.ruleMs), ("建立连接（含握手）", row.connectMs), ("等待 HTTP 响应", exchange?.durationMs)]
        let longest = max(1, steps.compactMap(\.1).max() ?? 1)
        return VStack(alignment: .leading, spacing: 16) {
            section("耗时") {
                fields { field("总计") { Text(DashboardRequest.durationText(row.duration())).monospacedDigit() } }
                ForEach(steps.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(L(steps[i].0)).font(DS.body).foregroundStyle(DS.ink2)
                            Spacer()
                            Text(steps[i].1.map { "\($0) ms" } ?? "—").font(DS.body).monospacedDigit()
                        }
                        GeometryReader { g in
                            Capsule().fill(DS.hairline)
                                .overlay(alignment: .leading) {
                                    if let ms = steps[i].1 {
                                        Capsule().fill(DS.ink3)
                                            .frame(width: max(4, g.size.width * CGFloat(ms) / CGFloat(longest)))
                                    }
                                }
                        }.frame(height: 4)
                    }
                    .padding(.vertical, 4)
                }
            }
            Divider()
            section("备注") {
                if row.notes.isEmpty {
                    Text(L(row.id.hasPrefix("active:") ? "活动连接只显示流量，切到“最近请求”可看到这条连接的处理过程" : "这个内核没有记录处理过程"))
                        .font(DS.body).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(row.notes.indices, id: \.self) { i in
                    let note = row.notes[i]
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(note.tone == "fail" ? DS.fail : note.tone == "warn" ? DS.warn : DS.ok).frame(width: 7, height: 7)
                        Text(note.text).font(DS.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
                if let exchange { ScriptExecutionDetails(runs: exchange.scripts) }
                if let error = exchange?.error {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(DS.fail).frame(width: 7, height: 7)
                        Text(String(format: L("HTTP 请求失败：%@"), error)).font(DS.body).textSelection(.enabled)
                    }
                }
            }
        }
    }

    // MARK: HTTP

    @ViewBuilder private var http: some View {
        if row.httpID == nil {
            Text(L("只有明文 HTTP 或经 MITM 解密的请求才有 HTTP 详情"))
                .font(DS.body).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
        } else if let exchange {
            VStack(alignment: .leading, spacing: 16) {
                section("请求头") { headers(exchange.requestHeaders) }
                Divider()
                section("响应头") { headers(exchange.responseHeaders) }
                Divider()
                section("请求正文") { bodyView(exchange.requestBody, exchange: exchange) }
                Divider()
                section("响应正文") { bodyView(exchange.responseBody, exchange: exchange) }
            }
        } else { pending }
    }

    @ViewBuilder private func headers(_ list: [HTTPExchange.Header]?) -> some View {
        let list = list ?? []
        if list.isEmpty { Text(L("无")).font(DS.body).foregroundStyle(DS.ink3) }
        else {
            ForEach(list) { header in
                VStack(alignment: .leading, spacing: 2) {
                    Text(header.name).font(DS.code).foregroundStyle(DS.ink2)
                    Text(header.value).font(DS.code).foregroundStyle(DS.ink).fixedSize(horizontal: false, vertical: true)
                }
                .textSelection(.enabled).padding(.vertical, 4)
            }
            Button(L("拷贝全部")) { copyText(list.map { "\($0.name): \($0.value)" }.joined(separator: "\n")) }
                .inlineLink().padding(.top, 4)
        }
    }

    @ViewBuilder private func bodyView(_ body: HTTPExchange.Body?, exchange: HTTPExchange) -> some View {
        if let body, !body.isEmpty {
            if let text = body.displayText {
                Text(text).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                    .lineLimit(40).frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Button(L("拷贝正文")) { copyText(text) }.inlineLink()
                    if exchange.canReplay { Button(L("拷贝为 cURL")) { copyText(exchange.curlCommand) }.inlineLink() }
                }.font(DS.footnote).padding(.top, 4)
            } else {
                Text(body.isOpaque ? String(format: L("以 %@ 压缩，内核不解码这种格式"), body.encoding ?? "") : L("不是文本内容，无法显示"))
                    .font(DS.body).foregroundStyle(DS.ink3)
            }
            Text(String(format: L("正文共 %@"), formatBytes(Double(body.size))) + (body.truncated ? L("，只记录了开头 32 KB") : ""))
                .font(DS.footnote).foregroundStyle(DS.ink3)
        } else {
            Text(L("没有正文")).font(DS.body).foregroundStyle(DS.ink3)
        }
    }

    @ViewBuilder private var pending: some View {
        if let exchangeError { Text(exchangeError).font(DS.body).foregroundStyle(DS.ink3) }
        else { ProgressView().controlSize(.small) }
    }
}
