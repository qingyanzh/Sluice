import SluiceMenuKit
import SwiftUI

/// One policy group's facts, worked out once (design-system.md 6.9 同源, 7.3): the policy table's
/// row, its 当前 and 延迟 columns and status line, the group inspector, the status menu's group
/// submenu, ⌘K, the activity page's route and exit inspector, and a request's decision chain all
/// read these, so one group never reads two ways. Pure: everything it depends on is passed in
/// (`PolicyGroupContext`), so the same inputs give the same facts in every place and in tests.
/// Views only lay the facts out; none counts members, words the choice or judges the group itself
/// (`PolicyGroupModelTests.testNoPageWorksOutAGroupAroundTheModel`).
struct PolicyGroupFacts: Equatable {
    /// What is wrong with the group itself (the core's note, or a group left with no node).
    struct Problem: Equatable {
        let title: String
        let detail: String
        let verdict: Verdict
    }
    /// One exception in the row, in the colour its word always has (6.4 一个词一种颜色).
    struct Exception: Equatable {
        let text: String
        let verdict: Verdict
    }

    /// The group's reference ("@Source/group/AI" or "AI").
    let name: String
    /// Its name for people, without its source.
    let title: String
    let type: String
    /// How it chooses, in words (“最低延迟”).
    let kind: String
    /// Its members' references, in the profile's order.
    let options: [String]
    /// The member it uses now; "" when none.
    let selected: String
    /// What it uses now, in words: a node's name, “直连”, “仅直连”, “拒绝”, a chain
    /// “A → B”, “按连接分配” for a load-balance group, “—” when nothing is chosen.
    let current: String
    /// The same, shortened where the group's members share a long prefix (a narrow column).
    let compactCurrent: String
    /// A load-balance group spreads each connection: it has no one node and no reading.
    let spreads: Bool
    /// The reading of the node it uses now (`PolicyLatencyLookup.latency`); nil when it spreads.
    let latency: Int?
    /// Its members, all of them (REJECT included).
    let total: Int
    /// Its measurable members by verdict (REJECT is neither 未测试 nor 失败), each by the one
    /// lookup, a nested group by the node it uses now.
    let members: NodeVerdicts
    let problem: Problem?
    /// The row's exceptions: “N 个失败” (always the error red), then the group's own problem.
    let exceptions: [Exception]
    /// Left with nothing: its members are not counted in the row (the problem says why).
    let isEmpty: Bool
    /// The group, or the node it uses now, is being tested.
    let testing: Bool
    /// Where the profile uses it; known on the policy page only (it reads the profile's text).
    let usage: Usage?
    /// What a url-test group compares, in words, with its tolerance (“往返延迟 · 容差 100 ms”), as
    /// the core applies it (`latency_metric`); nil for other types and older cores.
    var selectionBasis: String? = nil

    struct Usage: Equatable {
        let isDefault: Bool
        /// A bare list for a labelled row (“默认出口、2 条规则”); "" when nothing refers to it.
        let references: String
        /// The same as a sentence, for hover text.
        let sentence: String
    }

    var isSelectable: Bool { type == "select" }
    /// Its node does not answer: a group that spreads has no one node to time out.
    var timesOut: Bool { !spreads && LatencyClassification(milliseconds: latency) == .timeout }

    /// A member as a choice: its name, DIRECT with its meaning (the status menu's wording), a
    /// group by its title (`PolicyGroupContext.labels`: VM round 18, ⌘K read “AI · Proxy” for a
    /// template's AI the policy page calls “AI · Sluice 模板”).
    static func optionLabel(_ name: String, labels: [String: String]) -> String {
        // DIRECT in the words the policy page's 当前 uses (“DIRECT · Direct” read twice in English).
        Outbound.isDirect(name) || Outbound.isReject(name) ? Outbound.title(name) : labels[name] ?? Outbound.title(name)
    }

    /// A member as an item of a picker that has no badge column: its label and its reading
    /// (“香港 01 · 42 ms”); the status menu shows the same reading as a badge.
    static func choice(_ name: String, lookup: PolicyLatencyLookup, labels: [String: String]) -> String {
        var label = optionLabel(name, labels: labels)
        // The region's flag where the name has none, as the activity page's exit cards show it
        // (todo 26: some members of the 当前 menu had a flag and some did not).
        if let flag = NodeRegion.flag(for: label), !label.hasPrefix(flag) { label = flag + " " + label }
        guard let latency = lookup.latency(name) else { return label }
        return label + " · " + LatencyReading(milliseconds: latency).text
    }
}

