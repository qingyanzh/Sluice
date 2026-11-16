import Foundation

struct PolicyLatencyLookup {
    let groups: [String: PolicyGroup]
    let measurements: [String: Int]
    private let explicitTests: Set<String>
    private let optionMeasurements: [String: Int]
    init(groups: [PolicyGroup], measurements: [String: Int], explicitTests: Set<String>? = nil) {
        self.groups = Dictionary(groups.map { ($0.group, $0) }, uniquingKeysWith: { first, _ in first })
        self.measurements = measurements
        self.explicitTests = explicitTests ?? Set(measurements.keys)
        var options: [String: Int] = [:]
        for group in groups {
            for option in group.options {
                if options[option.name] == nil, let value = option.latencyMs { options[option.name] = value }
            }
        }
        optionMeasurements = options
    }
    func leaf(_ name: String) -> String? {
        var name = name, visited = Set<String>()
        while visited.insert(name).inserted {
            guard let group = groups[name] else { return name }
            if group.type == "relay" { return name }
            name = group.selected
        }
        return nil
    }
    func latency(_ name: String) -> Int? {
        guard let leaf = leaf(name) else { return nil }
        // An explicit test of a group measures its current route and test URL.
        // A cached measurement of the leaf must not hide that fresh result.
        var current = name
        while current != leaf {
            if explicitTests.contains(current), let measured = measurements[current] { return measured }
            guard let selected = groups[current]?.selected else { break }
            current = selected
        }
        return measurements[leaf] ?? measurements[name] ?? optionMeasurements[name] ?? optionMeasurements[leaf]
    }
    func onlyDirect(_ name: String) -> Bool {
        var pending = [name], visited = Set<String>(), foundDirect = false
        while let current = pending.popLast() {
            guard visited.insert(current).inserted else { continue }
            if current == "DIRECT" { foundDirect = true }
            else if current == "REJECT" { continue }
            else if let group = groups[current] { pending.append(contentsOf: group.options.map(\.name)) }
            else { return false }
        }
        return foundDirect
    }
}

enum MenuPolicyPresentation {
    static func selectionLabel(_ group: PolicyGroup, lookup: PolicyLatencyLookup) -> String {
        if group.type == "relay" { return group.options.map { subscriptionShortLabel($0.name) }.joined(separator: " → ") }
        if lookup.leaf(group.group) == "REJECT" { return "拒绝连接" }
        return lookup.onlyDirect(group.group) ? "仅直连" : group.selected == "DIRECT" ? "本机直连" : subscriptionShortLabel(group.selected)
    }
    static func optionLabel(_ name: String) -> String {
        name == "DIRECT" ? "DIRECT · 本机直连" : subscriptionShortLabel(name)
    }
    static func showsGroups(mode: OutboundMode) -> Bool { mode == .rule }
    static func dimsIcon(enabled: Bool, systemProxy: Bool, enhanced: Bool) -> Bool { enabled && !systemProxy && !enhanced }
    static func testCandidates(groups: [PolicyGroup], nodes: [SubscriptionNode], preferred: [String]) -> [String] {
        let groupNames = Set(groups.filter { $0.type != "relay" }.map(\.group))
        var aliases: [String: String] = [:]
        for node in nodes { aliases[node.id] = node.id; for alias in node.aliases ?? [] { aliases[alias] = node.id } }
        let priority = preferred.compactMap { PolicyLatencyLookup(groups: groups, measurements: [:]).leaf($0) }.map { aliases[$0] ?? $0 }
        let names = nodes.map(\.id) + groups.filter { $0.type == "relay" }.map(\.group) + groups.flatMap { $0.options.map(\.name) } + priority
        // DIRECT is no node: it is measured only as the current route (the menu's network
        // quality in direct mode). As one option among others it was probed every minute
        // through a test site that may be unreachable without a proxy, and always failed.
        let candidates = Set(names.filter { $0 != "REJECT" && ($0 != "DIRECT" || priority.contains("DIRECT")) && !groupNames.contains($0) }.map { aliases[$0] ?? $0 })
        var seen = Set<String>()
        return (priority + candidates.sorted()).filter { candidates.contains($0) && seen.insert($0).inserted }
    }
    /// DIRECT's own probe: Apple's connectivity check answers 200 from everywhere, where the
    /// default test site (Google's) cannot be reached directly from some networks.
    static let directProbeURL = "http://captive.apple.com/hotspot-detect.html"

    static func probeURLs(groups: [PolicyGroup], nodes: [SubscriptionNode]) -> [String: String] {
        var urls: [String: String] = ["DIRECT": directProbeURL]
        for group in groups {
            guard let url = group.url, !url.isEmpty else { continue }
            for option in group.options where urls[option.name] == nil { urls[option.name] = url }
        }
        for node in nodes {
            if let url = ([node.id] + (node.aliases ?? [])).compactMap({ urls[$0] }).first {
                urls[node.id] = url
                for alias in node.aliases ?? [] { urls[alias] = url }
            }
        }
        return urls
    }
}

struct ApplicationRequestCount: Identifiable, Equatable {
    let id: String
    let count: Int
}
enum ApplicationRequestFilter {
    static func key(_ process: String?) -> String {
        let name = process?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "未识别应用" : AppNames.display(name)
    }
    static func admits(_ process: String?, selected: String?) -> Bool { selected == nil || key(process) == selected }
    static func counts(_ processes: [String?]) -> [ApplicationRequestCount] {
        Dictionary(grouping: processes, by: key).map { ApplicationRequestCount(id: $0.key, count: $0.value.count) }
            .sorted { $0.count == $1.count ? $0.id.localizedStandardCompare($1.id) == .orderedAscending : $0.count > $1.count }
    }
}
