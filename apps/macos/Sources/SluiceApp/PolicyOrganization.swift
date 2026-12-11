import Foundation

// MARK: - Read model

/// A profile's text plus its expanded catalog, for previewing a profile that is not active.
struct ProfilePolicySnapshot {
    let name: String
    let path: String
    let text: String
    let catalog: SubscriptionCatalog
    var organization: PolicyOrganization { PolicyOrganization(document: StructuredConfig(text), groups: catalog.groups) }
}

/// One fold on the policy page: the user's own groups, or the groups of one subscription source.
struct PolicySourceSection: Identifiable {
    let id: String
    let title: String
    let groups: [PolicyGroup]
    let isLocal: Bool
}

/// Answers three questions about a profile's policy groups, independent of the
/// current UI state: where each group comes from (`source`), who uses it (`usage`)
/// and where traffic ends up (`chain`). Also used for read-only previews.
struct PolicyOrganization {
    let document: StructuredConfig
    let groups: [PolicyGroup]

    let defaultPolicy: String?
    let byName: [String: PolicyGroup]
    private let rulesByPolicy: [String: [StructuredConfig.Rule]]
    private let parentsByPolicy: [String: [String]]

    init(document: StructuredConfig, groups: [PolicyGroup]) {
        self.document = document; self.groups = groups
        defaultPolicy = document.rules.first(where: { $0.value.isFinal })?.value.policy
        byName = Dictionary(groups.map { ($0.group, $0) }, uniquingKeysWith: { first, _ in first })
        rulesByPolicy = Dictionary(grouping: document.rules.map(\.value), by: \.policy)
        var parents: [String: [String]] = [:]
        for group in groups {
            for name in Set(group.options.map(\.name)) { parents[name, default: []].append(group.group) }
        }
        parentsByPolicy = parents
    }

    // MARK: Source

    /// The subscription source a group belongs to, or nil for the user's own groups:
    /// `@Source/Name`, imported from a `[Subscription]` source.
    func source(of name: String) -> String? {
        // A local definition under a source group's name overrides it and is the user's own.
        if isOverride(name) { return nil }
        return Self.importedSource(of: name)
    }

    /// A local group written under a source group's reference (`@Source/group/Name`).
    func isOverride(_ name: String) -> Bool {
        Self.isGroupReference(name) && document.groups.contains { $0.value.name == name }
    }

    static func isGroupReference(_ name: String) -> Bool {
        name.hasPrefix("@") && name.split(separator: "/", maxSplits: 2).dropFirst().first == "group"
    }

    static func importedSource(of name: String) -> String? {
        guard name.hasPrefix("@"), let slash = name.firstIndex(of: "/") else { return nil }
        return String(name[name.index(after: name.startIndex)..<slash]).removingPercentEncoding
    }

