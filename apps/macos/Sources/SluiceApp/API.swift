import Foundation
import SluiceMenuKit
import SluiceHelperShared

struct SubscriptionNode: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let source: String
    var kind: String? = nil
    var server: String? = nil
    var port: UInt16? = nil
    var title: String { "\(source) / \(name)" }
}

struct SubscriptionCatalog: Decodable {
    let nodes: [SubscriptionNode]
    let groups: [PolicyGroup]
    var warnings: [String]? = nil
    var subscriptions: [SubscriptionStatus]? = nil
    /// The profile's problems as the core classifies them (`problem::of_config`).
    var problems: [CoreProblem]? = nil
    /// Every rule as loaded, a managed source's included, in matching order.
    var rules: [CatalogRule]? = nil
    /// Single nodes in the profile's `[Node Scope]` no source has any more.
    var node_scope_missing: Int? = nil
    /// What loading each `[Module]` line did.
    var modules: [ModuleStatus]? = nil
    var scripts: [ScriptStatus]? = nil
    var scripting: Bool? = nil
}

extension SubscriptionNode {
    /// What the node is apart from its name, as `[Node Scope]` and saved choices name it.
    var identity: String? {
        guard let kind, let server, let port else { return nil }
        return "\(kind.lowercased())|\(server.lowercased())|\(port)"
    }
}

struct CatalogRule: Decodable {
    /// Where the core says a rule came from: a template's source rule or a module's (`kind`,
    /// absent from older cores: a template's).
    struct Origin: Decodable { let source: String; let id: String; var kind: String? = nil }
    let rule: String
    let policy: String
    var origin: Origin? = nil
}

/// One subscription source as the core last fetched it. Times are Unix seconds.
struct SubscriptionStatus: Decodable, Identifiable, Hashable {
    struct Change: Decodable, Hashable {
        let at: UInt64
        let added: [String]
        let removed: [String]
        /// Managed sources: policy groups that appeared or went away, and the rule count.
        var groupsAdded: [String] = []
        var groupsRemoved: [String] = []
        var rules: [Int]? = nil

        enum CodingKeys: String, CodingKey {
            case at, added, removed, rules
            case groupsAdded = "groups_added", groupsRemoved = "groups_removed"
        }

        init(at: UInt64, added: [String], removed: [String], groupsAdded: [String] = [], groupsRemoved: [String] = [], rules: [Int]? = nil) {
            self.at = at; self.added = added; self.removed = removed
            self.groupsAdded = groupsAdded; self.groupsRemoved = groupsRemoved; self.rules = rules
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = try c.decode(UInt64.self, forKey: .at)
            added = try c.decode([String].self, forKey: .added)
            removed = try c.decode([String].self, forKey: .removed)
            groupsAdded = try c.decodeIfPresent([String].self, forKey: .groupsAdded) ?? []
            groupsRemoved = try c.decodeIfPresent([String].self, forKey: .groupsRemoved) ?? []
            rules = try c.decodeIfPresent([Int].self, forKey: .rules)
        }
    }
    let group: String
    let url: String
    var upload: UInt64? = nil
    var download: UInt64? = nil
    var total: UInt64? = nil
    var expire: UInt64? = nil
    var lastFetch: UInt64? = nil
    var lastError: String? = nil
    var nodeCount: Int = 0
    var change: Change? = nil
    /// Entries the core left out because it cannot use them (an unsupported protocol or option).
    var skippedEntries: [SkippedNode]? = nil
    /// A Sluice template (smart profiles): the version in use and where it came from.
    var template: TemplateInfo? = nil
    /// The source has its own filter (`policy-regex-filter` or `-exclude`), so no nodes can
    /// mean the filter left none. Not the core's: read from the lines by `Core.receiveSubscriptions`.
    var filtered = false

    var id: String { group }
    var skipped: [SkippedNode] { skippedEntries ?? [] }
    var used: UInt64? {
        guard let upload else { return download }
        let (sum, overflow) = upload.addingReportingOverflow(download ?? 0)
        return overflow ? .max : sum
    }
    /// 0…1 of the plan used, when the provider reports a total.
    var usedFraction: Double? {
        guard let total, total > 0, let used else { return nil }
        return min(1, Double(used) / Double(total))
    }
    var expiryDate: Date? { expire.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil } }
    var lastFetchDate: Date? { lastFetch.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    var host: String { URL(string: url)?.host ?? "本地文件" }

    enum CodingKeys: String, CodingKey {
        case group, url, upload, download, total, expire, change
        case lastFetch = "last_fetch", lastError = "last_error", nodeCount = "node_count"
        case skippedEntries = "skipped"
        case template
    }
}

/// The Sluice template a smart profile follows, as the core loaded it.
struct TemplateInfo: Decodable, Hashable {
    /// `# sluice-template-version:`, `yyyymmddNN` (0 for a template without one).
    let version: UInt64
    /// `builtin`, `signed` (from sluice.top), or `signed-cache` (the last signed copy, kept
    /// because the latest check failed).
    let from: String
    /// Local versions of groups the template renamed, still under the old reference.
    var renamedOverrides: [RenamedOverride]? = nil