/// What a group's facts depend on: the one latency lookup, the profile's definitions and the
/// subscriptions (a group left empty), what is being tested, and on the policy page the profile's
/// organisation (who refers to the group). `Core.groupContext` builds it from the core.
struct PolicyGroupContext {
    var lookup: PolicyLatencyLookup
    var definitions: [String: StructuredConfig.Group] = [:]
    var subscriptions: [SubscriptionStatus] = []
    /// Why a failed subscription failed, in a few words (`Core.subscriptionFailureReason`), asked
    /// only for a group that lost its nodes to it.
    var subscriptionFailure: (String) -> String? = { _ in nil }
    var organization: PolicyOrganization?
    var testingGroups: Set<String> = []
    var testingNodes: Set<String> = []
    /// The members a group test has not answered yet; a group missing here is pending whole.
    var pendingOptions: [String: Set<String>] = [:]
    /// Every group's name for people, told apart where two would read the same (`labels`).
    var labels: [String: String] = [:]

    /// Group names as people read them: the name without its source, and where two groups
    /// would read the same (the profile's own “AI” and a template's “AI”, VM round 17) the
    /// imported one says where it comes from: “AI · Sluice 模板”, “AI · 订阅名”. The one owner
    /// of a group's title (`PolicyGroupFacts.title`), so the inspectors, the menu and ⌘K agree.
    static func labels(_ references: [String], templates: Set<String>) -> [String: String] {
        var out: [String: String] = [:]
        for (label, same) in Dictionary(grouping: Set(references), by: subscriptionShortLabel) {
            for reference in same {
                guard same.count > 1, let source = PolicyOrganization.importedSource(of: reference) else { out[reference] = label; continue }
                out[reference] = label + " · " + (templates.contains(source) ? L("Sluice 模板") : source)
            }
        }
        return out
    }

    /// A member of a group under test whose result has not come back.
    func isTesting(group: String, option: String) -> Bool {
        Self.isTesting(group: group, option: option, testingGroups: testingGroups, pending: pendingOptions)
    }

    /// A node tested by itself, or as a member of a group under test.
    func isTesting(node: String) -> Bool {
        Self.isTesting(node: node, groups: lookup.groups.values, testingNodes: testingNodes, testingGroups: testingGroups, pending: pendingOptions)
    }

    /// The one rule for “being tested”, which `Core.isTesting` also reads.
    static func isTesting(group: String, option: String, testingGroups: Set<String>, pending: [String: Set<String>]) -> Bool {
        testingGroups.contains(group) && (pending[group]?.contains(option) ?? true)
    }
    static func isTesting(node: String, groups: some Sequence<PolicyGroup>, testingNodes: Set<String>,
                          testingGroups: Set<String>, pending: [String: Set<String>]) -> Bool {
        testingNodes.contains(node) || groups.contains { group in
            group.options.contains { $0.name == node }
                && isTesting(group: group.group, option: node, testingGroups: testingGroups, pending: pending)
        }
    }

    static func selectionBasis(_ group: PolicyGroup) -> String? {
        guard group.type == "url-test", let metric = group.latencyMetric else { return nil }
        let basis = StructuredConfig.Group.latencyMetricTitle(metric)
        guard let tolerance = group.tolerance else { return basis }
        return basis + " · " + String(format: L("容差 %@"), DisplayFormat.latency(milliseconds: Int(clamping: tolerance)))
    }

    func facts(_ group: PolicyGroup) -> PolicyGroupFacts {
        let spreads = group.type == "load-balance"
        let names = group.options.map(\.name)
        let current = Self.current(group, lookup: lookup, labels: labels)
        let plainNode = !spreads && group.type != "relay" && !group.selected.isEmpty && current == subscriptionShortLabel(group.selected)
        let problem = Self.problem(group, definition: definitions[group.group], subscriptions: subscriptions, failure: subscriptionFailure)
        let isEmpty = problem != nil && group.noteText == nil
        let members = NodeVerdicts(names.filter(PolicyRows.isMeasurable).map { lookup.latency($0) })
        var exceptions: [PolicyGroupFacts.Exception] = []
        if !isEmpty, members.failed > 0 { exceptions.append(.init(text: L("\(DisplayFormat.count(members.failed)) 个失败"), verdict: .problem)) }
        if let problem { exceptions.append(.init(text: problem.title, verdict: problem.verdict)) }
        let usage = organization.map {
            PolicyGroupFacts.Usage(isDefault: $0.isDefault(group.group), references: $0.referenceList(of: group.group),
                                   sentence: $0.usageText(of: group.group))
        }
        return PolicyGroupFacts(
            name: group.group, title: labels[group.group] ?? subscriptionShortLabel(group.group), type: group.type,
            kind: L(PolicyGroupKind.label(group.type)), options: names, selected: group.selected, current: current,
            compactCurrent: plainNode ? NodeNames.compact(group.selected, among: names) : current,
            spreads: spreads, latency: spreads ? nil : lookup.latency(group.group),
            total: names.count, members: members, problem: problem, exceptions: exceptions, isEmpty: isEmpty,
            testing: testingGroups.contains(group.group) || (!group.selected.isEmpty && isTesting(node: group.selected)),
            usage: usage, selectionBasis: Self.selectionBasis(group))
    }

