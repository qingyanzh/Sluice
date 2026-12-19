import AppKit
import SluiceMenuKit
import SwiftUI

/// What the rules page shows in the window's inspector: the selected rules (in list order), each
/// one's place, and their commands. The page sets it; `RulesInspectorPane` reads it, so the column
/// keeps one view while the selection changes (a new view resizes it, see the nodes page).
@Observable @MainActor final class RulesInspection {
    var rules: [RuleRow] = []
    /// Each rule's number in the whole list (the table's 序号).
    var places: [Int: Int] = [:]
    /// Whether the list has rules at all (the empty inspector says why there is nothing to choose).
    var hasRules = false
    /// The rules written in this profile (the others are a source's or a module's).
    var local: Set<Int> = []
    /// The connections each rule decided, while the core runs (`RuleHits.byRow`).
    var hits: [Int: UInt64] = [:]
    /// The commands for `rules` (the row menu's, from the same `rowCommands`).
    @ObservationIgnored var commands: ([RuleRow]) -> CommandSet = { _ in CommandSet() }
}

/// The rules page's inspector: one rule (what it matches, where it sends, where it comes from),
/// several (how many, their outbound and sources, what applies to all), or what to do to see one.
struct RulesInspectorPane: View {
    let model: RulesInspection

    var body: some View {
        if model.rules.count == 1, let rule = model.rules.first {
            RuleInspector(rule: rule, place: model.places[rule.id], origin: RuleOrigin(rule: rule, local: model.local.contains(rule.id)),
                          hits: model.hits[rule.id], commands: model.commands([rule]))
        } else if model.rules.count > 1 {
            RulesSelectionInspector(rules: model.rules, local: model.local, commands: model.commands(model.rules))
        } else {
            ContentUnavailableView {
                Label(model.hasRules ? L("未选择规则") : L("暂无规则"), systemImage: "sidebar.right")
            } description: {
                Text(model.hasRules ? L("选择规则以查看匹配、出站与来源") : L("添加规则后，在此处查看其详情")).foregroundStyle(DS.ink2)
            }
        }
    }
}

/// One rule in full: what it matches (its kind, its value in the profile's terms, its options;
/// a rule set's entries and a link to its page), where it sends (the policy, a group's current
/// choice and reading from the one lookup), and where it comes from, with its profile line.
private struct RuleInspector: View {
    @Environment(Core.self) private var core
    let rule: RuleRow
    let place: Int?
    let origin: RuleOrigin
    /// The connections it decided since the core started; nil while none runs.
    let hits: UInt64?
    let commands: CommandSet
    @State private var ruleSet: RuleSetStatus?