    struct RenamedOverride: Decodable, Hashable { let from: String; let to: String }
    enum CodingKeys: String, CodingKey { case version, from, renamedOverrides = "renamed_overrides" }

    /// "2026.11.25-01" for a dated version, the number otherwise.
    var versionText: String {
        let text = String(version)
        guard text.count == 10 else { return version == 0 ? L("未标版本") : text }
        let c = Array(text)
        return "\(String(c[0..<4])).\(String(c[4..<6])).\(String(c[6..<8]))-\(String(c[8..<10]))"
    }

    var sourceText: String {
        switch from {
        case "builtin": L("应用内置")
        case "signed-cache": L("在线更新 · 最近一次检查失败")
        default: L("在线更新")
        }
    }
}

/// One subscription entry Sluice did not take exactly as written. `key` names only the
/// protocol or option (`node-type:hysteria`, `node-option:smux`, `node:invalid`,
/// `node-ignored:alterId`); it is what gets reported. A `kept` entry is one option left
/// out of a node that is still used; otherwise the node itself was left out.
struct SkippedNode: Decodable, Hashable {
    let name: String
    let key: String
    let reason: String
    var kept = false

    enum CodingKeys: String, CodingKey { case name, key, reason, kept }

    init(name: String, key: String, reason: String, kept: Bool = false) {
        self.name = name; self.key = key; self.reason = reason; self.kept = kept
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        key = try c.decode(String.self, forKey: .key)
        reason = try c.decode(String.self, forKey: .reason)
        kept = try c.decodeIfPresent(Bool.self, forKey: .kept) ?? false
    }

    /// An external program node in pasted text or a subscription: added only by its own form.
    static let externalKey = "node-type:external"

    /// Why, in words, for the subscription card.
    var explanation: String { Self.explain(key) }

    static func explain(_ key: String) -> String {
        let (family, value) = key.split(separator: ":", maxSplits: 1).map(String.init).splitPair
        switch family {
        case "node-type" where key == externalKey: return L("外部程序节点仅能在“添加节点 → 外部程序”中添加")
        case "node-type": return String(format: L("暂不支持 %@ 协议，可将其客户端添加为外部程序节点"), protocolName(value))
        case "node-option": return String(format: L("暂不支持 %@"), optionName(value))
        case "node-ignored": return String(format: L("已忽略参数 %@"), value)
        default: return L("节点参数无效")
        }
    }

    private static func protocolName(_ value: String) -> String {
        ["hysteria": "Hysteria v1", "mieru": "mieru", "juicity": "Juicity", "vless": "VLESS", "vmess": "VMess", "ss": "Shadowsocks",
         "ssr": "ShadowsocksR", "tuic": "TUIC", "wireguard": "WireGuard", "naive": "NaïveProxy", "brook": "Brook"][value] ?? value
    }

    private static func optionName(_ value: String) -> String {
        ["smux": L("smux 多路复用"), "plugin": L("该插件"), "flow": L("该 flow")][value] ?? String(format: L("参数 %@"), value)
    }

    /// Counts per report key across sources, the only thing that is reported.
    static func reportCounts(_ statuses: [SubscriptionStatus]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for status in statuses { for node in status.skipped { counts[node.key, default: 0] += 1 } }
        return counts
    }
}

private extension Array where Element == String {
    var splitPair: (String, String) { (first ?? "", count > 1 ? self[1] : "") }
}

func subscriptionNodeLabel(_ reference: String) -> String {
    guard reference.hasPrefix("@"), let slash = reference.firstIndex(of: "/") else { return reference }
    let source = String(reference[reference.index(after: reference.startIndex)..<slash]).removingPercentEncoding
    let suffix = String(reference[reference.index(after: slash)...])
    let isGroup = suffix.hasPrefix("group/")
    let name = (isGroup ? String(suffix.dropFirst(6)) : suffix).removingPercentEncoding
    guard let source, let name else { return reference }
    return "\(source) / \(name)\(isGroup ? " · 策略组" : "")"
}

/// Text from the core (log lines, error details) with every subscription node reference in it
/// made readable: "health check @resip.net/美国%20Verizon%20·%20主线: timeout" becomes
/// "health check resip.net / 美国 Verizon · 主线: timeout". References are percent-encoded in
/// the config and the core quotes them as they are; people should never see the encoding.
func readableNodeReferences(in text: String) -> String {
    guard text.contains("@"), text.contains("/") else { return text }
    let pattern = #"@[^\s/@]+/[^\s,;\]\)\}\"'@]+"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
    var result = text
    for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
        guard let range = Range(match.range, in: result) else { continue }
        var reference = String(result[range])
        // A colon or full stop right after the name ends the sentence, not the name.
        var tail = ""
        while let last = reference.last, ":.".contains(last) { tail = String(last) + tail; reference.removeLast() }
        let label = subscriptionNodeLabel(reference)
        guard label != reference else { continue }
        result.replaceSubrange(range, with: label + tail)
    }
    return result
}

/// The name alone, without its source: "香港 01" for "@Airport/香港 01".
/// The full label belongs in help text and source badges.
func subscriptionShortLabel(_ reference: String) -> String {
    guard reference.hasPrefix("@"), let slash = reference.firstIndex(of: "/") else { return reference }
    let suffix = String(reference[reference.index(after: slash)...])
    let name = suffix.hasPrefix("group/") ? String(suffix.dropFirst(6)) : suffix
    return name.removingPercentEncoding ?? name
}

