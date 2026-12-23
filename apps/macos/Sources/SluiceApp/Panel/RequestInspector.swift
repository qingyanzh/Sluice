import AppKit
import SluiceMenuKit
import SwiftUI

/// How one request was decided, link by link, from what the core recorded for it (the rule,
/// the policies by name, the outbound, the server it reached) and the groups as they are now.
/// The inspector only draws this.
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
    enum Ending: Equatable {
        case node(String), direct, reject
        /// Answered on this Mac, by a rewrite or a local file.
        case local
        /// Something was connected to: a node's server or the target.
        var connects: Bool { self != .reject && self != .local }
    }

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
        let ending: Ending = Outbound.isReject(outbound) ? .reject : Outbound.isDirect(outbound) ? .direct
            : outbound == Outbound.localAnswer ? .local : .node(outbound)
        var place: String?
        if let code = row.country, code.count == 2 {
            let flag = code.uppercased().unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }.map(String.init).joined()
            let name = Locale(identifier: Localization.isEnglish ? "en" : "zh-Hans").localizedString(forRegionCode: code) ?? code
            place = "\(flag) \(name)" + (row.asn.map { " · AS\($0)" } ?? "")
        } else if let asn = row.asn { place = "AS\(asn)" }
        return RequestDecision(ruleType: row.ruleType, ruleValue: row.ruleValue, groups: groups, ending: ending,
                               server: ending.connects ? row.remote : nil, place: place)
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
        if Outbound.isReject(row.outbound) { return .refused }
        // The core's classification when it gives one (K4), else the notes (`ConnectionOutcome`): a
        // retried success is no failure, here, in 仅显示失败 and in the status band alike.
        if httpFailed || ConnectionOutcome.failed(classified: row.classifiesFailures, failure: row.failure, notes: row.notes) { return .failed }
        if let httpStatus, httpStatus >= 400 { return .httpError(httpStatus) }
        return row.open ? .open : .done
    }

}

/// A matched rule as people read it: what it matches first, then
/// where it sits, and the raw rule text last (the link's help). The core reports a rule by its
/// text, "GEOIP-DAT,https://…/geoip.dat|CN"; this reads it as "GEOIP CN" with "规则集 geoip.dat ·
/// 第 1 条" under it.
struct RuleReading: Equatable {
    /// What it matches: "GEOIP CN", "chatgpt.com", "规则集 Apple.list", "最终规则".
    let title: String
    /// Its kind and place: "域名后缀 · 第 4 条", "规则集 geoip.dat · 第 1 条".
    let detail: String?
    /// The rule as the core reported it.
    let raw: String
    /// The rule's type keyword where the title is only its value (“DOMAIN-SUFFIX” beside
    /// “chatgpt.com”), as the rules page's type column writes it; nil where the title
    /// already says what it is (“GEOIP CN”, “规则集 geoip.dat”, “最终规则”).
    let tag: String?
    /// Where the rule lives: the profile's [Rule] list, or the core's own routing that no profile
    /// line holds (the egress guard's `GUARD,<service>`). Only a profile rule can be missing from
    /// the profile (a guarded app's rule read “已不在当前配置中”).
    /// Or neither: a rewrite answered the request here, before any rule (`answered`).
    enum Origin: Equatable { case profile, guarded(String), answered }
    let origin: Origin
    /// Whether the profile's rule list should hold it (the final rule is always there, as its
    /// last line or the core's default).
    var inProfileList: Bool { origin == .profile && !["FINAL", "MATCH"].contains((raw.split(separator: ",").first.map(String.init) ?? raw).uppercased()) }

