import Foundation

/// The node library: `nodes.library` next to the profiles, shared by every profile.
/// `[Subscription]` holds subscriptions, `[Proxy]` manually added nodes, `[Proxy Group]`
/// chains (`relay` groups whose hops are nodes). Profiles hold only settings, policy
/// groups and rules, and refer to library items by name: `use=<subscription>`,
/// `@<subscription>/<node>`, a node or chain name, `use=*` for every node. The core adds
/// the library to whichever profile it loads (`subscription::merge_node_library`).
///
/// Everything here is pure text editing, so the rules (unique names, renames reaching
/// every profile, what a removal breaks) are tested without the app; `Core` saves.
struct NodeLibrary {
    static let fileName = "nodes.library"
    static let header = "# Sluice 节点库：所有配置共用的订阅、手动添加的节点和链路，由应用维护。\n"
    let file: URL

    init(directory: URL) { file = directory.appendingPathComponent(Self.fileName) }

    func read() -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }
    func write(_ text: String) throws { try text.write(to: file, atomically: true, encoding: .utf8) }

    /// Validation may suspend. Keep the destination and compare the original again before
    /// publishing, so another edit cannot be silently replaced by an older operation.
    @MainActor func writeValidated(_ text: String, expected: String, validate: () async throws -> Void) async throws {
        guard read() == expected else { throw APIError(message: L("节点库已被其他操作修改，刷新后重试")) }
        try await validate()
        try Task.checkCancellation()
        guard read() == expected else { throw APIError(message: L("节点库已被其他操作修改，刷新后重试")) }
        try write(text)
    }

    /// One thing in the library, by the name profiles use for it.
    enum Item: Hashable {
        case subscription(String), node(String), chain(String)
        var name: String { switch self { case .subscription(let n), .node(let n), .chain(let n): n } }
        var kind: String { switch self { case .subscription: L("订阅"); case .node: L("节点"); case .chain: L("链路") } }
    }

    struct Contents {
        var subscriptions: [SubscriptionSource] = []
        /// Manual nodes: name and the whole `[Proxy]` line.
        var nodes: [(name: String, line: String)] = []
        var chains: [StructuredConfig.Group] = []
        var names: Set<String> { Set(subscriptions.map(\.name) + nodes.map(\.name) + chains.map(\.name)) }
    }

    static func contents(of text: String) -> Contents {
        Contents(
            subscriptions: SubscriptionSource.all(in: text, statuses: []),
            nodes: ConfigText.lines(of: "Proxy", in: text).compactMap { line in
                line.split(separator: "=", maxSplits: 1).first.map { (StructuredConfig.trim(String($0)), line) }
            },
            chains: StructuredConfig(text).groups.map(\.value).filter(\.isRelay))
    }

    private static func base(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? header : text
    }

    // MARK: names

    /// Names a library item may not take: the library's own, and every profile's policy
    /// groups, own nodes and own subscriptions (the core refuses a profile whose names
    /// clash with the library's).
    static func takenNames(library: String, profiles: [(profile: String, text: String)]) -> [String: String] {
        var taken: [String: String] = ["DIRECT": L("内置策略"), "REJECT": L("内置策略")]
        let contents = contents(of: library)
        for name in contents.subscriptions.map(\.name) { taken[name] = L("订阅库中的订阅") }
        for name in contents.nodes.map(\.name) { taken[name] = L("节点库中的节点") }
        for name in contents.chains.map(\.name) { taken[name] = L("节点库中的链路") }
        for (profile, text) in profiles {
            let document = StructuredConfig(text)
            for group in document.groups.map(\.value) where !group.name.hasPrefix("@") {
                taken[group.name] = String(format: L("配置「%@」的策略组"), profile)
            }
            for line in ConfigText.lines(of: "Proxy", in: text) {
                if let name = line.split(separator: "=", maxSplits: 1).first.map({ StructuredConfig.trim(String($0)) }) {
                    taken[name] = String(format: L("配置「%@」的节点"), profile)
                }
            }
            for name in document.subscriptionNames { taken[name] = String(format: L("配置「%@」的订阅"), profile) }
        }
        return taken
    }

    /// Why `name` cannot be used for a library item, or nil. `except` is the item's own
    /// current name when renaming.
    static func nameProblem(_ name: String, library: String, profiles: [(profile: String, text: String)], except: String? = nil) -> String? {
        do { try SubscriptionChanges.validateName(name) } catch { return L("名称不能为空，不能以 @、#、; 开头，也不能包含 |、逗号、等号、双引号或换行") }
        guard name != except, let owner = takenNames(library: library, profiles: profiles)[name] else { return nil }
        return String(format: L("名称「%@」已被%@使用"), name, owner)
    }

    /// `base`, or `base 2`, `base 3`… until it is free.
    static func unique(_ base: String, taken: [String: String]) -> String {
        var name = base
        var n = 2
        while taken[name] != nil { name = "\(base) \(n)"; n += 1 }
        return name
    }

    // MARK: adding

    /// The library text with subscription `name` reading `url`; every other parameter stays.
    static func replacingPath(of name: String, with url: String, in text: String) -> String? {
        guard !url.contains(where: { $0.isNewline || $0 == "\"" }),
              let line = ConfigText.lines(of: "Subscription", in: text).first(where: { StructuredConfig.trim(String($0.split(separator: "=", maxSplits: 1).first ?? "")) == name }),
              let range = line.range(of: #"policy-path\s*=\s*"[^"]*""#, options: .regularExpression) else { return nil }
        return ConfigText.replace(name, in: "Subscription", with: line.replacingCharacters(in: range, with: "policy-path=\"\(url)\""), of: text)
    }

    /// Adds a subscription, or finds the one already there for this address and
    /// User-Agent. Returns the library text and the subscription's name.
    static func addingSubscription(name: String, url: String, filter: String = "", userAgent: String = "", intervalSeconds: Int = 86400,
                                   to text: String, taken: [String: String]) -> (text: String, name: String, existed: Bool) {
        if let existing = contents(of: text).subscriptions.first(where: { $0.url == url && $0.userAgent == userAgent }) {
            return (text, existing.name, true)
        }
        let unique = unique(name, taken: taken)
        var line = "\(unique) = policy-path=\"\(url)\", update-interval=\(max(3600, intervalSeconds))"
        if !filter.isEmpty { line += ", policy-regex-exclude=\"\(filter)\"" }
        if !userAgent.isEmpty { line += ", user-agent=\"\(userAgent)\"" }
        return (ConfigText.insert(line, into: "Subscription", of: base(text)), unique, false)
    }

    /// Adds manual nodes and chains as `sluice import-nodes` printed them, renaming any
    /// that would clash (chains follow their hops' new names). Returns the new names.
    static func addingNodes(_ nodes: [String], chains: [String], to text: String, taken: [String: String]) -> (text: String, added: [String]) {
        var taken = taken
        var renamed: [String: String] = [:]
        var updated = base(text)
        var added: [String] = []
        for line in nodes {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let name = StructuredConfig.trim(String(line[..<eq]))
            let unique = unique(name, taken: taken)
            taken[unique] = L("节点库中的节点")
            if unique != name { renamed[name] = unique }
            updated = ConfigText.insert("\(unique) " + line[eq...], into: "Proxy", of: updated)
            added.append(unique)
        }
        // Every imported chain is named first, so a chain through another imported one
        // follows that one's new name rather than an existing library chain of the old name.
        var parsed = chains.compactMap(StructuredConfig.Group.init(line:))
        for index in parsed.indices {
            let unique = unique(parsed[index].name, taken: taken)
            taken[unique] = L("节点库中的链路")
            if unique != parsed[index].name { renamed[parsed[index].name] = unique }
            parsed[index].name = unique
        }
        for var chain in parsed {
            chain.members = chain.members.map { renamed[$0] ?? $0 }
            updated = ConfigText.insert(chain.serialised, into: "Proxy Group", of: updated)
            added.append(chain.name)
        }
        return (updated, added)
    }

    // MARK: renaming and removing

    /// How references to `item` read after it is renamed to `new` (or nil when removed).
    static func map(_ item: Item, to new: String?) -> (String) -> String? {
        switch item {
        case .subscription(let old):
            let prefix = subscriptionNodeReference(source: old, name: "")
            return { value in
                guard value.hasPrefix(prefix) else { return value }
                guard let new else { return nil }
                return subscriptionNodeReference(source: new, name: "") + value.dropFirst(prefix.count)
            }
        case .node(let old), .chain(let old):
            return { value in value == old ? new : value }
        }
    }

    /// A profile with its references to `item` renamed to `new`, or removed when `new` is
    /// nil: groups' members, sources and network policies, rules, and `[Node Scope]`.
    static func editing(_ item: Item, to new: String?, inProfile text: String) -> String {
        let reference = map(item, to: new)
        var document = StructuredConfig(text)
        for entry in document.groups {
            var group = entry.value
            group.members = group.members.compactMap(reference)
            if case .subscription(let old) = item {
                group.sources = group.sources.compactMap { $0 == old ? new : $0 }
            }
            if group.isSubnet {
                if let mapped = reference(group.defaultPolicy) { group.defaultPolicy = mapped }
                for index in group.parameters.indices {
                    if var mapping = StructuredConfig.Group.NetworkMapping(parameter: group.parameters[index]), let mapped = reference(mapping.policy) {
                        mapping.policy = mapped
                        group.parameters[index] = mapping.serialised
                    }
                }
            }
            if group != entry.value { document.setGroup(group, at: entry.id) }
        }
        for entry in document.rules {
            guard let mapped = reference(entry.value.policy), mapped != entry.value.policy else { continue }
            var rule = entry.value
            rule.policy = mapped
            document.setRule(rule, at: entry.id)
        }
        var text = document.serialise()
        // Egress guards name their exit too (`policy=`, `nodes=`). A rename follows; a removal
        // never edits a guard (it is blocked while one uses the item, see `impact`).
        if new != nil {
            var guards = EgressGuardSettings(text)
            let before = guards
            for index in guards.entries.indices {
                if let mapped = reference(guards.entries[index].policy) { guards.entries[index].policy = mapped }
                guards.entries[index].nodes = guards.entries[index].nodes.compactMap(reference)
            }
            if guards != before { text = guards.applied(to: text) }
        }
        return editingScope(item, to: new, in: text)
    }

    private static func editingScope(_ item: Item, to new: String?, in text: String) -> String {
        var section = ""
        var out: [String] = []
        let key: String
        switch item { case .subscription: key = "subscription"; case .node, .chain: key = "node" }
        for line in text.components(separatedBy: "\n") {
            let trimmed = StructuredConfig.trim(line)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") { section = trimmed; out.append(line); continue }
            if section == "[Node Scope]", let eq = trimmed.firstIndex(of: "="),
               StructuredConfig.trim(String(trimmed[..<eq])) == key,
               StructuredConfig.trim(String(trimmed[trimmed.index(after: eq)...])).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) == item.name {
                if let new { out.append("\(key) = \(new)") }
                continue
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    /// The library with `item` renamed (definition and chain hops) or removed.
    static func editingLibrary(_ item: Item, to new: String?, in text: String) -> String {
        var updated = text
        switch item {
        case .subscription(let old):
            if let new, let line = ConfigText.lines(of: "Subscription", in: text).first(where: { lineName($0) == old }), let eq = line.firstIndex(of: "=") {
                updated = ConfigText.replace(old, in: "Subscription", with: new + " " + line[eq...], of: updated) ?? updated
            } else if new == nil {
                updated = ConfigText.remove(old, from: "Subscription", of: updated)
            }
        case .node(let old):
            if let new, let line = ConfigText.lines(of: "Proxy", in: text).first(where: { lineName($0) == old }), let eq = line.firstIndex(of: "=") {
                updated = ConfigText.replace(old, in: "Proxy", with: new + " " + line[eq...], of: updated) ?? updated
            } else if new == nil {
                updated = removingLine(old, in: "Proxy", of: updated)
            }
        case .chain(let old):
            if new == nil { updated = removingLine(old, in: "Proxy Group", of: updated) }
        }
        // Chains name their hops; a renamed chain or node is renamed there too.
        let reference = map(item, to: new)
        var document = StructuredConfig(updated)
        for entry in document.groups {
            var chain = entry.value
            if case .chain(let old) = item, chain.name == old, let new { chain.name = new }
            chain.members = chain.members.compactMap(reference)
            if chain != entry.value { document.setGroup(chain, at: entry.id) }
        }
        return document.serialise()
    }

    private static func lineName(_ line: String) -> String? {
        line.split(separator: "=", maxSplits: 1).first.map { StructuredConfig.trim(String($0)) }
    }

    private static func removingLine(_ name: String, in section: String, of text: String) -> String {
        var current = ""
        return text.components(separatedBy: "\n").filter { raw in
            let line = StructuredConfig.trim(raw)
            if line.hasPrefix("["), line.hasSuffix("]") { current = String(line.dropFirst().dropLast()); return true }
            return !(current == section && !line.hasPrefix("#") && lineName(line) == name)
        }.joined(separator: "\n")
    }

    /// What removing `item` does to one profile.
    struct Impact: Equatable {
        var profile: String
        /// Groups that lose members or sources.
        var groups: [String] = []
        /// Of those, the ones left with nothing (they reject traffic).
        var emptied: [String] = []
        /// Rules that use it as their policy: they must be changed first.
        var rules: [String] = []
        /// Network policies of `subnet` groups that send traffic to it (`group: SSID:Home`,
        /// `group: default`): also changed first, since dropping one reroutes that network.
        var networkPolicies: [String] = []
        var scope = false
        var isEmpty: Bool { groups.isEmpty && rules.isEmpty && networkPolicies.isEmpty && !scope }
        /// Whether something must be changed by hand before the removal.
        var blocks: Bool { !rules.isEmpty || !networkPolicies.isEmpty }
    }

    /// `library` is the node library as it is now: a group with `use=*` takes every node, so it
    /// loses the item without its text changing, and is left with nothing when the item was the
    /// last node anywhere (the sheet said 未被任何配置使用 and the group turned to REJECT;).
    /// Without the library, `use=*` groups are left out (nothing to count what remains).
    static func impact(ofRemoving item: Item, in profiles: [(profile: String, text: String)], library: String? = nil) -> [Impact] {
        let reference = map(item, to: nil)
        let left = library.map { contents(of: editingLibrary(item, to: nil, in: $0)) }
        let libraryLeft = left.map { $0.subscriptions.count + $0.nodes.count + $0.chains.count }
        return profiles.compactMap { profile, text in
            var impact = Impact(profile: profile)
            let before = StructuredConfig(text)
            let after = StructuredConfig(editing(item, to: nil, inProfile: text))
            for (old, new) in zip(before.groups.map(\.value), after.groups.map(\.value)) where old != new {
                impact.groups.append(old.name)
                if new.members.isEmpty && new.sources.isEmpty { impact.emptied.append(old.name) }
            }
            if let libraryLeft {
                let ownLeft = ConfigText.lines(of: "Proxy", in: text).count + ConfigText.lines(of: "Subscription", in: text).count
                for group in after.groups.map(\.value) where group.sources.contains("*") && !impact.groups.contains(group.name) {
                    impact.groups.append(group.name)
                    let others = group.members.isEmpty && group.sources.allSatisfy { $0 == "*" }
                    if others && libraryLeft + ownLeft == 0 { impact.emptied.append(group.name) }
                }
            }
            impact.rules = before.rules.map(\.value).filter { reference($0.policy) == nil }.map(\.serialised)
            for group in before.groups.map(\.value) where group.isSubnet {
                if reference(group.defaultPolicy) == nil { impact.networkPolicies.append("\(group.name): default") }
                for mapping in group.networkMappings where reference(mapping.policy) == nil {
                    impact.networkPolicies.append("\(group.name): \(mapping.kind):\(mapping.pattern)")
                }
            }
            // A guard that routes through it would be left pointing at nothing: change it first.
            for entry in EgressGuardSettings(text).entries where reference(entry.policy) == nil || entry.nodes.contains(where: { reference($0) == nil }) {
                impact.networkPolicies.append(L("出口守护") + " \(entry.name)")
            }
            impact.scope = editingScope(item, to: nil, in: text) != text
            return impact.isEmpty ? nil : impact
        }
    }

    /// Library chains that go through `item` (removing it would break them).
    static func chains(through item: Item, in library: String) -> [String] {
        let reference = map(item, to: nil)
        return contents(of: library).chains.filter { chain in chain.name != item.name && chain.members.contains { reference($0) == nil } }.map(\.name)
    }
}

/// A smart profile's `[Node Scope]`: whole subscriptions (new nodes join), single
/// subscription nodes by server identity, manual nodes and chains by name. None means
/// every node.
struct NodeScope: Equatable {
    var subscriptions: [String] = []
    var nodes: [String] = []

    static func read(_ text: String) -> NodeScope? {
        let lines = ConfigText.lines(of: "Node Scope", in: text)
        guard text.components(separatedBy: .newlines).contains(where: { StructuredConfig.trim($0) == "[Node Scope]" }) else { return nil }
        var scope = NodeScope()
        for line in lines {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = StructuredConfig.trim(String(line[..<eq]))
            let value = StructuredConfig.trim(String(line[line.index(after: eq)...])).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if key == "subscription" { scope.subscriptions.append(value) } else if key == "node" { scope.nodes.append(value) }
        }
        return scope
    }

    /// `text` with this scope as its `[Node Scope]`, or without one for every node.
    static func write(_ scope: NodeScope?, in text: String) -> String {
        var current = ""
        var kept: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let line = StructuredConfig.trim(raw)
            if line.hasPrefix("["), line.hasSuffix("]") { current = line; if current == "[Node Scope]" { continue } }
            if current == "[Node Scope]" { continue }
            kept.append(raw)
        }
        var out = kept.joined(separator: "\n")
        guard let scope else { return out }
        let body = scope.subscriptions.map { "subscription = \($0)" } + scope.nodes.map { "node = \($0)" }
        // Before the groups, where a reader looks for what the groups draw on.
        let section = "[Node Scope]\n" + body.joined(separator: "\n") + "\n\n"
        if let range = out.range(of: "[Proxy Group]") { out.insert(contentsOf: section, at: range.lowerBound) } else { out += "\n" + section }
        return out
    }

    /// The scope for a choice made in the picker: whole subscriptions, and single nodes as
    /// catalog ids (subscription nodes) or names (manual nodes, chains).
    static func from(subscriptions: [String], picked: Set<String>, catalog: [SubscriptionNode]) -> NodeScope {
        let whole = Set(subscriptions)
        var nodes: [String] = []
        for id in picked.sorted() {
            if let node = catalog.first(where: { $0.id == id }) {
                guard !whole.contains(node.source), let identity = node.identity else { continue }
                if !nodes.contains(identity) { nodes.append(identity) }
            } else if !nodes.contains(id) { nodes.append(id) }
        }
        return NodeScope(subscriptions: subscriptions, nodes: nodes)
    }

    /// Nodes `source` adds later stay out of this profile: it takes only some of that
    /// subscription's nodes, not the whole subscription. A subscription none of whose nodes
    /// are picked is not used at all, so its new nodes are no news for this profile.
    func leavesOutNewNodes(of source: String, catalog: [SubscriptionNode]) -> Bool {
        guard !subscriptions.contains(source) else { return false }
        let picked = Set(nodes.map { $0.lowercased() })
        return catalog.contains { $0.source == source && $0.identity.map(picked.contains) == true }
    }

    /// What the picker shows ticked for this scope: catalog ids and names.
    func picked(in catalog: [SubscriptionNode]) -> Set<String> {
        var out = Set<String>()
        for key in nodes {
            if key.contains("|") { out.formUnion(catalog.filter { $0.identity == key.lowercased() }.map(\.id)) } else { out.insert(key) }
        }
        return out
    }
}

/// Applying library edits: the library file, every profile that refers to the item, saved
/// node choices and the running core.
extension Core {
    var nodeLibrary: NodeLibrary { NodeLibrary(directory: URL(fileURLWithPath: configPath).deletingLastPathComponent()) }

    /// Writes the library after the core accepts it with the active profile, so a broken
    /// library never reaches the profiles that load it. Checked in a scratch folder beside
    /// the profiles, structurally only: the library's format, names and chain hops, with
    /// nothing downloaded (a new subscription is checked by its preview).
    /// `activeText`: what the active profile is about to become, when the same change
    /// rewrites it too (it is checked as it will be, not as it is).
    func writeLibrary(_ text: String, activeText: String? = nil, expected: String? = nil) async -> String? {
        guard let binary = coreBinary else { return L("找不到 Sluice 内核，重新安装应用") }
        let path = configPath
        let library = nodeLibrary
        let original = expected ?? library.read()
        let profileText = readConfig()
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(".sluice-library-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try await library.writeValidated(text, expected: original) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try text.write(to: dir.appendingPathComponent(NodeLibrary.fileName), atomically: true, encoding: .utf8)
                try (activeText ?? profileText).write(to: dir.appendingPathComponent("check.conf"), atomically: true, encoding: .utf8)
                let (status, out) = await runDownloadTool(binary.path, ["check", "--structure", dir.appendingPathComponent("check.conf").path], timeout: 30)
                guard status == 0 else {
                    throw APIError(message: L("节点库未保存：") + out.replacingOccurrences(of: "error: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines))
                }
                guard configPath == path, readConfig() == profileText else {
                    throw APIError(message: L("当前配置已切换或修改，刷新后重试"))
                }
            }
        } catch { return error.localizedDescription }
        refreshSummary()
        return nil
    }

    /// Saves a chain in the library: new, or `originalName` edited (a new name reaches
    /// every profile through `renameLibraryItem`). Every hop must be a node.
    func saveLibraryChain(_ group: StructuredConfig.Group, originalName: String?, expected: String? = nil) async -> String? {
        do { try ProxyChainChanges.validate(group) } catch { return error.localizedDescription }
        let text = nodeLibrary.read()
        guard expected == nil || text == expected else { return L("节点库已被其他操作修改，刷新后重试") }
        if let problem = NodeLibrary.nameProblem(group.name, library: text, profiles: profileTexts(), except: originalName) { return problem }
        let contents = NodeLibrary.contents(of: text)
        let own = originalName ?? group.name
        let nodes = Set(contents.nodes.map(\.name) + contents.chains.map(\.name).filter { $0 != own })
        guard group.members.allSatisfy({ $0.hasPrefix("@") || nodes.contains($0) }) else { return L("链路的每一跳都必须是节点，不能是策略组") }
        let programs = Set(contents.nodes.filter { ExternalNode(line: $0.line) != nil }.map(\.name))
        if let hop = group.members.dropFirst().first(where: programs.contains) {
            return String(format: L("外部程序节点「%@」仅在本机监听，仅能作为链路的第一跳"), hop)
        }
        var chain = group
        chain.type = "relay"
        if let originalName {
            chain.name = originalName
            guard let updated = ConfigText.replace(originalName, in: "Proxy Group", with: chain.serialised, of: text) else { return L("链路已被删除，刷新后重试") }
            if let error = await writeLibrary(updated, expected: text) { return error }
            if group.name != originalName, let error = await renameLibraryItem(.chain(originalName), to: group.name) { return error }
        } else {
            if let problem = NodeLibrary.nameProblem(chain.name, library: text, profiles: profileTexts()) { return problem }
            let base = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? NodeLibrary.header : text
            if let error = await writeLibrary(ConfigText.insert(chain.serialised, into: "Proxy Group", of: base), expected: text) { return error }
        }
        libraryChanged()
        return nil
    }

    /// Edits a library subscription's source: address, global node exclusion, User-Agent
    /// and update interval, for every profile.
    func editLibrarySubscription(_ name: String, url: String, exclude: String, userAgent: String, intervalHours: Int) async -> String? {
        var url = url.trimmingCharacters(in: .whitespaces)
        let exclude = exclude.trimmingCharacters(in: .whitespaces)
        let userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        guard Self.isSubscriptionURL(url) else { return L("订阅地址须以 http://、https:// 或 file:// 开头") }
        guard ![url, exclude, userAgent].contains(where: { $0.contains(where: { $0.isNewline || "\r\n\"".contains($0) }) }) else { return L("地址、过滤规则和 User-Agent 不能包含换行或双引号") }
        if !exclude.isEmpty, (try? NSRegularExpression(pattern: exclude)) == nil { return L("节点过滤不是有效的正则表达式") }
        let text = nodeLibrary.read()
        let subscriptions = NodeLibrary.contents(of: text).subscriptions
        guard let current = subscriptions.first(where: { $0.name == name }) else { return String(format: L("节点库中不存在「%@」"), name) }
        // A newly named local file is copied into Sluice's folder, as when adding one.
        if url != current.url {
            do { url = try importingSubscriptionFile(url) } catch { return String(format: L("无法读取此文件：%@"), error.localizedDescription) }
        }
        if let other = subscriptions.first(where: { $0.url == url && $0.userAgent == userAgent && $0.name != name }) {
            return String(format: L("节点库中的「%@」已使用此地址"), other.name)
        }
        var line = "\(name) = policy-path=\"\(url)\", update-interval=\(SubscriptionSource.intervalSeconds(hours: intervalHours))"
        if !exclude.isEmpty { line += ", policy-regex-exclude=\"\(exclude)\"" }
        if !userAgent.isEmpty { line += ", user-agent=\"\(userAgent)\"" }
        // What the form does not edit stays as it was: an inclusion filter
        // (`policy-regex-filter`) and any other parameter.
        let edited: Set<String> = ["policy-path", "update-interval", "policy-regex-exclude", "user-agent"]
        if let current = ConfigText.lines(of: "Subscription", in: text).first(where: { StructuredConfig.trim(String($0.split(separator: "=", maxSplits: 1).first ?? "")) == name }),
           let value = current.split(separator: "=", maxSplits: 1).dropFirst().first {
            for part in EgressGuardSettings.split(String(value)) {
                let key = StructuredConfig.trim(String(part.split(separator: "=", maxSplits: 1).first ?? "")).lowercased()
                if !edited.contains(key) { line += ", " + part }
            }
        }
        guard let updated = ConfigText.replace(name, in: "Subscription", with: line, of: text) else { return String(format: L("节点库中不存在「%@」"), name) }
        if let error = await writeLibrary(updated, expected: text) { return error }
        libraryChanged()
        return nil
    }

    func libraryChanged() {
        if state == .running { reload() }
        Task { await loadNodeCatalog(force: true) }
    }

    /// Where local subscription files live: beside the profiles, which the core can always read.
    var subscriptionFilesFolder: URL {
        URL(fileURLWithPath: configPath).deletingLastPathComponent().appendingPathComponent("subscription-files", isDirectory: true)
    }

    /// A local subscription file is copied into Sluice's own folder and used from there, as
    /// Surge does: the core in enhanced mode runs as root under the Helper, and macOS privacy
    /// protection keeps it out of Desktop, Documents, Downloads and iCloud Drive whatever its
    /// privileges. The app, which chose or names the file, reads it once. Other addresses are
    /// returned unchanged, and so is a file already in the folder. The same content reuses its copy.
    func importingSubscriptionFile(_ url: String) throws -> String {
        guard url.hasPrefix("file://"), let source = URL(string: url), source.isFileURL else { return url }
        let folder = subscriptionFilesFolder
        if source.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/") { return url }
        let data = try Data(contentsOf: source)
        guard data.count <= 32 << 20 else { throw APIError(message: L("订阅文件超过 32 MB")) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = source.pathExtension
        let base = source.deletingPathExtension().lastPathComponent
        var target = folder.appendingPathComponent(source.lastPathComponent)
        var number = 2
        while FileManager.default.fileExists(atPath: target.path) {
            if (try? Data(contentsOf: target)) == data { return target.absoluteString }
            target = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        try data.write(to: target, options: .atomic)
        return target.absoluteString
    }

    /// The library subscription that reads `path` (an error message's file), if any.
    func librarySubscription(readingFile path: String) -> SubscriptionSource? {
        NodeLibrary.contents(of: nodeLibrary.read()).subscriptions.first { URL(string: $0.url)?.isFileURL == true && URL(string: $0.url)?.path == path }
    }

    /// The local file a library subscription reads, by the subscription's name.
    func librarySubscriptionFile(named name: String) -> String? {
        NodeLibrary.contents(of: nodeLibrary.read()).subscriptions.first { $0.name == name }
            .flatMap { URL(string: $0.url) }.flatMap { $0.isFileURL ? $0.path : nil }
    }

    /// For a subscription whose file the core cannot read: copies it into Sluice's folder and
    /// points the subscription there. Reading the file may make macOS ask the user once.
    func copySubscriptionFileIntoSluice(path: String) async -> String? {
        guard let source = librarySubscription(readingFile: path) else { return L("节点库中已无使用此文件的订阅") }
        let copied: String
        do { copied = try importingSubscriptionFile(source.url) } catch { return String(format: L("无法读取此文件：%@"), error.localizedDescription) }
        let text = nodeLibrary.read()
        guard let updated = NodeLibrary.replacingPath(of: source.name, with: copied, in: text) else { return String(format: L("节点库中不存在「%@」"), source.name) }
        if let error = await writeLibrary(updated, expected: text) { return error }
        libraryChanged()
        events.post(NoticeCatalog.fileCopied((path as NSString).lastPathComponent, subscription: source.name))
        return nil
    }

    /// The first free “订阅 N”.
    nonisolated static func unnamedSubscription(taken: Set<String>) -> String {
        (1...).lazy.map { String(format: L("订阅 %lld"), $0) }.first { !taken.contains($0) } ?? L("订阅")
    }

    /// Adds a subscription to the library (or finds it, for an address already there).
    /// Returns the name it has there, or why it was not added. A local file is added as a copy in
    /// Sluice's folder (`importingSubscriptionFile`).
    func addLibrarySubscription(name: String, url: String, filter: String = "", userAgent: String = "", intervalHours: Int = 24) async -> (name: String?, error: String?) {
        var url = url.trimmingCharacters(in: .whitespaces)
        let filter = filter.trimmingCharacters(in: .whitespaces)
        let userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        guard Self.isSubscriptionURL(url) else { return (nil, L("订阅地址须以 http://、https:// 或 file:// 开头")) }
        guard ![url, filter, userAgent].contains(where: { $0.contains(where: { $0.isNewline || "\r\n\"".contains($0) }) }) else { return (nil, L("地址、过滤规则和 User-Agent 不能包含换行或双引号")) }
        if !filter.isEmpty, (try? NSRegularExpression(pattern: filter)) == nil { return (nil, L("节点过滤不是有效的正则表达式")) }
        do { url = try importingSubscriptionFile(url) } catch { return (nil, String(format: L("无法读取此文件：%@"), error.localizedDescription)) }
        let library = nodeLibrary
        let text = library.read()
        let profiles = profileTexts()
        let taken = NodeLibrary.takenNames(library: text, profiles: profiles)
        // An unnamed subscription is “订阅 N”, not its address's host: a name is shown
        // everywhere, and the host is what 订阅地址 hides (`PrivacyDisplay`).
        let base = name.trimmingCharacters(in: .whitespaces).isEmpty ? Self.unnamedSubscription(taken: Set(taken.keys)) : name.trimmingCharacters(in: .whitespaces)
        // A taken name gets a number below; only an unusable one is refused.
        do { try SubscriptionChanges.validateName(base) } catch { return (nil, L("名称不能为空，不能以 @、#、; 开头，也不能包含 |、逗号、等号、双引号或换行")) }
        let added = NodeLibrary.addingSubscription(name: base, url: url, filter: filter, userAgent: userAgent, intervalSeconds: SubscriptionSource.intervalSeconds(hours: intervalHours),
                                                   to: text, taken: taken)
        if !added.existed {
            if let error = await writeLibrary(added.text, expected: text) { return (nil, error) }
            libraryChanged()
        }
        return (added.name, nil)
    }

    /// Downloads a subscription once to show what it holds before it is added: nodes,
    /// what cannot be used, and its traffic and expiry. Nothing is saved.
    func previewSubscription(url: String, userAgent: String) async throws -> SubscriptionStatus {
        let url = url.trimmingCharacters(in: .whitespaces)
        let userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        guard Self.isSubscriptionURL(url) else { throw APIError(message: L("订阅地址须以 http://、https:// 或 file:// 开头")) }
        guard ![url, userAgent].contains(where: { $0.contains(where: { $0.isNewline || "\r\n\"".contains($0) }) }) else { throw APIError(message: L("地址和 User-Agent 不能包含换行或双引号")) }
        let name = "Sluice 预览 \(UUID().uuidString.prefix(8))"
        var line = "\(name) = policy-path=\"\(url)\""
        if !userAgent.isEmpty { line += ", user-agent=\"\(userAgent)\"" }
        let text = "[Subscription]\n\(line)\n[Proxy Group]\nP = select, DIRECT, use=\(name)\n[Rule]\nFINAL,P\n"
        let catalog = try await subscriptionCatalog(in: text)
        guard let status = catalog.subscriptions?.first(where: { $0.group == name }) else { throw APIError(message: L("订阅未返回结果")) }
        return status
    }

    /// Reads pasted or file text as nodes (`sluice import-nodes`) and adds them, with
    /// their chains, to the library. Returns the names added and what was skipped.
    func addManualNodes(from text: String) async -> (added: [String], skipped: [SkippedNode], error: String?) {
        guard let binary = coreBinary else { return ([], [], L("找不到 Sluice 内核")) }
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-nodes-\(UUID().uuidString).txt")
        do { try text.write(to: input, atomically: true, encoding: .utf8) } catch { return ([], [], error.localizedDescription) }
        defer { try? FileManager.default.removeItem(at: input) }
        let (status, output) = await runDownloadTool(binary.path, ["import-nodes", input.path])
        struct Parsed: Decodable { let nodes: [String]; let chains: [String]; let skipped: [SkippedNode]; var notices: [String]? }
        guard status == 0, let parsed = try? JSONDecoder().decode(Parsed.self, from: Data(output.utf8)) else {
            return ([], [], output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard !parsed.nodes.isEmpty else {
            let nothing = parsed.notices?.isEmpty == false ? L("粘贴的内容是订阅提示信息，不是节点") : L("未识别到节点")
            return ([], parsed.skipped, parsed.skipped.isEmpty ? nothing : nil)
        }
        let library = nodeLibrary
        let current = library.read()
        let added = NodeLibrary.addingNodes(parsed.nodes, chains: parsed.chains, to: current, taken: NodeLibrary.takenNames(library: current, profiles: profileTexts()))
        if let error = await writeLibrary(added.text, expected: current) { return ([], parsed.skipped, error) }
        libraryChanged()
        return (added.added, parsed.skipped, nil)
    }

    /// Sets a smart profile's node scope (nil: every node).
    func setNodeScope(_ scope: NodeScope?, profile: String) async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，稍后重试") }
        do {
            let text = try profiles().read(profile)
            let updated = NodeScope.write(scope, in: text)
            guard updated != text else { return nil }
            if let error = await saveProfileText(profile, updated, expected: text, choices: nil) { return error }
            Task { await loadNodeCatalog(force: true) }
            return nil
        } catch { return error.localizedDescription }
    }

    /// What removing `item` would do: per profile, and the library chains through it.
    func libraryImpact(ofRemoving item: NodeLibrary.Item) -> (profiles: [NodeLibrary.Impact], chains: [String]) {
        let library = nodeLibrary.read()
        return (NodeLibrary.impact(ofRemoving: item, in: profileTexts(), library: library), NodeLibrary.chains(through: item, in: library))
    }

    /// Renames a library item and every reference to it, in every profile, with saved
    /// node choices following. All or nothing: a profile that cannot be saved puts every
    /// file back as it was.
    func renameLibraryItem(_ item: NodeLibrary.Item, to new: String) async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，稍后重试") }
        let new = new.trimmingCharacters(in: .whitespaces)
        guard new != item.name else { return nil }
        let library = nodeLibrary
        let original = library.read()
        let profiles = profileTexts()
        if let problem = NodeLibrary.nameProblem(new, library: original, profiles: profiles, except: item.name) { return problem }
        let plans = profiles.map { ($0.profile, $0.text, NodeLibrary.editing(item, to: new, inProfile: $0.text)) }.filter { $0.1 != $0.2 }
        let reference = NodeLibrary.map(item, to: new)
        let choices: (String) -> String = { reference($0) ?? $0 }
        // The same item under its new name, mapped back, for undoing saved choices.
        let renamedItem: NodeLibrary.Item
        switch item { case .subscription: renamedItem = .subscription(new); case .node: renamedItem = .node(new); case .chain: renamedItem = .chain(new) }
        let backReference = NodeLibrary.map(renamedItem, to: item.name)
        let back: (String) -> String = { backReference($0) ?? $0 }
        // The library first, unchecked: the active profile still names the old item until
        // its own save below, which the core checks against this library.
        do { try library.write(NodeLibrary.editingLibrary(item, to: new, in: original)) } catch { return L("节点库无法保存：") + error.localizedDescription }
        var saved: [(String, String, String)] = []
        for plan in plans.sorted(by: { a, b in a.0 != activeProfileName && b.0 == activeProfileName }) {
            if let error = await saveProfileText(plan.0, plan.2, expected: plan.1, choices: choices) {
                // Put back what changed, the library last so no profile refers to a missing name.
                for done in saved.reversed() { _ = await saveProfileText(done.0, done.1, expected: done.2, choices: back) }
                try? library.write(original)
                return String(format: L("配置「%@」未重命名，所有修改已撤销：%@"), plan.0, error)
            }
            saved.append(plan)
        }
        // Profiles that only reach the item through `use=*` keep their text, but their saved
        // choices name it too: those follow the rename as well (live ones through the core).
        let untouched = Set(profiles.map(\.profile)).subtracting(plans.map(\.0))
        if let store = try? self.profiles() {
            for name in untouched {
                if name == activeProfileName, state == .running, let api {
                    for group in groups.filter(\.isSelectable) where choices(group.selected) != group.selected {
                        try? await api.select(group: group.group, option: choices(group.selected))
                    }
                } else {
                    try? SelectionFiles(config: store.url(for: name)).rename(choices)
                }
            }
        }
        if case .subscription(let old) = item { renameSubscriptionTraffic(from: old, to: new) }
        libraryChanged()
        return nil
    }

    /// Removes a library item and every reference to it. Refused while a rule, a network
    /// policy or a chain goes through it, since those are changed by hand.
    func removeLibraryItem(_ item: NodeLibrary.Item) async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，稍后重试") }
        let (impacts, chains) = libraryImpact(ofRemoving: item)
        if !chains.isEmpty { return String(format: L("链路「%@」经过此项，先修改这些链路"), chains.joined(separator: L("、"))) }
        if let blocked = impacts.first(where: \.blocks) {
            let what = (blocked.rules + blocked.networkPolicies).prefix(3).joined(separator: L("；"))
            return String(format: L("配置「%@」的规则或网络策略直接引用此项（%@），先修改"), blocked.profile, what)
        }
        let library = nodeLibrary
        let original = library.read()
        let profiles = profileTexts()
        var saved: [(String, String, String)] = []
        for (profile, text) in profiles.sorted(by: { a, b in a.profile != activeProfileName && b.profile == activeProfileName }) {
            let updated = NodeLibrary.editing(item, to: nil, inProfile: text)
            guard updated != text else { continue }
            if let error = await saveProfileText(profile, updated, expected: text, choices: nil) {
                for done in saved.reversed() { _ = await saveProfileText(done.0, done.1, expected: done.2, choices: nil) }
                return String(format: L("配置「%@」未修改，所有修改已撤销：%@"), profile, error)
            }
            saved.append((profile, text, updated))
        }
        let edited = NodeLibrary.editingLibrary(item, to: nil, in: original)
        if let error = await writeLibrary(edited, expected: original) {
            for done in saved.reversed() { _ = await saveProfileText(done.0, done.1, expected: done.2, choices: nil) }
            return error
        }
        if case .subscription(let name) = item { forgetSubscription(name) }
        libraryChanged()
        offerUndo(String(format: L("已删除%@「%@」"), item.kind, item.name)) { [weak self] in
            if case .subscription(let name) = item { self?.rememberSubscription(name) }
            return await self?.restoreLibraryRemoval(library: (original, edited), profiles: saved)
        }
        return nil
    }

    /// Undoes `removeLibraryItem`: the library first, so the profiles' references resolve
    /// again, then each profile, each only if nothing changed it after the removal.
    private func restoreLibraryRemoval(library: (before: String, after: String), profiles: [(String, String, String)]) async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，稍后重试") }
        if let error = await writeLibrary(library.before, expected: library.after) { return error }
        var failed: [String] = []
        for (profile, before, after) in profiles {
            if await saveProfileText(profile, before, expected: after, choices: nil) != nil { failed.append(profile) }
        }
        libraryChanged()
        return failed.isEmpty ? nil : String(format: L("节点已恢复，配置「%@」在删除后又被修改，未恢复其中的引用"), failed.joined(separator: L("、")))
    }
}