func subscriptionNodeReference(source: String, name: String) -> String {
    func component(_ value: String) -> String {
        value.unicodeScalars.map { scalar in
            if scalar.value < 33 || CharacterSet.controlCharacters.contains(scalar) || "%/,=|\"@".unicodeScalars.contains(scalar) {
                return String(scalar).utf8.map { String(format: "%%%02X", $0) }.joined()
            }
            return String(scalar)
        }.joined()
    }
    return "@\(component(source))/\(component(name))"
}

struct GroupOption: Decodable, Hashable {
    let name: String
    /// The latency the app shows, the round trip (`LatencyValue`): nil not tested yet, -1 the last
    /// test failed, -2 passed without a round trip.
    let latencyMs: Int?
    var error: String? = nil
    /// The test's other readings and why it has no round trip (cores since 2026-12-11).
    var connectMs: Int? = nil
    var firstResponseMs: Int? = nil
    var rttUnavailable: String? = nil

    init(name: String, latencyMs: Int?, error: String? = nil, connectMs: Int? = nil, firstResponseMs: Int? = nil, rttUnavailable: String? = nil) {
        self.name = name; self.latencyMs = latencyMs; self.error = error
        self.connectMs = connectMs; self.firstResponseMs = firstResponseMs; self.rttUnavailable = rttUnavailable
    }

    enum CodingKeys: String, CodingKey {
        case name, error, ok
        case latencyMs = "latency_ms", connectMs = "connect_ms", firstResponseMs = "first_response_ms"
        case rttMs = "rtt_ms", rttUnavailable = "rtt_unavailable"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        connectMs = try c.decodeIfPresent(Int.self, forKey: .connectMs)
        firstResponseMs = try c.decodeIfPresent(Int.self, forKey: .firstResponseMs)
        rttUnavailable = try c.decodeIfPresent(String.self, forKey: .rttUnavailable)
        let legacy = try c.decodeIfPresent(Int.self, forKey: .latencyMs)
        if c.contains(.rttMs) {
            // `ok`: null never tested, false failed, true passed (with or without a round trip).
            latencyMs = NodeTestResult.shown(ok: try c.decodeIfPresent(Bool.self, forKey: .ok) ?? (legacy.map { $0 >= 0 }),
                                             rtt: try c.decodeIfPresent(Int.self, forKey: .rttMs))
        } else {
            // A core from before the three readings: its one figure was the first response.
            latencyMs = legacy
        }
    }
}

struct PolicyGroup: Decodable, Identifiable, Hashable {
    let group: String
    let type: String
    var selected: String
    var options: [GroupOption]
    var url: String? = nil
    var interval: UInt64? = nil
    var tolerance: UInt64? = nil
    /// The reading a url-test group compares, `rtt` or `first-response`, as the core applies it
    /// (defaults included); nil for other types and older cores.
    var latencyMetric: String? = nil
    /// Ordered strategy-specific parameters; optional for older cores.
    var parameters: [String]? = nil
    /// Why the core changed the group while loading (`regions-unavailable`); newer cores only.
    var note: String? = nil

    enum CodingKeys: String, CodingKey {
        case group, type, selected, options, url, interval, tolerance, parameters, note
        case latencyMetric = "latency_metric"
    }

    var id: String { group }

    /// The note in words, for the policy page.
    var noteText: String? {
        switch note {
        case "regions-unavailable"?:
            let names = options.map { subscriptionShortLabel($0.name) }.joined(separator: L("、"))
            return String(format: L("订阅中无本组可用地区的节点，当前仅能经由 %@。AI 服务通常不向中国大陆和香港提供，可能无法使用。添加含其他地区节点的订阅，或在“节点”页确认出口地区"), names)
        default: return nil
        }
    }
    var isSelectable: Bool { type == "select" }
    func updated(selected: String? = nil, options: [GroupOption]? = nil) -> Self {
        var copy = self
        if let selected { copy.selected = selected }
        if let options { copy.options = options }
        return copy
    }
}

struct RouteResult: Decodable {
    let target: String
    let rule: String
    let policy: String
    let outbound: String
}

struct Traffic: Decodable {
    let up: UInt64
    let down: UInt64
    let active: Int
}

struct DNSCache: Decodable {
    let entries: [DNSCacheEntry]
}

struct DNSCacheEntry: Decodable, Identifiable {
    let name: String
    let type: String
    let ttl: Int
    let answers: [String]

    var id: String { "\(type):\(name)" }