    /// `position` is the rule's place in the profile's list (1-based), nil when the list is not
    /// at hand; `missing` when the list was read and the rule is not in it any more.
    /// `guardTitles`: the guard page's name for each guarded service (`GUARD,<service>`).
    init(rule: String, position: Int?, guardTitles: [String: String] = [:]) {
        raw = rule
        let parts = rule.split(separator: ",", maxSplits: 1).map(String.init)
        let type = (parts.first ?? rule).uppercased()
        let value = parts.count > 1 ? parts[1] : ""
        // Kept on one line (“第 7 条” never splits): the chain wraps between parts only.
        let place = position.map { unbroken(String(format: L("第 %@ 条"), DisplayFormat.count($0))) }
        origin = Self.origin(of: rule)
        tag = Self.titleIsValue(type) && !value.isEmpty ? type : nil
        func joined(_ items: String?...) -> String? {
            let kept = items.compactMap { $0 }.filter { !$0.isEmpty }
            return kept.isEmpty ? nil : kept.joined(separator: " · ")
        }
        switch type {
        case "GUARD":
            // The egress guard's own routing for a guarded service, ahead of every profile rule.
            title = String(format: L("出口守护 · %@"), guardTitles[value] ?? value)
            detail = L("经守护的出口连接，先于配置中的规则")
        case _ where origin == .answered:
            title = RewriteEntry.Kind(rawValue: rule)?.title ?? rule
            detail = L("在这台 Mac 上应答，未经过规则")
        case "FINAL", "MATCH":
            title = L("最终规则"); detail = joined(L("无其他规则命中"), place)
        case "GEOIP-DAT":
            // "<source>|<country>": the database is a rule set; the country is what matched.
            let (source, tag) = Self.splitOption(value)
            title = "GEOIP " + (tag ?? "").uppercased()
            detail = joined(L("规则集") + " " + Self.fileName(source), place)
        case "RULE-SET", "DOMAIN-SET", "CIDR-SET", "SRS-SET", "MRS-SET":
            // "<source>|<download via>": the set by its file name.
            let (source, _) = Self.splitOption(value)
            title = (RuleKind.kind(type)?.localizedTitle ?? L("规则集")) + " " + Self.fileName(source)
            detail = joined(type == "RULE-SET" ? nil : type, place)
        case "GEOIP", "SRC-GEOIP", "GEOSITE", "IP-ASN":
            // The keyword names the database the value is looked up in: "GEOIP CN", "GEOSITE cn".
            title = "\(type) \(RuleCell.displayValue(type: type, value: value))"
            detail = joined(RuleKind.kind(type).map(\.localizedTitle), place)
        case "AND", "OR", "NOT":
            title = (RuleKind.kind(type)?.localizedTitle ?? type); detail = joined(type, place)
        default:
            title = value.isEmpty ? type : RuleCell.displayValue(type: type, value: value)
            detail = joined(RuleKind.kind(type).map(\.localizedTitle) ?? type, place)
        }
    }

    /// The types whose title is the bare value (the `default` reading above).
    private static func titleIsValue(_ type: String) -> Bool {
        !["GUARD", "FINAL", "MATCH", "GEOIP-DAT", "RULE-SET", "DOMAIN-SET", "CIDR-SET", "SRS-SET", "MRS-SET",
          "GEOIP", "SRC-GEOIP", "GEOSITE", "IP-ASN", "AND", "OR", "NOT"].contains(type)
    }

    /// Where a rule the core reported lives (`Origin`), without reading it for people.
    static func origin(of rule: String) -> Origin {
        if RewriteEntry.Kind(rawValue: rule) != nil { return .answered }
        let parts = rule.split(separator: ",", maxSplits: 1).map(String.init)
        return (parts.first ?? "").uppercased() == "GUARD" ? .guarded(parts.count > 1 ? parts[1] : "") : .profile
    }

    /// The guard page's name for each guarded service, for `init(guardTitles:)`.
    @MainActor static func guardTitles(_ core: Core) -> [String: String] {
        Dictionary(core.guardSettings.entries.map { ($0.name, L($0.title)) }, uniquingKeysWith: { a, _ in a })
    }

    /// "a|b" into "a" and "b"; a value without "|" has no option.
    static func splitOption(_ value: String) -> (String, String?) {
        guard let bar = value.lastIndex(of: "|") else { return (value, nil) }
        return (String(value[..<bar]), String(value[value.index(after: bar)...]))
    }

