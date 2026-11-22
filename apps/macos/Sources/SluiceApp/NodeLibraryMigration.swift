import Foundation

/// The one-time move from nodes kept in each profile to the shared node library.
///
/// Pure text work: every profile's text and the old library files go in, the new node
/// library and every profile's new text come out, with what was renamed (so saved node
/// choices follow), notes for the user, and what the core still has to resolve (a
/// smart profile's filtered subscription becomes single nodes in its scope). `Core`
/// detaches managed imports before, and checks, backs up and writes after.
///
/// What moves: a profile's own node subscriptions (`[Subscription]` lines that are not
/// a template or a managed source), `Name = library` references to the first library
/// (`subscriptions.library`), its manual nodes (`[Proxy]`), its chains made only of nodes,
/// and legacy `Group = …, policy-path=…` groups (split into a subscription and a group
/// that uses it). A source is one library subscription per address and User-Agent; names
/// are unique across the library and every profile's policy groups.
enum NodeLibraryMigration {
    struct ProfileResult: Equatable {
        var text: String
        /// Old reference → new reference, for saved node choices.
        var renames: [String: String] = [:]
        /// What the user should look at in this profile after the move.
        var notes: [String] = []
    }

    /// A smart profile whose subscription had its own filter there: the nodes it kept
    /// are pinned in the profile's node scope once the core lists them.
    struct ScopeRequest: Equatable {
        var profile: String
        var subscription: String
        var filter: String
        var exclude: String
    }

    struct Result: Equatable {
        var library: String
        var profiles: [String: ProfileResult] = [:]
        var scopeRequests: [ScopeRequest] = []
        var moved = (subscriptions: 0, nodes: 0, chains: 0)
        static func == (a: Result, b: Result) -> Bool {
            a.library == b.library && a.profiles == b.profiles && a.scopeRequests == b.scopeRequests
                && a.moved.subscriptions == b.moved.subscriptions && a.moved.nodes == b.moved.nodes && a.moved.chains == b.moved.chains
        }
    }

    /// Whether `text` still holds anything the move takes.
    static func needsMigration(_ text: String) -> Bool {
        let subscriptions = ConfigText.lines(of: "Subscription", in: text).contains { line in
            let lower = line.lowercased().replacingOccurrences(of: " ", with: "")
            return !lower.contains("template=true") && !lower.contains("import-groups=true")
        }
        let legacy = StructuredConfig(text).groups.contains { $0.value.parameter("policy-path") != nil }
        return subscriptions || legacy || !ConfigText.lines(of: "Proxy", in: text).isEmpty
            || StructuredConfig(text).chainNodes.contains { chain in chain.value.members.allSatisfy { isNode($0, in: text) } }
    }

    private static func isNode(_ member: String, in text: String) -> Bool {
        member.hasPrefix("@") || ConfigText.lines(of: "Proxy", in: text).contains { lineName($0) == member }
    }

    static func lineName(_ line: String) -> String? {
        line.split(separator: "=", maxSplits: 1).first.map { StructuredConfig.trim(String($0)) }
    }

    private static func lineValue(_ line: String) -> String {
        line.split(separator: "=", maxSplits: 1).dropFirst().first.map { StructuredConfig.trim(String($0)) } ?? ""
    }

    /// A `[Subscription]` line's parameters, read as a group's.
    private static func parameters(_ name: String, _ value: String) -> StructuredConfig.Group? {
        StructuredConfig.Group(line: "\(name) = select, \(value)")
    }