    func matches(_ query: String) -> Bool {
        query.isEmpty || ([name, type] + answers).contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

struct DNSFlushResult: Decodable {
    let flushed: Int
}

extension APIError {
    /// A helper's failure reply; one that leaves the network changed carries that problem.
    init(helperReply reply: String) {
        self.init(message: reply, problem: HelperReply.leavesNetworkChanged(reply)
                  ? CoreProblem(code: NoticeCode.networkRestoreFailed.rawValue, raw: reply) : nil)
    }
}

struct APIError: LocalizedError {
    let message: String
    var status: Int? = nil
    /// The core's classification of the failure, when it sent one (`problem` beside `error`).
    var problem: CoreProblem? = nil
    var errorDescription: String? { message }
}

struct CoreStatus: Decodable {
    let pid: Int32
    let uid: UInt32
    let enhancedMode: Bool
    let config: String
    /// Older cores did not distinguish an open control port from completed startup.
    let ready: Bool?
    /// What the core actually ended up doing (scripts sandboxed or not, gateway, MITM, DNS).
    var capabilities: [String: CoreCapability]? = nil
    /// The core's account of the network (`netstate`); older cores have none.
    var connectivity: CoreConnectivity? = nil
    /// The network path and its one verdict (`netstate`); cores before stage 1 have none.
    var path: CoreNetworkPath? = nil
    var primaryService: Bool? = nil
    /// The core's version and when it started (Unix ms); older cores send neither.
    var version: String? = nil
    var startedMs: UInt64? = nil
    enum CodingKeys: String, CodingKey {
        case pid, uid, config, ready, capabilities, connectivity, path, version
        case enhancedMode = "enhanced_mode", primaryService = "primary_service", startedMs = "started_ms"
    }
}

/// Whether the network works, as the core judges it for its own background work (`netstate`):
/// `offline` (no router), `connected` (not proven yet), `online`, or `unknown`. `settled` is
/// when background work may run: online, or connected for a minute without proof.
struct CoreConnectivity: Decodable, Equatable {
    let state: String
    let generation: UInt64
    let settled: Bool
    var darkWake: Bool? = nil
    /// The background gate (`netstate::ready`): also closed by a login page or an outage.
    /// Cores before the network path have none; `settled` stands in then.
    var ready: Bool? = nil
    enum CodingKeys: String, CodingKey { case state, generation, settled, ready; case darkWake = "dark_wake" }
}

/// The `connectivity` event: sent when the generation, the verdict or any layer changes.
struct CoreConnectivityEvent: Decodable, Equatable {
    let state: String
    let generation: UInt64
    var path: CoreNetworkPath? = nil
}

/// The network path as the core judges it (`/v1/status` `path`, the `connectivity` event,
/// `POST /v1/network/check`): link, captive, internet and exit layers and one verdict, the
/// lowest failed layer. The app shows it and never recomputes it (docs/design-notes.md,
/// “网络结论的归属”). The names are `resources/network-path.txt`; `NetworkPathContractTests`
/// keeps these tables equal to it. A name a newer core adds decodes as unknown, never as a
/// failure, and never makes the whole status unreadable.
struct CoreNetworkPath: Decodable, Equatable {
    enum Layer: String, CaseIterable { case link, captive, internet, exit }
    enum State: String, CaseIterable { case ok, failed, unknown }
    enum Source: String, CaseIterable {
        case dynamicStore = "dynamic_store", directHTTP = "direct_http", ownConnection = "own_connection"
        case directProbe = "direct_probe", quality, exitCheck = "exit_check"
    }
    enum Code: String, CaseIterable {
        case noRouter = "network.no_router", captiveRedirect = "network.captive_redirect"
        case captiveRewrite = "network.captive_rewrite", internetSilent = "network.internet_silent"
        case failed = "connection.failed", connect = "connection.connect", handshake = "connection.handshake"
        case authentication = "connection.authentication", denied = "connection.denied", refused = "connection.refused"
        case unreachable = "connection.unreachable", timeout = "connection.timeout", dns = "connection.dns", tls = "connection.tls"
    }
    struct Verdict: Equatable {
        /// nil when everything is fine (or a newer core named a layer this app does not know).
        var layer: Layer?
        var state: State
    }
    struct Report: Equatable {
        var layer: Layer
        var state: State
        var source: Source?
        var code: Code?
        /// The exit layer's node.
        var node: String?
        var sinceMs: UInt64?
    }

    var generation: UInt64
    var verdict: Verdict
    var layers: [Report]

    func report(_ layer: Layer) -> Report? { layers.first { $0.layer == layer } }

    init(generation: UInt64, verdict: Verdict, layers: [Report]) {
        self.generation = generation; self.verdict = verdict; self.layers = layers
    }

    private struct RawVerdict: Decodable { let layer: String?; let state: String }
    private struct RawReport: Decodable {
        let layer: String; let state: String; let source: String?; let code: String?; let node: String?; let sinceMs: UInt64?
        enum CodingKeys: String, CodingKey { case layer, state, source, code, node; case sinceMs = "since_ms" }
    }
    private enum CodingKeys: String, CodingKey { case generation, verdict, layers }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generation = try c.decode(UInt64.self, forKey: .generation)
        let raw = try c.decode(RawVerdict.self, forKey: .verdict)
        let state = State(rawValue: raw.state) ?? .unknown
        let layer = raw.layer.flatMap(Layer.init(rawValue:))
        // A verdict about a layer this app cannot name is “still being confirmed”, not fine.
        verdict = raw.layer != nil && layer == nil ? Verdict(layer: nil, state: .unknown) : Verdict(layer: layer, state: state)
        layers = try c.decode([RawReport].self, forKey: .layers).compactMap { r in
            guard let layer = Layer(rawValue: r.layer) else { return nil }
            return Report(layer: layer, state: State(rawValue: r.state) ?? .unknown, source: r.source.flatMap(Source.init(rawValue:)),
                          code: r.code.flatMap(Code.init(rawValue:)), node: r.node, sinceMs: r.sinceMs)
        }
    }
}

/// Why a connection failed, as the core classified it where the error happened (K4,
/// `connection_failure`; names in `resources/connection-failure-codes.txt`): its code and whether
/// it failed at the node or at the target. Words only through `NetworkVerdictPresentation`.
/// A code a newer core adds reads as a plain failure, never as unreadable.
struct ConnectionFailure: Equatable, Hashable {
    /// The same names as the exit layer's connection codes: one table (`NetworkPathTests`).
    typealias Code = CoreNetworkPath.Code
    enum Stage: String, CaseIterable { case node, target }
    let code: Code
    let stage: Stage