    /// "我的策略组" first, then one section per source in natural order.
    func sections(filter: String = "") -> [PolicySourceSection] {
        let visible = groups.filter { $0.type != "relay" && matches($0, query: filter.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let local = visible.filter { source(of: $0.group) == nil }
        let sources = Set(visible.compactMap { source(of: $0.group) })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        var result: [PolicySourceSection] = []
        if !local.isEmpty {
            result.append(PolicySourceSection(id: "mine", title: "我的策略组", groups: local, isLocal: true))
        }
        for source in sources {
            result.append(PolicySourceSection(id: "source:\(source)", title: "\(source) · 订阅策略组",
                                              groups: visible.filter { self.source(of: $0.group) == source }, isLocal: false))
        }
        return result
    }

    /// A group matches by its own label, any option's label, or its source name.
    private func matches(_ group: PolicyGroup, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let hit = { (text: String) in text.localizedCaseInsensitiveContains(query) }
        return hit(subscriptionNodeLabel(group.group))
            || group.options.contains { hit(subscriptionNodeLabel($0.name)) }
            || source(of: group.group).map(hit) ?? false
    }

    // MARK: Usage

    func ruleReferences(to name: String) -> [StructuredConfig.Rule] { rulesByPolicy[name] ?? [] }
    func parentReferences(to name: String) -> [String] { parentsByPolicy[name] ?? [] }

    /// The facts the page acts on, apart from their wording (the wording was compared as data:
    /// "未引用", a prefix "默认出口").
    func isDefault(_ name: String) -> Bool { defaultPolicy == name }
    func isUnused(_ name: String) -> Bool {
        !isDefault(name) && ruleReferences(to: name).filter { !$0.isFinal }.isEmpty && parentReferences(to: name).isEmpty
    }

    /// What refers to a group, as a bare list for a labelled row (“被引用 · 1 个策略组”): the
    /// default outbound first, then rules and groups; "" when nothing does. `usageText` is the
    /// same as a sentence of its own, for hover text.
    func referenceList(of name: String) -> String {
        let rules = ruleReferences(to: name).filter { !$0.isFinal }.count
        let parents = parentReferences(to: name).count
        return [isDefault(name) ? L("默认出口") : nil,
                rules > 0 ? Localization.count("%lld 条规则", rules) : nil,
                parents > 0 ? Localization.count("%lld 个策略组", parents) : nil].compactMap { $0 }.joined(separator: L("、"))
    }

    /// Who uses the group, as a sentence: "默认出口，另有 2 条规则、1 个策略组使用",
    /// "1 条规则、1 个策略组使用", "未被规则或策略组使用".
    func usageText(of name: String) -> String {
        let rules = ruleReferences(to: name).filter { !$0.isFinal }.count
        let parents = parentReferences(to: name).count
        let users = [rules > 0 ? Localization.count("%lld 条规则", rules) : nil,
                     parents > 0 ? Localization.count("%lld 个策略组", parents) : nil].compactMap { $0 }.joined(separator: L("、"))
        if isDefault(name) { return users.isEmpty ? L("默认出口") : String(format: L("默认出口，另有 %@使用"), users) }
        return users.isEmpty ? L("未被规则或策略组使用") : String(format: L("%@使用"), users)
    }

    // MARK: Chain

    func outboundPath(mode: OutboundMode, globalSelection: String) -> [String] {
        switch mode {
        case .direct: return ["DIRECT"]
        case .global: return chain(from: globalSelection)
        case .rule: return chain(from: defaultPolicy ?? "DIRECT")
        }
    }

    /// Follows each group's selected option (or its first) from `root` down to a node.
    /// Ends with "按连接分配" at a load-balance group and "循环引用" on a cycle.
    func chain(from root: String) -> [String] {
        let byName = byName
        var remaining = 256
        func walk(_ name: String, seen: Set<String>) -> [String] {
            guard remaining > 0 else { return [] }
            remaining -= 1
            guard !seen.contains(name), seen.count < 16 else { return ["循环引用"] }
            guard let group = byName[name] else { return [name] }
            let visited = seen.union([name])
            if group.type == "load-balance" { return [name, "按连接分配"] }
            if group.type == "smart" { return [name, "按目标站点智能选择"] }
            if group.type == "relay" {
                var path = [name]
                for option in group.options {
                    guard remaining > 0 else { path.append("…"); break }
                    path += walk(option.name, seen: visited)
                }
                return path
            }
            let selected = group.options.first { $0.name == group.selected } ?? group.options.first
            guard let selected else { return [name] }
            return [name] + walk(selected.name, seen: visited)
        }
        return walk(root, seen: [])
    }

    // MARK: Owned copy

    /// An editable local group equivalent to `group`.
    func ownedCopy(of group: PolicyGroup, named name: String) -> StructuredConfig.Group {
        let original = document.groups.first(where: { $0.value.name == group.group })?.value

        // A local group: copy it verbatim under the new name.
        if let original {
            var copy = original
            copy.name = name
            return copy
        }

        var copy = StructuredConfig.Group()
        copy.name = name
        copy.type = group.type
        // An imported group's options are already node ids within its source.
        copy.members = group.options.map(\.name)
        copy.url = group.url ?? ""
        copy.interval = group.interval.map(String.init) ?? ""
        if let tolerance = group.tolerance { copy.parameters.append("tolerance=\(tolerance)") }
        // With its reading: a tolerance alone would be read as first responses.
        if let metric = group.latencyMetric { copy.parameters.append("latency-metric=\(metric)") }
        copy.parameters += group.parameters ?? []
        if copy.isSubnet { copy.members = [] }
        return copy
    }
}

// MARK: - Edits

/// What to do with a group after saving it.
struct PolicyGroupUse: Equatable {
    enum Mode: String, CaseIterable { case available, defaultExit, rule
        var title: String {
            switch self { case .available: "保存供其他组引用"; case .defaultExit: "设为默认出口"; case .rule: "关联专用规则" }
        }
    }
    var mode = Mode.available
    var ruleType = "DOMAIN-SUFFIX"
    var value = ""
}

/// Lossless text-to-text edits used by the policy page. Saving always goes through the
/// core validator and an expected-text comparison before writing the config.
enum PolicyChanges {
    private static let ruleTypes = ["DOMAIN", "DOMAIN-SUFFIX", "PROCESS-NAME"]

    /// Adds a `ruleType,value,name` rule.
    static func associate(_ name: String, usage: PolicyGroupUse, in text: String) throws -> String {
        let value = usage.value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: { $0.isNewline || ",\r\n".contains($0) }), ruleTypes.contains(usage.ruleType) else {
            throw APIError(message: "规则值无效")
        }
        if usage.ruleType != "PROCESS-NAME", value.contains(where: { "/: #".contains($0) }) {
            throw APIError(message: "填写域名，如 example.com")
        }
        var rule = StructuredConfig.Rule()
        rule.type = usage.ruleType; rule.value = value; rule.policy = name
        var document = StructuredConfig(text)
        document.setRule(rule)
        return document.serialise()
    }

    /// Points every FINAL rule at `name`, adding one if there is none.
    static func setDefault(_ name: String, in text: String) -> String {
        var document = StructuredConfig(text)
        let finals = document.rules.filter { $0.value.isFinal }
        if finals.isEmpty {
            var rule = StructuredConfig.Rule()
            rule.type = "FINAL"; rule.policy = name
            document.setRule(rule)
        }
        for entry in finals {
            var rule = entry.value
            rule.policy = name
            document.setRule(rule, at: entry.id)
        }
        return document.serialise()
    }

    /// Suppress source FINAL rules before installing the local default. IDs come from
    /// the effective catalog, never from a locally reconstructed matcher hash.
    static func overridingManagedFinal(in text: String, rules: [RuleRow]) throws -> String {
        let sources = Set(ProfileKind.of(text).followed)
        var text = text
        for rule in rules where rule.type.uppercased() == "FINAL" {
            guard let source = rule.source, sources.contains(source) else { continue }
            guard let id = rule.sourceID, let updated = ManagedRules.setSkipped(id, source: source, true, in: text) else {
                throw APIError(message: "无法识别模板的默认规则，请刷新后重试")
            }
            text = updated
        }
        return text
    }

    /// Why `name` cannot be deleted from `text`, read from the profile itself: rules, other
    /// groups, egress guards and DNS rule outbounds that would be left pointing at nothing.
    /// `nil` when it can go.
    static func removalBlocker(_ name: String, in text: String) -> String? {
        let document = StructuredConfig(text)
        let rules = document.rules.filter { $0.value.policy == name }.count
        if rules > 0 { return String(format: L("%lld 条规则使用此项"), rules) }
        let parents = document.groups.filter { $0.value.name != name && $0.value.members.contains(name) }.map(\.value.name)
        if !parents.isEmpty { return String(format: L("策略组「%@」包含此项"), parents.joined(separator: L("、"))) }
        let guards = EgressGuardSettings(text).entries.filter { $0.policy == name || $0.nodes.contains(name) }.map(\.name)
        if !guards.isEmpty { return String(format: L("出口守护「%@」使用此项"), guards.joined(separator: L("、"))) }
        if dnsRuleOutbounds(in: text).contains(name) { return L("DNS 规则使用此项") }
        return nil
    }

    /// Every name something in `text` points at (the union `removalBlocker` checks one by
    /// one), read once for a whole list of groups.
    static func namesInUse(in text: String) -> Set<String> {
        let document = StructuredConfig(text)
        var names = Set(document.rules.map(\.value.policy))
        for group in document.groups { names.formUnion(group.value.members) }
        for entry in EgressGuardSettings(text).entries { names.insert(entry.policy); names.formUnion(entry.nodes) }
        return names.union(dnsRuleOutbounds(in: text))
    }

    /// The `outbound` of every `[DNS Rule]` line, read from the JSON itself as
    /// `renamingDNSRuleOutbound` does: a line the table cannot show still names a policy.
    static func dnsRuleOutbounds(in text: String) -> Set<String> {
        Set(ConfigText.lines(of: "DNS Rule", in: text).compactMap { line in
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let outbound = object["outbound"] as? String, !outbound.isEmpty else { return nil }
            return outbound
        })
    }

    /// The profile without the group `name`, or an error saying what still uses it.
    static func removing(_ name: String, in text: String) throws -> String {
        var document = StructuredConfig(text)
        guard let entry = document.groups.first(where: { $0.value.name == name }) else { throw APIError(message: L("策略组已被删除，请刷新后重试")) }
        if let blocker = removalBlocker(name, in: text) { throw APIError(message: String(format: L("「%@」未删除：%@"), name, blocker)) }
        document.delete(entry.id, in: "Proxy Group")
        return document.serialise()
    }

    /// Creates `group`, or replaces `originalName` with it (renaming references),
    /// rejects cycles, then applies `usage`.
    static func upsert(_ group: StructuredConfig.Group, originalName: String?, usage: PolicyGroupUse,
                       in text: String, knownGroups: [PolicyGroup]) throws -> String {
        try validateName(group.name)
        if let failure = group.strategyValidationError { throw APIError(message: failure) }
        var document = StructuredConfig(text)
        let original = originalName.flatMap { name in document.groups.first { $0.value.name == name } }
        if originalName != nil && original == nil { throw APIError(message: "原策略组已被删除，请刷新后重试") }
        let renamed = originalName.flatMap { $0 != group.name ? $0 : nil }
        // A local version of a source group ("在本地修改此组") takes that group's own reference
        // on purpose: the name is "used" by the imported group, which it is meant to override.
        let overridesImported = originalName == nil && PolicyOrganization.isGroupReference(group.name)
            && !ConfigText.names(in: text).contains(group.name)
        if group.name != originalName && !overridesImported && (ConfigText.names(in: text).contains(group.name) || knownGroups.contains { $0.group == group.name }) {
            throw APIError(message: L("已有同名的策略组、节点或订阅"))
        }

        // Rename references before inserting lines, so physical indices remain valid.
        if let renamed { renameReferences(from: renamed, to: group.name, in: &document, except: original?.id) }
        document.setGroup(group, at: original?.id)
        try rejectCycles(from: group.name, in: document, knownGroups: knownGroups, removed: renamed)

        var saved = document.serialise()
        if let renamed { saved = renamingDependents(from: renamed, to: group.name, in: saved) }
        switch usage.mode {
        case .available: return saved
        case .defaultExit: return setDefault(group.name, in: saved)
        case .rule: return try associate(group.name, usage: usage, in: saved)
        }
    }

    /// Built-in policies and the `@` prefix (subscription groups) are reserved, except a
    /// source group's own reference, which a local version overrides; separators would
    /// break the config line.
    private static func validateName(_ name: String) throws {
        let reservedPrefixes = ["@", "#", ";", "//", "["]
        guard !name.isEmpty, !["DIRECT", "REJECT"].contains(name),
              PolicyOrganization.isGroupReference(name) || !reservedPrefixes.contains(where: name.hasPrefix),
              !name.contains(where: { $0.isNewline || ",=\r\n\"".contains($0) }) else {
            throw APIError(message: L("名称不能以 @ 开头，@ 留给订阅里的策略组"))
        }
    }

    /// Egress guards and DNS rules name groups too: renamed in the same save, so no
    /// intermediate profile refers to a group that is gone (the core would refuse it).
    static func renamingDependents(from old: String, to new: String, in text: String) -> String {
        var saved = text
        var guards = EgressGuardSettings(saved)
        let before = guards
        for index in guards.entries.indices {
            if guards.entries[index].policy == old { guards.entries[index].policy = new }
            guards.entries[index].nodes = guards.entries[index].nodes.map { $0 == old ? new : $0 }
        }
        if guards != before { saved = guards.applied(to: saved) }
        return renamingDNSRuleOutbound(from: old, to: new, in: saved)
    }

    /// A local version of a template group the template renamed (`renamed_overrides`): it is
    /// moved to the new reference with every reference to it, so it overrides the renamed
    /// group as it did the old one. Nil when there is nothing to move or the new name is taken.
    static func followingTemplateRename(from old: String, to new: String, in text: String) -> String? {
        var document = StructuredConfig(text)
        guard let entry = document.groups.first(where: { $0.value.name == old }),
              !document.groups.contains(where: { $0.value.name == new }) else { return nil }
        renameReferences(from: old, to: new, in: &document, except: entry.id)
        var group = entry.value
        group.name = new
        group.renamePolicy(from: old, to: new)
        document.setGroup(group, at: entry.id)
        return renamingDependents(from: old, to: new, in: document.serialise())
    }

    /// `[DNS Rule]` lines are JSON; their `outbound` names a policy group.
    static func renamingDNSRuleOutbound(from old: String, to new: String, in text: String) -> String {
        var section = ""
        var changed = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") { section = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces); return line }
            guard section == "DNS Rule", trimmed.hasPrefix("{"),
                  var object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any],
                  object["outbound"] as? String == old else { return line }
            object["outbound"] = new
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
                  let json = String(data: data, encoding: .utf8) else { return line }
            changed = true
            return json
        }
        return changed ? lines.joined(separator: "\n") : text
    }

    private static func renameReferences(from old: String, to new: String, in document: inout StructuredConfig, except skipped: Int?) {
        for entry in document.groups where entry.id != skipped {
            var value = entry.value
            value.renamePolicy(from: old, to: new)
            if value != entry.value { document.setGroup(value, at: entry.id) }
        }
        for entry in document.rules where entry.value.policy == old {
            var rule = entry.value
            rule.policy = new
            document.setRule(rule, at: entry.id)
        }
    }

    /// Depth-first search over local groups plus the expanded catalog, from `root`.
    private static func rejectCycles(from root: String, in document: StructuredConfig, knownGroups: [PolicyGroup], removed: String?) throws {
        var members = Dictionary(knownGroups.map { ($0.group, $0.options.map(\.name)) }, uniquingKeysWith: { first, _ in first })
        if let removed { members.removeValue(forKey: removed) }
        for entry in document.groups { members[entry.value.name] = entry.value.referencedPolicies }

        var visiting: Set<String> = []
        var finished: Set<String> = []
        var pending = [(name: root, exiting: false)]
        while let next = pending.popLast() {
            if next.exiting {
                visiting.remove(next.name)
                finished.insert(next.name)
                continue
            }
            guard let children = members[next.name], !finished.contains(next.name) else { continue }
            guard visiting.insert(next.name).inserted else { throw APIError(message: "策略组存在循环引用，请调整成员关系") }
            pending.append((next.name, true))
            pending.append(contentsOf: children.reversed().map { ($0, false) })
        }
    }
}