    private static func unquoted(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    /// One node source as it stands in a profile.
    private struct Source {
        var profile: String
        var name: String
        var url: String
        var userAgent: String
        var interval: Int
        var filter: String
        var exclude: String
        var key: String { url + "\u{0}" + userAgent }
    }

    /// Every name a profile defines itself: its subscriptions, nodes and policy groups.
    /// A profile the move leaves alone keeps these, so the library never takes one.
    static func ownNames(_ text: String) -> Set<String> {
        Set(StructuredConfig(text).subscriptionNames + ConfigText.lines(of: "Proxy", in: text).compactMap(lineName)
            + StructuredConfig(text).groups.map(\.value.name))
    }

    static func migrate(profiles: [(name: String, text: String)], library existing: String = "", legacyLibrary: String = "", reserved: Set<String> = []) -> Result {
        let smartProfiles = Set(profiles.filter { ProfileKind.of($0.text) != .custom && isSmart($0.text) }.map(\.name))
        // Names every profile's policy groups use (legacy source groups keep theirs as groups).
        var groupNames: Set<String> = []
        for profile in profiles {
            for group in StructuredConfig(profile.text).groups.map(\.value) where !group.name.hasPrefix("@") { groupNames.insert(group.name) }
        }
        let current = NodeLibrary.contents(of: existing)
        var taken: Set<String> = groupNames.union(current.names).union(["DIRECT", "REJECT"]).union(reserved)
        var library = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? NodeLibrary.header : existing
        var result = Result(library: library)
        let legacyEntries = Dictionary(SubscriptionLibrary.entries(in: legacyLibrary).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

        func uniqueName(_ base: String, profile: String) -> String {
            var name = base
            if taken.contains(name) { name = "\(base)（\(profile)）" }
            var n = 2
            while taken.contains(name) { name = "\(base)（\(profile)）\(n)"; n += 1 }
            taken.insert(name)
            return name
        }

        // 1. Every source, in profile order.
        var sources: [Source] = []
        for profile in profiles {
            for line in ConfigText.lines(of: "Subscription", in: profile.text) {
                guard let name = lineName(line), let group = parameters(name, lineValue(line)) else { continue }
                let value = lineValue(line)
                if value == "library" || value.hasPrefix("library,") || value.hasPrefix("library ,") {
                    guard let entry = legacyEntries[name] else { continue }
                    sources.append(Source(profile: profile.name, name: name, url: entry.url, userAgent: entry.userAgent, interval: entry.intervalSeconds,
                                          filter: unquoted(group.parameter("policy-regex-filter")).isEmpty ? entry.filter : unquoted(group.parameter("policy-regex-filter")),
                                          exclude: unquoted(group.parameter("policy-regex-exclude"))))
                    continue
                }
                guard let path = group.parameter("policy-path"), group.parameter("template") != "true", group.parameter("import-groups") != "true" else { continue }
                sources.append(Source(profile: profile.name, name: name, url: unquoted(path), userAgent: unquoted(group.parameter("user-agent")),
                                      interval: Int(group.parameter("update-interval") ?? "") ?? 86400,
                                      filter: unquoted(group.parameter("policy-regex-filter")), exclude: unquoted(group.parameter("policy-regex-exclude"))))
            }
            for group in StructuredConfig(profile.text).groups.map(\.value) {
                guard let path = group.parameter("policy-path") else { continue }
                sources.append(Source(profile: profile.name, name: "\u{1}legacy:" + group.name, url: unquoted(path), userAgent: unquoted(group.parameter("user-agent")),
                                      interval: Int(group.parameter("update-interval") ?? "") ?? 86400,
                                      filter: unquoted(group.parameter("policy-regex-filter")), exclude: unquoted(group.parameter("policy-regex-exclude"))))
            }
        }
        // 2. One library subscription per address and User-Agent.
        var entryName: [String: String] = [:]
        for entry in current.subscriptions { entryName[entry.url + "\u{0}" + entry.userAgent] = entry.name }
        var filters: [String: Set<String>] = [:]
        for source in sources { filters[source.key, default: []].insert(source.filter + "\u{0}" + source.exclude) }
        for source in sources where entryName[source.key] == nil {
            let base = source.name.hasPrefix("\u{1}legacy:") ? String(source.name.dropFirst("\u{1}legacy:".count)) + " 订阅" : source.name
            let name = uniqueName(base, profile: source.profile)
            entryName[source.key] = name
            // A filter every profile agrees on moves with the source.
            let shared = filters[source.key]?.count == 1 ? (source.filter, source.exclude) : ("", "")
            var line = "\(name) = policy-path=\"\(source.url)\", update-interval=\(max(3600, source.interval))"
            if !shared.0.isEmpty { line += ", policy-regex-filter=\"\(shared.0)\"" }
            if !shared.1.isEmpty { line += ", policy-regex-exclude=\"\(shared.1)\"" }
            if !source.userAgent.isEmpty { line += ", user-agent=\"\(source.userAgent)\"" }
            library = ConfigText.insert(line, into: "Subscription", of: library)
            result.moved.subscriptions += 1
        }
        // 3. Manual nodes: the same definition under the same name is one node.
        var nodeName: [String: String] = Dictionary(current.nodes.map { ($0.name + "\u{0}" + lineValue($0.line), $0.name) }, uniquingKeysWith: { first, _ in first })
        for profile in profiles {
            for line in ConfigText.lines(of: "Proxy", in: profile.text) {
                guard let name = lineName(line) else { continue }
                let key = name + "\u{0}" + lineValue(line)
                guard nodeName[key] == nil else { continue }
                let unique = uniqueName(name, profile: profile.name)
                nodeName[key] = unique
                library = ConfigText.insert("\(unique) = \(lineValue(line))", into: "Proxy", of: library)
                result.moved.nodes += 1
            }
        }
        // 4. Each profile: references renamed, moved lines gone, chains of nodes moved.
        var chainName: [String: String] = Dictionary(current.chains.map { ($0.members.joined(separator: "\u{0}"), $0.name) }, uniquingKeysWith: { first, _ in first })
        let allSubscriptions = Set(NodeLibrary.contents(of: library).subscriptions.map(\.name))
        for profile in profiles {
            var outcome = ProfileResult(text: profile.text)
            var renames: [String: String] = [:]            // plain names (nodes, chains)
            var sourceRenames: [String: String] = [:]      // subscription names, as @source/ prefixes
            var used: [String] = []
            var text = profile.text
            for source in sources where source.profile == profile.name {
                guard let name = entryName[source.key] else { continue }
                used.append(name)
                if source.name.hasPrefix("\u{1}legacy:") {
                    let group = String(source.name.dropFirst("\u{1}legacy:".count))
                    text = convertLegacyGroup(group, to: name, filter: source.filter, exclude: source.exclude, in: text)
                    sourceRenames[group] = name
                    continue
                }
                if source.name != name { sourceRenames[source.name] = name }
                text = removingLine(source.name, in: "Subscription", of: text)
                // A filter only this profile has stays with it.
                if filters[source.key]?.count ?? 0 > 1, !(source.filter.isEmpty && source.exclude.isEmpty) {
                    if smartProfiles.contains(profile.name) {
                        result.scopeRequests.append(ScopeRequest(profile: profile.name, subscription: name, filter: source.filter, exclude: source.exclude))
                    } else {
                        let (filtered, mixed) = movingFilter(of: source.name, filter: source.filter, exclude: source.exclude, in: text)
                        text = filtered
                        for group in mixed {
                            outcome.notes.append(String(format: L("策略组「%@」除了订阅「%@」还用了其他订阅，这个订阅原来的节点过滤没有搬过去，请检查"), group, name))
                        }
                    }
                }
            }
            for line in ConfigText.lines(of: "Proxy", in: profile.text) {
                guard let name = lineName(line), let unique = nodeName[name + "\u{0}" + lineValue(line)] else { continue }
                if unique != name { renames[name] = unique }
                text = removingLine(name, in: "Proxy", of: text)
            }
            // Renames first, so chains compare by their library members.
            for (old, new) in sourceRenames { text = NodeLibrary.editing(.subscription(old), to: new, inProfile: text) }
            for (old, new) in renames { text = NodeLibrary.editing(.node(old), to: new, inProfile: text) }
            var document = StructuredConfig(text)
            var movedChains: [String] = []
            for entry in document.chainNodes {
                let chain = entry.value
                let manual = Set(NodeLibrary.contents(of: library).nodes.map(\.name))
                // Relays made for an import's dialer-proxy carry the node's own name; they stay.
                let dialer = chain.members.count == 2 && chain.members[1].hasPrefix("@") && chain.members[1].hasSuffix("/" + subscriptionNodeReference(source: "x", name: chain.name).dropFirst("@x/".count))
                guard !dialer, chain.members.allSatisfy({ $0.hasPrefix("@") || manual.contains($0) || movedChains.contains($0) || chainName.values.contains($0) }) else { continue }
                let key = chain.members.joined(separator: "\u{0}")
                if let existing = chainName[key] {
                    if existing != chain.name { renames[chain.name] = existing }
                } else {
                    let unique = groupNames.contains(chain.name) && !otherProfilesUse(chain.name, besides: profile.name, in: profiles) ? chain.name : uniqueName(chain.name, profile: profile.name)
                    taken.insert(unique)
                    var moved = chain
                    moved.name = unique
                    library = ConfigText.insert(moved.serialised, into: "Proxy Group", of: library)
                    chainName[key] = unique
                    if unique != chain.name { renames[chain.name] = unique }
                    result.moved.chains += 1
                }
                movedChains.append(chainName[key]!)
                document.removeEntries(at: [entry.id])
            }
            text = document.serialise()
            for (old, new) in renames where !ConfigText.lines(of: "Proxy", in: profile.text).contains(where: { lineName($0) == old }) {
                text = NodeLibrary.editing(.chain(old), to: new, inProfile: text)
            }
            // A smart profile that used everything keeps every node; otherwise its own.
            if smartProfiles.contains(profile.name) {
                let ownNodes = ConfigText.lines(of: "Proxy", in: profile.text).compactMap { line in lineName(line).flatMap { nodeName[$0 + "\u{0}" + lineValue(line)] } }
                let everything = Set(used) == allSubscriptions && Set(ownNodes) == Set(NodeLibrary.contents(of: library).nodes.map(\.name))
                    && movedChains.count == NodeLibrary.contents(of: library).chains.count
                // A filtered subscription is resolved into single nodes later (step 5), which needs
                // an explicit scope: with one, the other subscriptions it used must be listed too,
                // or the scope would end up holding only the filtered nodes.
                let filtered = result.scopeRequests.contains { $0.profile == profile.name }
                if (!everything || filtered) && !(used.isEmpty && ownNodes.isEmpty) {
                    let scope = NodeScope(subscriptions: Array(Set(used)).sorted().filter { name in !result.scopeRequests.contains { $0.profile == profile.name && $0.subscription == name } },
                                          nodes: ownNodes + movedChains)
                    text = NodeScope.write(scope, in: text)
                }
                // The template's include-all now means the scope; the default exit too.
                text = text.replacingOccurrences(of: "默认出口 = select, use=" + used.joined(separator: "|"), with: "默认出口 = select, use=*")
            }
            outcome.text = text
            for (old, new) in sourceRenames {
                outcome.renames[subscriptionNodeReference(source: old, name: "")] = subscriptionNodeReference(source: new, name: "")
            }
            for (old, new) in renames { outcome.renames[old] = new }
            result.profiles[profile.name] = outcome
        }
        result.library = library
        return result
    }

    private static func isSmart(_ text: String) -> Bool {
        if case .smart = ProfileKind.of(text) { return true }
        return false
    }

    private static func otherProfilesUse(_ name: String, besides profile: String, in profiles: [(name: String, text: String)]) -> Bool {
        profiles.contains { $0.name != profile && StructuredConfig($0.text).groups.contains { $0.value.name == name } }
    }

    /// `Group = type, policy-path=…, …` becomes `Group = type, …, use=<subscription>`, with
    /// its name filter as the group's node filter.
    private static func convertLegacyGroup(_ name: String, to subscription: String, filter: String, exclude: String, in text: String) -> String {
        var document = StructuredConfig(text)
        guard let entry = document.groups.first(where: { $0.value.name == name }) else { return text }
        var group = entry.value
        for key in ["policy-path", "policy-regex-filter", "policy-regex-exclude", "update-interval", "user-agent"] { group.setParameter(key, to: "") }
        group.sources = group.sources + [subscription]
        if !filter.isEmpty && group.nodeFilter.isEmpty { group.setParameter("node-filter", to: "\"\(filter)\"") }
        if !exclude.isEmpty && group.parameter("node-exclude-filter") == nil { group.setParameter("node-exclude-filter", to: "\"\(exclude)\"") }
        document.setGroup(group, at: entry.id)
        return document.serialise()
    }

    /// A profile's own filter on `source` moved onto the groups that draw only on it.
    /// Returns the text and the groups that mix it with other sources (left unfiltered).
    private static func movingFilter(of source: String, filter: String, exclude: String, in text: String) -> (String, [String]) {
        var document = StructuredConfig(text)
        var mixed: [String] = []
        for entry in document.groups where entry.value.sources.contains(source) {
            var group = entry.value
            guard group.sources == [source] else { mixed.append(group.name); continue }
            if !filter.isEmpty {
                let own = unquoted(group.parameter("node-filter"))
                group.setParameter("node-filter", to: "\"" + (own.isEmpty ? filter : "(?=.*(?:\(own)))(?=.*(?:\(filter)))") + "\"")
            }
            if !exclude.isEmpty {
                let own = unquoted(group.parameter("node-exclude-filter"))
                group.setParameter("node-exclude-filter", to: "\"" + (own.isEmpty ? exclude : "(?:\(own))|(?:\(exclude))") + "\"")
            }
            document.setGroup(group, at: entry.id)
        }
        return (document.serialise(), mixed)
    }

    private static func removingLine(_ name: String, in section: String, of text: String) -> String {
        var current = ""
        return text.components(separatedBy: "\n").filter { raw in
            let line = StructuredConfig.trim(raw)
            if line.hasPrefix("["), line.hasSuffix("]") { current = String(line.dropFirst().dropLast()); return true }
            return !(current == section && !line.hasPrefix("#") && lineName(line) == name)
        }.joined(separator: "\n")
    }
}

/// What the last move into the node library did, for the nodes page and the profile list.
struct NodeLibraryMigrationReport: Codable, Equatable {
    var at: Date
    /// The folder holding every file as it was before.
    var backup: String
    var moved: [Int]
    /// Profiles left as they were, with why: the user decides what to do with them.
    var needsAttention: [String: String] = [:]
    /// Things to look at in profiles that did move.
    var notes: [String: [String]] = [:]
    var restored = false

    static let key = "nodeLibrary.migration.v1"
    static let restoreWindow: TimeInterval = 30 * 86400
    var canRestore: Bool { !restored && Date().timeIntervalSince(at) < Self.restoreWindow && FileManager.default.fileExists(atPath: backup) }
}

extension Core {
    var migrationReport: NodeLibraryMigrationReport? {
        guard let data = preferences.data(forKey: NodeLibraryMigrationReport.key) else { return nil }
        return try? JSONDecoder().decode(NodeLibraryMigrationReport.self, from: data)
    }

    private func saveMigrationReport(_ report: NodeLibraryMigrationReport) {
        objectWillChange.send()
        if let data = try? JSONEncoder().encode(report) { preferences.set(data, forKey: NodeLibraryMigrationReport.key) }
    }

    /// Moves every profile's own nodes into the node library, once (see
    /// `NodeLibraryMigration`). Everything is backed up first; managed imports are detached
    /// from their last download; a profile that cannot be detached or that the core will not
    /// load afterwards is left exactly as it was and listed for the user.
    func migrateToNodeLibraryIfNeeded() async {
        guard migrationReport == nil, let store = try? profiles(), let binary = coreBinary else { return }
        let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        let legacyFile = dir.appendingPathComponent(SubscriptionLibrary.fileName)
        let legacy = (try? String(contentsOf: legacyFile, encoding: .utf8)) ?? ""
        let originalPath = configPath
        let originalLibrary = nodeLibrary.read()
        let originals = profileTexts()
        var texts = originals
        var detachedRenames: [String: [String: String]] = [:]
        var originalStates: [URL: Data?] = [:]
        do {
            for (name, _) in originals {
                for file in store.stateURLs(for: name) { originalStates[file] = .some(try ProfileFileEdits.read(file)) }
            }
        } catch { appendLog(level: "ERROR", message: "节点库迁移没有进行：\(error.localizedDescription)"); return }
        let managed = texts.filter { if case .managed = ProfileKind.of($0.text) { return true }; return false }.map(\.profile)
        guard texts.contains(where: { NodeLibraryMigration.needsMigration($0.text) }) || !managed.isEmpty || !legacy.isEmpty else {
            saveMigrationReport(NodeLibraryMigrationReport(at: Date(), backup: "", moved: [0, 0, 0], restored: true))
            return
        }
        // 1. Back up every file this touches.
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = dir.appendingPathComponent(".backup-\(stamp)")
        do {
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            for (name, _) in texts {
                for file in [store.url(for: name)] + store.stateURLs(for: name) where FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.copyItem(at: file, to: backup.appendingPathComponent(file.lastPathComponent))
                }
            }
            for file in [legacyFile, nodeLibrary.file] where FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.copyItem(at: file, to: backup.appendingPathComponent(file.lastPathComponent))
            }
        } catch {
            appendLog(level: "ERROR", message: "节点库迁移没有进行：无法备份（\(error.localizedDescription)）")
            return
        }
        var report = NodeLibraryMigrationReport(at: Date(), backup: backup.path, moved: [0, 0, 0])
        // 2. Managed imports become custom profiles from their last download.
        for name in managed {
            let (status, output) = await runDownloadTool(binary.path, ["detach-profile", store.url(for: name).path])
            struct Detached: Decodable { let text: String; let renames: [String: String] }
            guard status == 0, let detached = try? JSONDecoder().decode(Detached.self, from: Data(output.utf8)) else {
                report.needsAttention[name] = L("这份完整导入的配置无法从来源转换（") + output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200) + L("），没有改动")
                texts.removeAll { $0.profile == name }
                continue
            }
            detachedRenames[name] = detached.renames
            if let index = texts.firstIndex(where: { $0.profile == name }) { texts[index].text = detached.text }
        }
        // 3. The move itself; names of the profiles left alone stay theirs.
        func reserved() -> Set<String> {
            originals.filter { report.needsAttention[$0.profile] != nil }.reduce(into: Set<String>()) { $0.formUnion(NodeLibraryMigration.ownNames($1.text)) }
        }
        var result = NodeLibraryMigration.migrate(profiles: texts.map { ($0.profile, $0.text) }, library: originalLibrary, legacyLibrary: legacy, reserved: reserved())
        var updated = result.profiles
        // 5. Every profile must load with the new library, the ones left alone included. One
        // that does not is left alone too, and the move is worked out again without it.
        let check = dir.appendingPathComponent(".sluice-migration-check-\(UUID().uuidString)")
        do { try FileManager.default.createDirectory(at: check, withIntermediateDirectories: true) }
        catch { appendLog(level: "ERROR", message: "节点库迁移没有进行：\(error.localizedDescription)"); return }
        defer { try? FileManager.default.removeItem(at: check) }
        while true {
            do { try result.library.write(to: check.appendingPathComponent(NodeLibrary.fileName), atomically: true, encoding: .utf8) }
            catch { appendLog(level: "ERROR", message: "节点库迁移没有进行：\(error.localizedDescription)"); return }
            var failed = false
            let candidates = updated.map { ($0.key, $0.value.text) } + originals.filter { report.needsAttention[$0.profile] != nil }.map { ($0.profile, $0.text) }
            for (name, text) in candidates {
                let file = check.appendingPathComponent("check.conf")
                do { try text.write(to: file, atomically: true, encoding: .utf8) }
                catch { appendLog(level: "ERROR", message: "节点库迁移没有进行：\(error.localizedDescription)"); return }
                let (status, output) = await runDownloadTool(binary.path, ["check", "--structure", file.path])
                guard status != 0 else { continue }
                if updated[name] != nil {
                    report.needsAttention[name] = L("迁移后这份配置无法载入（") + output.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200) + L("），没有改动")
                    texts.removeAll { $0.profile == name }
                    failed = true
                } else {
                    // A managed import may already be unreadable before the move. Only a
                    // newly introduced failure prevents otherwise independent migrations.
                    do { try originalLibrary.write(to: check.appendingPathComponent(NodeLibrary.fileName), atomically: true, encoding: .utf8) }
                    catch { appendLog(level: "ERROR", message: "节点库迁移没有进行：\(error.localizedDescription)"); return }
                    let (before, _) = await runDownloadTool(binary.path, ["check", "--structure", file.path])
                    do { try result.library.write(to: check.appendingPathComponent(NodeLibrary.fileName), atomically: true, encoding: .utf8) }
                    catch { appendLog(level: "ERROR", message: "节点库迁移没有进行：\(error.localizedDescription)"); return }
                    if before == 0 {
                        appendLog(level: "ERROR", message: "节点库迁移没有进行：保留的配置「\(name)」无法与新节点库一起载入")
                        return
                    }
                }
            }
            guard failed else { break }
            result = NodeLibraryMigration.migrate(profiles: texts.map { ($0.profile, $0.text) }, library: originalLibrary, legacyLibrary: legacy, reserved: reserved())
            updated = result.profiles.filter { report.needsAttention[$0.key] == nil }
        }
        // 4. A smart profile's own filter on a subscription: pin the nodes it kept.
        for request in result.scopeRequests {
            guard var profile = updated[request.profile] else { continue }
            let draft = dir.appendingPathComponent(".sluice-scope-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: draft) }
            let line = ConfigText.lines(of: "Subscription", in: result.library).first { NodeLibraryMigration.lineName($0) == request.subscription } ?? ""
            var probe = "[Subscription]\n\(line)"
            if !request.filter.isEmpty { probe += ", policy-regex-filter=\"\(request.filter)\"" }
            if !request.exclude.isEmpty { probe += ", policy-regex-exclude=\"\(request.exclude)\"" }
            try? (probe + "\n").write(to: draft.appendingPathComponent("probe.conf"), atomically: true, encoding: .utf8)
            let (status, output) = await runDownloadTool(binary.path, ["nodes", draft.appendingPathComponent("probe.conf").path])
            let nodes = status == 0 ? ((try? JSONDecoder().decode([SubscriptionNode].self, from: Data(output.utf8))) ?? []) : []
            var scope = NodeScope.read(profile.text) ?? NodeScope()
            guard !nodes.isEmpty else {
                appendLog(level: "ERROR", message: "节点库迁移没有进行：无法列出「\(request.profile)」过滤后保留的节点，原配置保持不变")
                return
            }
            for identity in nodes.compactMap(\.identity) where !scope.nodes.contains(identity) { scope.nodes.append(identity) }
            profile.text = NodeScope.write(scope, in: profile.text)
            updated[request.profile] = profile
        }
        // 6. Prepare all files and saved choices, then publish with rollback on errors.
        guard configPath == originalPath, nodeLibrary.read() == originalLibrary, !Task.isCancelled else { return }
        do {
            for (name, text) in originals {
                guard try store.read(name) == text else { throw APIError(message: L("配置或状态文件已被其他操作修改：") + name) }
            }
            for (file, data) in originalStates {
                guard try ProfileFileEdits.read(file) == data else { throw APIError(message: L("配置或状态文件已被其他操作修改：") + file.lastPathComponent) }
            }
            var changes: [ProfileFileEdits.Change] = [
                .init(url: nodeLibrary.file, original: try ProfileFileEdits.read(nodeLibrary.file), updated: Data(result.library.utf8))
            ]
            for (name, profile) in updated {
                guard let original = originals.first(where: { $0.profile == name })?.text else { continue }
                changes.append(.init(url: store.url(for: name), original: Data(original.utf8), updated: Data(profile.text.utf8)))
                let detached = detachedRenames[name] ?? [:]
                let renames = profile.renames
                let states = try SelectionFiles(config: store.url(for: name)).changes { value in
                    let value = detached[value] ?? value
                    return renames.reduce(value) { result, pair in
                        pair.key.hasPrefix("@") ? (result.hasPrefix(pair.key) ? pair.value + result.dropFirst(pair.key.count) : result) : (result == pair.key ? pair.value : result)
                    }
                }
                for state in states {
                    guard originalStates[state.url] == .some(state.original) else {
                        throw APIError(message: L("配置或状态文件已被其他操作修改：") + state.url.lastPathComponent)
                    }
                }
                changes += states
                if !profile.notes.isEmpty { report.notes[name] = profile.notes }
            }
            if !legacy.isEmpty { changes.append(.init(url: legacyFile, original: Data(legacy.utf8), updated: nil)) }
            try ProfileFileEdits.apply(changes)
        } catch {
            appendLog(level: "ERROR", message: "节点库迁移没有进行：\(error.localizedDescription)")
            return
        }
        report.moved = [result.moved.subscriptions, result.moved.nodes, result.moved.chains]
        saveMigrationReport(report)
        refreshProfiles()
        events.post(.info, title: L("节点已移入节点库"),
                    detail: String(format: L("订阅 %lld 个、节点 %lld 个、链路 %lld 条，现在所有配置共用；需要处理的配置 %lld 份。30 天内可以在节点页恢复到升级前"),
                                   result.moved.subscriptions, result.moved.nodes, result.moved.chains, report.needsAttention.count))
        if state == .running { reload() }
        Task { await loadNodeCatalog(force: true) }
    }

    /// Puts every file back from the backup the move made, and removes the node library
    /// when there was none before. Profiles keep working with their own nodes again.
    func restoreNodeLibraryBackup() async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，请稍后再试") }
        guard var report = migrationReport, report.canRestore else { return L("没有可以恢复的备份") }
        let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        let backup = URL(fileURLWithPath: report.backup)
        do {
            let files = try FileManager.default.contentsOfDirectory(at: backup, includingPropertiesForKeys: nil)
            var changes: [ProfileFileEdits.Change] = []
            if !files.contains(where: { $0.lastPathComponent == NodeLibrary.fileName }) {
                changes.append(.init(url: nodeLibrary.file, original: try ProfileFileEdits.read(nodeLibrary.file), updated: nil))
            }
            for file in files {
                let target = dir.appendingPathComponent(file.lastPathComponent)
                changes.append(.init(url: target, original: try ProfileFileEdits.read(target), updated: try ProfileFileEdits.read(file)))
            }
            try ProfileFileEdits.apply(changes)
        } catch { return L("没有完全恢复：") + error.localizedDescription }
        report.restored = true
        saveMigrationReport(report)
        refreshProfiles()
        if state == .running { reload() }
        Task { await loadNodeCatalog(force: true) }
        return nil
    }
}