    init(code: Code, stage: Stage) { self.code = code; self.stage = stage }

    /// The core's pair of fields; nil without a code (a success, or a core older than K4).
    init?(code raw: String?, stage rawStage: String?) {
        guard let raw else { return nil }
        // Only connection codes describe a connection; anything else is a plain failure.
        let code = Code(rawValue: raw).flatMap { $0.rawValue.hasPrefix("connection.") ? $0 : nil } ?? .failed
        self.init(code: code, stage: rawStage.flatMap(Stage.init(rawValue:)) ?? .target)
    }
}

struct CoreCapability: Decodable, Equatable {
    let state: String
    var detail: String? = nil
    var sinceMs: UInt64? = nil
    enum CodingKeys: String, CodingKey { case state, detail; case sinceMs = "since_ms" }

    /// Names and states the settings page shows in words.
    static func title(_ name: String) -> String {
        switch name {
        case "scripts": "脚本"
        case "privileges": "内核权限"
        case "enhanced-mode": "增强模式"
        case "gateway": "网关转发"
        case "mitm": "HTTPS 解密"
        case "dns-upstream": "上游 DNS"
        case "fake-ip": "虚拟地址表"
        case "ipv6": "IPv6"
        case "check/system-dns": "系统 DNS 自检"
        case "check/gateway-forwarding": "网关转发自检"
        case "check/tunnel-routes": "隧道路由自检"
        case "check/guard-routing": "守护转发自检"
        case "check/guard-sockets": "守护套接字自检"
        default: name
        }
    }
    var stateText: String {
        switch state {
        case "sandboxed": "沙盒子进程"
        case "in-process": "内核进程内"
        case "root": "root"
        case "user": "普通用户"
        case "tun": "TUN（辅助程序）"
        case "network-extension": "系统扩展"
        case "forwarding": "已开启"
        case "ready": "已就绪"
        case "error": "出错"
        case "passed": "自检通过"
        case "degraded": "自检未通过"
        case "unknown": "尚无法确认"
        case "not_applicable": "当前不适用"
        case "off": "未开启"
        case "follows-dhcp": "跟随 DHCP"
        case "fixed": "固定"
        case "persistent": "跨重启保留"
        case "memory": "仅内存"
        case "captured": "经隧道"
        case "held": "网络无 IPv6，已阻断"
        default: state
        }
    }
    /// The core's detail when it reads as words; machine counters ("checked=0; failed=0") and ids
    /// ("uid 501") stay in the hover help and the diagnostics bundle (VM 12-15).
    var readableDetail: String? {
        guard let detail, !detail.isEmpty, !detail.contains("="), !detail.hasPrefix("uid ") else { return nil }
        return detail
    }
    /// States worth a second look: a fallback or an error (a fake-IP table that cannot be kept
    /// across restarts is one: apps that cached an answer lose it when the core restarts).
    var needsAttention: Bool { state == "error" || state == "degraded" || state == "unknown" || state == "in-process" || state == "memory" }
}

struct GlobalRoute: Codable, Equatable {
    let selected: String
    let options: [String]
}

/// Client for the core's control API (see src/api.rs).
struct APIClient {
    let port: Int
    let host: String
    let session: URLSession
    private let tokenDirectory: URL?

    /// Control traffic must never traverse the very proxy it is switching.
    static let controlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        configuration.timeoutIntervalForRequest = 5
        return URLSession(configuration: configuration)
    }()