    /// What the group uses now, in words (the status menu's 2.1.8 wording, now everywhere).
    static func current(_ group: PolicyGroup, lookup: PolicyLatencyLookup, labels: [String: String]) -> String {
        if group.type == "load-balance" { return L("按连接分配") }
        if group.type == "relay" { return group.options.map { subscriptionShortLabel($0.name) }.joined(separator: " → ") }
        if group.selected.isEmpty { return DisplayFormat.none }
        // REJECT in the one word every page uses (`Outbound.title`; VM round 13: the menu wrote
        // 拒绝连接 beside the rules page's 拒绝).
        if lookup.leaf(group.group).map(Outbound.isReject) == true { return Outbound.title(Outbound.reject) }
        if lookup.onlyDirect(group.group) { return L("仅直连") }
        return PolicyGroupFacts.optionLabel(group.selected, labels: labels)
    }

    /// What is wrong with the group, for its row (a few words) and its inspector (the reason): the
    /// core's own note, or a group that was to take nodes from sources or by a filter and was left
    /// with none (the core then gives it REJECT alone and says nothing; it read as a normal group
    /// of one). `definition`: the profile's own line for the group.
    /// `failure`: a failed subscription's reason as every page words it (`Core.subscriptionFailureReason`).
    static func problem(_ group: PolicyGroup, definition: StructuredConfig.Group?, subscriptions: [SubscriptionStatus],
                        failure: (String) -> String? = { _ in nil }) -> PolicyGroupFacts.Problem? {
        if let note = group.noteText { return .init(title: L("缺少可用地区"), detail: note, verdict: .attention) }
        guard group.options.count == 1, Outbound.isReject(group.options[0].name), let definition, !definition.members.contains(where: Outbound.isReject),
              !definition.sources.isEmpty || !definition.nodeFilter.isEmpty else { return nil }
        let failed = definition.sources.compactMap { source in subscriptions.first { $0.group == source } }
            .filter { $0.lastError != nil || $0.nodeCount == 0 }
        if let failing = failed.first(where: { $0.lastError != nil }) {
            let reason = failure(failing.group) ?? failing.lastError.map(NoticeCatalog.shortReason) ?? ""
            // The group's state in the core's word for it (“策略组「X」无可用节点”, the activity
            // page's problem row); the subscription's reason is the detail, worded by its owner
            // (`Core.subscriptionFailureReason`). VM round 16: DE read 订阅更新失败 here and
            // 无可用节点 on the activity page.
            return .init(title: L("无可用节点"), detail: String(format: L("订阅“%@”更新失败：%@，本组无可用节点，请求将被拒绝"), subscriptionShortLabel(failing.group), reason), verdict: .problem)
        }
        if let empty = failed.first {
            return .init(title: L("无可用节点"), detail: String(format: L("订阅“%@”中无节点，本组请求将被拒绝"), subscriptionShortLabel(empty.group)), verdict: .problem)
        }
        return .init(title: L("无可用节点"), detail: L("无符合筛选条件的节点，本组请求将被拒绝"), verdict: .problem)
    }
}

extension Core {
    /// The context every place builds its groups' facts from; pass one for a whole table or menu.
    func groupContext(organization: PolicyOrganization? = nil) -> PolicyGroupContext {
        PolicyGroupContext(lookup: latencyLookup, definitions: groupDefinitions, subscriptions: subscriptions,
                           subscriptionFailure: { [weak self] in self?.subscriptionFailureReason($0) },
                           organization: organization, testingGroups: testingGroups, testingNodes: testingNodes,
                           pendingOptions: groupPendingOptions, labels: groupLabels)
    }

    /// Every group's name for people (`PolicyGroupContext.labels`).
    var groupLabels: [String: String] {
        PolicyGroupContext.labels(policyGroups.map(\.group), templates: Set(subscriptions.filter(\.isTemplate).map(\.group)))
    }

    /// One group's facts by name (`policyGroups`, relays included); nil for a group the profile
    /// no longer has.
    func groupFacts(named name: String, organization: PolicyOrganization? = nil) -> PolicyGroupFacts? {
        policyGroups.first { $0.group == name }.map { groupContext(organization: organization).facts($0) }
    }
}
