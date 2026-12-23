import AppKit
import SwiftUI
import SluiceMenuKit

/// Only display metadata is extracted; passwords and subscription tokens stay out of the UI.
struct NodeRecord: Identifiable {
    let id: String
    let name: String
    let kind: String
    let endpoint: String
    let transport: String
    let filter: String
    let interval: String
    /// The subscription an imported node comes from; nil for any other node. Grouping and
    /// filtering compare this, never a display string.
    var source: String? = nil
    /// A chain's hops, in order; empty for any other node.
    var hops: [String] = []
    let isSubscription: Bool
    let section: String
    let reference: String
    /// From the node library (every profile's), as opposed to one profile's own text.
    var inLibrary = false
    /// The node's own proxy line, for those written in this Mac's profile or library (a
    /// subscription's nodes have none here): what its share link is made from (`Core.shareLink`).
    var line: String? = nil
    /// A program of the user's carries this node (`ExternalNode`).
    var external: ExternalNode?
    var displayName: String { subscriptionShortLabel(reference) }
    /// The library item this record is, for renames and removals that reach every profile.
    var libraryItem: NodeLibrary.Item? {
        guard inLibrary else { return nil }
        return isChain ? .chain(name) : isSubscription ? .subscription(name) : .node(name)
    }
    var canDelete: Bool { section != "Imported" }

    var isChain: Bool { section == "Chain" }
    /// Only a real server is copied: not a chain's hops, a direct node's interface or a
    /// subscription's host (an empty endpoint means the node has no server of its own).
    var copyableEndpoint: String? { isSubscription || isChain || external != nil || endpoint.isEmpty ? nil : endpoint }
    /// The endpoint as shown (`PrivacyDisplay`): a subscription's host while 订阅地址 is hidden, a
    /// server while 节点服务器 is; an external program's local port is not sensitive.
    func shownEndpoint(_ privacy: PrivacyDisplay) -> String {
        guard !endpoint.isEmpty, external == nil else { return endpoint }
        if isSubscription { return privacy.subscriptionHost(endpoint) }
        return privacy.server(endpoint)
    }

    init(line: String, id: String, section: String? = nil) {
        self.line = line
        if let program = ExternalNode(line: line) {
            self.id = id; name = program.name; reference = program.name; external = program
            kind = L("外部程序"); endpoint = "\(program.programName) · 127.0.0.1:\(program.port)"
            transport = program.udp ? "SOCKS5 · TCP / UDP" : "SOCKS5 · TCP"
            filter = ""; interval = ""; isSubscription = false; self.section = section ?? "Proxy"
            return
        }
        self.id = id
        let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        name = pair.first ?? line
        reference = name
        let body = (section == "Subscription" ? "select, " : "") + (pair.count > 1 ? pair[1] : "")
        var quoted = false
        let parts = body.split { c in
            if c == "\"" { quoted.toggle() }
            return c == "," && !quoted
        }.map { $0.trimmingCharacters(in: .whitespaces) }
        var parameters: [String: String] = [:]
        for part in parts.dropFirst() {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2 { parameters[kv[0].lowercased()] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        }
        isSubscription = parameters["policy-path"] != nil
        self.section = section ?? (isSubscription ? "Subscription" : "Proxy")
        kind = isSubscription ? L("订阅") : (parts.first ?? L("未知")).uppercased()
        let direct = (parts.first ?? "").lowercased() == "direct"
        if let source = parameters["policy-path"] {
            endpoint = URL(string: source)?.host ?? L("本地订阅文件")
        } else if direct {
            // A direct node has no server: the network interface it leaves by is its transport.
            endpoint = ""
        } else {
            let host = parts.count > 1 ? parts[1] : ""
            let port = parts.count > 2 ? parts[2] : ""
            endpoint = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)"
        }
        let layer = parameters["grpc"] == "true" ? "gRPC" : parameters["ws"] == "true" ? "WebSocket" : "TCP"
        transport = direct ? (parameters["interface"].map { String(format: L("网卡 %@"), $0) } ?? L("默认网络")) :
            ["hysteria2", "hy2", "tuic"].contains(parts.first?.lowercased() ?? "") ? "QUIC / TLS" :
            parameters["shadow-tls-password"] != nil ? "TCP / ShadowTLS" :
            layer + (parameters["reality-public-key"] != nil ? " / REALITY" : (parameters["tls"] == "true" || ["https", "socks5-tls", "trojan", "anytls", "http2", "trust-tunnel", "trusttunnel", "masque"].contains(parts.first?.lowercased() ?? "")) ? " / TLS" : "")
        filter = parameters["policy-regex-filter"] ?? L("不过滤")
        interval = humanInterval(Int(parameters["update-interval"] ?? "") ?? 86400)
    }