extension Core {
    /// A profile the move left alone, made custom by hand: its managed sources keep only the
    /// groups and rules already written locally (upstream ones are dropped), then its nodes
    /// move to the library like everyone else's.
    func convertKeepingLocalRules(_ name: String) async -> String? {
        guard canChangeProfile else { return L("内核正在应用配置，请稍后再试") }
        do {
            let store = try profiles()
            let text = try store.read(name)
            var current = ""
            let plain = text.components(separatedBy: "\n").compactMap { raw -> String? in
                let line = StructuredConfig.trim(raw)
                if line.hasPrefix("["), line.hasSuffix("]") { current = line; return raw }
                if current == "[Rule]", line.uppercased().hasPrefix("SUBSCRIPTION-RULES,") { return nil }
                if current == "[Subscription]", !line.lowercased().contains("template=true") {
                    return raw.replacingOccurrences(of: #",\s*import-(?:groups|rules)\s*=\s*true"#, with: "", options: .regularExpression)
                }
                return raw
            }.joined(separator: "\n")
            let others = migrationReport?.needsAttention.keys.filter { $0 != name } ?? []
            let reserved = others.reduce(into: Set<String>()) { names, other in names.formUnion(NodeLibraryMigration.ownNames((try? store.read(other)) ?? "")) }
            let result = NodeLibraryMigration.migrate(profiles: [(name, plain)], library: nodeLibrary.read(), reserved: reserved)
            guard let profile = result.profiles[name] else { return nil }
            if let error = await writeLibrary(result.library, activeText: name == activeProfileName ? profile.text : nil) { return error }
            let renames = profile.renames
            if let error = await saveProfileText(name, profile.text, expected: text, choices: { value in
                renames.reduce(value) { result, pair in
                    pair.key.hasPrefix("@") ? (result.hasPrefix(pair.key) ? pair.value + result.dropFirst(pair.key.count) : result) : (result == pair.key ? pair.value : result)
                }
            }) { return error }
            if var report = migrationReport {
                report.needsAttention.removeValue(forKey: name)
                if !profile.notes.isEmpty { report.notes[name] = profile.notes }
                if let data = try? JSONEncoder().encode(report) { objectWillChange.send(); preferences.set(data, forKey: NodeLibraryMigrationReport.key) }
            }
            refreshProfiles()
            Task { await loadNodeCatalog(force: true) }
            return nil
        } catch { return error.localizedDescription }
    }
}
