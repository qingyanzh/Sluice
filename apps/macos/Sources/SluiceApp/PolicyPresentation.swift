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
    /// The one reading of a node, or of a group by the node it uses now (design-system.md 6.9
    /// 同源): the nodes table, its inspector, the policy table and inspector, the status menu and
    /// the activity page all read this, so one node shows one figure everywhere. The app's own
    /// test of the node first, else the core's group reading. REJECT, a group that chose nothing
    /// and a load-balance group ("*") have no reading (`PolicyRows.isMeasurable`); DIRECT is
    /// measured like any node.
    func latency(_ name: String) -> Int? {
        guard PolicyRows.isMeasurable(name), let leaf = leaf(name), !leaf.isEmpty, leaf != "*", PolicyRows.isMeasurable(leaf) else { return nil }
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
    static func showsGroups(mode: OutboundMode) -> Bool { mode == .rule }
    static func dimsIcon(enabled: Bool, systemProxy: Bool, enhanced: Bool) -> Bool { enabled && !systemProxy && !enhanced }
    static func testCandidates(groups: [PolicyGroup], nodes: [SubscriptionNode], preferred: [String]) -> [String] {
        let groupNames = Set(groups.filter { $0.type != "relay" }.map(\.group))
        let priority = preferred.compactMap { PolicyLatencyLookup(groups: groups, measurements: [:]).leaf($0) }
        let names = nodes.map(\.id) + groups.filter { $0.type == "relay" }.map(\.group) + groups.flatMap { $0.options.map(\.name) } + priority
        // DIRECT is no node: it is measured only as the current route (the menu's network
        // quality in direct mode). As one option among others it was probed every minute
        // through a test site that may be unreachable without a proxy, and always failed.
        let candidates = Set(names.filter { $0 != "REJECT" && ($0 != "DIRECT" || priority.contains("DIRECT")) && !groupNames.contains($0) })
        var seen = Set<String>()
        return (priority + candidates.sorted()).filter { candidates.contains($0) && seen.insert($0).inserted }
    }
    /// DIRECT's own probe: Apple's connectivity check answers 200 from everywhere, where the
    /// default test site (Google's) cannot be reached directly from some networks.
    static let directProbeURL = "http://captive.apple.com/hotspot-detect.html"

    static func probeURLs(groups: [PolicyGroup]) -> [String: String] {
        var urls: [String: String] = ["DIRECT": directProbeURL]
        for group in groups {
            guard let url = group.url, !url.isEmpty else { continue }
            for option in group.options where urls[option.name] == nil { urls[option.name] = url }
        }
        return urls
    }
}

/// The app a request belongs to, as one fact (design-system.md 6.9 同源): the sidebar's groups,
/// the filter, the search, the client column and its sort, and “仅显示此应用的请求” from other
/// pages all read it. Its `key` is the app's identity, never its words: the bundle identifier of
/// the app around the executable (a helper inside X.app/Contents/… is X.app), else the
/// executable's path, else the process name. Two apps that read the same stay two groups; the
/// display name is only the title.
struct ApplicationOwner: Equatable {
    let key: String
    /// The display name (`AppNames.display`).
    let name: String
    /// What tells it from another app of the same name, in words people can read: the bundle
    /// identifier, the path's tail, the process name, or the interpreter's; empty for Sluice's
    /// own keys, whose names are unique. Never the key.
    let detail: String
}

enum ApplicationRequestFilter {
    /// The group of requests the core named no process for: empty, a fact, not the words shown
    /// for it (`owner(_:).name`), so no decision compares display text (design-system.md 6.9 数据).
    static let unidentified = ""

    /// The app that owns a client key (`AppNames.identity`: an executable path, a process name,
    /// a script, or one of Sluice's own keys), worked out once per client (`AppNames.owner`).
    static func owner(_ client: String?) -> ApplicationOwner {
        let client = client?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !client.isEmpty else { return resolve(client) }
        return AppNames.owner(client) { resolve(client) }
    }

    /// `owner` without the cache; `bundleID` and `display` are injectable so tests read no real
    /// apps. The key comes from the client string alone: a client with no path is its process
    /// name, never whatever path another request last reported under that name.
    static func resolve(_ client: String,
                        bundleID: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier },
                        display: (String) -> String = { AppNames.display($0) }) -> ApplicationOwner {
        let client = client.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !client.isEmpty else { return ApplicationOwner(key: unidentified, name: L("未识别的应用"), detail: "") }
        // A process whose display name comes out empty keeps its own name: never unidentified.
        let name = AppNames.named(display(client), process: client)
        // A script is its own identity (Gemini CLI and another node tool are two apps); told
        // apart by its interpreter.
        if let range = client.range(of: AppNames.scriptSeparator) {
            let interpreter = String(client[..<range.lowerBound])
            return ApplicationOwner(key: client, name: name, detail: interpreter.hasPrefix("/") ? tail(interpreter) : interpreter)
        }
        // Sluice's own keys (itself, the system, a device) are identities already.
        if client.hasPrefix("\u{2063}") { return ApplicationOwner(key: client, name: name, detail: "") }
        guard client.hasPrefix("/") else { return ApplicationOwner(key: "process:" + client, name: name, detail: client) }
        let url = URL(fileURLWithPath: client)
        // Named as the product, not the app around it (`AppNames.nestedProduct`, `isDeveloperTool`).
        if let product = AppNames.nestedProduct(on: client), let id = bundleID(product.bundle), !id.isEmpty {
            return ApplicationOwner(key: "bundle:" + id, name: name, detail: id)
        }
        let app = AppNames.containingApplicationURL(url)
        if !AppNames.isDeveloperTool(client), app.pathExtension == "app" {
            if let id = bundleID(app), !id.isEmpty { return ApplicationOwner(key: "bundle:" + id, name: name, detail: id) }
            return ApplicationOwner(key: "path:" + app.path, name: name, detail: tail(app.path))
        }
        return ApplicationOwner(key: "path:" + client, name: name, detail: tail(client))
    }
    private static func tail(_ path: String) -> String {
        URL(fileURLWithPath: path).pathComponents.filter { $0 != "/" }.suffix(2).joined(separator: "/")
    }

    /// The group a client is listed under (`owner(_:).key`).
    static func key(_ client: String?) -> String { owner(client).key }
    /// Only the app's name, for callers that need no group (the traffic table): `AppNames.display`,
    /// cached, with no bundle lookup.
    static func name(_ client: String?) -> String {
        let client = client?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return client.isEmpty ? L("未识别的应用") : AppNames.named(AppNames.display(client), process: client)
    }

    /// Each owner's title: its name, and where two apps read the same, the name and what tells
    /// them apart (“Mail · com.example.mail”), as `PolicyGroupContext.labels` does for groups.
    /// The sidebar and the client column read the same map.
    static func titles(_ owners: some Sequence<ApplicationOwner>) -> [String: String] {
        var unique: [String: ApplicationOwner] = [:]
        for owner in owners where unique[owner.key] == nil { unique[owner.key] = owner }
        var out: [String: String] = [:]
        for same in Dictionary(grouping: unique.values, by: \.name).values {
            for owner in same {
                out[owner.key] = same.count > 1 && !owner.detail.isEmpty ? owner.name + " · " + owner.detail : owner.name
            }
        }
        return out
    }
}