    init(chain: StructuredConfig.Group) {
        id = "Chain:" + chain.name; reference = chain.name; name = chain.name
        // A chain has no server or transport of its own: its hops are its facts.
        kind = L("链路节点"); endpoint = ""; hops = chain.members.map(subscriptionNodeLabel)
        transport = ""; filter = ""; interval = ""; isSubscription = false; section = "Chain"
    }

    init(subscription node: SubscriptionNode) {
        id = node.id; reference = node.id; name = node.name
        kind = node.kind?.uppercased() ?? L("订阅节点")
        if let server = node.server, let port = node.port {
            endpoint = "\(server.contains(":") ? "[\(server)]" : server):\(port)"
        } else { endpoint = "" }
        source = node.source; transport = ""; filter = ""; interval = ""
        isSubscription = false; section = "Imported"
    }

    /// The record behind a source's own row (`NodeRow.heading`): its name, and a subscription's
    /// host in the server column.
    init(heading id: String, title: String, host: String = "") {
        self.id = id; reference = id; name = title; kind = ""; endpoint = host; transport = ""
        filter = ""; interval = ""; isSubscription = false; section = "Heading"
    }

    /// The search reads the server as shown: while it is hidden a query matches only the mask,
    /// so the list never tells which row holds a hidden server (`PrivacyDisplay`).
    func matches(_ query: String, privacy: PrivacyDisplay) -> Bool {
        query.isEmpty || ([name, displayName, subscriptionNodeLabel(reference), kind, shownEndpoint(privacy), transport, source ?? ""] + hops).contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// One node in the table: the record and what the page reads about it now.
struct NodeRow: Identifiable {
    let record: NodeRecord
    let latency: Int?
    let testing: Bool
    /// The source this row stands for (a subscription, the nodes added by hand, the chains); nil
    /// for a node. A source is a parent row whose children are its nodes (`DisclosureTableRow`).
    var heading: NodeTableSection? = nil
    var id: String { heading?.id ?? record.id }
    var name: String { record.displayName }
    var kind: String { record.kind.uppercased() }
    /// The region the name points to, in the app's language; "" when it points to none.
    let region: String
    var server: String { record.endpoint }

    /// A node's reading in the table: the one lookup every page uses; a subscription's own
    /// record has none.
    static func latency(of record: NodeRecord, lookup: PolicyLatencyLookup) -> Int? {
        record.isSubscription ? nil : lookup.latency(record.reference)
    }

    /// The region's code, "" when the name points to none.
    var regionCode = ""
    /// Its last day of tests; nil without any.
    var day: NodeDay? = nil
    /// The policy groups that use it now, by the names the pages write.
    var users: [String] = []

    /// The availability order: the least available first, untested last.
    var uptimeKey: Double { day?.total.availability ?? 2 }

    /// The latency order: measured fastest first, then not measured, then failed.
    var latencyKey: Int {
        guard let latency else { return 1_000_000 }
        // Passed without a round trip: after every figure, before the untested and the failures.
        return latency == LatencyValue.noRoundTrip ? 999_999 : latency < 0 ? 2_000_000 : latency
    }
}

extension NodeRow {
    /// The name as the table writes it: without the flag a provider put before it (the row has a
    /// flag of its own, and macOS draws some of theirs as a crossed box), and the traffic
    /// multiplier at its end apart, so it can be written in the secondary ink.
    static func parts(of name: String) -> (name: String, multiplier: String) {
        var text = name
        let scalars = Array(name.unicodeScalars.prefix(2))
        if scalars.count == 2, scalars.allSatisfy({ (0x1F1E6...0x1F1FF).contains($0.value) }) {
            let rest = String(name.unicodeScalars.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { text = rest }
        }
        guard let range = text.range(of: #"(?<=[\s|·_-])([xX×]\s?\d+(\.\d+)?|\d+(\.\d+)?\s?[xX×])$"#, options: .regularExpression) else { return (text, "") }
        let head = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        return head.isEmpty ? (text, "") : (head, String(text[range]))
    }

    /// A source's own row, the parent of its nodes.
    init(heading section: NodeTableSection) {
        self.init(record: NodeRecord(heading: section.id, title: section.title), latency: nil, testing: false, region: "")
        heading = section
    }
}

/// A source's nodes in the table: a subscription (with its plan and health), the nodes added
/// by hand, the chains, or a profile's own; `title` is empty for one source shown alone.
struct NodeTableSection: Identifiable {
    let id: String
    let title: String
    /// The subscription it is, when it is one.
    var subscription: String?
    var status: SubscriptionStatus?
    let rows: [NodeRow]
    /// Why its last update failed, in a few words (`Core.subscriptionFailureReason`); the cell
    /// takes no core of its own.
    var failure: String? = nil
    /// A search or a region leaves only some of the source's nodes: the count is theirs, not the plan's.
    var filtered = false
    var count: Int { filtered ? rows.count : status?.nodeCount ?? rows.count }
}

/// The one sheet the nodes page shows.
enum NodesSheet: Identifiable {
    case addNode, addSubscription
    case chain(ChainEditorRequest)
    case subscription(SubscriptionSource)
    case rename(NodeLibrary.Item)
    case removal(LibraryRemoval)
    case scope(String)
    case external(ExternalNode)

    var id: String {
        switch self {
        case .addNode: "add-node"
        case .addSubscription: "add-subscription"
        case .chain(let request): "chain:" + request.id.uuidString
        case .subscription(let source): "subscription:" + source.name
        case .rename(let item): "rename:" + item.kind + item.name
        case .removal(let removal): "removal:" + removal.id.uuidString
        case .scope(let profile): "scope:" + profile
        case .external(let program): "external:" + program.name
        }
    }
}

/// Whether the nodes shown answer, by the one latency judgement every page uses
/// (`LatencyClassification`): answered (whatever its speed, which the reading's colour says),
/// timed out, not tested. The only counts the interface writes about latency (no
/// speed words in counts either); the same terms as a source's "19 / 28 可用".
struct NodeVerdicts: Equatable {
    var available = 0, failed = 0, untested = 0
    init(_ latencies: [Int?]) {
        for latency in latencies {
            switch LatencyClassification(milliseconds: latency) {
            case .untested: untested += 1
            case .timeout: failed += 1
            // Passed without a round trip: it answers; there is just no figure.
            default: available += 1
            }
        }
    }
}

/// Where a round trip falls on the page's one scale, 0–1: logarithmic, 20 to 600 ms, so 30 and 60
/// are as far apart as 150 and 300. The table's bars and the chart of every node share it.
enum LatencyScale {
    static let low = 20.0, high = 600.0
    static func position(_ milliseconds: Int) -> CGFloat {
        let value = min(high, max(low, Double(milliseconds)))
        return CGFloat(log(value / low) / log(high / low))
    }
}

/// The order of the nodes in each source: the 筛选 menu offers the default order, by latency and
/// by name; the table's headers sort by any column, either way.
enum NodeSort: String, CaseIterable {
    case original, latency, name
    var title: String {
        switch self {
        case .original: L("默认顺序")
        case .latency: L("按延迟")
        case .name: L("按名称")
        }
    }
    static let menu: [NodeSort] = [.original, .latency, .name]

    /// The menu's choice for a stored order: a header's ascending latency or name is the menu's.
    static func menuChoice(_ key: String) -> String { NodeSort(rawValue: key)?.rawValue ?? "" }

    /// The table's sort for a stored order ("latency", "name", or "<column>" / "<column>-desc").
    static func comparators(_ key: String) -> [KeyPathComparator<NodeRow>] {
        let descending = key.hasSuffix("-desc")
        let column = descending ? String(key.dropLast(5)) : key
        let order: SortOrder = descending ? .reverse : .forward
        switch column {
        case "latency": return [KeyPathComparator(\NodeRow.latencyKey, order: order)]
        case "name": return [KeyPathComparator(\NodeRow.name, comparator: .localizedStandard, order: order)]
        case "kind": return [KeyPathComparator(\NodeRow.kind, order: order)]
        case "region": return [KeyPathComparator(\NodeRow.region, order: order)]
        case "server": return [KeyPathComparator(\NodeRow.server, order: order)]
        case "uptime": return [KeyPathComparator(\NodeRow.uptimeKey, order: order)]
        default: return []
        }
    }

    /// The rows in the stored order; while a test the person started runs, in the order `held`
    /// (the row ids when it began), so readings arrive in place instead of moving rows under the
    /// pointer (the last reading dims, the row stays). Rows not in `held` follow, sorted.
    static func ordered(_ rows: [NodeRow], key: String, held: [String]?) -> [NodeRow] {
        let sorted = rows.sorted(using: comparators(key))
        guard let held else { return sorted }
        let place = Dictionary(held.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let kept = sorted.filter { place[$0.id] != nil }.sorted { place[$0.id]! < place[$1.id]! }
        return kept + sorted.filter { place[$0.id] == nil }
    }

    /// The stored order for the table's sort.
    static func key(for comparators: [KeyPathComparator<NodeRow>]) -> String {
        guard let first = comparators.first else { return NodeSort.original.rawValue }
        let columns: [(PartialKeyPath<NodeRow>, String)] = [(\NodeRow.latencyKey, "latency"), (\NodeRow.name, "name"), (\NodeRow.kind, "kind"),
                                                            (\NodeRow.region, "region"), (\NodeRow.server, "server"), (\NodeRow.uptimeKey, "uptime")]
        guard let column = columns.first(where: { $0.0 == first.keyPath })?.1 else { return NodeSort.original.rawValue }
        return first.order == .reverse ? column + "-desc" : column
    }
}

/// The regions among the nodes shown, for the 筛选 menu: the region a node's name points to,
/// most nodes first.
enum NodeRegionFilter {
    struct Region: Equatable { let code: String; let count: Int }

    static func regions(of nodes: [NodeRecord]) -> [Region] {
        var counts: [String: Int] = [:]
        for node in nodes { if let code = NodeRegion.code(for: node.displayName) { counts[code, default: 0] += 1 } }
        return counts.map { Region(code: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.code < $1.code }
    }

    /// In the app's own language (not the system's), so the names read like the rest of the page.
    static func name(_ code: String) -> String {
        let locale = Locale(identifier: Localization.isEnglish ? "en" : "zh-Hans")
        return locale.localizedString(forRegionCode: code).map { $0.replacingOccurrences(of: "中国", with: "") }.flatMap { $0.isEmpty ? nil : $0 } ?? code
    }
}

/// Copies `value`. What the person hid is never copied (`PrivacyDisplay`): a copy control of a
/// hidden kind is off, and any other copy (details, a summary, a raw error) carries the mask.
func copyText(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(PrivacyDisplay.current().redact(value), forType: .string)
}

/// "24 小时", "30 分钟", "45 秒".
func humanInterval(_ seconds: Int) -> String {
    if seconds >= 3600, seconds % 3600 == 0 { return String(format: L("%lld 小时"), seconds / 3600) }
    if seconds >= 60, seconds % 60 == 0 { return String(format: L("%lld 分钟"), seconds / 60) }
    return String(format: L("%lld 秒"), seconds)
}

/// Where the nodes on the page come from.
enum NodeSource: Equatable {
    case all, manual, chains, subscriptions
    case subscription(String)

    init(key: String) {
        switch key {
        case "manual": self = .manual
        case "chains": self = .chains
        case "subs": self = .subscriptions
        default: self = key.hasPrefix("sub:") ? .subscription(String(key.dropFirst(4))) : .all
        }
    }
    var key: String {
        switch self {
        case .all: "all"
        case .manual: "manual"
        case .chains: "chains"
        case .subscriptions: "subs"
        case .subscription(let name): "sub:" + name
        }
    }
    func contains(_ node: NodeRecord) -> Bool {
        switch self {
        case .all: true
        case .manual: node.canDelete && !node.isChain
        case .chains: node.isChain
        case .subscriptions: !node.canDelete
        case .subscription(let name): node.source == name
        }
    }
}

/// A protocol as people write it ("AnyTLS", "Hysteria2", "VMess"), not the config's lowercase or
/// all capitals.
enum NodeProtocolName {
    static let names: [String: String] = [
        "anytls": "AnyTLS", "trojan": "Trojan", "vmess": "VMess", "vless": "VLESS", "ss": "Shadowsocks",
        "shadowsocks": "Shadowsocks", "ssr": "ShadowsocksR", "hysteria": "Hysteria", "hysteria2": "Hysteria2",
        "hy2": "Hysteria2", "tuic": "TUIC", "wireguard": "WireGuard", "socks5": "SOCKS5", "socks5-tls": "SOCKS5 TLS",
        "http": "HTTP", "https": "HTTPS", "snell": "Snell", "juicity": "Juicity", "mieru": "Mieru",
        "ssh": "SSH", "direct": "DIRECT", "http2": "HTTP/2", "masque": "MASQUE",
    ]
    static func display(_ kind: String) -> String { names[kind.lowercased()] ?? kind }
}

/// The policy groups a node is a member of, as the core lists them (after a group's `use=` and
/// filters, which the written definition does not spell out), and whether each uses it now.
enum NodeUses {
    struct Use: Equatable { let group: String; let current: Bool }
    static func of(_ reference: String, in groups: [PolicyGroup]) -> [Use] {
        groups.filter { $0.options.contains { $0.name == reference } }
            .map { Use(group: $0.group, current: $0.selected == reference) }
    }
}