    /// A set's file name: the last part of its URL or path, decoded; a named set as it is.
    static func fileName(_ source: String) -> String {
        let trimmed = source.trimmingCharacters(in: .whitespaces)
        let path = URL(string: trimmed)?.path(percentEncoded: false) ?? trimmed
        let last = path.split(separator: "/").last.map(String.init) ?? trimmed
        return last.isEmpty ? trimmed : last
    }

    /// The rule's place in `rules` (the rule page's list), nil when it is not there.
    static func position(of rule: String, in rules: [RuleRow]) -> Int? {
        rules.firstIndex { RuleView.decided(reported: rule, key: $0.matchKey) }.map { $0 + 1 }
    }
}

/// A sheet opened from a request, with all it shows and changes taken when it is opened: the request
/// ends, rolls out or is filtered away under it, or the core starts again, and what was typed stays.
struct RequestSheet: Identifiable {
    enum Content { case edit(RequestDraft), compare(HTTPExchange, HTTPExchange), rewrite(RewriteEdit) }
    let id = UUID()
    let content: Content
    static func edit(_ draft: RequestDraft) -> Self { .init(content: .edit(draft)) }
    static func compare(_ first: HTTPExchange, _ second: HTTPExchange) -> Self { .init(content: .compare(first, second)) }
    static func rewrite(_ edit: RewriteEdit) -> Self { .init(content: .rewrite(edit)) }
}

/// Where those sheets hang: on the request view, which stays while the panel is open. The inspector's
/// content is made anew for every row.
struct RequestSheets: ViewModifier {
    @Bindable var model: RequestInspection
    func body(content: Content) -> some View {
        content.sheet(item: $model.sheet) { sheet in
            switch sheet.content {
            case .edit(let draft): EditRequestSheet(draft: draft)
            case .compare(let first, let second): ExchangeDiffSheet(first: first, second: second)
            case .rewrite(let edit): RewriteEditorSheet(edit: edit)
            }
        }
    }
}

/// How long a request has taken, counted on by itself while it is open: its record changes only as
/// it moves data, so an idle connection's time stood still.
struct RequestDuration<Content: View>: View {
    let row: DashboardRequest
    var held = false
    @ViewBuilder let content: (String) -> Content
    @Environment(\.pageActive) private var pageActive
    private var now: Content { content(DashboardRequest.durationText(row.duration())) }
    var body: some View {
        if row.open, !held, pageActive {
            // From its start, so it turns with its own seconds and an update does not restart it.
            TimelineView(.periodic(from: Date(timeIntervalSince1970: Double(row.startMs) / 1000), by: 1)) { _ in now }
        } else { now }
    }
}

/// The request page's inspector: what the request is, the decision chain that answers "how did it
/// go and where do I change it", then its details.
struct RequestInspector: View {
    @Environment(\.pageActive) private var pageActive
    enum Tab: String, CaseIterable, Identifiable {
        case general, timing
        var id: Self { self }
        var title: String {
            switch self {
            case .general: "概要"
            case .timing: "处理过程"
            }
        }
    }

    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    let row: DashboardRequest
    let active: Bool
    /// The list is paused: what it shows stands still.
    let held: Bool
    var filter: ((RequestIntent) -> Void)?
    /// Opens a sheet over the request view, which outlives the row it was opened from.
    let present: (RequestSheet) -> Void
    @State private var tab: Tab
    @State private var exchange: HTTPExchange?
    /// What a replay answered.
    @State private var replayNote: String?
    /// The profile's rules, to place the matched rule (nil until read, or when they cannot be).
    @State private var profileRules: [RuleRow]?

    init(row: DashboardRequest, active: Bool, held: Bool = false, filter: ((RequestIntent) -> Void)? = nil, initialTab: Tab = .general, initialExchange: HTTPExchange? = nil,
         present: @escaping (RequestSheet) -> Void = { _ in }) {
        self.row = row; self.active = active; self.held = held; self.filter = filter; self.present = present
        _tab = State(initialValue: initialTab)
        _exchange = State(initialValue: initialExchange)
    }