    var body: some View {
        let reading = RuleReading(rule: rule.matchKey, position: nil)
        let kind = RuleKind.kind(rule.type)
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    ObjectSymbol(symbol: kind?.category.icon ?? "line.3.horizontal.decrease.circle", header: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title(reading)).font(DS.display).foregroundStyle(DS.ink).lineLimit(2).truncationMode(.middle)
                            .textSelection(.enabled)
                        Text(verbatim: subtitle(kind)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("匹配") {
                LabeledContent("类型") {
                    Text(verbatim: rule.type.uppercased()).font(DS.code)
                }
                .appHelp(kind.map { L($0.summary) } ?? "")
                if !rule.value.isEmpty {
                    LabeledContent("目标") {
                        Text(verbatim: rule.value).font(DS.code).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                    }
                }
                if !rule.options.isEmpty {
                    LabeledContent("选项") { Text(verbatim: rule.options).font(DS.code) }
                        .appHelp(rule.options.localizedCaseInsensitiveContains("no-resolve") ? L("no-resolve：不为匹配解析域名") : "")
                }
                if RuleSetSources.kinds.contains(rule.type.uppercased()) {
                    ruleSetRows
                }
            }
            outbound
            Section("来源") {
                LabeledContent(L("出处"), value: origin.long).appHelp(origin.help)
                LabeledContent(L("命中")) {
                    Text(verbatim: hits.map { String(format: L("%@ 次"), DisplayFormat.count(Int($0))) } ?? DisplayFormat.none).monospacedDigit()
                }
                .appHelp(L("内核本次运行以来由这条规则决定的连接数，重载后保留；规则测试与路由追踪不计"))
                LabeledContent("配置行") {
                    // Policies by their names, hyphens that do not break (“DOMAIN-SUFFIX” stays whole).
                    Text(verbatim: RuleInspector.readableLine(rule)).font(DS.codeSmall).lineLimit(4).truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            Section {
                HStack {
                    if let edit = commands[.edit] {
                        Button(L(AppCommand.edit.title)) { edit.perform() }.disabled(!edit.enabled)
                    } else if let skip = commands[.toggleEnabled] {
                        Button(L("停用")) { skip.perform() }.disabled(!skip.enabled)
                            .appHelp(skip.title ?? "")
                    }
                    Spacer()
                    if let hits = commands[.showHitRequests] {
                        Button(L(AppCommand.showHitRequests.title)) { hits.perform() }.disabled(!hits.enabled)
                    }
                }
            }
        }
        .formStyle(.cards)
        .task(id: "\(rule.matchKey)|\(core.state)") { await loadRuleSet() }
    }

    /// What it matches, as the table reads it: an app by its name, the final rule in words.
    private func title(_ reading: RuleReading) -> String {
        if rule.type.uppercased() == "PROCESS-BUNDLE", let url = AppLookup.url(for: rule.value) { return AppNames.appName(at: url) }
        // A rule set by its file name; its kind is the subtitle (“Rule Sets x.list” read wrong in English).
        if RuleSetSources.kinds.contains(rule.type.uppercased()), rule.type.uppercased() != "GEOIP-DAT" {
            return RuleReading.fileName(RuleReading.splitOption(rule.value).0)
        }
        return reading.title
    }

    /// “域名后缀 · 第 12 条”; the final rule only its place (its title already says what it is).
    private func subtitle(_ kind: RuleKind?) -> String {
        let final = rule.value.isEmpty
        let set = RuleSetSources.kinds.contains(rule.type.uppercased())
        return [final ? nil : set ? rule.type.uppercased() : kind.map(\.localizedTitle), place.map { String(format: L("第 %@ 条"), DisplayFormat.count($0)) }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    /// A rule's profile line as people read it: a source's internal group reference by its
    /// name, and non-breaking hyphens so the type is never split across lines.
    static func readableLine(_ rule: RuleRow) -> String {
        var shown = rule
        shown = RuleRow(id: rule.id, type: rule.type, value: rule.value, policy: subscriptionShortLabel(rule.policy), options: rule.options,
                        source: rule.source, sourceID: rule.sourceID, sourceKind: rule.sourceKind)
        // A break is offered after each comma (zero-width space), so a long line wraps between
        // its fields, not inside a word (VM 12-12: “REJ / ECT”).
        return RuleView.line(shown).replacingOccurrences(of: "-", with: "\u{2011}").replacingOccurrences(of: ",", with: ",\u{200B}")
    }

    /// The rule set this rule reads: its entries and last update from the running core, a link to
    /// its row on the rule sets page; “—” while the core is not running.
    @ViewBuilder private var ruleSetRows: some View {
        let health = FetchHealth(failure: ruleSet?.error, hasContent: ruleSet?.updated_at != nil)
        if let word = health.word {
            // The rule set page's own words for a failed update (6.4 一个词一种颜色).
            LabeledContent(L("状态")) { Text(word).foregroundStyle(health.verdict.color) }
                .appHelp(health.reason ?? "")
        }
        LabeledContent("条目", value: ruleSet.map { L("\(DisplayFormat.count($0.entries)) 条") } ?? DisplayFormat.none)
            .appHelp(core.state == .running ? "" : L("Sluice 运行后读取规则集"))
        if let updated = ruleSet?.updated_at, updated > 0 {
            LabeledContent("更新于", value: SubscriptionFormat.relative(Date(timeIntervalSince1970: TimeInterval(updated))))
        }
        if let set = ruleSet {
            LabeledContent {
                EmptyView()
            } label: {
                InspectorLink(title: L(AppCommand.showInRuleSets.title)) { core.reveal(ruleSet: set.id) }
            }
        }
    }

    /// Where the rule sends: a group with what it uses now and that node's reading (the group's
    /// facts, as the policy page shows them), a node with its reading, or a built-in outbound.
    @ViewBuilder private var outbound: some View {
        Section("出站") {
            if let facts = core.groupFacts(named: rule.policy) {
                LabeledContent {
                    EmptyView()
                } label: {
                    InspectorLink(title: facts.title, help: L("在策略页查看")) { core.reveal(policyGroup: facts.name) }
                }
                LabeledContent(L("选择方式"), value: facts.kind)
                LabeledContent("选用", value: core.state == .running ? facts.current : DisplayFormat.none)
                    .appHelp(core.state == .running ? "" : L("Sluice 运行后显示策略组当前的选择"))
                if !facts.spreads {
                    LatencyReadingRow(reading: LatencyReading(milliseconds: facts.latency, testing: facts.testing))
                }
            } else {
                LabeledContent("策略", value: Outbound.title(rule.policy))
                if !Outbound.isReject(rule.policy) {
                    LatencyReadingRow(reading: LatencyReading(milliseconds: core.nodeLatency(rule.policy),
                                                              testing: core.isTesting(node: rule.policy)))
                }
            }
        }
    }

    private func loadRuleSet() async {
        guard RuleSetSources.kinds.contains(rule.type.uppercased()), core.state == .running else { ruleSet = nil; return }
        let source = RuleReading.splitOption(rule.value).0.trimmingCharacters(in: .whitespaces)
        let sets = (try? await core.ruleSetStatus()) ?? []
        guard !Task.isCancelled else { return }
        ruleSet = sets.first { $0.kind.uppercased() == rule.type.uppercased() && $0.source == source }
            ?? sets.first { $0.source == source }
    }
}

/// Several rules, as Finder's info for several items: how many, where they send and where they
/// come from by count, and the commands that apply to all of them.
private struct RulesSelectionInspector: View {
    let rules: [RuleRow]
    let local: Set<Int>
    let commands: CommandSet

    var body: some View {
        let policies = Self.counted(rules.map { Outbound.title($0.policy) })
        let sources = Self.counted(rules.map { RuleOrigin(rule: $0, local: local.contains($0.id)).short })
        Form {
            Section {
                Text(verbatim: L("已选择 \(DisplayFormat.count(rules.count)) 条规则")).font(DS.display).foregroundStyle(DS.ink)
                    .padding(.vertical, 4)
            }
            Section("出站") {
                ForEach(policies, id: \.name) { item in
                    LabeledContent(item.name) { Text(verbatim: L("\(DisplayFormat.count(item.count)) 条")).monospacedDigit() }
                }
            }
            Section("来源") {
                ForEach(sources, id: \.name) { item in
                    LabeledContent(item.name) { Text(verbatim: L("\(DisplayFormat.count(item.count)) 条")).monospacedDigit() }
                }
            }
            Section {
                HStack {
                    Button(L("拷贝")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(rules.map(RuleView.line).joined(separator: "\n"), forType: .string)
                    }
                    .appHelp(L("拷贝为配置行"))
                    Spacer()
                    if let delete = commands[.delete] {
                        Button(delete.title ?? L(AppCommand.delete.title), role: .destructive) { delete.perform() }.disabled(!delete.enabled)
                    }
                }
            }
        }
        .formStyle(.cards)
    }

    /// Each name once with how many rules have it, most first, ties in list order.
    static func counted(_ names: [String]) -> [(name: String, count: Int)] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for name in names {
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += 1
        }
        return order.enumerated().sorted { (counts[$0.element]!, -$0.offset) > (counts[$1.element]!, -$1.offset) }
            .map { (name: $0.element, count: counts[$0.element]!) }
    }
}
