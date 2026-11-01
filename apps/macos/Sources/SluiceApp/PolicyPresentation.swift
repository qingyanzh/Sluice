import Foundation

struct PolicyLatencyLookup {
    let groups: [String: PolicyGroup]
    let measurements: [String: Int]
    private let optionMeasurements: [String: Int]
    init(groups: [PolicyGroup], measurements: [String: Int]) {
        self.groups = Dictionary(groups.map { ($0.group, $0) }, uniquingKeysWith: { first, _ in first })
        self.measurements = measurements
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
            name = group.selected
        }
        return nil
    }
    func latency(_ name: String) -> Int? {
        guard let leaf = leaf(name) else { return nil }
        return measurements[leaf] ?? measurements[name] ?? optionMeasurements[leaf]
    }
}

enum MenuPolicyPresentation {
    static func showsGroups(mode: OutboundMode) -> Bool { mode == .rule }
    static func dimsIcon(enabled: Bool, systemProxy: Bool, enhanced: Bool) -> Bool { enabled && !systemProxy && !enhanced }
    static func testCandidates(groups: [PolicyGroup], nodes: [SubscriptionNode], preferred: [String]) -> [String] {
        let groupNames = Set(groups.map(\.group))
        var aliases: [String: String] = [:]
        for node in nodes { aliases[node.id] = node.id; for alias in node.aliases ?? [] { aliases[alias] = node.id } }
        let priority = preferred.compactMap { PolicyLatencyLookup(groups: groups, measurements: [:]).leaf($0) }.map { aliases[$0] ?? $0 }
        let names = nodes.map(\.id) + groups.flatMap { $0.options.map(\.name) } + priority
        let candidates = Set(names.filter { $0 != "REJECT" && !groupNames.contains($0) }.map { aliases[$0] ?? $0 })
        var seen = Set<String>()
        return (priority + candidates.sorted()).filter { candidates.contains($0) && seen.insert($0).inserted }
    }
    static func probeURLs(groups: [PolicyGroup], nodes: [SubscriptionNode]) -> [String: String] {
        var urls: [String: String] = [:]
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
        return name.isEmpty ? "未识别应用" : name
    }
    static func admits(_ process: String?, selected: String?) -> Bool { selected == nil || key(process) == selected }
    static func counts(_ processes: [String?]) -> [ApplicationRequestCount] {
        Dictionary(grouping: processes, by: key).map { ApplicationRequestCount(id: $0.key, count: $0.value.count) }
            .sorted { $0.count == $1.count ? $0.id.localizedStandardCompare($1.id) == .orderedAscending : $0.count > $1.count }
    }
}