    var body: some View {
        let facts = RequestFacts(dashboard: row)
        // The inspectors' cards (`CardFormStyle`), as a node's, a rule's and a guarded service's.
        Form {
            Section { header(facts) }
            Section { chain; actions(facts) }
            Section {} footer: {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases) { item in Text(L(item.title)).tag(item) }
                }
                .pickerStyle(.segmented).labelsHidden().neutralSegments().flexibleWidth()
            }
            switch tab {
            case .general: general(facts)
            case .timing: timing
            }
        }
        .formStyle(.cards)
        .task(id: "\(row.id)|\(row.httpID ?? -1)|\(row.open)|\(pageActive)|\(core.controlGeneration)") {
            guard pageActive else { return }
            exchange = nil
            guard let id = row.httpID else { return }
            await HTTPExchangeRefresh.run(fetch: { try await core.httpExchange(connection: id) },
                                          keepRefreshing: { row.open }, receive: { if exchange != $0 { exchange = $0 } },
                                          failed: { _ in exchange = nil })
        }
        .task(id: "\(core.configPath)|\(core.configRevision)|\(core.reloading)") {
            guard !core.reloading else { return }
            let path = core.configPath
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            profileRules = try? await core.browserRules(path: path, text: text)
        }
        // The same in the main menu's 请求 while this request is selected.
        .focusedSceneValue(\.exchangeCommands, exchangeCommands)
    }

    /// cURL and replay, when the core kept the request's HTTP content.
    private var exchangeCommands: CommandSet {
        var set = CommandSet()
        if let exchange, exchange.canReplay {
            set.set(.copyCurl) { copyText(exchange.curlCommand) }
            set.set(.replay) { Task { replayNote = await core.replay(exchange) } }
        }
        if let exchange {
            set.set(.editRequest) { present(.edit(RequestDraft(exchange))) }
            let editable = core.canChangeProfile
            set.set(.mapLocal, enabled: editable) { present(.rewrite(.mapLocal(exchange, snapshot: core.readConfig(), path: core.configPath))) }
            set.set(.mapRemote, enabled: editable) { present(.rewrite(.mapRemote(exchange, snapshot: core.readConfig(), path: core.configPath))) }
            set.set(.requestScript, enabled: editable) { core.newScript(from: exchange, kind: .httpRequest) }
            set.set(.responseScript, enabled: editable && exchange.status != nil) { core.newScript(from: exchange, kind: .httpResponse) }
            set.set(.compareBase, checked: core.compareBase == exchange) { core.compareBase = exchange }
            set.set(.compare, enabled: core.compareBase != nil && core.compareBase != exchange) { if let base = core.compareBase { present(.compare(base, exchange)) } }
        }
        return set
    }

    // MARK: Header: what it is and how it ended

    private func header(_ facts: RequestFacts) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(nsImage: AppNames.icon(row.process)).resizable().interpolation(.high).frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                let parts = RequestFacts.split(row.target)
                Text("\(Text(parts.host).foregroundStyle(DS.ink))\(Text(parts.port.map { ":\($0)" } ?? "").foregroundStyle(DS.ink2))" as LocalizedStringKey)
                    .font(DS.heading).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                verdictLine.padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
    }

    /// How it ended, with when and how long: one line, the colour only on the dot.
    private var verdictLine: some View {
        let verdict = RequestDecision.verdict(row, httpStatus: exchange?.status, httpFailed: exchange?.error != nil)
        // Refused is the policy's action, not a failure: no dot.
        let (text, tone): (String, Verdict?) = switch verdict {
        case .refused: (L("已拒绝"), nil)
        // Why, by the core's code and stage (K4); a core older than K4 says only that it failed.
        case .failed: (row.failure.map { NetworkVerdictPresentation.connectionFailureText($0, viaNode: !Outbound.isDirect(row.outbound)) } ?? L("连接失败"), .problem)
        case .httpError(let status): ("HTTP \(status)", .attention)
        case .open: (L("正在进行"), nil)
        case .done: (L("已完成"), nil)
        }
        // One text, so a narrow inspector wraps it after a whole part instead of cutting each part.
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let tone { Circle().fill(tone.fill).frame(width: 7, height: 7).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 } }
            RequestDuration(row: row, held: held) { duration in
                Text("\(Text(verbatim: text).foregroundStyle(DS.ink)) · \(Text(verbatim: row.time).monospacedDigit()) · \(Text(verbatim: duration).monospacedDigit())" as LocalizedStringKey)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2)
    }

    // MARK: The decision chain

    private var chain: some View {
        let decision = RequestDecision.make(row, groups: core.policyGroups)
        var steps: [RouteStep] = []
        // The rule: what it matches, then its kind and place; the raw text in the help. A rule
        // the profile no longer has is a state to notice, not a footnote (attention).
        let position = profileRules.flatMap { RuleReading.position(of: row.rule, in: $0) }
        let reading = RuleReading(rule: row.rule, position: position, guardTitles: RuleReading.guardTitles(core))
        // Only a rule the profile should hold can be gone from it (`RuleReading.inProfileList`).
        let ruleGone = profileRules != nil && position == nil && reading.inProfileList
        var rule = RouteStep(label: L("规则"), value: reading.title, detail: ruleGone ? L("已不在当前配置中") : reading.detail,
                             icon: reading.origin == .profile ? "list.bullet.rectangle" : reading.origin == .answered ? Pane.rewrite.icon : "checkmark.shield") {
            // `.showRule` takes a guard's rule to the egress guard page, the rest to the rules page.
            core.perform(.showRule(row.rule))
        }
        rule.help = reading.raw
        if ruleGone { rule.verdict = .attention }
        steps.append(rule)
        let context = core.groupContext()
        for group in decision.groups {
            // The group as the policy page reads it (`PolicyGroupFacts`); a group the profile no
            // longer has has no facts.
            let facts = core.policyGroups.first { $0.group == group.name }.map(context.facts)
            let gone = facts == nil
            let kind = facts?.kind ?? L("已不在当前配置中")
            let detail = facts.flatMap { facts in group.nowSelected.map { _ in String(format: L("%@ · 当前选择 %@"), kind, facts.current) } } ?? kind
            // The group's name as the policy page and the activity page write it (`facts.title`).
            var step = RouteStep(label: L("策略组"), value: facts?.title ?? subscriptionShortLabel(group.name), detail: detail,
                                 icon: gone ? Symbols.group : PolicyGroupKind.icon(group.type)) { AppWindows.showPane?(.policy) }
            // A group the profile no longer has: noticed, not greyed out (attention).
            if gone { step.verdict = .attention }
            if !group.choices.isEmpty, core.state == .running {
                step.choices = group.choices
                step.chosen = group.nowSelected ?? group.took
                let labels = core.groupLabels
                step.choiceLabel = { PolicyGroupFacts.optionLabel($0, labels: labels) }
                step.choose = { core.select(group: group.name, option: $0) }
            }
            steps.append(step)
        }
        switch decision.ending {
        case .node(let name):
            steps.append(RouteStep(label: L("节点"), value: subscriptionNodeLabel(name), icon: Symbols.node) { AppWindows.showPane?(.nodes) })
        case .direct:
            steps.append(RouteStep(label: L("出站"), value: Outbound.title(Outbound.direct), icon: Symbols.direct))
        case .local:
            steps.append(RouteStep(label: L("出站"), value: Outbound.title(Outbound.localAnswer), detail: L("未建立连接"), icon: Pane.rewrite.icon))
        case .reject:
            // Refused by a guard: its reason (the core notes it on the request), not just the fact.
            let refusal = row.notes.first { $0.kind == "guard" && $0.node == nil }
            var step = RouteStep(label: L("出站"), value: Outbound.title(Outbound.reject), detail: refusal?.text ?? L("未建立连接"), icon: "nosign")
            // The core's own words in full on hover; the line itself is classified and two lines at most.
            step.help = refusal?.detail
            if refusal != nil { step.verdict = .problem }
            steps.append(step)
        }
        if decision.ending.connects {
            steps.append(RouteStep(label: decision.ending == .direct ? L("目标服务器") : L("节点服务器"),
                                   // A node's server masked while 节点服务器 is hidden; the direct target is the request's own.
                                   value: decision.server.map { decision.ending == .direct ? $0 : privacy.server($0) } ?? "—",
                                   detail: decision.server == nil ? (row.id.hasPrefix("active:") ? L("可在“最近”中查看") : nil) : decision.place,
                                   icon: "mappin.and.ellipse"))
        }
        return VStack(alignment: .leading, spacing: 8) {
            // The chain ends at the node's server: its eye beside the title (`PrivacyDisplay`).
            HStack(spacing: DS.inline) {
                Text(L("决定链")).font(DS.bodyStrong).foregroundStyle(DS.ink)
                Spacer(minLength: DS.inline)
                if decision.ending != .direct && decision.ending.connects { PrivacyEyeButton(kind: .server) }
            }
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
                        .appHelp(L("以此请求的域名、IP、端口或应用新建规则，添加到规则开头"))
                }
                Menu {
                    RequestMenuItems(entries: collapsed(more)) { core.perform($0, filter: filter ?? { _ in }) }
                    ContextCommands([.separator, .command(.copyCurl), .command(.replay), .command(.editRequest), .separator, .command(.compareBase), .command(.compare), .separator, .command(.mapLocal), .command(.mapRemote), .command(.requestScript), .command(.responseScript)], exchangeCommands)
                } label: { Image(systemName: "ellipsis") }
                    .roundMenu().actionHelp("更多", detail: "拷贝、筛选、路由追踪、解密与出口守护")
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
        Group {
            section("连接") { fields {
                field("目标") { Text(row.target).font(DS.code) }
                if let url = row.url ?? exchange.map({ _ in row.displayURL }) { field("URL") { URLText(text: url).lineLimit(4) } }
                field("协议") { Text(row.network.uppercased()) }
                if row.httpID != nil {
                    field("HTTP") { HStack(spacing: 8) { Text(exchange?.method ?? "…"); httpStatus; Text(exchange?.durationMs.map { DisplayFormat.elapsed(milliseconds: Int64($0)) } ?? "").foregroundStyle(DS.ink2) } }
                } else {
                    field("HTTP") { Text(L("仅明文 HTTP 或经 MITM 解密的请求提供 HTTP 详情")).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true) }
                }
            } }
            if let rewrites = exchange?.rewrites, !rewrites.isEmpty {
                section("重写") { fields {
                    ForEach(Array(rewrites.enumerated()), id: \.offset) { _, rewrite in
                        field(rewrite.section) { Text(verbatim: rewrite.entry).font(DS.code).fixedSize(horizontal: false, vertical: true) }
                    }
                } }
            }
            section("来源") { fields {
                field("应用") { Text(verbatim: facts.applicationName) }
                field("进程") { Text((row.process?.split(separator: "/").last.map(String.init) ?? "—") + (row.pid.map { " · PID \($0)" } ?? "")).monospacedDigit() }
                if let path = row.processPath { field("路径") { Text(path).font(DS.code).foregroundStyle(DS.ink2) } }
                field("地址") { Text(row.source).font(DS.code) }
            } }
            section("流量") { fields {
                field("上传") { Text(DashboardRequest.bytesText(row.up, of: row, precision: .detail)).monospacedDigit() }
                field("下载") { Text(DashboardRequest.bytesText(row.down, of: row, precision: .detail)).monospacedDigit() }
                field("峰值") { Text(peakText).monospacedDigit() }
                if row.open {
                    field("当前") { Text("↑ \(DashboardRequest.rateText(row.rateUp, open: true, precision: .detail)) · ↓ \(DashboardRequest.rateText(row.rateDown, open: true, precision: .detail))").monospacedDigit() }
                }
                field("开始") { Text(startText).monospacedDigit() }
                field("时长") { RequestDuration(row: row, held: held) { Text(verbatim: $0).monospacedDigit() } }
            } }
        }
    }

    private var peakText: String {
        guard row.peakUp > 0 || row.peakDown > 0 else { return DisplayFormat.none }
        return "↑ \(DashboardRequest.rateText(row.peakUp, open: true, precision: .detail)) · ↓ \(DashboardRequest.rateText(row.peakDown, open: true, precision: .detail))"
    }

    @ViewBuilder private var httpStatus: some View {
        if let status = exchange?.status {
            // Only failures take a colour; success is the normal case.
            Text("\(status)").monospacedDigit().foregroundStyle(status >= 400 ? Verdict.problem.color : DS.ink)
        } else if exchange?.error != nil {
            Text(L("失败")).foregroundStyle(Verdict.problem.color)
        } else { Text(verbatim: "—") }
    }

    /// A titled card, its content one row of it.
    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        Section { VStack(alignment: .leading, spacing: 8) { content() } } header: { Text(L(title)) }
    }

    /// Name and value rows as Finder's Get Info lays them out: names right-aligned in a column
    /// as wide as the longest, values left-aligned on the same baseline.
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
        // The full moment here; the table's column has the time alone.
        guard row.startMs > 0 else { return row.time }
        let date = Date(timeIntervalSince1970: Double(row.startMs) / 1000)
        return DisplayFormat.date(date) + " " + DisplayFormat.timestamp(date)
    }

    // MARK: Timing and notes

    private var timing: some View {
        let steps: [(String, Int?)] = [("规则匹配（含 DNS）", row.ruleMs), ("建立连接（含握手）", row.connectMs), ("等待 HTTP 响应", exchange?.durationMs)]
        let longest = max(1, steps.compactMap(\.1).max() ?? 1)
        return Group {
            section("耗时") {
                fields { field("总计") { RequestDuration(row: row, held: held) { Text(verbatim: $0).monospacedDigit() } } }
                ForEach(steps.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(L(steps[i].0)).font(DS.body).foregroundStyle(DS.ink2)
                            Spacer()
                            Text(DisplayFormat.elapsed(milliseconds: steps[i].1.map(Int64.init))).font(DS.body).monospacedDigit()
                        }
                        ThemeBar(fraction: steps[i].1.map { Double($0) / Double(longest) } ?? 0, fill: DS.ink2)
                    }
                    .padding(.vertical, 4)
                }
            }
            section("备注") {
                if row.notes.isEmpty {
                    Text(L(row.id.hasPrefix("active:") ? "活动连接仅显示流量，切换到“最近请求”可查看此连接的处理过程" : "此内核未记录处理过程"))
                        .font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(row.notes.indices, id: \.self) { i in
                    let note = row.notes[i]
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(Self.noteVerdict(note).fill).frame(width: 7, height: 7)
                        // The core's words name servers and exits: masked as everywhere (`PrivacyDisplay.redact`).
                        Text(privacy.redact(note.text)).font(DS.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
                if let exchange { ScriptExecutionDetails(runs: exchange.scripts) }
                if let error = exchange?.error {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(Verdict.problem.fill).frame(width: 7, height: 7)
                        Text(String(format: L("HTTP 请求失败：%@"), privacy.redact(error))).font(DS.body).textSelection(.enabled)
                    }
                }
            }
        }
    }

    /// A note's mark: a failed attempt is a problem, a retry needs attention; the policy's
    /// refusal is an action, not a failure, so it stays neutral.
    static func noteVerdict(_ note: ConnectionNote) -> Verdict {
        if note.kind == "rejected" { return .neutral }
        switch note.tone {
        case "fail": return .problem
        case "warn": return .attention
        default: return .ok
        }
    }
}