    // URLSession defaults to six HTTP/1 connections per host. Keep measurements
    // in a separate pool so sixteen probes neither queue behind that default nor
    // occupy the control channel used for mode/configuration changes.
    static let measurementSession: URLSession = {
        let configuration = controlSession.configuration
        configuration.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: configuration)
    }()
    private var probeSession: URLSession { session === Self.controlSession ? Self.measurementSession : session }

    init(port: Int, session: URLSession = APIClient.controlSession, host: String = "127.0.0.1", tokenDirectory: URL? = nil) {
        self.port = port
        self.host = host
        self.session = session
        self.tokenDirectory = tokenDirectory
    }

    private func url(_ path: String) -> URL {
        URL(string: "http://\(host):\(port)\(path)")!
    }

    private func authorize(_ request: inout URLRequest) {
        let directory = tokenDirectory ?? ProcessInfo.processInfo.environment["SLUICE_API_TOKEN_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Sluice", isDirectory: true)
        let file = directory.appendingPathComponent("api-token-\(port)")
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        if let token = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    // A restart can rotate the token after a request was constructed. A 401
    // guarantees the mutation was rejected, so retry once only with a new token.
    private func refreshAuthorization(_ request: inout URLRequest) -> Bool {
        let previous = request.value(forHTTPHeaderField: "Authorization")
        authorize(&request)
        let current = request.value(forHTTPHeaderField: "Authorization")
        return current != nil && current != previous
    }

    private var authorizationError: APIError {
        APIError(message: "无法验证内核控制凭据，关闭并重新开启代理后重试", status: 401)
    }

    /// An authorized request for extensions of the client in other files.
    func requestData(_ method: String, _ path: String, timeout: TimeInterval = 15) async throws -> Data { try await request(method, path, timeout: timeout) }

    /// A request with a JSON body.
    func requestData(_ method: String, _ path: String, body: Data, timeout: TimeInterval = 15) async throws -> Data {
        try await request(method, path, timeout: timeout, body: body)
    }

    private func request(_ method: String, _ path: String, timeout: TimeInterval = 15, using requestSession: URLSession? = nil, body: Data? = nil) async throws -> Data {
        var req = URLRequest(url: url(path), timeoutInterval: timeout)
        req.httpMethod = method
        if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        authorize(&req)
        var (data, response) = try await (requestSession ?? session).data(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 401, refreshAuthorization(&req) {
            (data, response) = try await (requestSession ?? session).data(for: req)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw authorizationError }
        guard (200..<300).contains(status) else {
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            struct Body: Decodable { let problem: CoreProblem? }
            let problem = (try? JSONDecoder().decode(Body.self, from: data))?.problem
            throw APIError(message: body?["error"] as? String ?? "HTTP \(status)", status: status, problem: problem)
        }
        return data
    }

    private static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+/?#%"))) ?? s
    }

    /// The core's current problems (`GET /v1/problems`).
    func problems() async throws -> [CoreProblem] {
        try JSONDecoder().decode([CoreProblem].self, from: await request("GET", "/v1/problems", timeout: 5))
    }

    func status() async throws -> CoreStatus {
        try JSONDecoder().decode(CoreStatus.self, from: await request("GET", "/v1/status", timeout: 2))
    }

    func shutdown() async throws { _ = try await request("POST", "/v1/shutdown", timeout: 10) }

    /// Asks the core to check the network path again (`POST /v1/network/check`). The answer is
    /// the path as it stands; the new results follow as `connectivity` events.
    func checkNetwork() async throws -> CoreNetworkPath {
        try JSONDecoder().decode(CoreNetworkPath.self, from: await request("POST", "/v1/network/check", timeout: 5))
    }

    /// The activity page is open: the exit check alone (`POST /v1/network/exit-check`), never the
    /// web login or internet probes. Nil from a core without it (404): nothing else is asked then.
    func checkExit() async throws -> CoreNetworkPath? {
        do {
            return try JSONDecoder().decode(CoreNetworkPath.self, from: await request("POST", "/v1/network/exit-check", timeout: 5))
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    /// The current resolver's DNS account (K2, `GET /v1/dns/privacy`); nil from a core without it.
    func dnsPrivacy() async throws -> DNSPrivacy? {
        do {
            return try JSONDecoder().decode(DNSPrivacy.self, from: await request("GET", "/v1/dns/privacy", timeout: 5))
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    /// The core's service checks (K3, `POST /v1/services/check`), one answer per request in order;
    /// nil from a core without them (404). At most 32 a batch, four at a time, eight seconds each.
    func checkServices(_ requests: [ServiceCheckRequest]) async throws -> [ServiceCheckResult]? {
        struct Body: Encodable { let services: [ServiceCheckRequest] }
        struct Answer: Decodable { let results: [ServiceCheckResult] }
        do {
            let data = try await request("POST", "/v1/services/check", timeout: 90, body: try JSONEncoder().encode(Body(services: requests)))
            return try JSONDecoder().decode(Answer.self, from: data).results
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    func policies() async throws -> [PolicyGroup] {
        try JSONDecoder().decode([PolicyGroup].self, from: await request("GET", "/v1/policies"))
    }

    func select(group: String, option: String) async throws {
        _ = try await request("POST", "/v1/policies/\(Self.escape(group))?select=\(Self.escape(option))")
    }

    static func groupTestTimeout(optionCount: Int) -> TimeInterval {
        // The core probes four options concurrently, each with a 10-second limit.
        max(15, ceil(Double(max(1, optionCount)) / 4) * 10 + 5)
    }

    func test(group: String, optionCount: Int = 1) async throws -> GroupTestResult {
        try JSONDecoder().decode(GroupTestResult.self, from: await request("POST", "/v1/policies/\(Self.escape(group))/test?source=manual",
                                                                         timeout: Self.groupTestTimeout(optionCount: optionCount)))
    }

    func testGroupStream(_ group: String, optionCount: Int,
                         receive: @escaping @Sendable (GroupTestEvent) async throws -> Void) async throws -> GroupTestResult {
        var req = URLRequest(url: url("/v1/policies/\(Self.escape(group))/test?stream=1&source=manual"),
                             // A pre-streaming core can still be running after an
                             // app update; allow its four-worker JSON response too.
                             timeoutInterval: Self.groupTestTimeout(optionCount: optionCount))
        req.httpMethod = "POST"
        authorize(&req)
        req.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        var (bytes, response) = try await probeSession.bytes(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 401, refreshAuthorization(&req) {
            (bytes, response) = try await probeSession.bytes(for: req)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw authorizationError }
        guard status == 200 else { throw APIError(message: "延迟测试请求失败 (HTTP \(status))", status: status) }
        let streaming = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("application/x-ndjson") == true
        if !streaming {
            // Older running cores ignore stream=1 and return the full JSON result.
            var data = Data()
            for try await byte in bytes {
                guard data.count < 4_194_304 else { throw APIError(message: "延迟测试结果过大") }
                data.append(byte)
            }
            let result = try JSONDecoder().decode(GroupTestResult.self, from: data)
            try await receive(.complete(result))
            return result
        }
        var parser = GroupTestStreamParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            if let event = try parser.append(byte) {
                try await receive(event)
                if case .complete(let result) = event { return result }
            }
        }
        if let event = try parser.finish() {
            try await receive(event)
            if case .complete(let result) = event { return result }
        }
        throw APIError(message: "延迟测试未完成，可重试")
    }

    /// Who asked for a test, for the core's record of it (`/v1/nodes/history`): a person, or the
    /// app's own periodic test.
    enum TestSource: String, Sendable { case manual, background }

    func test(node: String, url: String? = nil, source: TestSource = .manual) async throws -> NodeTestResult {
        let query = "?source=\(source.rawValue)" + (url.map { "&url=" + Self.escape($0) } ?? "")
        return try JSONDecoder().decode(NodeTestResult.self, from: await request("POST", "/v1/nodes/\(Self.escape(node))/test" + query, using: probeSession))
    }

    /// The core's record of `node`'s tests since `sinceMs` (Unix ms): the last day test by test,
    /// before that by the hour.
    struct NodeHistorySpan: Decodable {
        let records: [NodeTestRecord]
        var hours: [NodeTestHour] = []
        enum CodingKeys: String, CodingKey { case records, hours }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            records = try c.decode([NodeTestRecord].self, forKey: .records)
            hours = try c.decodeIfPresent([NodeTestHour].self, forKey: .hours) ?? []
        }
    }

    func nodeHistory(node: String, sinceMs: UInt64) async throws -> NodeHistorySpan {
        try JSONDecoder().decode(NodeHistorySpan.self, from: await request("GET", "/v1/nodes/history?node=\(Self.escape(node))&since=\(sinceMs)"))
    }

    func activeConnections() async throws -> [ActiveConnection] {
        try JSONDecoder().decode([ActiveConnection].self, from: await request("GET", "/v1/connections/active"))
    }

    func closeConnection(_ id: UInt64) async throws {
        _ = try await request("DELETE", "/v1/connections/\(id)")
    }

    func closeAllConnections() async throws {
        _ = try await request("DELETE", "/v1/connections")
    }

    func switchProfile(path: String) async throws {
        // Switching expands subscriptions and rule sets before committing. A short
        // control-request deadline can abandon a still-running switch in the core.
        _ = try await request("POST", "/v1/profile?path=\(Self.escape(path))", timeout: 120)
    }

    /// Cancellation closes URLSession's byte stream. A quiet stream times out so the
    /// caller can reconnect; the core normally sends a heartbeat every 15 seconds.
    func events(opened: @MainActor () async throws -> Void,
                receive: @MainActor (SSEFrame) async throws -> Void) async throws {
        var req = URLRequest(url: url("/v1/events"), timeoutInterval: 45)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        // The event stream carries every request and log line: the core gives it only to the
        // holder of the API token, like every other endpoint.
        authorize(&req)
        var (bytes, response) = try await session.bytes(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 401, refreshAuthorization(&req) {
            (bytes, response) = try await session.bytes(for: req)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw authorizationError }
        guard status == 200,
              (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?
                .lowercased().hasPrefix("text/event-stream") == true else {
            throw APIError(message: "事件流不可用 (HTTP \(status))", status: status)
        }
        try Task.checkCancellation()
        try await opened()
        var parser = SSEParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            if let frame = try parser.append(byte) { try await receive(frame) }
        }
        throw APIError(message: "事件流已结束")
    }

    func ipInfo(policy: String, family: IPFamily, language: String) async throws -> PublicIPInfo {
        let path = "/v1/ip-info?policy=" + Self.escape(policy) + "&family=\(family.rawValue)&lang=" + Self.escape(language)
        return try JSONDecoder().decode(PublicIPInfo.self, from: await request("GET", path))
    }

    func mode() async throws -> String {
        let body = try JSONSerialization.jsonObject(with: await request("GET", "/v1/mode")) as? [String: Any]
        return body?["mode"] as? String ?? "rule"
    }

    func setMode(_ mode: String) async throws {
        _ = try await request("POST", "/v1/mode?set=\(Self.escape(mode))")
    }

    func globalRoute() async throws -> GlobalRoute {
        try JSONDecoder().decode(GlobalRoute.self, from: await request("GET", "/v1/global"))
    }

    func selectGlobal(_ name: String) async throws {
        _ = try await request("POST", "/v1/global?select=\(Self.escape(name))")
    }

    func traffic() async throws -> Traffic {
        try JSONDecoder().decode(Traffic.self, from: await request("GET", "/v1/traffic"))
    }

    /// Only a missing endpoint enables the overall-only compatibility history.
    func stats() async throws -> TrafficStats? {
        do {
            return try JSONDecoder().decode(TrafficStats.self, from: await request("GET", "/v1/stats"))
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    /// Older cores only report connection events in their logs.
    func connections() async throws -> [Connection]? {
        do {
            return try JSONDecoder().decode([Connection].self, from: await request("GET", "/v1/connections"))
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    func dns() async throws -> DNSCache {
        try JSONDecoder().decode(DNSCache.self, from: await request("GET", "/v1/dns"))
    }

    func flushDNS() async throws -> DNSFlushResult {
        try JSONDecoder().decode(DNSFlushResult.self, from: await request("POST", "/v1/dns/flush"))
    }

    func reload() async throws {
        _ = try await request("POST", "/v1/reload", timeout: 120)
    }

    /// Every rule the running core uses, in order, with the connections it decided (`GET /v1/rules`).
    func ruleHits() async throws -> [RuleHits] {
        try JSONDecoder().decode([RuleHits].self, from: await request("GET", "/v1/rules"))
    }

    func ruleSets() async throws -> [RuleSetStatus] {
        try JSONDecoder().decode([RuleSetStatus].self, from: await request("GET", "/v1/rulesets"))
    }

    struct RuleSetUpdate: Decodable { let updated: Int; let failed: [String] }
    /// Every remote rule set, or only the one with `source`.
    func updateRuleSets(source: String? = nil) async throws -> RuleSetUpdate {
        let path = source.map { "/v1/rulesets/update?source=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0) } ?? "/v1/rulesets/update"
        return try JSONDecoder().decode(RuleSetUpdate.self, from: await request("POST", path, timeout: 180))
    }

    /// One remote module downloaded now, then the profile reloaded (`POST /v1/modules/update`).
    func updateModule(name: String) async throws {
        _ = try await request("POST", "/v1/modules/update?name=" + (name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name), timeout: 180)
    }

    func modules() async throws -> [ModuleStatus] {
        try JSONDecoder().decode([ModuleStatus].self, from: await request("GET", "/v1/modules"))
    }

    func subscriptions() async throws -> [SubscriptionStatus] {
        try JSONDecoder().decode([SubscriptionStatus].self, from: await request("GET", "/v1/subscriptions"))
    }

    /// `name`: only that subscription is downloaded now; nil, every one.
    func updateSubscriptions(name: String? = nil) async throws {
        var path = "/v1/subscriptions/update"
        if let name, let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))) {
            path += "?name=" + encoded
        }
        _ = try await request("POST", path, timeout: 120)
    }

    /// Asks the running core for a diagnostics bundle. The core chooses the path itself
    /// (it may run as root, so a request must not decide where it writes) and returns it.
    func exportDiagnostics() async throws -> URL {
        struct BundlePath: Decodable { let path: String }
        let data = try await request("POST", "/v1/diag", timeout: 180)
        let result = try JSONDecoder().decode(BundlePath.self, from: data)
        guard result.path.hasPrefix("/") else { throw APIError(message: "诊断导出返回了无效的文件路径") }
        return URL(fileURLWithPath: result.path)
    }

    func route(_ target: String) async throws -> RouteResult {
        try JSONDecoder().decode(RouteResult.self, from: await request("GET", "/v1/route?target=\(Self.escape(target))"))
    }
}

extension URLSession {
    /// Requests to Sluice's own servers (account, reports, the shared guard list). No disk
    /// cache: `URLSession.shared` keeps one in ~/Library/Caches, and cleaners that delete that
    /// folder while the app runs corrupt it (SQLite "vnode unlinked while in use"). The guard
    /// list sends its own ETag, so nothing relies on the cache. Their replies also announce
    /// new releases (`ReleaseHint`).
    static let sluiceServers = URLSession(configuration: .ephemeral, delegate: ReleaseHintObserver(), delegateQueue: nil)
}

/// One rule as the running core counts it: its place (0-based), its text and policy, and how many
/// connections it decided since the core started (carried across reloads; previews not counted).
struct RuleHits: Decodable, Equatable {
    let index: Int
    let rule: String
    let policy: String
    let hits: UInt64

    /// Each row's count, by the row's id (its 1-based place), for the rows the running core has at
    /// that place: the profile on disk may differ from the one the core loaded.
    static func byRow(_ hits: [RuleHits], rows: [RuleRow]) -> [Int: UInt64] {
        let at = Dictionary(hits.map { ($0.index + 1, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Int: UInt64] = [:]
        for row in rows {
            guard let hit = at[row.id], RuleView.decided(reported: hit.rule, key: row.matchKey) else { continue }
            out[row.id] = hit.hits
        }
        return out
    }
}
