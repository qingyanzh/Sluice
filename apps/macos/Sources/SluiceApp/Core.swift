import Combine
import AppKit
import Foundation
import ServiceManagement
import SwiftUI

/// Byte-based incremental splitting: each incoming byte is visited once, UTF-8
/// may straddle reads, and even output without a newline has bounded storage.
struct CoreLogLines: Sendable {
    static let maxLineBytes = 64 * 1024
    private(set) var partial = Data()
    private var discarding = false

    mutating func append(_ data: Data) -> [String] {
        var result: [String] = []
        for byte in data {
            if byte == 10 {
                result.append(String(decoding: partial, as: UTF8.self) + (discarding ? " [日志行过长，已截断]" : ""))
                partial.removeAll(keepingCapacity: true)
                discarding = false
            } else if partial.count < Self.maxLineBytes {
                partial.append(byte)
            } else { discarding = true }
        }
        return result
    }

    mutating func finish() -> String? {
        guard !partial.isEmpty || discarding else { return nil }
        let line = String(decoding: partial, as: UTF8.self) + (discarding ? " [日志行过长，已截断]" : "")
        self = Self()
        return line
    }
}

/// Used only by a detached worker; the MainActor receives complete, bounded lines.
struct CoreLogTail: Sendable {
    static let maxReadBytes = 256 * 1024
    var offset: UInt64 = 0
    private var device: Int32?
    private var inode: UInt64?
    var splitter = CoreLogLines()

    mutating func read(path: String, flush: Bool = false) -> (lines: [String], skipped: Bool) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return ([], false) }
        defer { try? handle.close() }
        var st = stat()
        guard fstat(handle.fileDescriptor, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return ([], false) }
        let size = UInt64(max(0, st.st_size))
        let replaced = inode != nil && (inode != UInt64(st.st_ino) || device != st.st_dev)
        var skipped = replaced || size < offset
        if skipped { offset = 0; splitter = CoreLogLines() }
        device = st.st_dev; inode = UInt64(st.st_ino)
        let budget = UInt64(Self.maxReadBytes)
        let tailOnly = size - offset > budget
        if tailOnly {
            offset = size - budget
            splitter = CoreLogLines()
            skipped = true
        }
        do {
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: Self.maxReadBytes) ?? Data()
            offset += UInt64(data.count)
            // A tail cut may start in the middle of a line or UTF-8 scalar.
            let complete = tailOnly ? data.firstIndex(of: 10).map { Data(data[data.index(after: $0)...]) } ?? Data() : data
            var lines = splitter.append(complete)
            if flush, let last = splitter.finish() { lines.append(last) }
            if lines.count > 2000 { lines = Array(lines.suffix(2000)); skipped = true }
            return (lines, skipped)
        } catch { return ([], skipped) }
    }
}

/// Governs automatic network recovery so a flapping physical path cannot restart
/// the core or reopen the failure popup in a tight loop. A successful recovery
/// starts a short cooldown; each consecutive failure doubles the wait up to a
/// ceiling. `noteSuccess` is also called from any takeover that completes, so a
/// manual toggle resets the backoff after the network has recovered.
struct NetworkRecoveryGate {
    private(set) var failures = 0
    private(set) var retryAfter = Date.distantPast
    private(set) var cooldownUntil = Date.distantPast

    mutating func noteSuccess(now: Date = Date()) {
        failures = 0
        retryAfter = .distantPast
        cooldownUntil = now.addingTimeInterval(Self.cooldown)
    }

    mutating func noteFailure(now: Date = Date()) -> TimeInterval {
        failures += 1
        let seconds = Self.backoff(afterFailures: failures)
        retryAfter = now.addingTimeInterval(seconds)
        return seconds
    }

    func allowsAttempt(now: Date = Date()) -> Bool {
        now >= retryAfter && now >= cooldownUntil
    }

    /// Success cooldown: a settled path is not restarted again within this window.
    static let cooldown: TimeInterval = 10

    /// 10s, 20s, 40s, 80s, 160s, then capped at 300s.
    static func backoff(afterFailures failures: Int) -> TimeInterval {
        let steps = max(failures - 1, 0)
        let capped = min(steps, 5)          // 2^0 … 2^5 = 1 … 32
        return min(10.0 * TimeInterval(1 << capped), 300.0)
    }
}

struct LogLine: Identifiable, Equatable {
    let id: Int
    let time: String
    let level: String
    let message: String
}

/// One step the core noted while handling a connection; `text` words it for people.
struct ConnectionNote: Decodable, Equatable, Hashable {
    let kind: String
    var node: String?
    var ms: Int?
    var detail: String?

    var text: String {
        let node = node.map(subscriptionNodeLabel) ?? ""
        switch kind {
        case "rule": return L("命中规则 \(detail ?? "")，交给 \(node)")
        case "connected": return L("经 \(node) 建立连接，用时 \(ms ?? 0) ms")
        case "failed": return L("经 \(node) 连接失败（\(ms ?? 0) ms）：\(detail ?? "")")
        case "timeout": return L("经 \(node) 连接超时（\(ms ?? 0) ms）")
        case "retry": return L("改用 \(node) 重试")
        case "rejected": return L("按策略拒绝，未建立连接")
        case "guard": return Self.guardText(detail ?? "")
        default: return [kind, node, detail ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }
    var tone: String {
        if kind == "guard" { return node == nil ? "fail" : "ok" }
        return ["failed", "timeout", "rejected"].contains(kind) ? "fail" : kind == "retry" ? "warn" : "ok"
    }

    /// The egress guard's reasons (`src/router.rs`, `guard_reason` and the guard checks), worded for people.
    static func guardText(_ detail: String) -> String {
        func match(_ pattern: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: "^" + pattern + "$"),
                  let m = regex.firstMatch(in: detail, range: NSRange(detail.startIndex..., in: detail)) else { return nil }
            return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: detail).map { String(detail[$0]) } }
        }
        let node = { (name: String) in subscriptionNodeLabel(name) }
        if let m = match("exit (.+) verified") { return L("出口守护：出口 \(m[0]) 已核实") }
        if let m = match("(.+) leaves over both IPv4 and IPv6 \\((.+)\\); allowed: (.+)") {
            return L("出口守护拦截：\(node(m[0])) 为双栈节点，以 \(m[1]) 出站，不在允许的出口 \(m[2]) 内")
        }
        if let m = match("exit (.+) of (.+) is outside (.+)") { return L("出口守护拦截：\(node(m[1])) 的出口 \(m[0]) 不在允许范围 \(m[2]) 内") }
        if let m = match("(.+) rotates its exit \\((.+)\\)") { return L("出口守护拦截：\(node(m[0])) 的出口不固定（\(m[1])）") }
        if let m = match("(.+) exits from this machine's own address") { return L("出口守护拦截：\(node(m[0])) 的出口为本机公网 IP") }
        if let m = match("could not check the exit of ([^:]+): (.*)") { return L("出口守护拦截：无法检测 \(node(m[0])) 的出口：\(m[1])") }
        if let m = match("the exit of (.+) is not checked yet") { return L("出口守护拦截：\(node(m[0])) 的出口未检测") }
        if let m = match("the check of (.+) expired") { return L("出口守护拦截：\(node(m[0])) 的检测已过期") }
        if detail.hasPrefix("guarded UDP is blocked") { return L("出口守护拦截了 UDP，应用会改用 TCP") }
        if detail.hasPrefix("guarded ICMP is blocked") { return L("出口守护拦截了 ICMP") }
        if detail.hasPrefix("guarded IPv6 is blocked") { return L("出口守护拦截了 IPv6：没有允许的 IPv6 出口") }
        if let m = match("policy (.+) has no node") { return L("出口守护拦截：策略 \(m[0]) 没有节点") }
        return L("出口守护：\(detail)")
    }
}

struct Connection: Decodable, Identifiable, Equatable {
    /// The core's id; negative for a request kept from an earlier run of the core.
    var id: Int
    let time: String
    let proto: String
    let target: String
    let policy: String
    let rule: String
    let outbound: String
    let process: String?
    let src: String?
    var up: UInt64? = nil
    var down: UInt64? = nil
    /// The request URL when the core could read it: plain HTTP, or HTTPS decrypted by MITM.
    var url: String? = nil
    /// Whether the core kept this request's HTTP details (method, headers, status).
    var hasHTTP = false
    /// Unix ms when it opened and, once it has, when it closed or failed.
    var startMs: Int64 = 0
    var endMs: Int64? = nil
    var pid: Int? = nil
    /// Full executable path of the client; the icon and app name come from it.
    var processPath: String? = nil
    /// Where it went: the node's server for a proxy, the target for DIRECT, with GeoIP data.
    var remote: String? = nil
    var country: String? = nil
    var asn: Int? = nil
    /// Highest one-second rates, bytes per second.
    var peakUp: UInt64 = 0
    var peakDown: UInt64 = 0
    /// Rule matching (with DNS for IP rules) and opening the outbound, in milliseconds.
    var ruleMs: Int? = nil
    var connectMs: Int? = nil
    var notes: [ConnectionNote] = []

    enum CodingKeys: String, CodingKey {
        case id, network, target, src, policy, rule, outbound, process, up, down, url, http, pid, remote, country, asn, notes, ownRequest = "internal", hiddenOwner = "hidden_owner"
        case endMs = "end_ms", processPath = "process_path", peakUp = "peak_up", peakDown = "peak_down", ruleMs = "rule_ms", connectMs = "connect_ms"
        case timeMs = "time_ms"
    }

    var policyChain: String { policy == outbound ? subscriptionNodeLabel(policy) : "\(subscriptionNodeLabel(policy)) → \(subscriptionNodeLabel(outbound))" }

    var byteCounts: [(String, String)] {
        [("↑ 上传", up), ("↓ 下载", down)].compactMap { label, bytes in
            bytes.map { (label, formatBytes(Double($0))) }
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [target, policy, outbound, subscriptionNodeLabel(outbound), process ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

extension Connection {
    private static let clock: DateFormatter = {
        let clock = DateFormatter()
        // A fixed 24-hour clock; the user's 12-hour preference would otherwise turn it into "凌晨 h:mm:ss".
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "HH:mm:ss"
        return clock
    }()

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(Int.self, forKey: .id)
        let timeMs = try fields.decode(Int64.self, forKey: .timeMs)
        startMs = timeMs
        time = Self.clock.string(from: Date(timeIntervalSince1970: Double(timeMs) / 1000))
        proto = try fields.decode(String.self, forKey: .network).uppercased()
        target = try fields.decode(String.self, forKey: .target)
        src = try fields.decodeIfPresent(String.self, forKey: .src)
        policy = try fields.decode(String.self, forKey: .policy)
        rule = try fields.decode(String.self, forKey: .rule)
        outbound = try fields.decode(String.self, forKey: .outbound)
        processPath = try fields.decodeIfPresent(String.self, forKey: .processPath)
        let ownRequest = try fields.decodeIfPresent(Bool.self, forKey: .ownRequest) ?? false
        pid = try fields.decodeIfPresent(Int.self, forKey: .pid)
        process = AppNames.client(name: try fields.decodeIfPresent(String.self, forKey: .process), path: processPath, ownRequest: ownRequest, src: src,
                                  hidden: try fields.decodeIfPresent(Bool.self, forKey: .hiddenOwner) ?? false, pid: pid)
        endMs = try fields.decodeIfPresent(Int64.self, forKey: .endMs)
        remote = try fields.decodeIfPresent(String.self, forKey: .remote)
        country = try fields.decodeIfPresent(String.self, forKey: .country)
        asn = try fields.decodeIfPresent(Int.self, forKey: .asn)
        peakUp = try fields.decodeIfPresent(UInt64.self, forKey: .peakUp) ?? 0
        peakDown = try fields.decodeIfPresent(UInt64.self, forKey: .peakDown) ?? 0
        ruleMs = try fields.decodeIfPresent(Int.self, forKey: .ruleMs)
        connectMs = try fields.decodeIfPresent(Int.self, forKey: .connectMs)
        notes = try fields.decodeIfPresent([ConnectionNote].self, forKey: .notes) ?? []
        up = try fields.decodeIfPresent(UInt64.self, forKey: .up)
        down = try fields.decodeIfPresent(UInt64.self, forKey: .down)
        url = try fields.decodeIfPresent(String.self, forKey: .url)
        hasHTTP = try fields.decodeIfPresent(Bool.self, forKey: .http) ?? false
    }
}

/// What the app reads from the config file itself (the core owns the rest).
struct ConfigSummary {
    var apiPort: Int?
    var apiListen: String?
    var httpListen: String?
    var socksListen: String?
    var finalPolicy = "DIRECT"
    var enhancedMode = false
    var networkExtension = false
    var ipv6Enabled = true
    private var tunSettings: [String: String] = [:]
    /// Nodes in [Proxy] and subscription groups (policy-path) in [Proxy Group].
    var proxyCount = 0
    var subscriptionCount = 0
    var hasNodes: Bool { proxyCount + subscriptionCount > 0 }
    var fakeIPRange: String? { tunSettings["fake-ip-range"] }

    init(text: String) {
        var section = ""
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast())
                continue
            }
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if section == "Rule", line.uppercased().hasPrefix("FINAL,") {
                finalPolicy = StructuredConfig.splitRule(line).dropFirst().first ?? "DIRECT"
            }
            if section == "Proxy", line.contains("=") { proxyCount += 1; continue }
            if section == "Subscription", line.contains("=") { subscriptionCount += 1; continue }
            if section == "Proxy Group", StructuredConfig.Group(line: line)?.parameter("policy-path") != nil { subscriptionCount += 1; continue }
            guard section == "General", let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "api-listen": apiListen = value; apiPort = Int(value.split(separator: ":").last ?? "")
            case "http-listen": httpListen = value
            case "socks5-listen": socksListen = value
            case "ipv6": ipv6Enabled = value == "true" || value == "1"
            case "enhanced-mode": enhancedMode = value == "true" || value == "1"
            case "enhanced-backend": networkExtension = value == "network-extension"
            case "tun-mtu", "fake-ip-range", "dns-server", "tun-included-routes", "tun-excluded-routes": tunSettings[key] = value
            default: break
            }
        }
    }

    func requiresRestart(comparedTo running: ConfigSummary) -> Bool {
        apiListen != running.apiListen || httpListen != running.httpListen
            || socksListen != running.socksListen || enhancedMode != running.enhancedMode || networkExtension != running.networkExtension || tunSettings != running.tunSettings
    }
}

/// State that changes many times a second while the core is busy. Views that show
/// it wrap their body in `LiveScope`; everything else observes `Core` only.
@MainActor
final class LiveFeed: ObservableObject {
    @Published fileprivate(set) var logs: [LogLine] = []
    @Published fileprivate(set) var connections: [Connection] = []
    @Published fileprivate(set) var activeConnections: [ActiveConnection] = []
    @Published fileprivate(set) var displayedConnectionRates: [UInt64: DisplayedRates] = [:]
    @Published fileprivate(set) var displayedRates = DisplayedRates()
    @Published fileprivate(set) var traffic: Traffic?
    @Published fileprivate(set) var rateHistory: [TrafficRatePoint] = []
    @Published fileprivate(set) var stats: TrafficStats?
    @Published fileprivate(set) var statsHistory: [TrafficRatePoint] = []
}

/// Redraws its content when the live feed changes, as well as when `Core` does.
struct LiveScope<Content: View>: View {
    private let live: LiveFeed
    private let content: () -> Content
    @StateObject private var gate = LiveGate()
    init(_ live: LiveFeed, @ViewBuilder content: @escaping () -> Content) { self.live = live; self.content = content }
    var body: some View {
        let _ = gate.attach(live)
        // Visibility is read by a small view beside the page, never by this body: hiding or
        // showing a kept page must not rebuild the whole page.
        content().background(PageActiveReader(gate: gate))
    }
}

private struct PageActiveReader: View {
    let gate: LiveGate
    @Environment(\.pageActive) private var active
    var body: some View {
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            .onAppear { gate.setActive(active) }
            .onChange(of: active) { _, now in gate.setActive(now) }
    }
}

/// Forwards `LiveFeed` changes to a page only while the page is shown (`pageActive`); a page
/// kept alive behind another one stays still, and catches up once when it is shown again.
@MainActor final class LiveGate: ObservableObject {
    private var subscription: AnyCancellable?
    private var active = true
    private var missed = false
    func attach(_ live: LiveFeed) {
        guard subscription == nil else { return }
        subscription = live.objectWillChange.sink { [weak self] _ in
            guard let self else { return }
            if self.active { self.objectWillChange.send() } else { self.missed = true }
        }
    }
    func setActive(_ now: Bool) {
        guard now != active else { return }
        active = now
        if now && missed { missed = false; objectWillChange.send() }
    }
}

private struct PageActiveKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// False for a page kept alive while another page is shown.
    var pageActive: Bool {
        get { self[PageActiveKey.self] }
        set { self[PageActiveKey.self] = newValue }
    }
}

/// Calls `change(true)` when a page is shown and `change(false)` when it is hidden, whether it
/// is shown by appearing or by becoming the active page of those kept alive.
private struct PageVisibility: ViewModifier {
    @Environment(\.pageActive) private var active
    @State private var appeared = false
    let change: (Bool) -> Void
    func body(content: Content) -> some View {
        content
            .onAppear { appeared = true; if active { change(true) } }
            .onDisappear { appeared = false; if active { change(false) } }
            .onChange(of: active) { _, now in if appeared { change(now) } }
    }
}
extension View {
    func onPageVisibility(_ change: @escaping (Bool) -> Void) -> some View { modifier(PageVisibility(change: change)) }
}

/// Runs the Sluice core as a child process and mirrors its state for the UI.
@MainActor
final class Core: ObservableObject {
    enum State: Equatable {
        case stopped, starting, running
        case failed(String)

        var isFailed: Bool { if case .failed = self { true } else { false } }

        var label: String {
            switch self {
            case .stopped: "已停止"
            case .starting: "启动中…"
            case .running: "运行中"
            case .failed: "出错"
            }
        }
    }

    @Published private(set) var state: State = .stopped {
        didSet {
            if case .failed(let reason) = state { reportProblem(reason) }
        }
    }
    @Published private(set) var groups: [PolicyGroup] = []
    /// Logs, connections and traffic samples. Kept apart from `Core`'s own
    /// publisher so pages that do not show them are not redrawn on every sample.
    let live = LiveFeed()
    private struct LocalProxyNames {
        struct Stamp: Equatable { let path: String; let modified: Date?; let size: Int64? }
        let stamp: Stamp
        let names: [String]
    }
    private var localProxyNamesCache: LocalProxyNames?
    private struct PendingSelection { let option: String; let previous: String; let token: UUID }
    /// Selections shown in the interface before the core has confirmed them.
    private var pendingSelections: [String: PendingSelection] = [:]
    private(set) var logs: [LogLine] { get { live.logs } set { live.logs = newValue } }
    private(set) var connections: [Connection] { get { live.connections } set { live.connections = newValue } }
    private(set) var activeConnections: [ActiveConnection] { get { live.activeConnections } set { live.activeConnections = newValue } }
    #if DEBUG
    /// Sample rows for tests and offscreen renders.
    func seedRequestsForTesting(recent: [Connection], active: [ActiveConnection] = []) {
        connections = recent; activeConnections = active
    }
    #endif
    @Published private(set) var activeConnectionsError: String?
    @Published private(set) var activeConnectionsLoaded = false
    @Published private(set) var connectionsLoaded = false
    @Published private(set) var policiesLoaded = false
    private(set) var displayedConnectionRates: [UInt64: DisplayedRates] { get { live.displayedConnectionRates } set { live.displayedConnectionRates = newValue } }
    @Published private(set) var eventsConnected = false
    @Published private(set) var testingNodes: Set<String> = []
    /// Progress of "确认出口地区": nodes checked and the total, while it runs.
    @Published private(set) var confirmingRegions: (done: Int, total: Int)?
    @Published private(set) var nodeTests: [String: NodeTestResult] = [:]
    @Published private(set) var nodeLatencies: [String: Int] = [:]
    @Published private(set) var catalogNodes: [SubscriptionNode] = []
    /// Nodes a smart profile's scope names that its sources no longer have.
    @Published private(set) var scopeMissing = 0
    @Published private(set) var catalogGroups: [PolicyGroup] = []
    @Published private(set) var catalogError: String?
    @Published private(set) var loadingCatalog = false
    /// Subscription usage and the latest node change, from the core or the catalog tool.
    @Published private(set) var subscriptions: [SubscriptionStatus] = []
    /// Node changes not yet dismissed on the subscription page, newest first.
    @Published private(set) var subscriptionNotices: [SubscriptionNotice] = []
    @Published private(set) var updatingSubscriptions = false
    private var lastSubscriptionFailureAt = Date.distantPast
    private var lastSubscriptionFailureText: String?
    /// Bytes per subscription per day, from the core's per-node totals.
    @Published private(set) var subscriptionTraffic = SubscriptionTrafficLedger()
    @Published private(set) var resettingSubscriptionTraffic = false
    private var subscriptionTrafficRevision = UUID()
    private var subscriptionTrafficRun: String {
        (process?.processIdentifier ?? rootPID).map { "pid:\($0)" } ?? "\(monitoringID)"
    }
    private var pendingLogs: [LogLine] = []
    private var logFlushTask: Task<Void, Never>?
    private var lastSubscriptionPoll = Date.distantPast
    private var catalogRevision = UUID()
    private var nodeTestTokens: [String: UUID] = [:]
    private var groupTestTokens: [String: UUID] = [:]
    @Published private(set) var groupPendingOptions: [String: Set<String>] = [:]
    private var batchNodeTest: Task<Void, Never>?
    private var batchNodeTestToken = UUID()
    @Published private(set) var batchPendingNodes: Set<String> = []
    @Published private(set) var publicIPAddresses: [IPFamily: PublicIPInfo] = [:]
    @Published private(set) var loadingIPFamilies: Set<IPFamily> = []
    @Published private(set) var ipInfoErrors: [IPFamily: String] = [:]
    var loadingIPInfo: Bool { !loadingIPFamilies.isEmpty }
    private var ipInfoGenerations: [IPFamily: UUID] = [:]
    private var ipInfoLoadedKey = ""
    private var ipInfoLoadedAt: [IPFamily: Date] = [:]
    private var ipRegionTranslationTasks: [IPFamily: Task<Void, Never>] = [:]
    var ipInfoRouteKey: String {
        [configPath, state == .running ? "running" : "stopped", mode, currentPolicyReference,
         Localization.isEnglish ? "en" : "zh-CN",
         policyGroups.map { $0.group + "=" + $0.selected }.joined(separator: "|")].joined(separator: "\n")
    }
    func refreshIPInfo(force: Bool = false, lookup: (@Sendable (IPFamily) async throws -> PublicIPInfo)? = nil,
                       translate: (@Sendable (IPRegionTranslationRequest) async -> String?)? = nil) async {
        guard attachment == nil || state == .running else { return }
        let key = ipInfoRouteKey
        if key != ipInfoLoadedKey {
            ipRegionTranslationTasks.values.forEach { $0.cancel() }; ipRegionTranslationTasks = [:]
            publicIPAddresses = [:]; ipInfoErrors = [:]; ipInfoLoadedAt = [:]
            ipInfoGenerations = [:]; loadingIPFamilies = []
        }
        ipInfoLoadedKey = key
        if !summary.ipv6Enabled {
            // Only what is there: assigning a published value notifies every observer even when
            // it was already empty, and each notice redrew the whole activity page.
            ipRegionTranslationTasks.removeValue(forKey: .ipv6)?.cancel()
            if publicIPAddresses[.ipv6] != nil { publicIPAddresses[.ipv6] = nil }
            if ipInfoErrors[.ipv6] != nil { ipInfoErrors[.ipv6] = nil }
            if ipInfoLoadedAt[.ipv6] != nil { ipInfoLoadedAt[.ipv6] = nil }
            if ipInfoGenerations[.ipv6] != nil { ipInfoGenerations[.ipv6] = nil }
            if loadingIPFamilies.contains(.ipv6) { loadingIPFamilies.remove(.ipv6) }
        }
        let families = IPFamily.allCases.filter { family in
            (family != .ipv6 || summary.ipv6Enabled) && (force || (!loadingIPFamilies.contains(family) && IPLookupFreshness.needsRefresh(last: ipInfoLoadedAt[family], failed: ipInfoErrors[family] != nil)))
        }
        guard !families.isEmpty else { return }
        let generation = UUID()
        for family in families { ipInfoGenerations[family] = generation; loadingIPFamilies.insert(family) }
        let api = state == .running ? self.api : nil, binary = coreBinary
        let policy = state == .running ? currentPolicyReference : "DIRECT", language = Localization.isEnglish ? "en" : "zh-CN"
        let allowDirectFallback = attachment == nil
        defer {
            for family in families where ipInfoGenerations[family] == generation {
                ipInfoGenerations[family] = nil; loadingIPFamilies.remove(family)
            }
        }
        await withTaskGroup(of: (IPFamily, PublicIPInfo?, String?).self) { tasks in
            for family in families {
                tasks.addTask {
                    do {
                        let info: PublicIPInfo
                        if let lookup { info = try await lookup(family) }
                        else if let api {
                            do { info = try await api.ipInfo(policy: policy, family: family, language: language) }
                            catch {
                                // An older helper can still be running after an app update.
                                // Only DIRECT may use a direct standalone fallback.
                                guard policy == "DIRECT", allowDirectFallback else { throw error }
                                info = try await Self.directIPInfo(binary: binary, family: family, language: language)
                            }
                        } else { info = try await Self.directIPInfo(binary: binary, family: family, language: language) }
                        guard family.matches(info.ip) else { throw APIError(message: "返回的 IP 地址类型不匹配，请重启新版代理服务后重试") }
                        return (family, info, nil)
                    } catch { return (family, nil, error.localizedDescription) }
                }
            }
            for await (family, info, error) in tasks {
                guard generation == ipInfoGenerations[family], ipInfoRouteKey == key, !Task.isCancelled,
                      family != .ipv6 || summary.ipv6Enabled else { continue }
                if let info {
                    publicIPAddresses[family] = info
                    ipRegionTranslationTasks.removeValue(forKey: family)?.cancel()
                    if (translate != nil || !Localization.isEnglish), let request = info.regionTranslationRequest {
                        ipRegionTranslationTasks[family] = Task { [weak self] in
                            let name: String?
                            if let translate { name = await translate(request) }
                            else { name = await IPRegionTranslator.shared.translate(request) }
                            guard !Task.isCancelled, let self, self.ipInfoRouteKey == key,
                                  self.publicIPAddresses[family]?.ip == info.ip,
                                  self.publicIPAddresses[family]?.regionTranslationRequest == request else { return }
                            if let name {
                                var translated = info; translated.translatedRegion = name
                                self.publicIPAddresses[family] = translated
                            }
                            self.ipRegionTranslationTasks[family] = nil
                        }
                    }
                }
                ipInfoErrors[family] = error
                ipInfoLoadedAt[family] = Date()
                loadingIPFamilies.remove(family)
            }
        }
    }

    nonisolated static func directIPInfo(binary: URL?, family: IPFamily, language: String) async throws -> PublicIPInfo {
        guard let binary else { throw APIError(message: "找不到 Sluice 内核") }
        let (status, output) = await runTool(binary.path, ["ip-info", "--direct", "--family", String(family.rawValue), "--lang", language], timeout: 14)
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(PublicIPInfo.self, from: Data(output.utf8))
    }

    @Published private(set) var summary = ConfigSummary(text: "")
    @Published var lastActionError: String? {
        didSet { if let message = lastActionError, message != oldValue { reportProblem(message) } }
    }
    @Published var problemNotice: ProblemNotice?
    let events: AppEvents
    @Published var requestedEvents = false
    private var recentProblems: [String: Date] = [:]

    func reportProblem(_ message: String, now: Date = Date()) {
        let error = FriendlyError.explain(message)
        let urgent = AppEvents.needsImmediateAttention(message)
        let conflict = message.contains("already used by") && message.contains("TUN")
        let action = conflict ? AppEventAction(title: "使用系统代理", perform: { [weak self] in
            self?.requestOrdinaryProxy()
        }) : nil
        events.post(urgent ? .critical : .error, title: error.headline, hint: error.hint,
                    detail: error.detail, action: action, key: "problem." + error.headline, now: now)
        guard urgent, !systemSleeping else { return }
        // Enrich an open notice instead of stacking the inner error and the
        // takeover transaction's wrapped version in two separate popups.
        if problemNotice?.error.headline != error.headline,
           let previous = recentProblems[error.headline], now.timeIntervalSince(previous) < 60 { return }
        if problemNotice?.error == error { return }
        recentProblems = recentProblems.filter { now.timeIntervalSince($0.value) < 60 }
        recentProblems[error.headline] = now
        problemNotice = ProblemNotice(id: problemNotice?.id ?? UUID(), error: error)
    }
    @Published private(set) var systemProxyOn = false
    @Published private(set) var settingSystemProxy = false
    @Published private(set) var settingEnhancedMode = false
    private(set) var takeoverProgress: String?
    @Published private(set) var pendingTakeover: PendingTakeover?
    private var takeoverWorker: Task<Void, Never>?
    private var requestedTakeoverActions: TakeoverActions?
    private var requestedTakeoverSystem: TakeoverSystem?
    var takeoverBusy: Bool { pendingTakeover != nil || settingSystemProxy || settingEnhancedMode }
    private var canBeginTakeover: Bool { !discovering && !settingSystemProxy && !settingEnhancedMode && !restarting && !reloading && !validatingStart && state != .starting && !updatingProxyChain && !changingMode && !changingGlobalRoute && switchingProfile == nil }
    var canToggleTakeover: Bool { canBeginTakeover && pendingTakeover == nil }
    var canRequestTakeover: Bool { attachment == nil && (takeoverWorker != nil || canToggleTakeover) }
    var enhancedModeOn: Bool { state == .running && (runningSummary ?? summary).enhancedMode && privileged && systemProxyOn }
    var displayedSystemProxyOn: Bool { pendingTakeover.map { $0.target != .off } ?? systemProxyOn }
    var displayedEnhancedModeOn: Bool { pendingTakeover.map { $0.target == .enhanced } ?? enhancedModeOn }
    var displayedCoreState: State {
        guard let pendingTakeover else { return state }
        return pendingTakeover.target == .off && !pendingTakeover.keepCoreOnDisable ? .stopped : .running
    }
    @Published private(set) var validatingStart = false
    @Published private(set) var otherSystemProxy: String?
    @Published private(set) var privileged = false
    /// Smoothed display values. Charts below retain the accepted raw samples.
    private(set) var displayedRates: DisplayedRates { get { live.displayedRates } set { live.displayedRates = newValue } }
    var upRate: Double { displayedRates.up.value }
    var downRate: Double { displayedRates.down.value }
    private(set) var traffic: Traffic? { get { live.traffic } set { live.traffic = newValue } }
    /// Last 60 raw per-second samples, oldest first, with stable timestamp IDs.
    private(set) var rateHistory: [TrafficRatePoint] { get { live.rateHistory } set { live.rateHistory = newValue } }
    private(set) var stats: TrafficStats? { get { live.stats } set { live.stats = newValue } }
    @Published private(set) var statsFallback = false
    private(set) var statsHistory: [TrafficRatePoint] { get { live.statsHistory } set { live.statsHistory = newValue } }
    @Published private(set) var statsError: String?
    /// Outbound mode reported by the core: "rule", "direct" or "global".
    @Published private(set) var mode = "rule"
    @Published private(set) var globalRoute: GlobalRoute?
    @Published private(set) var switchingProfile: String?
    @Published private(set) var changingMode = false
    @Published private(set) var changingGlobalRoute = false
    var canChangeRouting: Bool {
        !changingMode && !changingGlobalRoute && switchingProfile == nil && state != .starting
            && !validatingStart && !reloading && !restarting && !takeoverBusy && !updatingProxyChain
    }
    @Published private(set) var automaticLatencyRemaining = 0
    @Published private(set) var automaticLatencyTotal = 0
    var isMeasuringLatency: Bool { automaticLatencyTotal > 0 || !testingGroups.isEmpty || !testingNodes.isEmpty }
    private var automaticLatencyEnabled = false
    private var automaticLatencyTask: Task<Void, Never>?
    private var automaticLatencyGeneration = UUID()
    private var automaticTestingNames: Set<String> = []
    private var automaticMeasuredAt: [String: Date] = [:]
    private var catalogLoadedAt: Date?
    private var validatedConfigs: [String: Date] = [:]
    private struct Presentation {
        let groups: [PolicyGroup]; let catalogGroups: [PolicyGroup]; let nodes: [SubscriptionNode]
        let latencies: [String: Int]; let tests: [String: NodeTestResult]; let measuredAt: [String: Date]
        let subscriptions: [SubscriptionStatus]; let global: GlobalRoute?; let mode: String
    }
    private var presentations: [String: Presentation] = [:]
    @Published private(set) var testingGroups: Set<String> = []
    @Published private(set) var testingTotal = 0
    @Published private(set) var reloading = false
    @Published private(set) var restarting = false
    @Published private(set) var profileNames: [String] = []
    /// Where each profile's groups and rules come from, read with the list.
    @Published private(set) var profileKinds: [String: ProfileKind] = [:]
    /// A menu bar shortcut to a pane, consumed when the main window appears.
    @Published var requestedPane: Pane?
    /// A profile sheet another part of the app asks the sidebar's profile switcher to open.
    @Published var requestedProfileSheet: ProfileSheetRequest?
    /// Set by the command palette: the nodes page opens its add-subscription or add-node sheet.
    @Published var requestedNodesIntent: NodesIntent?
    /// A request to select in the dashboard's recent requests, consumed when the dashboard shows it.
    @Published var dashboardFocus: DashboardFocus?
    @Published var autoStart: Bool {
        didSet { defaults.set(autoStart, forKey: "autoStart") }
    }
    @Published private(set) var configPath: String {
        didSet { defaults.set(configPath, forKey: "configPath") }
    }

    var preferences: UserDefaults { defaults }
    private let defaults: UserDefaults
    private let attachment: E2ELaunch?
    private var process: Process?
    private var profileStore: ProfileStore?
    private var profileDirectoryMonitor: ProfileDirectoryMonitor?
    /// Root core (enhanced mode), started by the helper or the admin prompt; followed via its log file.
    private var rootPID: Int32?
    private var rootViaHelper = false
    private var rootLog = Core.logDir.appendingPathComponent("core.log").path
    private var logTail = CoreLogTail()
    private var logReadID: UUID?
    private var logReadTask: Task<Void, Never>?
    private var logSessionID = UUID()
    private var stopping = false
    /// The core is stopped only to start again (a switch that restarts it): the kill switch
    /// stays on in between, so apps cannot open direct connections in that gap.
    private var holdKillSwitchThroughStop = false
    private var pollTask: Task<Void, Never>?
    private var networkRecoveryTask: Task<Void, Never>?
    private var networkRecoveryID = UUID()
    private var lastNetworkChangeAt = Date.distantPast
    private var recoveryGate = NetworkRecoveryGate()
    private var systemSleeping = false
    private var resumeAfterWake: TakeoverMode? = nil
    /// Whether macOS pointed at Sluice when the Mac went to sleep: only then is a missing
    /// system proxy after wake something to put back.
    private var proxyBeforeSleep = false
    /// Remains set across retry backoff until recovery succeeds or the user acts.
    private var wakeRecoveryPending = false
    /// Automatic (silent) takeover failures must not raise the problem sheet.
    private var suppressProblemPopup = false
    private var eventTask: Task<Void, Never>?
    private var eventRefreshTask: Task<Void, Never>?
    private var monitoringID = UUID()
    private var systemProxyRefreshID = UUID()
    private var activeConnectionObservers: Set<String> = []
    private var observingActiveConnections: Bool { !activeConnectionObservers.isEmpty }
    private var visibleWindows: Set<String> = ["main"]
    private(set) var windowVisible = true
    private var runningSummary: ConfigSummary?
    private var requestsDirty = true
    private var latencyRevision = 0
    private var outputLines = CoreLogLines()
    private var nextID = 0
    private let maxLines = 2000
    // Prefer the API until the core explicitly reports 404.
    private var usesConnectionAPI = true
    private var clearedConnectionIDs: Set<Connection.ID> = []
    private var rateSource = LiveRateSource()
    private var trafficPollTask: Task<Traffic, Error>?
    private var pollBaseline: (traffic: Traffic, time: Date)?
    private var lastEventTimeMs: UInt64?
    private var policyRateHistory: [TrafficStatsSample] = []
    private var connectionRatesSampleAt: Date?
    private var activeSnapshotChanges: Set<UInt64> = []
    private var activeRefreshInFlight = false
    private var activeRefreshID = UUID()
    private var connectionsRefreshID = UUID()

    static let defaultConfigPath: String = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Sluice", isDirectory: true)
        return dir.appendingPathComponent("sluice.conf").path
    }()

    static let profilesDirectory = URL(fileURLWithPath: defaultConfigPath)
        .deletingLastPathComponent().appendingPathComponent("profiles", isDirectory: true)

    var activeProfileName: String? { profileStore?.activeName }
    var canChangeProfile: Bool { state != .starting && !validatingStart && !reloading && !restarting && !takeoverBusy && !updatingProxyChain && !changingMode && !changingGlobalRoute }

    static let starterConfig = """
        # Sluice config created by the app. Edit it, then press Reload.
        [General]
        http-listen = 127.0.0.1:6252
        socks5-listen = 127.0.0.1:6253
        api-listen = 127.0.0.1:6170
        loglevel = info
        geoip-db = builtin:cn

        [Proxy]
        # HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=change-me

        [Proxy Group]
        Proxy = select, DIRECT

        [Rule]
        DOMAIN-SUFFIX,local,DIRECT
        IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
        IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
        IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
        IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
        IP-CIDR,169.254.0.0/16,DIRECT,no-resolve
        IP-CIDR6,fc00::/7,DIRECT,no-resolve
        IP-CIDR6,fe80::/10,DIRECT,no-resolve
        GEOIP,CN,DIRECT
        # Optional CN domains (downloads a remote rule set when enabled):
        # RULE-SET,https://example.com/rules/direct.list,DIRECT
        FINAL,Proxy
        """

    // Only the application's root instance opts into reconciling local processes.
    // Models created for tests or previews must not stop the user's running core
    // or replace the application's license-expiry handler.
    init(defaults: UserDefaults = .standard, profilesDirectory: URL? = nil, attachment: E2ELaunch? = nil, discoverExisting: Bool = false) {
        self.attachment = attachment
        events = attachment == nil && discoverExisting ? .shared : AppEvents()
        let defaults = attachment?.preferences() ?? defaults
        self.defaults = defaults
        if let data = defaults.data(forKey: "subscriptionTraffic.v1"),
           let ledger = try? JSONDecoder().decode(SubscriptionTrafficLedger.self, from: data) { subscriptionTraffic = ledger }
        configPath = defaults.string(forKey: "configPath") ?? Core.defaultConfigPath
        autoStart = defaults.bool(forKey: "autoStart")
        ensureConfigExists()
        do {
            let store = try ProfileStore(baseDirectory: attachment?.config.deletingLastPathComponent() ?? profilesDirectory ?? Self.profilesDirectory, defaults: defaults,
                                         migratingFrom: URL(fileURLWithPath: configPath))
            profileStore = store
            profileNames = try store.names()
            profileKinds = Dictionary(uniqueKeysWithValues: profileNames.map { ($0, ((try? store.read($0)).map(ProfileKind.of)) ?? .custom) })
            configPath = store.url(for: store.activeName).path
            profileDirectoryMonitor = ProfileDirectoryMonitor(directory: store.baseDirectory) { [weak self] in
                self?.refreshProfiles()
            }
        } catch {
            lastActionError = "无法载入配置列表：\(error.localizedDescription)"
        }
        refreshSummary()
        if attachment == nil && discoverExisting {
            // An expired or revoked license turns the proxy off.
            LicenseManager.shared.onLapse = { [weak self] in
                guard let self, self.isActive || self.displayedSystemProxyOn || self.displayedEnhancedModeOn else { return }
                _ = self.requestTakeover(.off, control: .systemProxy)
            }
        }
        if attachment == nil && discoverExisting {
            // Discovery has its own flag and prevents launching until reconciliation
            // finishes. It is not a start/apply operation: idle profiles remain editable.
            Task { await self.reconcileExistingCore() }
        } else { discovering = false }
        if let attachment {
            requestedPane = attachment.pane
            runningSummary = summary
            state = .starting
            if let file = attachment.nodeTests, let data = try? Data(contentsOf: file),
               let results = try? JSONDecoder().decode([NodeTestResult].self, from: data) {
                for result in results {
                    nodeTests[result.node] = result
                    nodeLatencies[result.node] = result.ok ? (result.latencyMs ?? -1) : -1
                }
            }
            appendLog(level: "APP", message: "attached to existing core at \(attachment.host):\(attachment.port)")
            // There is no child stdout/log file in attach mode. Subscribe immediately;
            // the shared monitor reconnects this stream and consumes its log events.
            pollTask = Task { await self.poll() }
            Task {
                if let api, let status = try? await api.status() { privileged = status.uid == 0 }
            }
        }
    }

    /// Reconcile an orphan before reporting stopped or launching another process.
    private func reconcileExistingCore() async {
        defer {
            discovering = false
            startIfAutoStart()
            if !autoStart && !isActive { networkEnvironmentChanged() }
        }
        if (try? await NetworkExtensionController.shared.adoptConnected()) == true {
            networkExtensionActive = true; privileged = true; runningSummary = summary
            state = .running; pollTask = Task { await self.poll() }; return
        }
        let helperPID = (try? await HelperClient.status()) ?? 0
        if helperPID > 0 {
            rootPID = helperPID
            rootViaHelper = true
            privileged = true
            do { try await Core.stopRoot(pid: helperPID, viaHelper: true) }
            catch {
                state = .failed("无法停止现有内核：\(error.localizedDescription)")
                runningSummary = summary
                pollTask = Task { await self.poll() }
                return
            }
            rootPID = nil
            privileged = false
        }
        if let port = summary.apiPort {
            let client = APIClient(port: port)
            if let status = try? await client.status() {
                runningSummary = ConfigSummary(text: (try? String(contentsOfFile: status.config, encoding: .utf8)) ?? "")
                runningSummary?.enhancedMode = status.enhancedMode
                rootPID = status.pid
                privileged = status.uid == 0
                rootViaHelper = false
                do {
                    try await client.shutdown()
                    try await Core.waitForExit(pid: status.pid)
                    rootPID = nil
                    privileged = false
                    runningSummary = nil
                } catch {
                    state = .running
                    lastActionError = error.localizedDescription
                    pollTask = Task { await self.poll() }
                    return
                }
            } else if (try? await client.policies()) != nil {
                // Older cores lack /v1/status. Identify the actual listener rather
                // than treating a 404 as proof that no core is running.
                let owners = ListenConflict.parseOwners(await ListenConflict.output(port: port))
                if let owner = owners.first(where: { $0.process == "sluice" }), let pid = Int32(exactly: owner.pid) {
                    rootPID = pid
                    privileged = true
                    rootViaHelper = false
                    do {
                        try await Core.stopRoot(pid: pid, viaHelper: false)
                        rootPID = nil
                        privileged = false
                    } catch {
                        state = .failed(error.localizedDescription)
                        pollTask = Task { await self.poll() }
                        return
                    }
                } else {
                    state = .failed("检测到运行中的内核，但无法确定其 PID，请停止现有内核后重试")
                    return
                }
            }
        }
        let pidFile = Core.logDir.appendingPathComponent("core.pid")
        if let text = try? String(contentsOf: pidFile, encoding: .utf8),
           let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0, Core.alive(pid) {
            let (_, command) = await runTool("/bin/ps", ["-p", String(pid), "-o", "comm="])
            if URL(fileURLWithPath: command.trimmingCharacters(in: .whitespacesAndNewlines)).lastPathComponent == "sluice" {
                rootPID = pid
                rootViaHelper = false
                privileged = true
                do {
                    try await Core.stopRoot(pid: pid, viaHelper: false)
                    rootPID = nil
                    privileged = false
                } catch {
                    state = .failed(error.localizedDescription)
                    pollTask = Task { await self.poll() }
                    return
                }
            }
        }
        state = .stopped
    }

    var api: APIClient? {
        if let attachment { return APIClient(port: attachment.port, host: attachment.host) }
        return (isActive ? (runningSummary ?? summary) : summary).apiPort.map { APIClient(port: $0) }
    }

    /// The core binary: bundled in the app, or $SLUICE_CORE, or the repo's release build.
    var coreBinary: URL? {
        if let bundled = Bundle.main.url(forResource: "sluice", withExtension: nil) { return bundled }
        if let env = ProcessInfo.processInfo.environment["SLUICE_CORE"] { return URL(fileURLWithPath: env) }
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("target/release/sluice")
        return FileManager.default.isExecutableFile(atPath: repo.path) ? repo : nil
    }

    private func ensureConfigExists() {
        guard configPath == Core.defaultConfigPath, !FileManager.default.fileExists(atPath: configPath) else { return }
        let url = URL(fileURLWithPath: configPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Core.starterConfig.write(to: url, atomically: true, encoding: .utf8)
    }

    func refreshSummary() {
        summary = ConfigSummary(text: (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? "")
        refreshSystemProxy()
    }

    // MARK: lifecycle

    private var autoStarted = false
    @Published private(set) var discovering = true

    /// Auto-start uses the same complete takeover action as the two UI switches.
    func startIfAutoStart() { requestAutoStart() }

    private var networkExtensionActive = false
    /// Chosen when quitting: leave the kill switch on, so guarded apps stay offline until Sluice runs again.
    var keepKillSwitchAfterQuit = false
    /// The Network Extension backend carries enhanced mode (it has its own kill switch).
    var networkExtensionUsed: Bool { networkExtensionActive }
    var isActive: Bool { networkExtensionActive || attachment != nil || process != nil || rootPID != nil }

    static let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Sluice")

    func start(resetProblemHistory: Bool = true) {
        guard !discovering, !isActive else { return }
        if resetProblemHistory { resetProblemsForUserAction() }
        refreshSummary()
        guard FileManager.default.fileExists(atPath: configPath) else {
            state = .failed("Config file not found: \(configPath)")
            return
        }
        guard summary.apiPort != nil else {
            state = .failed("The app controls Sluice through its API. Add `api-listen = 127.0.0.1:6170` to [General].")
            return
        }
        guard let binary = coreBinary else {
            state = .failed("Sluice core binary not found. Build it with `cargo build --release`.")
            return
        }

        usesConnectionAPI = true
        outputLines = CoreLogLines()
        startupError = nil
        resetStats()
        runningSummary = summary

        if summary.enhancedMode, summary.networkExtension {
            startNetworkExtension()
            return
        }
        if summary.enhancedMode {
            startPrivileged()
            return
        }
        let p = Process()
        p.executableURL = binary
        p.arguments = ["run", configPath]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            state = .failed("Couldn't launch the core: \(error.localizedDescription)")
            return
        }
        process = p
        // Read through EOF before reporting exit, so short-lived startup errors are
        // always ingested before the failure is presented. The main queue preserves order.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                let text = String(decoding: data, as: UTF8.self)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === p else { return }
                    self.ingest(text)
                }
            }
            p.waitUntilExit()
            let code = p.terminationStatus
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === p else { return }
                self.exited(code: code)
            }
        }
        stopping = false
        state = .starting
        appendLog(level: "APP", message: "started core \(binary.path) with \(configPath)")
        pollTask = Task { await self.poll() }
    }

    private func startNetworkExtension() {
        state = .starting; stopping = false; networkExtensionActive = true; privileged = true
        Task {
            do {
                try await EnhancedModePreflight.check(readConfig())
                let guards = guardSettings
                try await NetworkExtensionController.shared.start(path: configPath, includeAllNetworks: guards.strict && guards.killSwitch && !guards.entries.isEmpty)
                pollTask = Task { await self.poll() }
            } catch {
                networkExtensionActive = false; privileged = false
                state = .failed(error.localizedDescription); lastActionError = error.localizedDescription
            }
        }
    }

    /// Only the once-approved helper may start a privileged core. Do not silently
    /// fall back to a fresh administrator password prompt on every attempt.
    private func startPrivileged() {
        state = .starting
        stopping = false
        logTail = CoreLogTail(); logSessionID = UUID()
        Task {
            do {
                try await EnhancedModePreflight.check(readConfig())
                try await HelperClient.checkReady()
                await engageKillSwitchIfWanted()
                let (pid, log) = try await HelperClient.start(config: configPath)
                rootStarted(pid: pid, log: log, viaHelper: true)
            } catch {
                let message = "增强模式启动失败：\(error.localizedDescription)"
                appendLog(level: "ERROR", message: message)
                if !suppressProblemPopup, HelperPrompt.handle(error, retry: { self.start() }) { state = .stopped; return }
                state = .failed(message)
                lastActionError = message
            }
        }
    }

    private func rootStarted(pid: Int32, log: String, viaHelper: Bool) {
        rootPID = pid
        rootLog = log
        rootViaHelper = viaHelper
        privileged = true
        appendLog(level: "APP", message: "started core as root (pid \(pid)\(viaHelper ? ", via helper" : "")) with \(configPath)")
        pollTask = Task { await self.poll() }
    }

    /// Asks whoever started the root core to stop it. Nonisolated: `stopForQuit` blocks the
    /// main thread waiting for it, so it must never need the main actor.
    nonisolated static func stopRoot(pid: Int32, viaHelper: Bool) async throws {
        // An invalid PID must not stop the helper's current core (or signal a
        // process group through the administrator-prompt fallback).
        guard pid > 0 else { throw APIError(message: "invalid core PID: \(pid)") }
        if viaHelper {
            try await HelperClient.stop()
        } else {
            _ = try await Privileged.run("kill -INT \(pid)")
        }
        try await waitForExit(pid: pid)
    }

    /// A shutdown response only acknowledges the request. Keep ownership until
    /// the actual core exits and releases its listeners, including during restart.
    nonisolated static func waitForExit(pid: Int32, timeout: Duration = .seconds(12)) async throws {
        guard pid > 0 else { throw APIError(message: "invalid core PID: \(pid)") }
        let deadline = ContinuousClock.now + timeout
        while alive(pid), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard !alive(pid) else { throw APIError(message: "内核停止超时 (pid \(pid))") }
    }

    /// Read and split a bounded tail away from the MainActor. A stale read can
    /// never append one process's output to the replacement process's session.
    private func followLog(flush: Bool = false) async {
        guard let pid = rootPID else { return }
        let path = rootLog, session = logSessionID
        while let inFlight = logReadTask {
            await inFlight.value
            // Stopping must read again after an earlier poll, so the final error
            // and partial line are not lost when those two callers overlap.
            guard flush else { return }
        }
        guard rootPID == pid, logSessionID == session else { return }
        let cursor = logTail, readID = UUID()
        logReadID = readID
        let task = Task {
            defer {
                if logReadID == readID { logReadID = nil; logReadTask = nil }
            }
            let (next, result) = await Task.detached(priority: .utility) {
                var next = cursor
                let result = next.read(path: path, flush: flush)
                return (next, result)
            }.value
            guard rootPID == pid, rootLog == path, logSessionID == session else { return }
            logTail = next
            if result.skipped { appendLog(level: "INFO", message: "日志已轮转或积压过多，已从最近的日志继续", recordEvent: false) }
            for line in result.lines { parse(line) }
        }
        logReadTask = task
        await task.value
    }

    /// kill(pid, 0) on a root process from a user process fails with EPERM while it lives.
    nonisolated private static func alive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    func stop() {
        guard attachment == nil, !stopping else { return }
        if networkExtensionActive {
            stopping = true
            Task {
                do { try await NetworkExtensionController.shared.waitUntilStopped(); networkExtensionActive = false; exited(code: 0) }
                catch { stopping = false; lastActionError = error.localizedDescription }
            }
            return
        }
        if let pid = rootPID {
            stopping = true
            let viaHelper = rootViaHelper
            Task {
                do {
                    if !viaHelper, let api, (try? await api.status())?.pid == pid {
                        try await api.shutdown()
                        try await Core.waitForExit(pid: pid)
                    } else {
                        try await Core.stopRoot(pid: pid, viaHelper: viaHelper)
                    }
                    if rootPID == pid {
                        await followLog(flush: true)
                        if rootPID == pid { exited(code: 0) }
                    }
                } catch {
                    guard rootPID == pid else { return }
                    stopping = false
                    lastActionError = "停止失败：\(error.localizedDescription)"
                }
            }
            return
        }
        guard let p = process else { return }
        stopping = true
        p.interrupt()
        Task {
            let deadline = ContinuousClock.now + .seconds(3)
            while p.isRunning && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
            if p.isRunning { p.terminate() }
            do { try await Core.waitForExit(pid: p.processIdentifier) }
            catch {
                guard process === p else { return }
                stopping = false
                lastActionError = "停止失败：\(error.localizedDescription)"
            }
        }
    }

    func restart() {
        guard attachment == nil else { return }
        guard !restarting else { return }
        guard isActive else { return start() }
        restarting = true
        stop()
        Task {
            defer { restarting = false }
            let deadline = Date().addingTimeInterval(20)
            while isActive && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
            if !isActive { start() }
            else { lastActionError = "内核停止超时，未能应用新配置" }
        }
    }

    /// Synchronous stop used when the app quits, so the child never outlives it.
    func stopForQuit() {
        if let attachment {
            defaults.removePersistentDomain(forName: attachment.preferenceDomain)
            pollTask?.cancel()
            trafficPollTask?.cancel()
            eventTask?.cancel()
            eventRefreshTask?.cancel()
            return
        }
        HelperClient.restoreSystemProxySynchronously(ifNeeded: systemProxyOn)
        if EgressGuardState.shared.killSwitchOn, !keepKillSwitchAfterQuit { HelperClient.setKillSwitchSynchronously(enabled: false, tunnelSource: tunnelSource) }
        if networkExtensionActive { NetworkExtensionController.shared.stop(); return }
        if let pid = rootPID {
            if rootViaHelper {
                HelperClient.stopSynchronously()
                return
            }
            let sema = DispatchSemaphore(value: 0)
            let viaHelper = rootViaHelper
            Task.detached {
                try? await Core.stopRoot(pid: pid, viaHelper: viaHelper)
                sema.signal()
            }
            // Quitting must stay quick even if the root core hangs: give it 8 s, then go.
            _ = sema.wait(timeout: .now() + 8)
            return
        }
        guard let p = process else { return }
        stopping = true
        p.interrupt()
        let deadline = Date().addingTimeInterval(2)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate() }
        // SIGINT 2 s, SIGTERM 3 s, SIGKILL: quitting never waits more than ~7 s on a stuck core.
        let termDeadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < termDeadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        let killDeadline = Date().addingTimeInterval(2)
        while p.isRunning && Date() < killDeadline { usleep(50_000) }
        if !p.isRunning { p.waitUntilExit() }
    }

    private func exited(code: Int32, statusKnown: Bool = true) {
        let wasStopping = stopping
        if let last = outputLines.finish() { parse(last) }
        pollTask?.cancel()
        eventTask?.cancel()
        eventTask = nil
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        runningSummary = nil
        setEventsConnected(false)
        activeConnections = []
        activeConnectionsError = nil
        savePresentation()
        cancelAutomaticLatencyTests()
        process = nil
        networkExtensionActive = false
        rootPID = nil
        privileged = false
        stopping = false
        traffic = nil
        rateHistory = []
        displayedRates = DisplayedRates()
        resetStats()
        appendLog(level: "APP", message: statusKnown ? "core exited with status \(code)" : "core process ended; exit status unavailable")
        if wasStopping || code == 0 {
            state = .stopped
        } else {
            let reason = startupError ?? (statusKnown ? "the core exited with status \(code)" : "增强模式内核进程已退出，退出码未知，请查看诊断日志")
            state = .failed(reason)
            if attachment == nil {
                ReportCenter.shared.coreExited(status: statusKnown ? code : nil, reason: startupError,
                                               recentLog: logs.suffix(200).map { "\($0.time) \($0.level) \($0.message)" })
            }
            Task {
                guard let message = await ListenConflict.message(for: reason),
                      state == .failed(reason), !isActive else { return }
                state = .failed(message)
            }
        }
        refreshSystemProxy()
        if !wasStopping { networkEnvironmentChanged() }
        // A crash or an outside shutdown keeps the kill switch on; only a stop the user
        // asked for (not a restart) lifts it.
        if wasStopping, !restarting, !holdKillSwitchThroughStop { Task { await releaseKillSwitch() } }
    }

    private func resetStats() {
        setEventsConnected(false)
        stats = nil
        statsFallback = false
        statsHistory = []
        statsError = nil
        trafficPollTask?.cancel()
        trafficPollTask = nil
        pollBaseline = nil
        lastEventTimeMs = nil
        policyRateHistory = []
        displayedRates = DisplayedRates()
        displayedConnectionRates = [:]
        connectionRatesSampleAt = nil
        activeConnectionsLoaded = false
        connectionsLoaded = false
        policiesLoaded = false
    }

    private func setEventsConnected(_ connected: Bool) {
        guard rateSource.connected != connected else { return }
        rateSource.setConnected(connected)
        eventsConnected = connected
        // Never derive a rate across a source handoff or a core counter reset.
        pollBaseline = nil
        if connected {
            trafficPollTask?.cancel()
            trafficPollTask = nil
        }
    }

    private func sampleTraffic(_ api: APIClient) async {
        guard let lease = rateSource.lease(for: .poll) else { return }
        let generation = monitoringID
        let task = Task { try await api.traffic() }
        trafficPollTask = task
        defer { if rateSource.accepts(lease) { trafficPollTask = nil } }
        guard let now = try? await task.value, !Task.isCancelled,
              monitoringID == generation, rateSource.accepts(lease) else { return }
        let time = Date()
        if let previous = pollBaseline {
            let elapsed = time.timeIntervalSince(previous.time)
            if elapsed > 0, now.up >= previous.traffic.up, now.down >= previous.traffic.down {
                recordRates(up: Double(now.up - previous.traffic.up) / elapsed,
                            down: Double(now.down - previous.traffic.down) / elapsed,
                            traffic: now, at: time)
            } else if now.up < previous.traffic.up || now.down < previous.traffic.down {
                rateHistory = []
                statsHistory = []
                policyRateHistory = []
                displayedRates = DisplayedRates()
            }
        }
        traffic = now
        pollBaseline = (now, time)
    }

    /// All live rates, counts and histories pass through the selected source.
    private func recordRates(up: Double, down: Double, traffic: Traffic, at time: Date,
                             statsSample: TrafficStatsSample? = nil) {
        self.traffic = traffic
        displayedRates.update(up: up, down: down)
        rateHistory.append(TrafficRatePoint(time: time, up: up, down: down))
        rateHistory = Array(rateHistory.suffix(60))
        statsHistory.append(TrafficRatePoint(time: time, up: up, down: down))
        statsHistory = Array(statsHistory.filter { time.timeIntervalSince($0.time) < 600 }.suffix(600))
        if let statsSample {
            policyRateHistory = Array((policyRateHistory.filter { $0.timeMs < statsSample.timeMs } + [statsSample]).suffix(600))
        }
        if let stats {
            self.stats = TrafficStats(up: traffic.up, down: traffic.down, active: traffic.active,
                                      policies: stats.policies, nodes: stats.nodes, history: policyRateHistory)
        }
    }

    private func sampleStats(_ api: APIClient) async {
        guard !statsFallback else { return }
        let generation = monitoringID
        let trafficRevision = subscriptionTrafficRevision
        // Stats polls supply policy/node totals. They must never rewind live
        // counters or overwrite the history assembled from accepted traffic ticks.
        let lease = rateSource.lease(for: .poll)
        do {
            let fresh = try await api.stats()
            guard !Task.isCancelled, monitoringID == generation else { return }
            statsFallback = fresh == nil
            if let fresh {
                if let lease, rateSource.accepts(lease) {
                    // The core's raw policy history is authoritative while polling.
                    // A response crossing either handoff can supply metadata only.
                    policyRateHistory = Array(fresh.history.suffix(600))
                }
                stats = TrafficStats(up: traffic?.up ?? 0, down: traffic?.down ?? 0,
                                     active: traffic?.active ?? 0,
                                     policies: fresh.policies, nodes: fresh.nodes, history: policyRateHistory)
                if !resettingSubscriptionTraffic, trafficRevision == subscriptionTrafficRevision {
                    var ledger = subscriptionTraffic
                    ledger.record(nodes: fresh.nodes, run: subscriptionTrafficRun)
                    if ledger != subscriptionTraffic { subscriptionTraffic = ledger; saveSubscriptionTraffic() }
                }
            }
            statsError = nil
        } catch {
            guard !Task.isCancelled, monitoringID == generation else { return }
            statsError = "统计刷新失败：\(error.localizedDescription)"
        }
    }

    private func refreshConnections(_ api: APIClient) async {
        guard usesConnectionAPI else { return }
        let generation = monitoringID
        let refreshID = UUID()
        connectionsRefreshID = refreshID
        do {
            let fresh = try await api.connections()
            guard !Task.isCancelled, state == .running, monitoringID == generation,
                  connectionsRefreshID == refreshID else { return }
            if let fresh {
                let next = Self.mergedConnections(old: connections, fresh: fresh.filter { !clearedConnectionIDs.contains($0.id) }, limit: maxLines)
                if connections != next { connections = next }
            } else {
                usesConnectionAPI = false
                connections = logs.compactMap { connection(from: $0) }
            }
            if !connectionsLoaded { connectionsLoaded = true }
        } catch { /* Preserve the last good snapshot on a transient failure. */ }
    }

    private func refreshActiveConnections(_ api: APIClient) async {
        let generation = monitoringID
        let refreshID = UUID()
        activeRefreshID = refreshID
        activeSnapshotChanges = []
        activeRefreshInFlight = true
        defer {
            if activeRefreshID == refreshID {
                activeRefreshInFlight = false
                activeSnapshotChanges = []
            }
        }
        do {
            let fresh = try await api.activeConnections()
            guard !Task.isCancelled, state == .running, monitoringID == generation,
                  activeRefreshID == refreshID else { return }
            let merged = ActiveConnection.reconcile(fresh, current: activeConnections, changedIDs: activeSnapshotChanges)
            if activeConnections != merged { activeConnections = merged }
            if !activeConnectionsLoaded { activeConnectionsLoaded = true }
            let now = Date()
            if connectionRatesSampleAt.map({ now.timeIntervalSince($0) >= 0.75 }) ?? true {
                displayedConnectionRates = Dictionary(uniqueKeysWithValues: merged.map { connection in
                    var rates = displayedConnectionRates[connection.id] ?? DisplayedRates()
                    rates.update(up: Double(connection.rateUp), down: Double(connection.rateDown))
                    return (connection.id, rates)
                })
                connectionRatesSampleAt = now
            }
            activeConnectionsError = nil
        } catch {
            guard !Task.isCancelled, state == .running, monitoringID == generation else { return }
            guard activeRefreshID == refreshID else { return }
            activeConnectionsError = "活动连接刷新失败：\(error.localizedDescription)"
        }
    }

    private func followEvents(_ api: APIClient) async {
        var backoff: Double = 1
        let generation = monitoringID
        while !Task.isCancelled, monitoringID == generation,
              MonitoringPolicy.shouldFollowEvents(state: state, windowVisible: windowVisible) {
            let started = Date()
            do {
                try await api.events {
                    try Task.checkCancellation()
                    guard self.monitoringID == generation,
                          MonitoringPolicy.shouldFollowEvents(state: self.state, windowVisible: self.windowVisible) else { throw CancellationError() }
                    self.setEventsConnected(true)
                    // Reconcile events missed during a disconnect before consuming new frames.
                    await self.refreshConnections(api)
                    await self.refreshActiveConnections(api)
                } receive: { frame in
                    guard self.monitoringID == generation,
                          MonitoringPolicy.shouldFollowEvents(state: self.state, windowVisible: self.windowVisible) else { throw CancellationError() }
                    try await self.receiveEvent(frame, api: api)
                }
            } catch {
                guard !Task.isCancelled, monitoringID == generation else { return }
                setEventsConnected(false)
                eventRefreshTask?.cancel()
                eventRefreshTask = nil
                requestsDirty = true
            }
            if Date().timeIntervalSince(started) > 30 { backoff = 1 }
            do { try await Task.sleep(for: .seconds(backoff)) } catch { return }
            backoff = min(backoff * 2, 30)
        }
    }

    private func receiveEvent(_ frame: SSEFrame, api: APIClient) async throws {
        try Task.checkCancellation()
        let data = Data(frame.data.utf8)
        let decoder = JSONDecoder()
        switch frame.event {
        case "traffic":
            guard rateSource.source == .events else { return }
            let event = try decoder.decode(TrafficEvent.self, from: data)
            guard lastEventTimeMs.map({ event.timeMs > $0 }) ?? true else { return }
            lastEventTimeMs = event.timeMs
            let time = Date(timeIntervalSince1970: Double(event.timeMs) / 1000)
            recordRates(up: Double(event.up), down: Double(event.down),
                        traffic: Traffic(up: event.totalUp, down: event.totalDown, active: event.active),
                        at: time, statsSample: TrafficStatsSample(timeMs: event.timeMs, up: event.up,
                                                                down: event.down, policies: event.policies))
            refreshEventSnapshots(api)
        case "conn_open":
            let connection = try decoder.decode(ActiveConnection.self, from: data)
            if activeRefreshInFlight { activeSnapshotChanges.insert(connection.id) }
            activeConnections.removeAll { $0.id == connection.id }
            activeConnections.append(connection)
            activeConnections.sort(by: ActiveConnection.displayOrder)
            requestsDirty = true
        case "conn_close":
            let connection = try decoder.decode(ActiveConnection.self, from: data)
            if activeRefreshInFlight { activeSnapshotChanges.insert(connection.id) }
            activeConnections.removeAll { $0.id == connection.id }
            displayedConnectionRates.removeValue(forKey: connection.id)
            requestsDirty = true
        case "guard":
            Task { await refreshGuardStatus() }
        case "log":
            let log = try decoder.decode(LogEvent.self, from: data)
            let time = Self.clock.string(from: Date(timeIntervalSince1970: Double(log.timeMs) / 1000))
            let line = appendLog(time: time, level: log.level, message: log.message, coalesce: log.level != "ERROR", recordEvent: false)
            // A core warning the person has to act on: a DNS server their own rules refuse.
            if log.level == "WARN", log.message.contains("is rejected by your rules"),
               let server = log.message.components(separatedBy: "encrypted DNS server ").dropFirst().first?.split(separator: " ").first {
                events.post(.warning, title: L("DNS 服务器 \(server) 被你的规则拒绝"),
                            hint: L("它负责解析的域名无法解析。给它加一条走代理的规则，或关闭“加密 DNS 跟随出站模式”"),
                            detail: log.message, key: "dns.refused.\(server)")
            }
            // Routing decisions include rejected requests, which have no active event.
            // A log event invalidates the recent snapshot as well.
            requestsDirty = true
            if !usesConnectionAPI, let connection = connection(from: line) {
                connections.append(connection)
                if connections.count > maxLines { connections.removeFirst(connections.count - maxLines) }
            }
        default: break
        }
    }

    /// SSE carries counters at open/close only. While the activity tab is visible,
    /// fetch its rates after traffic events. Coalesce snapshot requests so a slow
    /// endpoint never blocks delivery of logs or connection events.
    private func refreshEventSnapshots(_ api: APIClient) {
        guard eventRefreshTask == nil, windowVisible, state == .running else { return }
        let generation = monitoringID
        let refreshRequests = requestsDirty
        requestsDirty = false
        eventRefreshTask = Task {
            defer { if monitoringID == generation { eventRefreshTask = nil } }
            if observingActiveConnections { await refreshActiveConnections(api) }
            if refreshRequests { await refreshConnections(api) }
        }
    }

    func observeActiveConnections(_ observing: Bool, source: String = "main") {
        if observing { activeConnectionObservers.insert(source) }
        else { activeConnectionObservers.remove(source) }
        if observing, windowVisible, state == .running, let api {
            Task { await refreshActiveConnections(api) }
        }
    }

    func setWindowVisible(_ visible: Bool, source: String = "main") {
        if visible { visibleWindows.insert(source) } else { visibleWindows.remove(source) }
        let anyVisible = !visibleWindows.isEmpty
        guard windowVisible != anyVisible else { return }
        windowVisible = anyVisible
        if !anyVisible {
            eventTask?.cancel()
            eventTask = nil
            eventRefreshTask?.cancel()
            eventRefreshTask = nil
            trafficPollTask?.cancel()
            setEventsConnected(false)
        }
    }

    private func poll() async {
        guard MonitoringPolicy.shouldPoll(state: state) else { return }
        let generation = UUID()
        monitoringID = generation
        var tick = 0
        var lastStatsPoll = Date.distantPast
        usesConnectionAPI = true
        clearedConnectionIDs = []
        defer {
            if monitoringID == generation {
                eventTask?.cancel()
                eventTask = nil
                eventRefreshTask?.cancel()
                eventRefreshTask = nil
                setEventsConnected(false)
            }
        }
        while !Task.isCancelled, MonitoringPolicy.shouldPoll(state: state) {
            if let pid = rootPID {
                if !eventsConnected { await followLog() }
                guard monitoringID == generation, rootPID == pid else { return }
                if !Core.alive(pid) {
                    await followLog(flush: true)
                    guard rootPID == pid else { return }
                    exited(code: stopping ? 0 : 1, statusKnown: stopping)
                    return
                }
            }
            let maintenanceDue = MonitoringPolicy.maintenanceDue(windowVisible: windowVisible, tick: tick)
            if let api, state == .starting, let status = try? await api.status(),
               !Task.isCancelled, state == .starting, status.ready != false {
                let ownedPID = process?.processIdentifier ?? rootPID
                if networkExtensionActive || attachment != nil || ownedPID == status.pid {
                    runningSummary?.enhancedMode = status.enhancedMode
                    await restoreRoutingPreferences(api)
                    guard !Task.isCancelled, state == .starting else { return }
                    state = .running
                    refreshSystemProxy()
                    // A kill switch kept from before (quit, reboot) must not block a run that does not want it.
                    Task { await self.refreshKillSwitchStatus(); await self.syncKillSwitch(); await self.refreshGuardStatus() }
                }
            }
            if let api, state == .running, maintenanceDue && tick % 2 == 0 {
                _ = await refreshPolicies(api)
                if !changingMode, let m = try? await api.mode(), !changingMode, mode != m { mode = m }
            }
            guard !Task.isCancelled else { return }
            if let api, state == .running, maintenanceDue {
                if MonitoringPolicy.shouldFollowEvents(state: state, windowVisible: windowVisible), eventTask == nil {
                    eventTask = Task { await self.followEvents(api) }
                }
                if !eventsConnected { await sampleTraffic(api) }
                if windowVisible, !eventsConnected { await refreshConnections(api) }
                if windowVisible, !eventsConnected, observingActiveConnections { await refreshActiveConnections(api) }
                if Date().timeIntervalSince(lastSubscriptionPoll) >= 60 {
                    lastSubscriptionPoll = Date()
                    recheckRegionsIfDue()
                    if let fresh = try? await api.subscriptions() { receiveSubscriptions(fresh) }
                }
                // Visible: live charts. Hidden: still sample, slowly, so daily totals stay complete.
                if Date().timeIntervalSince(lastStatsPoll) >= (windowVisible ? 5 : 30) {
                    await sampleStats(api)
                    lastStatsPoll = Date()
                }
            }
            tick += 1
            // Low-frequency policy/stats maintenance; live activity uses SSE.
            try? await Task.sleep(for: .seconds(state == .starting ? 0.1 : 1))
        }
    }

    private func refreshPolicies(_ api: APIClient) async -> Bool {
        let revision = latencyRevision
        let generation = monitoringID
        let path = configPath
        guard let fresh = try? await api.policies(), !Task.isCancelled, generation == monitoringID, configPath == path else { return false }
        updateGroups(fresh, preferTestResults: revision != latencyRevision)
        return true
    }

    func updateGroups(_ fresh: [PolicyGroup], preferTestResults: Bool = false) {
        // A request started before a test finished must not overwrite its results.
        // Keep explicit node-test measurements aligned with the detail sheet;
        // automatic group checks may measure a different URL. A group test
        // explicitly replaces those measurements for its options.
        var latencies = nodeLatencies
        let groupTestOptions = Set(fresh.filter { testingGroups.contains($0.group) }.flatMap { $0.options.map(\.name) })
        if !preferTestResults {
            for option in fresh.flatMap(\.options) {
                if !testingNodes.contains(option.name),
                   !groupTestOptions.contains(option.name),
                   nodeTests[option.name] == nil, let latency = option.latencyMs {
                    latencies[option.name] = latency
                }
            }
        }
        if nodeLatencies != latencies { nodeLatencies = latencies }
        if !policiesLoaded { policiesLoaded = true }
        let next = fresh.map { group in
            // A poll that left before the core applied a pending choice must not flash the old one back.
            let pending = pendingSelections[group.group].flatMap { choice in
                group.options.contains(where: { $0.name == choice.option }) ? choice.option : nil
            }
            return group.updated(selected: pending, options: group.options.map(measuredOption))
        }
        if groups != next { groups = next }
        scheduleAutomaticLatencyTests()
    }

    // MARK: actions

    private func perform(_ what: String, _ body: @escaping (APIClient) async throws -> Void) {
        guard let api else { return }
        Task {
            do {
                try await body(api)
                lastActionError = nil
                _ = await refreshPolicies(api)
            } catch {
                lastActionError = "\(what)失败：\(error.localizedDescription)"
            }
        }
    }

    func select(group: String, option: String) {
        guard state == .running, !reloading, !restarting, !updatingProxyChain,
              groups.contains(where: { $0.group == group && $0.isSelectable && $0.options.contains(where: { $0.name == option }) }) else { return }
        guard let api, let index = groups.firstIndex(where: { $0.group == group }) else { return }
        // Show the choice at once; the core confirms in the background and a
        // failure restores the previous selection.
        let previous = pendingSelections[group]?.previous ?? groups[index].selected
        let token = UUID()
        pendingSelections[group] = PendingSelection(option: option, previous: previous, token: token)
        if groups[index].selected != option { groups[index].selected = option }
        let path = configPath
        Task {
            do {
                try await api.select(group: group, option: option)
                guard pendingSelections[group]?.token == token else { return }
                pendingSelections[group] = nil
                if configPath == path { lastActionError = nil }
            } catch {
                guard pendingSelections[group]?.token == token else { return }
                pendingSelections[group] = nil
                guard configPath == path else { return }
                if let index = groups.firstIndex(where: { $0.group == group }), groups[index].selected == option {
                    groups[index].selected = previous
                }
                lastActionError = "切换到 \(option) 失败：\(error.localizedDescription)"
            }
            _ = await refreshPolicies(api)
        }
    }

    func test(group: String) {
        guard canTestNodes else {
            appendLog(level: "INFO", message: "配置正在更新，暂不开始策略组测速")
            return
        }
        guard !testingGroups.contains(group) else { return }
        cancelAutomaticLatencyTests()
        // A foreground group test takes priority over queued automatic/batch work.
        // Already-running node probes finish before the new group request starts.
        cancelBatchNodeTest()
        let path = configPath
        let liveAPI = state == .running ? api : nil
        let token = UUID()
        let current = policyGroups.first { $0.group == group }
        let options = current?.type == "relay" ? [group] : current?.options.map(\.name) ?? []
        let optionCount = options.count
        groupTestTokens[group] = token
        groupPendingOptions[group] = Set(options)
        lastActionError = nil
        testingGroups.insert(group)
        testingTotal += 1
        let binary = coreBinary
        Task.detached(priority: .userInitiated) { [self] in
            do {
                while true {
                    let readiness = await InteractiveMainActor.run {
                        (self.configPath == path && self.groupTestTokens[group] == token, self.canTestNodes, self.testingNodes.isEmpty)
                    }
                    guard readiness.0 else { return }
                    guard readiness.1 else { throw APIError(message: "配置正在更新，测试已中止，请重试") }
                    if readiness.2 { break }
                    try await Task.sleep(for: .milliseconds(50))
                }
                let receive: @Sendable (GroupTestEvent) async throws -> Void = { event in
                    let valid = await InteractiveMainActor.run {
                        guard self.configPath == path, self.groupTestTokens[group] == token else { return false }
                        if case .result(let option, let url) = event { self.receiveGroupProgress(option, url: url, group: group) }
                        return true
                    }
                    if !valid { throw CancellationError() }
                }
                let result: GroupTestResult
                if let liveAPI { result = try await liveAPI.testGroupStream(group, optionCount: optionCount, receive: receive) }
                else {
                    guard let binary else { throw APIError(message: "找不到 Sluice 内核") }
                    result = try await GroupProbeStream.run(binary: binary, config: path, group: group, receive: receive)
                }
                await InteractiveMainActor.run {
                    guard self.configPath == path, self.groupTestTokens[group] == token else { return }
                    defer { self.finishGroupTest(group, token: token) }
                    self.latencyRevision += 1
                    // Legacy responses have no progress frames. Do not re-apply
                    // already published options over a newer individual retest.
                    for option in result.results where self.groupPendingOptions[group]?.contains(option.name) == true {
                        self.recordMeasurement(NodeTestResult(node: option.name, outbound: nil, ok: option.latencyMs != nil && option.latencyMs != -1,
                                                             connectMs: nil, latencyMs: option.latencyMs, status: nil, error: option.error, testURL: result.testURL), for: option.name)
                    }
                    self.updateGroups(self.groups.map { current in
                        current.updated(selected: current.group == result.tested ? result.selected : current.selected)
                    }, preferTestResults: true)
                    self.catalogGroups = self.catalogGroups.map { current in
                        current.updated(selected: current.group == result.tested ? result.selected : current.selected)
                    }
                    self.updateCatalogMeasurements()
                    self.lastActionError = nil
                }
            } catch {
                await InteractiveMainActor.run {
                    guard self.configPath == path, self.groupTestTokens[group] == token else { return }
                    if !(error is CancellationError) {
                        self.appendLog(level: "WARN", message: "测试 \(group) 未完成：\(error.localizedDescription)")
                        for name in self.groupPendingOptions[group] ?? [] {
                            self.recordMeasurement(NodeTestResult(node: name, outbound: nil, ok: false, connectMs: nil, latencyMs: nil,
                                                                  status: (error as? APIError)?.status, error: error.localizedDescription), for: name)
                        }
                        self.updateGroups(self.groups, preferTestResults: true)
                        self.updateCatalogMeasurements()
                    }
                    self.finishGroupTest(group, token: token)
                }
            }
        }
    }

    private func finishGroupTest(_ group: String, token: UUID) {
        guard groupTestTokens[group] == token else { return }
        testingGroups.remove(group); groupTestTokens.removeValue(forKey: group)
        groupPendingOptions.removeValue(forKey: group)
        if testingGroups.isEmpty { testingTotal = 0 }
    }

    private func receiveGroupProgress(_ option: GroupOption, url: String?, group: String) {
        guard groupPendingOptions[group]?.contains(option.name) == true else { return }
        recordMeasurement(NodeTestResult(node: option.name, outbound: nil, ok: option.latencyMs.map { $0 >= 0 } ?? false,
                                         connectMs: nil, latencyMs: option.latencyMs, status: nil, error: option.error, testURL: url), for: option.name)
        groupPendingOptions[group]?.remove(option.name)
        latencyRevision += 1
        updateGroups(groups, preferTestResults: true)
        updateCatalogMeasurements()
    }

    func isTesting(group: String, option: String) -> Bool {
        testingGroups.contains(group) && (groupPendingOptions[group]?.contains(option) ?? true)
    }

    func isTesting(node: String) -> Bool {
        let keys = measurementKeys(for: node)
        return testingNodes.contains(where: { keys.contains($0) }) || policyGroups.contains { group in
            group.options.contains { keys.contains($0.name) && isTesting(group: group.group, option: $0.name) }
        }
    }

    func test(node: String) {
        cancelAutomaticLatencyTests()
        guard canTestNodes, !isTesting(node: node) else { return }
        let path = configPath
        let token = UUID()
        nodeTestTokens[node] = token
        let liveAPI = state == .running ? api : nil
        testingNodes.insert(node)
        let binary = coreBinary
        Task.detached(priority: .userInitiated) { [self] in
            do {
                let result: NodeTestResult
                // DIRECT goes to a site reachable without a proxy (`directProbeURL`).
                let url = node == "DIRECT" ? MenuPolicyPresentation.directProbeURL : nil
                if let liveAPI { result = try await liveAPI.test(node: node, url: url) }
                else {
                    guard let binary else { throw APIError(message: "找不到 Sluice 内核") }
                    result = try await Self.probe(binary: binary, config: path, node: node, url: url)
                }
                await InteractiveMainActor.run {
                    guard self.configPath == path, self.nodeTestTokens[node] == token else { return }
                    defer { self.finishNodeTest(node, token: token) }
                    self.latencyRevision += 1
                    self.recordMeasurement(result, for: node)
                    self.updateGroups(self.groups, preferTestResults: true)
                    self.updateCatalogMeasurements()
                    self.lastActionError = nil
                }
            } catch {
                await InteractiveMainActor.run {
                    guard self.configPath == path, self.nodeTestTokens[node] == token else { return }
                    if !(error is CancellationError) {
                        self.appendLog(level: "WARN", message: "测试 \(subscriptionNodeLabel(node)) 未完成：\(error.localizedDescription)")
                        self.recordMeasurement(NodeTestResult(node: node, outbound: nil, ok: false, connectMs: nil, latencyMs: nil,
                                                              status: (error as? APIError)?.status, error: error.localizedDescription), for: node)
                    }
                    self.finishNodeTest(node, token: token)
                }
            }
        }
    }

    private func finishNodeTest(_ node: String, token: UUID) {
        guard nodeTestTokens[node] == token else { return }
        testingNodes.remove(node); nodeTestTokens.removeValue(forKey: node)
        batchPendingNodes.remove(node)
    }

    var canTestNodes: Bool { state != .starting && !reloading && !restarting && (state == .running || coreBinary != nil) }
    var policyGroups: [PolicyGroup] { groups.isEmpty ? catalogGroups : groups }
    var strategyGroups: [PolicyGroup] { policyGroups.filter { $0.type != "relay" } }
    var latencyLookup: PolicyLatencyLookup {
        PolicyLatencyLookup(groups: policyGroups, measurements: nodeLatencies, explicitTests: Set(nodeTests.keys))
    }
    var currentPolicyReference: String {
        switch mode {
        case "direct": "DIRECT"
        case "global": menuGlobalRoute.selected
        default: summary.finalPolicy
        }
    }
    var networkLatency: Int? { latencyLookup.latency(currentPolicyReference) }
    var currentOutboundReference: String { latencyLookup.leaf(currentPolicyReference) ?? currentPolicyReference }

    func savePresentation() {
        if presentations.count >= 16, presentations[configPath] == nil { presentations.removeValue(forKey: presentations.keys.sorted().first!) }
        presentations[configPath] = Presentation(groups: groups, catalogGroups: catalogGroups, nodes: catalogNodes,
            latencies: nodeLatencies, tests: nodeTests, measuredAt: automaticMeasuredAt, subscriptions: subscriptions, global: globalRoute, mode: mode)
    }

    func enableAutomaticLatencyTesting() {
        guard !automaticLatencyEnabled else { return }
        automaticLatencyEnabled = true
        Task { await loadNodeCatalog(); scheduleAutomaticLatencyTests() }
    }

    private func cancelAutomaticLatencyTests() {
        automaticLatencyGeneration = UUID()
        automaticLatencyTask?.cancel(); automaticLatencyTask = nil
        for name in automaticTestingNames { automaticMeasuredAt.removeValue(forKey: name) }
        testingNodes.subtract(automaticTestingNames); automaticTestingNames = []
        automaticLatencyTotal = 0; automaticLatencyRemaining = 0
    }

    func scheduleAutomaticLatencyTests(force: Bool = false) {
        guard automaticLatencyEnabled, automaticLatencyTask == nil, canTestNodes, !takeoverBusy, testingGroups.isEmpty, testingNodes.isEmpty else { return }
        let path = configPath
        let preferred = [currentPolicyReference]
        let names = MenuPolicyPresentation.testCandidates(groups: policyGroups, nodes: catalogNodes, preferred: preferred).filter {
            force || Date().timeIntervalSince(automaticMeasuredAt[$0] ?? .distantPast) >= (nodeLatencies[$0] == -1 ? 60 : 300)
        }
        guard !names.isEmpty else { return }
        let liveAPI = state == .running ? api : nil
        let binary = coreBinary
        let urls = MenuPolicyPresentation.probeURLs(groups: policyGroups, nodes: catalogNodes)
        automaticLatencyTotal = names.count; automaticLatencyRemaining = names.count
        let generation = UUID()
        automaticLatencyGeneration = generation
        automaticLatencyTask = Task {
            defer {
                if automaticLatencyGeneration == generation {
                    for name in automaticTestingNames { automaticMeasuredAt.removeValue(forKey: name) }
                    testingNodes.subtract(automaticTestingNames); automaticTestingNames = []; automaticLatencyTask = nil
                    automaticLatencyRemaining = 0; automaticLatencyTotal = 0
                }
            }
            for start in stride(from: 0, to: names.count, by: 4) {
                guard !Task.isCancelled, configPath == path, canTestNodes, !takeoverBusy else { return }
                let batch = Array(names[start..<min(start + 4, names.count)])
                for name in batch { testingNodes.insert(name); automaticTestingNames.insert(name); automaticMeasuredAt[name] = Date() }
                let results = await withTaskGroup(of: (String, NodeTestResult).self, returning: [(String, NodeTestResult)].self) { tasks in
                    for name in batch {
                        tasks.addTask {
                            do {
                                let result: NodeTestResult
                                if let liveAPI { result = try await liveAPI.test(node: name, url: urls[name]) }
                                else if let binary { result = try await Self.probe(binary: binary, config: path, node: name, url: urls[name]) }
                                else { throw APIError(message: "找不到内核") }
                                return (name, result)
                            } catch {
                                return (name, NodeTestResult(node: name, outbound: nil, ok: false, connectMs: nil, latencyMs: nil, status: nil, error: error.localizedDescription))
                            }
                        }
                    }
                    var result: [(String, NodeTestResult)] = []
                    for await value in tasks { result.append(value) }
                    return result
                }
                guard !Task.isCancelled, configPath == path, automaticLatencyGeneration == generation, !takeoverBusy else { return }
                for (name, result) in results { testingNodes.remove(name); automaticTestingNames.remove(name); recordMeasurement(result, for: name) }
                automaticLatencyRemaining = max(0, automaticLatencyRemaining - batch.count)
                latencyRevision += 1
                updateGroups(groups, preferTestResults: true); updateCatalogMeasurements(); savePresentation()
            }
        }
    }

    func measurementKeys(for reference: String) -> Set<String> {
        var keys: Set<String> = [reference]
        let matching = catalogNodes.filter { $0.id == reference || ($0.aliases ?? []).contains(reference) }
        for node in matching { keys.insert(node.id); keys.formUnion(node.aliases ?? []) }
        for node in catalogNodes where !(Set(node.aliases ?? []).isDisjoint(with: keys)) { keys.insert(node.id) }
        return keys
    }

    func recordMeasurement(_ result: NodeTestResult, for reference: String, at date: Date = Date()) {
        for key in measurementKeys(for: reference) {
            nodeTests[key] = result
            automaticMeasuredAt[key] = date
            nodeLatencies[key] = result.ok ? (result.latencyMs ?? -1) : -1
        }
    }

    private func measuredOption(_ option: GroupOption) -> GroupOption {
        let error: String?
        if let measurement = nodeTests[option.name] { error = measurement.error }
        else { error = option.error }
        return GroupOption(name: option.name, latencyMs: nodeLatencies[option.name] ?? option.latencyMs, error: error)
    }

    private func updateCatalogMeasurements() {
        catalogGroups = catalogGroups.map { group in
            group.updated(options: group.options.map(measuredOption))
        }
    }

    nonisolated static func probeGroup(binary: URL, config: String, group: String) async throws -> GroupTestResult {
        let (status, output) = await runTool(binary.path, ["probe-group", config, group])
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(GroupTestResult.self, from: Data(output.utf8))
    }

    nonisolated static func probe(binary: URL, config: String, node: String, url: String? = nil) async throws -> NodeTestResult {
        let args = ["probe", config, node] + (url.map { [$0] } ?? [])
        let (status, output) = await runTool(binary.path, args)
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(NodeTestResult.self, from: Data(output.utf8))
    }

    var testingGlobalNodes: Bool { !batchPendingNodes.isEmpty }
    func isGlobalNodeTesting(_ name: String) -> Bool { batchPendingNodes.contains(name) || isTesting(node: name) }

    private func cancelBatchNodeTest() {
        batchNodeTestToken = UUID()
        batchNodeTest?.cancel(); batchNodeTest = nil
        batchPendingNodes = []
    }

    func testNodes(_ names: [String]) {
        guard canTestNodes, testingGroups.isEmpty, batchNodeTest == nil, batchPendingNodes.isEmpty else { return }
        cancelAutomaticLatencyTests()
        let path = configPath, token = UUID()
        batchNodeTestToken = token
        var seen = Set<String>()
        let names = names.filter { seen.insert($0).inserted }
        batchPendingNodes = Set(names)
        batchNodeTest = Task.detached(priority: .userInitiated) { [self] in
            for name in names {
                while !Task.isCancelled {
                    let ready = await InteractiveMainActor.run { () -> Int in
                        guard self.configPath == path, self.batchNodeTestToken == token, self.canTestNodes else { return -1 }
                        guard self.testingNodes.count < 16 else { return 0 }
                        self.test(node: name)
                        if !self.testingNodes.contains(name) { self.batchPendingNodes.remove(name) }
                        return 1
                    }
                    if ready < 0 { break }
                    if ready > 0 { break }
                    try? await Task.sleep(for: .milliseconds(30))
                }
                if Task.isCancelled { break }
            }
            await InteractiveMainActor.run {
                if self.batchNodeTestToken == token { self.batchNodeTest = nil; self.batchPendingNodes.formIntersection(self.testingNodes) }
            }
        }
    }

    func closeConnection(_ id: UInt64) {
        guard state == .running, let api else { return }
        Task {
            do {
                try await api.closeConnection(id)
                if activeRefreshInFlight { activeSnapshotChanges.insert(id) }
                activeConnections.removeAll { $0.id == id }
                displayedConnectionRates.removeValue(forKey: id)
                lastActionError = nil
            } catch { lastActionError = "断开连接失败：\(error.localizedDescription)" }
        }
    }

    func closeAllConnections() {
        guard state == .running, let api else { return }
        Task {
            do {
                try await api.closeAllConnections()
                await refreshActiveConnections(api)
                lastActionError = nil
            } catch { lastActionError = "全部断开失败：\(error.localizedDescription)" }
        }
    }

    func testAll() {
        guard canTestNodes, testingNodes.isEmpty, testingGroups.isEmpty else { return }
        cancelAutomaticLatencyTests()
        automaticMeasuredAt = [:]
        automaticLatencyEnabled = true
        scheduleAutomaticLatencyTests(force: true)
    }

    func setMode(_ m: String) {
        guard OutboundMode(rawValue: m) != nil, canChangeRouting, mode != m else { return }
        let path = configPath
        let previous = mode
        mode = m
        preferences.set(m, forKey: "routing.mode." + configPath)
        guard state == .running, let api else { return }
        changingMode = true
        Task {
            defer { changingMode = false }
            do {
                try await api.setMode(m)
                guard configPath == path else { return }
                lastActionError = nil
                if let global = try? await api.globalRoute(), configPath == path { globalRoute = global }
            } catch {
                guard configPath == path else { return }
                mode = previous; preferences.set(previous, forKey: "routing.mode." + path)
                lastActionError = "切换出站模式失败：\(error.localizedDescription)"
            }
        }
    }

    /// Node names in [Proxy]. Views ask on every redraw, so the file is parsed
    /// again only after it has changed on disk.
    private func localProxyNames() -> [String] {
        let attributes = try? FileManager.default.attributesOfItem(atPath: configPath)
        let stamp = LocalProxyNames.Stamp(path: configPath, modified: attributes?[.modificationDate] as? Date,
                                          size: (attributes?[.size] as? NSNumber)?.int64Value)
        if let cached = localProxyNamesCache, cached.stamp == stamp { return cached.names }
        let names = ConfigText.lines(of: "Proxy", in: readConfig()).compactMap { line in
            line.firstIndex(of: "=").map { String(line[..<$0]).trimmingCharacters(in: .whitespaces) }
        }.filter { !$0.isEmpty && $0 != "REJECT" }
        localProxyNamesCache = LocalProxyNames(stamp: stamp, names: names)
        return names
    }

    var menuGlobalRoute: GlobalRoute {
        if let globalRoute { return globalRoute }
        let groups = policyGroups
        let names = MenuPolicyPresentation.testCandidates(groups: groups, nodes: catalogNodes, preferred: [])
        let localNodes = localProxyNames()
        let options = Array(Set(names + localNodes + ["DIRECT", summary.finalPolicy])).sorted()
        let saved = preferences.string(forKey: "routing.global." + configPath)
        return GlobalRoute(selected: saved.flatMap { options.contains($0) ? $0 : nil } ?? summary.finalPolicy, options: options)
    }

    func selectGlobal(_ name: String) {
        let route = menuGlobalRoute
        guard route.options.contains(name), canChangeRouting, route.selected != name else { return }
        let path = configPath
        let previous = route
        let previousPreference = preferences.string(forKey: "routing.global." + path)
        globalRoute = GlobalRoute(selected: name, options: route.options)
        preferences.set(name, forKey: "routing.global." + path)
        guard state == .running, let api else { return }
        changingGlobalRoute = true
        Task {
            defer { changingGlobalRoute = false }
            do { try await api.selectGlobal(name); if configPath == path { lastActionError = nil } }
            catch { if configPath == path { globalRoute = previous; preferences.set(previousPreference, forKey: "routing.global." + path); lastActionError = "全局出口没有切换：\(error.localizedDescription)" } }
        }
    }

    private func restoreRoutingPreferences(_ api: APIClient) async {
        let path = configPath
        if let global = try? await api.globalRoute() {
            guard configPath == path, !Task.isCancelled else { return }
            let saved = preferences.string(forKey: "routing.global." + path)
            if let saved, global.options.contains(saved), (try? await api.selectGlobal(saved)) != nil {
                guard configPath == path, !Task.isCancelled else { return }
                globalRoute = GlobalRoute(selected: saved, options: global.options)
            } else { globalRoute = global }
        }
        guard configPath == path, !Task.isCancelled else { return }
        let saved = preferences.string(forKey: "routing.mode." + path) ?? mode
        if OutboundMode(rawValue: saved) != nil {
            do { try await api.setMode(saved); if configPath == path { mode = saved } }
            catch { if configPath == path { appendLog(level: "ERROR", message: "恢复出站模式失败：\(error.localizedDescription)") } }
        }
    }

    /// "每周自动复查出口地区": off unless turned on. While a smart profile runs, its exit
    /// regions are confirmed again once they are a week old, without asking.
    var autoRecheckRegions: Bool {
        get { preferences.bool(forKey: "regions.autoRecheck") }
        set { objectWillChange.send(); preferences.set(newValue, forKey: "regions.autoRecheck") }
    }
    nonisolated static let regionRecheckInterval: TimeInterval = 7 * 86400

    private var regionCheckKey: String { "regions.lastCheck." + configPath }

    /// Whether a weekly recheck is due now, as a pure rule for tests.
    nonisolated static func regionRecheckDue(enabled: Bool, running: Bool, smart: Bool, busy: Bool, lastCheck: Date?, now: Date = Date()) -> Bool {
        guard enabled, running, smart, !busy else { return false }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= regionRecheckInterval
    }

    func recheckRegionsIfDue() {
        let smart: Bool
        if case .smart = profileKinds[activeProfileName ?? ""] ?? .custom { smart = true } else { smart = false }
        let last = preferences.object(forKey: regionCheckKey) as? Date
        guard Self.regionRecheckDue(enabled: autoRecheckRegions, running: state == .running, smart: smart, busy: confirmingRegions != nil, lastCheck: last) else { return }
        // Recorded first, so a failing recheck waits a week like a successful one.
        preferences.set(Date(), forKey: regionCheckKey)
        Task {
            let summary = await confirmNodeRegions()
            events.post(.info, title: L("已自动复查出口地区"), detail: summary)
        }
    }

    /// Asks each subscription node for its exit address (through that node, as the IP
    /// page does) and records the exit region by node identity in
    /// `<profile>.node-regions.json`, which a smart profile's region groups follow.
    /// Returns a summary, or why it could not run.
    func confirmNodeRegions() async -> String {
        guard state == .running, let api else { return L("请先启动代理，再确认出口地区") }
        guard confirmingRegions == nil else { return L("正在确认出口地区") }
        let nodes = catalogNodes.compactMap { node -> (String, String)? in
            guard let kind = node.kind, let server = node.server, let port = node.port else { return nil }
            return (node.id, "\(kind.lowercased())|\(server.lowercased())|\(port)")
        }
        guard !nodes.isEmpty else { return L("没有可确认的订阅节点") }
        let file = URL(fileURLWithPath: configPath).appendingPathExtension("node-regions.json")
        var regions = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))) ?? [:]
        confirmingRegions = (0, nodes.count)
        defer { confirmingRegions = nil }
        var confirmed = 0, failed = 0
        // A few at a time, like the core's own exit checks.
        for batch in stride(from: 0, to: nodes.count, by: 4).map({ Array(nodes[$0..<min($0 + 4, nodes.count)]) }) {
            let results = await withTaskGroup(of: (String, String?).self) { group in
                for (id, identity) in batch {
                    group.addTask { (identity, try? await api.ipInfo(policy: id, family: .ipv4, language: "en").countryCode) }
                }
                return await group.reduce(into: [(String, String?)]()) { $0.append($1) }
            }
            for (identity, code) in results {
                if let code, code.count == 2 { regions[identity] = code.uppercased(); confirmed += 1 } else { failed += 1 }
            }
            confirmingRegions = (min((confirmingRegions?.done ?? 0) + batch.count, nodes.count), nodes.count)
        }
        do { try JSONEncoder().encode(regions).write(to: file, options: .atomic) }
        catch { return L("无法保存出口地区：") + error.localizedDescription }
        preferences.set(Date(), forKey: regionCheckKey)
        if confirmed > 0 { reload() }
        return failed == 0 ? String(format: L("已确认 %lld 个节点的出口地区"), confirmed)
            : String(format: L("已确认 %lld 个节点的出口地区，%lld 个节点没有查到"), confirmed, failed)
    }

    func reload() {
        guard state == .running, !reloading, !takeoverBusy else { return }
        Task {
            do { try await reloadAndWait(); lastActionError = nil }
            catch { lastActionError = "重载配置失败：\(error.localizedDescription)" }
        }
    }

    private func reloadAndWait() async throws {
        guard let api else { throw APIError(message: "未配置控制 API") }
        reloading = true
        defer { reloading = false }
        refreshSummary()
        if summary.requiresRestart(comparedTo: runningSummary ?? summary) {
            restart()
            return
        }
        try await api.reload()
        refreshSummary()
        if summary.requiresRestart(comparedTo: runningSummary ?? summary) { restart() }
        else { runningSummary = summary }
        _ = await refreshPolicies(api)
        if let route = try? await api.globalRoute() { globalRoute = route }
    }

    func route(_ target: String) async throws -> RouteResult {
        guard let api, state == .running else { throw APIError(message: "Sluice 未运行") }
        return try await api.route(target)
    }

    // MARK: config editing

    func requestAutoStart(actions: TakeoverActions? = nil) {
        guard !discovering, autoStart, !autoStarted, !isActive, attachment != nil || LicenseManager.shared.allowsUse else { return }
        // A manual request already owns startup. Never schedule a competing
        // unreserved transaction or replace the user's last click.
        autoStarted = true
        guard canToggleTakeover else { return }
        let previous = preferences.string(forKey: "takeover.lastMode").flatMap(TakeoverMode.init(rawValue:))
        let target: TakeoverMode = previous == .enhanced || (previous == nil && summary.enhancedMode) ? .enhanced : .system
        _ = requestTakeover(target, control: target == .enhanced ? .enhancedMode : .systemProxy, actions: actions)
    }

    func startValidated(resetProblemHistory: Bool = true, check: (URL?, String) async -> String? = ConfigValidation.check) async {
        guard !isActive, !validatingStart else { return }
        if resetProblemHistory { resetProblemsForUserAction() }
        lastActionError = nil
        validatingStart = true
        defer { validatingStart = false }
        let path = configPath
        let error = await check(coreBinary, path)
        guard configPath == path, !isActive else { return }
        if let error {
            let message = "启动失败：\(error)"
            lastActionError = message
            appendLog(level: "ERROR", message: message)
            return
        }
        lastActionError = nil
        start(resetProblemHistory: false)
    }

    /// Copy the editor contents to the selected destination, never to the source.
    /// Restore the destination if validation/hot reload fails, leaving the draft available.
    func copyDraftAndSwitch(to name: String, text: String,
                            check: (String) async -> String?) async throws {
        try requireProfileChange()
        let store = try profiles()
        guard name != store.activeName else { return }
        let sourcePath = configPath
        let original = try store.read(name)
        if let error = await check(text) { throw APIError(message: error) }
        try requireProfileChange()
        guard configPath == sourcePath else { throw APIError(message: "当前配置文件已切换，请重试") }
        try store.replace(name, contents: text, expected: original)
        do { try await switchProfile(to: name) }
        catch {
            try store.replace(name, contents: original, expected: text)
            throw error
        }
    }

    func copyDraftAndSwitch(to name: String, text: String) async throws {
        try await copyDraftAndSwitch(to: name, text: text, check: { await self.validate($0) })
    }

    func profiles() throws -> ProfileStore {
        guard let profileStore else { throw APIError(message: "配置目录不可用，请检查权限后重新打开应用") }
        return profileStore
    }

    func refreshProfiles() {
        do {
            let store = try profiles()
            let names = try store.names()
            if profileNames != names { profileNames = names }
            let kinds = Dictionary(uniqueKeysWithValues: names.map { ($0, ((try? store.read($0)).map(ProfileKind.of)) ?? .custom) })
            if profileKinds != kinds { profileKinds = kinds }
        }
        catch { lastActionError = "无法刷新配置列表：\(error.localizedDescription)" }
    }

    func profilePolicySnapshot(_ name: String) async throws -> ProfilePolicySnapshot {
        let store = try profiles()
        let text = try store.read(name)
        let path = store.url(for: name).path
        guard let binary = coreBinary else { throw APIError(message: "找不到 Sluice 内核") }
        let (status, output) = await runDownloadTool(binary.path, ["catalog", path])
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard try store.read(name) == text else { throw APIError(message: "配置已更新，请重新展开后查看") }
        return ProfilePolicySnapshot(name: name, path: path, text: text,
                                     catalog: try JSONDecoder().decode(SubscriptionCatalog.self, from: Data(output.utf8)))
    }

    func savePolicyGroup(_ group: StructuredConfig.Group, originalName: String?, usage: PolicyGroupUse,
                         path: String, expected: String, knownGroups: [PolicyGroup]) async -> String? {
        guard canChangeProfile, configPath == path else { return "当前配置已切换或正在应用修改，请重新打开编辑器" }
        guard StructuredConfig.Group.strategyTypes.contains(group.type.lowercased()) else { return "链路节点请在首页或节点页管理" }
        do {
            let text = try PolicyChanges.upsert(group, originalName: originalName, usage: usage, in: expected, knownGroups: knownGroups)
            if let error = await saveConfig(text, expected: expected) { return error }
            await loadNodeCatalog(force: true)
            return nil
        } catch { return error.localizedDescription }
    }

    func makeDefaultPolicy(_ name: String, path: String, expected: String) async -> String? {
        guard canChangeProfile, configPath == path, policyGroups.contains(where: { $0.group == name }) else {
            return "当前配置或策略组已变化，请刷新后重试"
        }
        if let error = await saveConfig(PolicyChanges.setDefault(name, in: expected), expected: expected) { return error }
        await loadNodeCatalog()
        return nil
    }

    /// Adds a rule made from a request: `type,value,policy` at the top of [Rule], so it
    /// applies to the next connection whatever the older rules say. `policy` is a policy
    /// group, DIRECT or REJECT. Returns an error to show, or nil.
    func addRequestRule(type: String, value: String, policy: String) async -> String? {
        guard canChangeProfile else { return "内核正在启动或应用配置，请稍后再试" }
        guard policy == "DIRECT" || policy == "REJECT" || policyGroups.contains(where: { $0.group == policy }) else {
            return "策略「\(policy)」已不存在，请刷新后重试"
        }
        let original = readConfig()
        do {
            let text = try RequestRules.adding(type: type, value: value, policy: policy, to: original)
            if let error = await saveConfig(text, expected: original) { return error }
            appendLog(level: "APP", message: "已新建规则：\(type),\(value),\(policy)")
            return nil
        } catch { return error.localizedDescription }
    }

    func linkPolicyRule(_ name: String, usage: PolicyGroupUse, path: String, expected: String) async -> String? {
        guard canChangeProfile, configPath == path, policyGroups.contains(where: { $0.group == name }) else {
            return "当前配置或策略组已变化，请刷新后重试"
        }
        do {
            let text = try PolicyChanges.associate(name, usage: usage, in: expected)
            if let error = await saveConfig(text, expected: expected) { return error }
            await loadNodeCatalog(force: true)
            return nil
        } catch { return error.localizedDescription }
    }

    /// Subscription addresses used by any local profile, once each, with the name they
    /// have there; templates are not subscriptions a user picks.
    func knownSubscriptions() -> [(name: String, url: String)] {
        guard let store = try? profiles() else { return [] }
        var seen: Set<String> = []
        let library = subscriptionLibrary.entries
        return (library + profileNames.flatMap { name in SubscriptionSource.all(in: (try? store.read(name)) ?? "", statuses: [], library: library) })
            .filter { !$0.isLegacy && Self.isSubscriptionURL($0.url) && seen.insert($0.url).inserted }
            .map { ($0.name, $0.url) }
    }

    /// Every local profile's text, by name.
    func profileTexts() -> [(profile: String, text: String)] {
        guard let store = try? profiles() else { return [] }
        return profileNames.compactMap { name in (try? store.read(name)).map { (name, $0) } }
    }

    /// The library next to the profiles, which the core reads next to the active one.
    var subscriptionLibrary: SubscriptionLibrary {
        SubscriptionLibrary(directory: URL(fileURLWithPath: configPath).deletingLastPathComponent())
    }

    /// Profiles that refer to the library entry `name`.
    func libraryUsers(of name: String) -> [String] { SubscriptionLibrary.users(of: name, in: profileTexts()) }

    /// Every library entry with the profiles that use it.
    func libraryOverview() -> [(entry: SubscriptionSource, users: [String])] {
        let texts = profileTexts()
        return subscriptionLibrary.entries.map { ($0, SubscriptionLibrary.users(of: $0.name, in: texts)) }
    }

    /// Saves `updated` as profile `name`: through the core when it is the active profile
    /// (validated and reloaded), otherwise straight to its file. `renamed` maps old
    /// subscription names to new ones, so saved node choices follow.
    private func saveProfileText(_ name: String, _ updated: String, expected: String, renamed: [String: String]) async -> String? {
        await saveProfileText(name, updated, expected: expected, choices: renamed.isEmpty ? nil : { value in
            renamed.reduce(value) { SubscriptionChanges.reference($0, from: $1.key, to: $1.value) }
        })
    }

    /// Saves `updated` as profile `name`: through the core when it is the active profile
    /// (validated and reloaded), otherwise straight to its file. `choices` maps old
    /// group and option names to new ones, so saved node choices follow a rename.
    func saveProfileText(_ name: String, _ updated: String, expected: String, choices: ((String) -> String)?) async -> String? {
        guard updated != expected else { return nil }
        let renamed = choices != nil
        let map = choices ?? { $0 }
        do {
            let store = try profiles()
            if name == activeProfileName {
                let selected = groups.filter(\.isSelectable).map { ($0.group, $0.selected) }
                if let error = await saveConfig(updated, expected: expected) { return error }
                if renamed {
                    if state == .running, let api {
                        for (group, option) in selected where map(group) != group || map(option) != option {
                            if groups.contains(where: { $0.group == map(group) && $0.options.contains(where: { $0.name == map(option) }) }) {
                                try? await api.select(group: map(group), option: map(option))
                            }
                        }
                        if let fresh = try? await api.policies() { updateGroups(fresh) }
                    } else {
                        try SelectionFiles(config: URL(fileURLWithPath: configPath)).rename(map)
                    }
                }
            } else {
                try store.replace(name, contents: updated, expected: expected)
                if renamed { try SelectionFiles(config: store.url(for: name)).rename(map) }
            }
            return nil
        } catch { return error.localizedDescription }
    }

    /// Renames a library entry and every profile's reference to it. The new entry is added
    /// before profiles change and the old one removed after, so no profile ever refers to
    /// a name the library lacks.
    func renameLibrarySubscription(_ old: String, to new: String) async -> String? {
        guard canChangeProfile else { return "内核正在应用配置，请稍后再试" }
        let new = new.trimmingCharacters(in: .whitespaces)
        guard new != old else { return nil }
        do { try SubscriptionChanges.validateName(new) } catch { return error.localizedDescription }
        let library = subscriptionLibrary
        let libraryText = library.read()
        let entries = SubscriptionLibrary.entries(in: libraryText)
        guard let entry = entries.first(where: { $0.name == old }) else { return "订阅库中没有「\(old)」" }
        guard !entries.contains(where: { $0.name == new }) else { return "订阅库里已有名为「\(new)」的订阅" }
        let texts = profileTexts()
        let users = SubscriptionLibrary.users(of: old, in: texts)
        var plans: [(profile: String, expected: String, updated: String)] = []
        for (profile, text) in texts where users.contains(profile) {
            guard !ConfigText.names(in: text).contains(new) else { return "配置「\(profile)」里已有名为「\(new)」的项目" }
            do { plans.append((profile, text, try SubscriptionChanges.rename(old, to: new, in: text))) }
            catch { return "配置「\(profile)」没有改动：\(error.localizedDescription)" }
        }
        let copy = SubscriptionLibrary.entryLine(name: new, url: entry.url, filter: entry.filter, userAgent: entry.userAgent, intervalSeconds: entry.intervalSeconds)
        do { try library.write(ConfigText.insert(copy, into: "Subscription", of: libraryText)) } catch { return "订阅库无法保存：\(error.localizedDescription)" }
        var failures: [String] = []
        for plan in plans.sorted(by: { a, _ in a.profile != activeProfileName }) {
            if let error = await saveProfileText(plan.profile, plan.updated, expected: plan.expected, renamed: [old: new]) {
                failures.append("「\(plan.profile)」：\(error)")
            }
        }
        if !failures.isEmpty {
            return "订阅库中「\(old)」和「\(new)」都保留了，以下配置没有改名：\n" + failures.joined(separator: "\n")
        }
        do { try library.write(ConfigText.remove(old, from: "Subscription", of: library.read())) } catch { return "订阅库无法保存：\(error.localizedDescription)" }
        renameSubscriptionTraffic(from: old, to: new)
        Task { await loadNodeCatalog(force: true) }
        return nil
    }

    /// Edits a library entry's address, User-Agent and interval for every profile that
    /// uses it, then reloads the active profile when it is one of them.
    func editLibraryEntry(_ name: String, url: String, userAgent: String, intervalHours: Int) async -> String? {
        let url = url.trimmingCharacters(in: .whitespaces)
        let userAgent = userAgent.trimmingCharacters(in: .whitespaces)
        guard Self.isSubscriptionURL(url) else { return "订阅地址需要以 http://、https:// 或 file:// 开头" }
        guard ![url, userAgent].contains(where: { $0.contains(where: { "\r\n\"".contains($0) }) }) else { return "地址和 User-Agent 不能包含换行或双引号" }
        let library = subscriptionLibrary
        let text = library.read()
        guard let entry = SubscriptionLibrary.entries(in: text).first(where: { $0.name == name }) else { return "订阅库中没有「\(name)」" }
        if let other = SubscriptionLibrary.entry(for: url, userAgent: userAgent, in: text), other.name != name { return "订阅库里的「\(other.name)」已经使用这个地址" }
        let line = SubscriptionLibrary.entryLine(name: name, url: url, filter: entry.filter, userAgent: userAgent, intervalSeconds: max(1, intervalHours) * 3600)
        guard let updated = ConfigText.replace(name, in: "Subscription", with: line, of: text) else { return "订阅库中没有「\(name)」" }
        do { try library.write(updated) } catch { return "订阅库无法保存：\(error.localizedDescription)" }
        if state == .running, let active = activeProfileName, libraryUsers(of: name).contains(active) { reload() }
        Task { await loadNodeCatalog(force: true) }
        return nil
    }

    /// Removes a library entry no profile uses.
    func deleteLibrarySubscription(_ name: String) -> String? {
        let users = libraryUsers(of: name)
        guard users.isEmpty else { return "「\(name)」正被 \(users.joined(separator: "、")) 使用，先在这些配置中删除它" }
        let library = subscriptionLibrary
        let text = library.read()
        let updated = ConfigText.remove(name, from: "Subscription", of: text)
        guard updated != text else { return "订阅库中没有「\(name)」" }
        do { try library.write(updated) } catch { return "订阅库无法保存：\(error.localizedDescription)" }
        return nil
    }

    /// Moves the profiles' own subscriptions into the library (all profiles, or `only`).
    /// Returns how many moved and the problems, profile by profile.
    func migrateSubscriptionsToLibrary(only: String? = nil) async -> (moved: Int, problems: [String]) {
        guard canChangeProfile else { return (0, ["内核正在应用配置，请稍后再试"]) }
        let library = subscriptionLibrary
        var moved = 0
        var problems: [String] = []
        let texts = profileTexts().filter { only == nil || $0.profile == only }
        for (profile, text) in texts.sorted(by: { a, _ in a.profile != activeProfileName }) {
            let libraryText = library.read()
            let migration = SubscriptionLibrary.migrate(text, library: libraryText)
            guard migration.moved > 0 else {
                if !migration.skipped.isEmpty { problems.append("「\(profile)」：\(migration.skipped.joined(separator: "、")) 与已有名称冲突，留在配置里") }
                continue
            }
            if migration.library != libraryText {
                do { try library.write(migration.library) } catch { problems.append("订阅库无法保存：\(error.localizedDescription)"); break }
            }
            if let error = await saveProfileText(profile, migration.text, expected: text, renamed: migration.renamed) {
                problems.append("「\(profile)」没有改动：\(error)")
                continue
            }
            moved += migration.moved
            if !migration.skipped.isEmpty { problems.append("「\(profile)」：\(migration.skipped.joined(separator: "、")) 与已有名称冲突，留在配置里") }
        }
        Task { await loadNodeCatalog(force: true) }
        return (moved, problems)
    }

    /// A smart profile (for beginners): rules managed by the Sluice template, nodes from
    /// the node library. Addresses typed into the new-profile window are added to the
    /// library first; with none, the library must already have nodes.
    func createSmartProfile(name: String, template: SmartTemplate, addresses: [String]) async throws {
        guard let binary = coreBinary else { throw APIError(message: L("找不到 Sluice 内核")) }
        let store = try profiles()
        try store.validateAvailableName(name)
        for address in addresses {
            let address = address.hasPrefix("/") ? URL(fileURLWithPath: address).absoluteString : address
            let added = await addLibrarySubscription(name: "", url: address)
            if let error = added.error { throw APIError(message: error) }
        }
        let library = NodeLibrary.contents(of: nodeLibrary.read())
        guard !library.subscriptions.isEmpty || !library.nodes.isEmpty else { throw APIError(message: L("节点库里还没有节点，请填写一个订阅地址")) }
        let (status, output) = await runDownloadTool(binary.path, ["smart-profile", configPath, template.rawValue])
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if let error = await validate(output) { throw APIError(message: error) }
        try store.create(name: name, contents: output)
        refreshProfiles()
    }

    /// Where a new custom profile starts.
    enum CustomStart: Hashable {
        /// `默认出口 = select, use=*` and `FINAL,默认出口`.
        case blank
        /// A copy of a Sluice template's groups and rules as the profile's own, not managed.
        case sluiceRules(SmartTemplate)
    }

    /// A custom profile with this device's settings, from a blank start or from a copy of
    /// Sluice's rules (a smart profile detached at once: its groups and rules become local).
    func createCustomProfile(name: String, start: CustomStart) async throws {
        let store = try profiles()
        try store.validateAvailableName(name)
        let general = ConfigText.lines(of: "General", in: readConfig())
        var text = "# Custom profile\n[General]\n" + general.joined(separator: "\n") + "\n\n[Proxy Group]\n默认出口 = select, use=*\n\n[Rule]\nFINAL,默认出口\n"
        if case .sluiceRules(let template) = start {
            guard let binary = coreBinary else { throw APIError(message: L("找不到 Sluice 内核")) }
            let (status, smart) = await runDownloadTool(binary.path, ["smart-profile", configPath, template.rawValue])
            guard status == 0 else { throw APIError(message: smart.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
            let draft = dir.appendingPathComponent(".sluice-start-\(UUID().uuidString).conf")
            try smart.write(to: draft, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: draft) }
            let (detached, json) = await runDownloadTool(binary.path, ["detach-profile", draft.path])
            struct Detached: Decodable { let text: String }
            guard detached == 0, let local = try? JSONDecoder().decode(Detached.self, from: Data(json.utf8)) else {
                throw APIError(message: json.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            text = local.text.replacingOccurrences(of: "# Smart profile: groups and rules follow the Sluice template; nodes come from the node library.", with: "# Custom profile, started from Sluice's rules")
        }
        if let error = await validate(text) { throw APIError(message: error) }
        try store.create(name: name, contents: text)
        refreshProfiles()
    }

    func createProfile(name: String, contents: String) throws {
        try profiles().create(name: name, contents: contents)
        refreshProfiles()
    }

    func runDownloadTool(_ path: String, _ args: [String], timeout: TimeInterval? = nil) async -> (Int32, String) {
        var environment: [String: String] = [:]
        if state == .running, let listener = (runningSummary ?? summary).httpListen,
           let (host, port) = SystemProxy.split(listener) {
            let endpoint = host == "::" || host == "0.0.0.0" || host == "*" ? "127.0.0.1" : host
            if endpoint == "127.0.0.1" || endpoint == "::1" || endpoint == "localhost" {
                environment["SLUICE_DOWNLOAD_PROXY"] = endpoint == "::1" ? "[::1]:\(port)" : "127.0.0.1:\(port)"
            }
        }
        return await runTool(path, args, environment: environment, timeout: timeout)
    }

    func prepareProfileImport(_ source: String, name: String? = nil, nodesOnly: Bool = false, managed: Bool = false) async throws -> PreparedProfileImport {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = source.hasPrefix("/") ? URL(fileURLWithPath: source).absoluteString : source
        guard Self.isSubscriptionURL(address), let binary = coreBinary else { throw APIError(message: "请填写 HTTP/HTTPS、file:// 地址，或选择本地配置文件") }
        let path = configPath
        if let name { try SubscriptionChanges.validateName(name) }
        let (status, output) = await runDownloadTool(binary.path, ["import-profile", address, path] + (name.map { [$0] } ?? []) + (nodesOnly ? ["--nodes-only"] : managed ? ["--managed"] : []))
        guard status == 0 else {
            Task { await ReportCenter.shared.submitImportFailure() }
            throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard configPath == path else { throw APIError(message: "当前配置已切换，请重新准备导入") }
        if let error = await validate(output) { throw APIError(message: error) }
        Task { await ReportCenter.shared.submitImportIssues(in: output) }
        let catalog = try await subscriptionCatalog(in: output)
        return PreparedProfileImport(text: output, nodes: catalog.nodes.count + ConfigText.lines(of: "Proxy", in: output).count,
                                     groups: catalog.groups.count, rules: ImportIssues(profile: output).rules ?? StructuredConfig(output).rules.count)
    }

    func importProfile(name: String, text: String) async throws {
        try requireProfileChange()
        let store = try profiles()
        try store.validateAvailableName(name)
        if let error = await validate(text) { throw APIError(message: error) }
        try store.create(name: name, contents: text)
        refreshProfiles()
        // Its node sources go to the library like every new subscription; managed sources stay.
        _ = await migrateSubscriptionsToLibrary(only: name)
    }

    func duplicateProfile(_ name: String, as newName: String) throws {
        try profiles().duplicate(name, as: newName)
        refreshProfiles()
    }

    func renameProfile(_ name: String, to newName: String) async throws {
        let store = try profiles()
        let wasActive = store.activeName == name
        if wasActive { try requireProfileChange() }
        try store.rename(name, to: newName)
        if wasActive {
            reloading = true
            defer { reloading = false }
            do {
                if state == .running, let api { try await api.switchProfile(path: store.url(for: newName).path) }
                applyProfilePath(store)
            } catch {
                try? store.rename(newName, to: name)
                refreshProfiles()
                throw error
            }
        }
        refreshProfiles()
    }

    /// Stops following a managed profile's sources: its groups and rules become local
    /// entries (the core's `detach-profile`), and saved choices move to the new names.
    func detachProfile(_ name: String) async throws {
        struct Detached: Decodable { let text: String; let renames: [String: String] }
        let store = try profiles()
        let text = try store.read(name)
        guard let binary = coreBinary else { throw APIError(message: "找不到 Sluice 内核") }
        let (status, output) = await runDownloadTool(binary.path, ["detach-profile", store.url(for: name).path])
        guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let detached = try JSONDecoder().decode(Detached.self, from: Data(output.utf8))
        guard try store.read(name) == text else { throw APIError(message: "配置已被修改，没有改动，请重试") }
        let files = SelectionFiles(config: store.url(for: name))
        let back = Dictionary(detached.renames.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        // Choices are renamed first, so the reload that follows restores them.
        try files.rename { detached.renames[$0] ?? $0 }
        if name == activeProfileName {
            if let error = await saveConfig(detached.text, expected: text) {
                try? files.rename { back[$0] ?? $0 }
                throw APIError(message: error)
            }
        } else {
            do { try store.replace(name, contents: detached.text, expected: text) }
            catch { try? files.rename { back[$0] ?? $0 }; throw error }
        }
        refreshProfiles()
    }

    func deleteProfile(_ name: String) throws {
        try profiles().delete(name)
        refreshProfiles()
    }

    /// Makes `name` the active profile. A stopped core only changes the active file.
    /// A running core either restarts (listen/TUN settings changed) or hot-switches
    /// through the API; in both cases the new profile is validated first, so a bad
    /// profile leaves the old one active.
    func switchProfile(to name: String) async throws {
        try requireProfileChange()
        let store = try profiles()
        guard name != store.activeName else { return }
        try ProfileStore.validateName(name)
        guard try store.names().contains(name) else { throw ProfileStore.StoreError.missingProfile }
        cancelAutomaticLatencyTests()
        cancelBatchNodeTest()
        groupTestTokens = [:]; groupPendingOptions = [:]; testingGroups = []; testingTotal = 0
        reloading = true; switchingProfile = name
        appendLog(level: "APP", message: "切换配置：\(store.activeName) → \(name)")
        let timing = SwitchTiming(start: "读取配置")
        defer {
            reloading = false; switchingProfile = nil
            if let summary = timing.summary(slowerThan: 1.5) { appendLog(level: "APP", message: "切换配置用时 \(summary)", recordEvent: false) }
        }
        let path = store.url(for: name).path
        let snapshot = try await ProfileSnapshotLoader.shared.load(path)
        let next = snapshot.summary
        let previousName = store.activeName
        let proxyWasOn = systemProxyOn
        savePresentation()
        enum Route { case stopped, restart, hotSwitch }
        let route: Route = state != .running ? .stopped
            : next.requiresRestart(comparedTo: runningSummary ?? summary) ? .restart : .hotSwitch
        switch route {
        case .restart:
            timing.mark("检查配置")
            if let error = await validate(snapshot.text, preferCached: true) { throw APIError(message: error) }
            if next.enhancedMode, !(runningSummary ?? summary).enhancedMode {
                try await EnhancedModePreflight.check(snapshot.text)
            }
            if next.enhancedMode, next.networkExtension { try await NetworkExtensionController.shared.prepare() }
            else if next.enhancedMode {
                do { try await HelperClient.ensureReady() } catch { throw HelperUnavailable.wrap(error) }
            }
            timing.mark("停止内核")
            try await stopAndWait(holdingKillSwitch: true)
            defer { Task { await self.settleKillSwitchAfterSwitch() } }
            do {
                try activate(name, in: store)
                timing.mark("启动内核")
                try await ensureCoreRunning()
                if proxyWasOn { try await writeSystemProxy(true, using: .live) }
            } catch {
                let failure = error
                try? await stopAndWait()
                try activate(previousName, in: store)
                try await ensureCoreRunning()
                if proxyWasOn { try await writeSystemProxy(true, using: .live) }
                throw failure
            }
        case .hotSwitch:
            guard let api else { throw APIError(message: "未配置控制 API") }
            timing.mark("内核载入")
            try await api.switchProfile(path: path)
            try activate(name, in: store)
            runningSummary = next
            timing.mark("刷新策略")
            async let restore: Void = restoreRoutingPreferences(api)
            async let policies: Bool = refreshPolicies(api)
            _ = await (restore, policies)
        case .stopped:
            try activate(name, in: store)
        }
        if automaticLatencyEnabled { Task { await loadNodeCatalog(); scheduleAutomaticLatencyTests() } }
    }

    private func activate(_ name: String, in store: ProfileStore) throws {
        try store.activate(name)
        applyProfilePath(store)
    }

    private func stopAndWait(holdingKillSwitch: Bool = false) async throws {
        holdKillSwitchThroughStop = holdingKillSwitch
        defer { holdKillSwitchThroughStop = false }
        stop()
        let deadline = ContinuousClock.now + .seconds(20)
        while isActive, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        guard !isActive else { throw APIError(message: "旧内核停止超时，当前配置未切换") }
    }

    private func requireProfileChange() throws {
        guard canChangeProfile else { throw APIError(message: "内核正在启动或应用配置，请稍后再试") }
    }

    private func applyProfilePath(_ store: ProfileStore) {
        let path = store.url(for: store.activeName).path
        guard configPath != path else { return }
        savePresentation(); cancelAutomaticLatencyTests()
        pendingSelections = [:]
        configPath = path
        recentProblems = [:]
        catalogRevision = UUID(); catalogError = nil; loadingCatalog = false; catalogLoadedAt = nil
        cancelBatchNodeTest()
        nodeTestTokens = [:]; testingNodes = []
        groupTestTokens = [:]; groupPendingOptions = [:]; testingGroups = []; testingTotal = 0
        let cached = presentations[path]
        groups = cached?.groups ?? []; catalogGroups = cached?.catalogGroups ?? []; catalogNodes = cached?.nodes ?? []
        nodeTests = cached?.tests ?? [:]; nodeLatencies = cached?.latencies ?? [:]; automaticMeasuredAt = cached?.measuredAt ?? [:]
        subscriptions = cached?.subscriptions ?? []; globalRoute = cached?.global
        mode = cached?.mode ?? preferences.string(forKey: "routing.mode." + path) ?? "rule"
        refreshSummary()
    }

    func readConfig() -> String {
        (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? ""
    }

    /// Runs `sluice check` on `text` (as a sibling temp file, so relative paths still
    /// resolve); returns the error message, or nil if the config is valid.
    func validate(_ text: String, preferCached: Bool = false) async -> String? {
        guard let binary = coreBinary else { return "找不到 Sluice 内核，请重新安装应用" }
        let validationKey = (preferCached ? "cached\n" : "strict\n") + configPath + "\n" + ConfigText.setGeneral("enhanced-mode", "false", in: text)
        if let last = validatedConfigs[validationKey], Date().timeIntervalSince(last) < 300 { return nil }
        let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".sluice-check-\(UUID().uuidString).conf")
        do { try text.write(to: tmp, atomically: true, encoding: .utf8) } catch { return error.localizedDescription }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (status, out) = await runDownloadTool(binary.path, preferCached ? ["check", "--cached", tmp.path] : ["check", tmp.path], timeout: 30)
        // First line is for people; the core's own message follows as detail.
        if status == 0 {
            if validatedConfigs.count >= 8 { validatedConfigs.removeAll(keepingCapacity: true) }
            validatedConfigs[validationKey] = Date()
            return nil
        }
        let detail = out.replacingOccurrences(of: "error: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let line = Self.errorLine(in: detail) { return "第 \(line) 行有错误，配置没有保存\n" + detail }
        return "配置检查未通过，没有保存\n" + detail
    }

    /// The line a `sluice check` message points at ("line 17: …"), if any.
    nonisolated static func errorLine(in message: String) -> Int? {
        guard let r = message.range(of: #"line (\d+)"#, options: .regularExpression) else { return nil }
        return Int(message[r].dropFirst(5))
    }

    /// Validates, saves and (if running) reloads. Returns an error message on failure.
    @discardableResult
    func saveConfig(_ text: String, expected: String? = nil) async -> String? {
        guard !takeoverBusy else { return "正在切换代理模式，请完成后再修改配置" }
        let destination = configPath
        if let err = await validate(text) { return err }
        return await persistConfig(text, destination: destination, expected: expected)
    }

    /// A namespace-only rename preserves all endpoints and rules. The structured
    /// rewrite validates names/references locally; avoid a second network-capable
    /// CLI build before the running core validates its transactional reload.
    func saveSubscriptionRename(from old: String, to new: String, expected: String) async -> String? {
        guard canChangeProfile else { return "内核正在应用配置，请稍后再试" }
        do {
            let text = try SubscriptionChanges.rename(old, to: new, in: expected)
            return await persistConfig(text, destination: configPath, expected: expected, rollbackOnFailure: true)
        } catch { return error.localizedDescription }
    }

    func resetSubscriptionTraffic() async -> String? {
        guard !resettingSubscriptionTraffic else { return nil }
        resettingSubscriptionTraffic = true
        defer { resettingSubscriptionTraffic = false }
        let generation = monitoringID
        do {
            var baseline: [TrafficTotal]?
            if state == .running, let api { baseline = try await api.stats()?.nodes }
            guard generation == monitoringID else { return "代理状态已改变，请重新重置" }
            // Invalidate every stats request started before this reset completed.
            subscriptionTrafficRevision = UUID()
            subscriptionTraffic.reset(nodes: baseline, run: subscriptionTrafficRun)
            saveSubscriptionTraffic()
            return nil
        } catch { return error.localizedDescription }
    }

    private func saveSubscriptionTraffic() {
        if let data = try? JSONEncoder().encode(subscriptionTraffic) { preferences.set(data, forKey: "subscriptionTraffic.v1") }
    }

    func renameSubscriptionTraffic(from old: String, to new: String) {
        subscriptionTraffic.rename(old, to: new)
        subscriptions = subscriptions.map { status in
            guard status.group == old else { return status }
            return SubscriptionStatus(group: new, url: status.url, upload: status.upload, download: status.download,
                                      total: status.total, expire: status.expire, lastFetch: status.lastFetch,
                                      lastError: status.lastError, nodeCount: status.nodeCount, change: status.change)
        }
        saveSubscriptionTraffic()
    }

    private func persistConfig(_ text: String, destination: String, expected: String?, rollbackOnFailure: Bool = false) async -> String? {
        guard configPath == destination else { return "当前配置文件已切换，请重新保存" }
        if let expected, readConfig() != expected {
            return "配置文件已被其他操作修改，没有覆盖，请先载入磁盘版本，或复制当前草稿保留修改"
        }
        do {
            try text.write(toFile: configPath, atomically: true, encoding: .utf8)
        } catch {
            return error.localizedDescription
        }
        // A saved edit can change node definitions under the same names. Do not
        // reuse the old catalog's freshness or let its in-flight load publish.
        cancelAutomaticLatencyTests()
        catalogRevision = UUID(); loadingCatalog = false; catalogLoadedAt = nil
        automaticMeasuredAt = [:]
        if state != .running { groups = []; globalRoute = nil }
        refreshSummary()
        if state == .running {
            do { try await reloadAndWait() }
            catch {
                if rollbackOnFailure, configPath == destination, readConfig() == text, let expected {
                    do { try expected.write(toFile: destination, atomically: true, encoding: .utf8); refreshSummary() }
                    catch { return "恢复原配置失败\n\(error.localizedDescription)" }
                    return "订阅没有保存\n\(error.localizedDescription)"
                }
                return "配置已保存，但应用失败，请重试载入配置\n\(error.localizedDescription)"
            }
        }
        if automaticLatencyEnabled { Task { await loadNodeCatalog() } }
        return nil
    }

    @Published private(set) var updatingProxyChain = false
    func saveProxyChain(_ group: StructuredConfig.Group, originalName: String?, path: String, expected: String) async -> String? {
        guard canChangeProfile, !takeoverBusy, !updatingProxyChain, configPath == path else { return "正在应用配置，请稍后再试" }
        updatingProxyChain = true
        defer { updatingProxyChain = false }
        do {
            try ProxyChainChanges.validate(group)
            let localNodes = Set(ConfigText.lines(of: "Proxy", in: expected).map { NodeRecord(line: $0, id: $0).name })
            if !Set(group.members).isSubset(of: localNodes) {
                let catalog = try await subscriptionCatalog(in: expected)
                guard Set(group.members).isSubset(of: localNodes.union(catalog.nodes.map(\.id))) else {
                    return "链路中只能使用实际代理节点，不能包含策略组或其他链路"
                }
            }
            let text = try PolicyChanges.upsert(group, originalName: originalName, usage: PolicyGroupUse(), in: expected, knownGroups: policyGroups)
            if let error = await validate(text) { return error }
            let renamed = originalName != nil && originalName != group.name
            let renamedGlobal = renamed && menuGlobalRoute.selected == originalName
            let selectedParents = renamed ? policyGroups.filter { $0.isSelectable && $0.selected == originalName }.map(\.group) : []
            if let error = await persistConfig(text, destination: path, expected: expected, rollbackOnFailure: true) { return error }
            do {
                if state == .running, let api {
                    for parent in selectedParents { try await api.select(group: parent, option: group.name) }
                    if renamedGlobal { try await api.selectGlobal(group.name) }
                    if !selectedParents.isEmpty { _ = await refreshPolicies(api) }
                }
                if renamedGlobal {
                    globalRoute = GlobalRoute(selected: group.name, options: menuGlobalRoute.options.map { $0 == originalName ? group.name : $0 })
                    preferences.set(group.name, forKey: "routing.global." + path)
                }
            } catch {
                _ = await persistConfig(expected, destination: path, expected: text, rollbackOnFailure: true)
                if state == .running, let api, let originalName {
                    for parent in selectedParents { try? await api.select(group: parent, option: originalName) }
                    if renamedGlobal { try? await api.selectGlobal(originalName) }
                    _ = await refreshPolicies(api)
                }
                return "链路节点没有保存：\(error.localizedDescription)"
            }
            await loadNodeCatalog(force: true)
            return nil
        } catch { return error.localizedDescription }
    }

    func deleteProxyChain(_ name: String, path: String, expected: String) async -> String? {
        guard canChangeProfile, !takeoverBusy, !updatingProxyChain, configPath == path else { return "正在应用配置，请稍后再试" }
        updatingProxyChain = true
        defer { updatingProxyChain = false }
        guard menuGlobalRoute.selected != name else { return "此链路节点已被选为全局出口，请先选择其他节点" }
        do {
            let text = try ProxyChainChanges.removing(name, in: expected)
            if let error = await validate(text) { return error }
            if let error = await persistConfig(text, destination: path, expected: expected, rollbackOnFailure: true) { return error }
            await loadNodeCatalog(force: true)
            return nil
        } catch { return error.localizedDescription }
    }

    func setEnhancedMode(_ on: Bool) async -> String? {
        await changeTakeover(to: on ? .enhanced : enhancedModeReturnTarget, restoreFromEnhanced: !on)
    }

    static let enhancedModeReturnKey = "takeover.beforeEnhanced"
    var enhancedModeReturnTarget: TakeoverMode {
        if let saved = preferences.string(forKey: Self.enhancedModeReturnKey).flatMap(TakeoverMode.init(rawValue:)), saved != .enhanced {
            return saved
        }
        // Older installations did not record the prior mode. Do not turn the
        // system proxy on merely because an enhanced core is still alive.
        return isActive && !(runningSummary ?? summary).enhancedMode && systemProxyOn ? .system : .off
    }

    @discardableResult
    func requestEnhancedMode(_ on: Bool, actions: TakeoverActions? = nil,
                             system: TakeoverSystem? = nil) -> Task<Void, Never>? {
        let target: TakeoverMode = on ? .enhanced : enhancedModeReturnTarget
        return requestTakeover(target, control: .enhancedMode, actions: actions, system: system)
    }

    private func requestTakeover(_ target: TakeoverMode, control: TakeoverControl, keepCoreOnDisable: Bool = false,
                                 actions: TakeoverActions? = nil, system: TakeoverSystem? = nil) -> Task<Void, Never>? {
        guard canRequestTakeover else { return nil }
        if target != .off, attachment == nil, !LicenseManager.shared.allowsUse {
            let manager = LicenseManager.shared
            if case .stale = manager.status {
                // A stale license only needs to sync, which the app does on its own.
                // Refresh first; ask the user only if it still can't come back online.
                Task { @MainActor in
                    await manager.refresh()
                    if manager.allowsUse {
                        _ = self.requestTakeover(target, control: control, keepCoreOnDisable: keepCoreOnDisable, actions: actions, system: system)
                    } else {
                        manager.explainBlocked()
                    }
                }
                return nil
            }
            manager.explainBlocked()
            return nil
        }
        // The helper switches system proxy and enhanced mode. Ask for it up front instead of
        // failing halfway with "proxy not switched"; the switch retries once it's ready.
        if target != .off, attachment == nil, actions == nil, system == nil,
           !(target == .enhanced && summary.networkExtension), HelperClient.bundled,
           let state = HelperPrompt.blockingState() {
            HelperPrompt.ask(state) { [weak self] in
                _ = self?.requestTakeover(target, control: control, keepCoreOnDisable: keepCoreOnDisable)
            }
            return nil
        }
        resetProblemsForUserAction()
        let pending = PendingTakeover(id: UUID(), control: control, target: target,
                                      keepCoreOnDisable: keepCoreOnDisable)
        pendingTakeover = pending
        requestedTakeoverActions = actions
        requestedTakeoverSystem = system
        takeoverProgress = switch control {
        case .enhancedMode: target == .enhanced ? "正在开启增强模式…" : "正在关闭增强模式…"
        case .systemProxy: target == .off ? "正在关闭系统代理…" : "正在开启系统代理…"
        }
        lastActionError = nil
        if let takeoverWorker { return takeoverWorker }
        let worker = Task {
            while let requested = pendingTakeover {
                let actions = requestedTakeoverActions
                let system = requestedTakeoverSystem
                // Decide whether a normal core can stay warm when this request
                // actually runs; the mode may have changed since the click.
                let keepCore = requested.control == .systemProxy && requested.target == .off &&
                    isActive && !(runningSummary ?? summary).enhancedMode
                let error = await changeTakeover(to: requested.target, keepCoreOnDisable: keepCore,
                                                 reservation: requested.id, restoreFromEnhanced: requested.control == .enhancedMode && requested.target != .enhanced,
                                                 actions: actions, system: system)
                // A preflight guard can fail before the transaction's defer runs.
                if pendingTakeover?.id == requested.id {
                    pendingTakeover = nil; takeoverProgress = nil
                    if let error, lastActionError == nil { lastActionError = error }
                }
            }
            requestedTakeoverActions = nil
            requestedTakeoverSystem = nil
            takeoverWorker = nil
        }
        takeoverWorker = worker
        return worker
    }

    /// A single transaction owns configuration, process lifetime and proxy state.
    /// Pending presentation is separate from confirmed runtime state and rolls back
    /// when the transaction fails.
    func changeTakeover(to target: TakeoverMode, forceRestart: Bool = false, keepCoreOnDisable: Bool = false,
                        reservation: UUID? = nil, restoreFromEnhanced: Bool = false, actions injected: TakeoverActions? = nil,
                        system injectedSystem: TakeoverSystem? = nil, silent: Bool = false) async -> String? {
        guard attachment == nil else { return "界面预览模式不能修改本机代理" }
        guard canBeginTakeover, pendingTakeover?.id == reservation else { return "正在切换代理模式，请稍后再试" }
        cancelAutomaticLatencyTests()
        let wasSuppressingPopups = suppressProblemPopup
        if silent { suppressProblemPopup = true }
        settingSystemProxy = true
        settingEnhancedMode = target == .enhanced || (isActive && (runningSummary ?? summary).enhancedMode)
        systemProxyRefreshID = UUID()
        defer {
            suppressProblemPopup = wasSuppressingPopups
            settingSystemProxy = false; settingEnhancedMode = false; takeoverProgress = nil
            if pendingTakeover?.id == reservation { pendingTakeover = nil }
            refreshSystemProxy()
            scheduleAutomaticLatencyTests()
        }
        let path = configPath
        let system = injectedSystem ?? .live
        var proxyComplete = systemProxyOn
        if injected == nil {
            let config = isActive ? (runningSummary ?? summary) : summary
            let status = await system.status(config.httpListen, config.socksListen, state == .running)
            guard status.isAvailable else { return "无法读取系统代理状态，请稍后重试" }
            systemProxyOn = status.hasSluiceProxy
            proxyComplete = status.isSluice
            otherSystemProxy = status.otherProxy
        }
        let before = TakeoverSnapshot(config: readConfig(), running: isActive,
                                      enhanced: isActive && (runningSummary ?? summary).enhancedMode, proxy: systemProxyOn, proxyComplete: proxyComplete)
        if injected == nil, target == .enhanced, !before.enhanced {
            do { try await system.checkEnhanced(before.config) }
            catch {
                let message = "增强模式启动失败：\(error.localizedDescription)"
                appendLog(level: "WARN", message: message)
                reportProblem(message)
                return message
            }
        }
        if target == .enhanced, !before.enhanced, preferences.object(forKey: Self.enhancedModeReturnKey) == nil {
            preferences.set((before.running && before.proxy ? TakeoverMode.system : .off).rawValue, forKey: Self.enhancedModeReturnKey)
        }
        // Each progress message starts a step; a slow switch says which step took the time.
        let timing = SwitchTiming(start: "准备")
        let actions = injected ?? TakeoverActions(
            prepare: {
                if target == .enhanced, self.summary.networkExtension { try await NetworkExtensionController.shared.prepare() }
                else { try await system.prepare() }
            },
            validate: { text in
                let config = ConfigSummary(text: text)
                guard config.apiPort != nil else { throw APIError(message: "配置中缺少 api-listen，无法控制代理服务") }
                guard config.httpListen != nil || config.socksListen != nil else { throw APIError(message: "配置中没有 http-listen 或 socks5-listen") }
                // A takeover changes only enhanced-mode. Full strict checks may
                // download subscriptions; the core itself must reach API readiness
                // before this transaction enables the system proxy.
            },
            save: { text, expected in
                guard self.configPath == path, self.readConfig() == expected else { throw APIError(message: "配置已被其他操作修改，请重试") }
                try text.write(toFile: path, atomically: true, encoding: .utf8)
                self.refreshSummary()
            },
            start: { try await self.ensureCoreRunning() },
            // Stopping on the way to another running mode is a restart: keep the kill switch on.
            stop: { try await self.stopAndWait(holdingKillSwitch: target != .off) },
            proxy: { on in try await self.writeSystemProxy(on, using: system) },
            progress: { step in
                self.takeoverProgress = step
                timing.mark(step)
            })
        defer {
            if let summary = timing.summary(slowerThan: 1.5) {
                appendLog(level: "APP", message: "代理模式切换用时 \(summary)", recordEvent: false)
            }
            if target != .off { Task { await self.settleKillSwitchAfterSwitch() } }
        }
        do {
            let applied = try await TakeoverTransition.run(from: before, to: target, forceRestart: forceRestart,
                                                           keepCoreOnDisable: keepCoreOnDisable,
                                                           clearEnhancedModeOnStop: restoreFromEnhanced,
                                                           isCurrent: { reservation == nil || self.pendingTakeover?.id == reservation },
                                                           using: actions)
            lastActionError = nil
            recoveryGate.noteSuccess()
            if applied {
                if target != .enhanced { preferences.removeObject(forKey: Self.enhancedModeReturnKey) }
                if target != .off || restoreFromEnhanced { preferences.set(target.rawValue, forKey: "takeover.lastMode") }
            }
            return nil
        } catch {
            appendLog(level: "ERROR", message: "代理模式没有切换：\(error.localizedDescription)")
            // A helper problem gets its fix, then the same switch again, not an error banner.
            if !silent, injected == nil, injectedSystem == nil, HelperPrompt.handle(error, retry: { [weak self] in
                _ = self?.requestTakeover(target, control: target == .enhanced || restoreFromEnhanced ? .enhancedMode : .systemProxy)
            }) { return nil }
            let message = "代理模式没有切换：\(error.localizedDescription)"
            if !silent, reservation == nil || pendingTakeover?.id == reservation { lastActionError = message }
            return message
        }
    }

    /// Wait for the control API, not just a spawned process. Never point macOS at
    /// listeners whose startup or validation failed.
    private func ensureCoreRunning() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while discovering || restarting || validatingStart || (stopping && isActive) {
            guard ContinuousClock.now < deadline else { throw APIError(message: "等待内核就绪超时") }
            try await Task.sleep(for: .milliseconds(50))
        }
        if state != .running, state != .starting { await startValidated(resetProblemHistory: false, check: { _, _ in nil }) }
        while state == .starting || restarting {
            guard ContinuousClock.now < deadline else { throw APIError(message: "内核启动超时，系统代理未开启") }
            try await Task.sleep(for: .milliseconds(50))
        }
        if case .failed(let why) = state { throw APIError(message: why) }
        guard state == .running else { throw APIError(message: lastActionError ?? "内核未能启动：\(state.label)") }
    }

    private func uniqueName(_ base: String, in text: String) -> String {
        let taken = ConfigText.names(in: text)
        var name = base.isEmpty ? "Node" : base
        var i = 2
        while taken.contains(name) { name = "\(base) \(i)"; i += 1 }
        return name
    }

    /// Adds a node from a share link or a INI `[Proxy]` line; returns an error or nil.
    func addNode(_ input: String) async -> String? {
        var line = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return "请先粘贴分享链接或代理行" }
        if line.contains("://") {
            guard let binary = coreBinary else { return "找不到 Sluice 内核，请重新安装应用" }
            let (status, out) = await runTool(binary.path, ["convert", line])
            guard status == 0 else {
                return "无法识别这个分享链接\n" + out.replacingOccurrences(of: "error: ", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            line = out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let eq = line.firstIndex(of: "=") else {
            return "格式不正确：代理行需要写成「名称 = 类型, 服务器, 端口, 参数…」，缺少「名称 =」"
        }
        var text = readConfig()
        let name = uniqueName(line[..<eq].trimmingCharacters(in: .whitespaces), in: text)
        line = "\(name) =\(line[line.index(after: eq)...])"
        text = ConfigText.insert(line, into: "Proxy", of: text)
        text = ConfigText.addToFinalGroup(name, in: text)
        return Core.explain(await saveConfig(text), as: "这个节点无法加入配置，配置没有改动，请检查代理类型和参数是否正确")
    }

    /// Removes a node (`[Proxy]`) or a subscription group (`[Proxy Group]`) and every
    /// reference to it in other groups. Rules that still use it make the check fail,
    /// and then nothing is changed.
    func removeEntry(_ name: String, isSubscription: Bool) async -> String? {
        let text = readConfig()
        let independent = StructuredConfig(text).subscriptionNames.contains(name) && ConfigText.lines(of: "Subscription", in: text).contains {
            $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == name
        }
        let updated = ConfigText.remove(name, from: isSubscription ? (independent ? "Subscription" : "Proxy Group") : "Proxy", of: text)
        guard updated != text else { return "配置里找不到「\(name)」" }
        return Core.explain(await saveConfig(updated, expected: text),
                            as: "「\(name)」没有删除，配置没有改动，如果有规则直接使用它，请先在配置中修改这些规则")
    }

    /// Store the source independently (nodes only); the FINAL select group uses its nodes.
    func addSubscription(name: String, url: String, filter: String, userAgent: String = "", intervalHours: Int = 24, shared: Bool = true) async -> String? {
        let url = url.trimmingCharacters(in: .whitespaces)
        guard Self.isSubscriptionURL(url) else { return "订阅地址需要以 http://、https:// 或 file:// 开头" }
        var text = readConfig()
        if shared {
            guard ![url, filter, userAgent].contains(where: { $0.contains(where: { "\r\n\"".contains($0) }) }) else { return "订阅地址、过滤规则和 User-Agent 不能包含换行或双引号" }
            let library = subscriptionLibrary
            let base = name.trimmingCharacters(in: .whitespaces).isEmpty ? "Subscription" : name.trimmingCharacters(in: .whitespaces)
            guard !base.contains(where: { "|,=\r\n\"".contains($0) }) else { return "订阅名称不能包含 |、逗号、等号、双引号或换行" }
            // The library entry's name is what profiles refer to; reuse an entry for the same address.
            var libraryText = library.read()
            let existing = SubscriptionLibrary.entry(for: url, userAgent: userAgent.trimmingCharacters(in: .whitespaces), in: libraryText)
            var entryName = existing?.name ?? base
            if existing == nil, StructuredConfig(text).subscriptionNames.contains(entryName) || SubscriptionLibrary.entries(in: libraryText).contains(where: { $0.name == entryName }) {
                entryName = uniqueName(base, in: text + "\n" + libraryText)
            }
            guard !StructuredConfig(text).subscriptionNames.contains(entryName) else { return "这份配置已经在使用订阅库中的「\(entryName)」" }
            if existing == nil {
                libraryText = SubscriptionLibrary.adding(name: entryName, url: url, userAgent: userAgent.trimmingCharacters(in: .whitespaces), intervalSeconds: max(1, intervalHours) * 3600, to: libraryText).text
                do { try library.write(libraryText) } catch { return "订阅库无法保存：\(error.localizedDescription)" }
            }
            text = ConfigText.insert(SubscriptionLibrary.referenceLine(name: entryName, filter: filter.trimmingCharacters(in: .whitespaces)), into: "Subscription", of: text)
            text = ConfigText.addSourceToFinalGroup(entryName, in: text)
            return Core.explain(await saveConfig(text), as: "订阅没有添加，配置没有改动，请确认地址可以访问，且内容是节点列表")
        }
        let group = uniqueName(name.trimmingCharacters(in: .whitespaces).isEmpty ? "Subscription" : name, in: text)
        guard !group.contains(where: { "|,=\r\n\"".contains($0) }) else { return "订阅名称不能包含 |、逗号、等号、双引号或换行" }
        guard !url.contains(where: { "\r\n\"".contains($0) }), !filter.contains(where: { "\r\n\"".contains($0) }) else { return "订阅地址和过滤规则不能包含换行或双引号" }
        var line = "\(group) = policy-path=\"\(url)\""
        line += ", update-interval=\(max(1, intervalHours) * 3600)"
        if !filter.trimmingCharacters(in: .whitespaces).isEmpty { line += ", policy-regex-filter=\"\(filter)\"" }
        let userAgent = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userAgent.contains("\r"), !userAgent.contains("\n"), !userAgent.contains("\"") else {
            return "User-Agent 不能包含换行或双引号"
        }
        if !userAgent.isEmpty { line += ", user-agent=\"\(userAgent)\"" }
        text = ConfigText.insert(line, into: "Subscription", of: text)
        text = ConfigText.addSourceToFinalGroup(group, in: text)
        return Core.explain(await saveConfig(text), as: "订阅没有添加，配置没有改动，请确认地址可以访问，且内容是节点列表")
    }

    /// Resolve the draft's sources without starting a proxy or exposing credentials.
    func subscriptionNodes(in text: String) async throws -> [SubscriptionNode] {
        try await subscriptionCatalog(in: text).nodes
    }

    /// The rules of the profile at `path` as the core loads them, managed sources included.
    func loadedRules(path: String) async throws -> [RuleRow] {
        guard let binary = coreBinary else { throw APIError(message: "找不到 Sluice 内核") }
        let (status, out) = await runDownloadTool(binary.path, ["catalog", path])
        guard status == 0 else { throw APIError(message: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let rules = try JSONDecoder().decode(SubscriptionCatalog.self, from: Data(out.utf8)).rules ?? []
        return rules.enumerated().map { index, rule in
            let parts = StructuredConfig.splitRule(rule.rule)
            let type = parts.first ?? ""
            return RuleRow(id: index + 1, type: type, value: type.uppercased() == "FINAL" ? "" : (parts.count > 1 ? parts[1] : ""),
                           policy: rule.policy, options: parts.dropFirst(2).joined(separator: ","),
                           source: rule.origin?.source, sourceID: rule.origin?.id)
        }
    }

    func subscriptionCatalog(in text: String) async throws -> SubscriptionCatalog {
        guard let binary = coreBinary else { throw APIError(message: "找不到 Sluice 内核") }
        let dir = URL(fileURLWithPath: configPath).deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".sluice-nodes-\(UUID().uuidString).conf")
        try text.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let (status, out) = await runDownloadTool(binary.path, ["catalog", tmp.path])
        guard status == 0 else { throw APIError(message: out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return try JSONDecoder().decode(SubscriptionCatalog.self, from: Data(out.utf8))
    }

    func loadNodeCatalog(force: Bool = false) async {
        guard !loadingCatalog else { return }
        if !force, let loaded = catalogLoadedAt, Date().timeIntervalSince(loaded) < 300 { scheduleAutomaticLatencyTests(); return }
        guard let binary = coreBinary else { catalogError = "找不到 Sluice 内核"; return }
        let path = configPath
        let revision = UUID()
        catalogRevision = revision
        loadingCatalog = true
        defer { if catalogRevision == revision { loadingCatalog = false } }
        do {
            let (status, output) = await runDownloadTool(binary.path, ["catalog", path])
            guard status == 0 else { throw APIError(message: output.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let catalog = try JSONDecoder().decode(SubscriptionCatalog.self, from: Data(output.utf8))
            guard configPath == path, catalogRevision == revision else { return }
            catalogNodes = catalog.nodes; catalogGroups = catalog.groups
            scopeMissing = catalog.node_scope_missing ?? 0
            catalogLoadedAt = Date()
            if let fresh = catalog.subscriptions, state != .running { receiveSubscriptions(fresh) }
            for (reference, result) in Array(nodeTests) { recordMeasurement(result, for: reference, at: automaticMeasuredAt[reference] ?? .distantPast) }
            updateCatalogMeasurements()
            savePresentation(); scheduleAutomaticLatencyTests()
            catalogError = catalog.warnings.flatMap { $0.isEmpty ? nil : $0.joined(separator: "\n") }
        } catch {
            if configPath == path, catalogRevision == revision { catalogError = error.localizedDescription }
        }
    }

    // MARK: subscriptions

    /// Downloads every subscription now: through the running core, or with the
    /// catalog tool when the core is stopped.
    func updateSubscriptions() async -> String? {
        guard !updatingSubscriptions else { return nil }
        updatingSubscriptions = true
        defer { updatingSubscriptions = false }
        if state == .running, let api {
            do {
                try await api.updateSubscriptions()
                receiveSubscriptions(try await api.subscriptions())
                _ = await refreshPolicies(api)
            } catch { return error.localizedDescription }
            await loadNodeCatalog(force: true)
            return nil
        }
        guard let binary = coreBinary else { return "找不到 Sluice 内核" }
        let (status, output) = await runDownloadTool(binary.path, ["catalog", configPath, "--refresh"])
        guard status == 0 else { return output.trimmingCharacters(in: .whitespacesAndNewlines) }
        await loadNodeCatalog(force: true)
        return nil
    }

    func dismissSubscriptionNotice(_ notice: SubscriptionNotice) {
        subscriptionNotices.removeAll { $0 == notice }
    }

    /// Takes the latest status and announces node changes not seen before.
    /// The first sighting of a source only records its last change, so launching
    /// the app does not replay old notices.
    func receiveSubscriptions(_ fresh: [SubscriptionStatus]) {
        if subscriptions != fresh { subscriptions = fresh }
        var seen = preferences.dictionary(forKey: "subscriptions.seenChanges.v1") as? [String: UInt64] ?? [:]
        let key = { (s: SubscriptionStatus) in "\(s.group)|\(s.url)" }
        var announced: [SubscriptionNotice] = []
        for status in fresh {
            guard let change = status.change else { continue }
            defer { seen[key(status)] = change.at }
            guard let last = seen[key(status)], change.at > last else { continue }
            announced.append(SubscriptionNotice(source: status.group, change: change))
        }
        preferences.set(seen, forKey: "subscriptions.seenChanges.v1")
        if !announced.isEmpty {
            subscriptionNotices = (announced + subscriptionNotices).prefix(6).map { $0 }
            for notice in announced { events.post(.info, title: "订阅「\(notice.source)」已更新", detail: notice.summary) }
        }
        announceUnusableSubscriptions(fresh)
        let counts = SkippedNode.reportCounts(fresh)
        if !counts.isEmpty { Task { await ReportCenter.shared.submitSubscriptionIssues(counts) } }
    }

    /// A failed subscription refresh falls back to cached nodes and retries on its own, so
    /// it posts a system notification instead of a dialog, throttled so the same failure
    /// doesn't repeat. Only a subscription that can no longer be used opens a dialog.
    func noteSubscriptionUpdateFailure(_ error: String) {
        let headline = FriendlyError.explain(error).headline
        let now = Date()
        if headline == lastSubscriptionFailureText, now.timeIntervalSince(lastSubscriptionFailureAt) < 300 { return }
        lastSubscriptionFailureText = headline
        lastSubscriptionFailureAt = now
        events.post(.warning, title: "订阅更新失败", hint: headline, detail: error)
    }

    /// Records an event when a subscription becomes unusable (expired or traffic used up),
    /// once per source per reason so it doesn't nag on every refresh.
    private func announceUnusableSubscriptions(_ statuses: [SubscriptionStatus]) {
        var seen = preferences.dictionary(forKey: "subscriptions.seenUnusable.v1") as? [String: String] ?? [:]
        var fresh: [String] = []
        for s in statuses {
            let key = "\(s.group)|\(s.url)"
            let reason: String?
            if let date = s.expiryDate, date < Date() { reason = "已过期" }
            else if let fraction = s.usedFraction, fraction >= 1 { reason = "流量已用完" }
            else { reason = nil }
            guard let reason else { seen.removeValue(forKey: key); continue }
            if seen[key] != reason { fresh.append("「\(s.group)」\(reason)") }
            seen[key] = reason
        }
        preferences.set(seen, forKey: "subscriptions.seenUnusable.v1")
        guard !fresh.isEmpty else { return }
        reportProblem("订阅无法使用\n" + fresh.joined(separator: "\n"))
    }

    /// Replaces the generic first line of a check failure with one that fits the action,
    /// keeping the core's message as the detail.
    static func explain(_ error: String?, as headline: String) -> String? {
        guard let error else { return nil }
        if error.hasPrefix("配置已保存") { return error }
        let detail = error.split(separator: "\n", maxSplits: 1).dropFirst().first.map(String.init) ?? error
        return headline + "\n" + detail
    }

    static func isSubscriptionURL(_ url: String) -> Bool {
        ["http://", "https://", "file://"].contains { url.hasPrefix($0) }
    }

    // MARK: system proxy

    func refreshSystemProxy() {
        guard attachment == nil, !settingSystemProxy else { return }
        let config = isActive ? (runningSummary ?? summary) : summary
        let coreRunning = state == .running
        let refreshID = UUID()
        systemProxyRefreshID = refreshID
        Task {
            let status = await SystemProxy.status(http: config.httpListen, socks: config.socksListen, coreRunning: coreRunning)
            guard status.isAvailable, systemProxyRefreshID == refreshID, !settingSystemProxy, (state == .running) == coreRunning else { return }
            if systemProxyOn != status.hasSluiceProxy { systemProxyOn = status.hasSluiceProxy }
            if otherSystemProxy != status.otherProxy { otherSystemProxy = status.otherProxy }
        }
    }

    func setSystemProxy(_ on: Bool) {
        _ = requestSystemProxy(on)
    }

    @discardableResult
    func requestSystemProxy(_ on: Bool, system: TakeoverSystem? = nil) -> Task<Void, Never>? {
        let target: TakeoverMode = on ? (displayedEnhancedModeOn ? .enhanced : .system) : .off
        let keepCore = !on && !displayedEnhancedModeOn && isActive
        return requestTakeover(target, control: .systemProxy, keepCoreOnDisable: keepCore, system: system)
    }

    /// A TUN core pins its physical interface and upstream DNS at startup. After
    /// sleep or a physical path change, restart it once the network has settled.
    /// A stale system proxy with no core is also recovered so it cannot strand the Mac.
    /// Failures back off exponentially and successes apply a short cooldown, so a
    /// flapping path neither restarts the core nor reopens the error popup in a loop.
    /// A network loss caused by system sleep is not an error: wake resumes silently.
    func networkEnvironmentChanged() {
        guard attachment == nil, !networkExtensionActive else { return }
        guard !systemSleeping else { return }   // wake drives the resume instead
        lastNetworkChangeAt = Date()
        // Background recovery failures stay in the log, even after slow DHCP.
        guard networkRecoveryTask == nil else { return }
        runNetworkRecovery { [self] in
            // Debounce wake and physical-path notifications to avoid starting on
            // a half-configured Wi-Fi/DHCP state. Cap the wait so a storm of
            // changes cannot starve the task forever.
            var debounceWaits = 0
            while Date().timeIntervalSince(lastNetworkChangeAt) < 3 && debounceWaits < 40 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                debounceWaits += 1
            }
            var waits = 0
            while !canToggleTakeover && waits < 60 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                waits += 1
            }
            guard canToggleTakeover, !Task.isCancelled, recoveryGate.allowsAttempt() else { return }
            let config = isActive ? (runningSummary ?? summary) : summary
            let status = await SystemProxy.status(http: config.httpListen, socks: config.socksListen, coreRunning: state == .running)
            guard status.isAvailable, status.hasSluiceProxy, !Task.isCancelled else { return }
            let target: TakeoverMode
            let forceRestart: Bool
            let reason: String
            if isActive, config.enhancedMode {
                // The core follows DNS and egress itself; only the interface it pinned matters.
                // Same interface (another Wi-Fi, a DHCP change, another VPN's routes): it re-points
                // its own route and keeps running, with every connection and the request list intact.
                if state == .running, let api, let verdict = await Self.networkVerdict(api), verdict != "restart" {
                    if verdict == "repaired" { appendLog(level: "APP", message: "network changed on the same interface; enhanced mode moved its route to the new gateway and keeps running") }
                    return
                }
                target = .enhanced
                forceRestart = true
                reason = "network changed to another interface; restarting enhanced mode to refresh egress and DNS"
            } else if !isActive || state != .running {
                forceRestart = false
                let last = preferences.string(forKey: "takeover.lastMode").flatMap(TakeoverMode.init(rawValue:))
                target = last == .enhanced || (last == nil && config.enhancedMode) ? .enhanced : .system
                reason = "network changed; restarting stopped core with an active system proxy"
            } else {
                return
            }
            appendLog(level: "APP", message: reason)
            let error = await recoverTakeover(to: target, forceRestart: forceRestart)
            guard !Task.isCancelled, !systemSleeping else { return }
            if let error {
                let seconds = recoveryGate.noteFailure()
                appendLog(level: "APP", message: "自动恢复代理失败，\(Int(seconds)) 秒后重试：\(error)")
            } else if resumeAfterWake == nil {
                wakeRecoveryPending = false
            }
        }
    }

    /// `POST /v1/network/refresh`: what the network change means for the running core
    /// (`unchanged`, `repaired`, `restart`, or `not-enhanced`); nil when it cannot say.
    nonisolated static func networkVerdict(_ api: APIClient) async -> String? {
        struct Answer: Decodable { let result: String }
        guard let data = try? await api.requestData("POST", "/v1/network/refresh", timeout: 10) else { return nil }
        return (try? JSONDecoder().decode(Answer.self, from: data))?.result
    }

    /// The Mac is going to sleep, so the interfaces will drop. The takeover stays in place:
    /// stopping it here would leave a window after wake (and during dark wakes) where apps
    /// reconnect straight to the network, on the real address, before Sluice is back. The
    /// core is suspended with everything else; a sleep-driven disconnect must neither restart
    /// it nor pop up an error. `systemDidWake` checks it is still in charge.
    func systemWillSleep() {
        guard !systemSleeping else { return }
        systemSleeping = true
        proxyBeforeSleep = systemProxyOn
        wakeRecoveryPending = true
        problemNotice = nil
        cancelNetworkRecovery()
        guard attachment == nil, !networkExtensionActive else { resumeAfterWake = nil; return }
        if let requested = pendingTakeover?.target {
            resumeAfterWake = requested == .off ? nil : requested
        } else if resumeAfterWake == nil, isActive || state == .starting {
            resumeAfterWake = (runningSummary ?? summary).enhancedMode ? .enhanced : .system
        }
        if isActive, resumeAfterWake != nil {
            appendLog(level: "APP", message: "系统即将休眠，代理保持接管，唤醒后检查")
        }
    }

    /// The Mac woke up. If the core came through sleep, the proxy never stopped: only check
    /// the system proxy still points here. Otherwise restore what sleep interrupted —
    /// silently, retrying with backoff until the physical path is usable again. A changed
    /// network restarts enhanced mode through the path monitors, as at any other time.
    func systemDidWake() {
        systemSleeping = false
        wakeRecoveryPending = true
        lastNetworkChangeAt = Date()
        recoveryGate = NetworkRecoveryGate()
        guard let target = resumeAfterWake else {
            networkEnvironmentChanged()
            return
        }
        if isActive, state == .running, pendingTakeover == nil {
            appendLog(level: "APP", message: "系统已唤醒，代理一直保持接管")
            resumeAfterWake = nil
            Task { [self] in
                let config = runningSummary ?? summary
                let read = { await SystemProxy.status(http: config.httpListen, socks: config.socksListen, coreRunning: self.state == .running) }
                var status = await read()
                // The global proxy settings are the primary service's, and right after wake there
                // is none until DHCP finishes (seconds): they read empty though every service
                // still has Sluice saved, and come back by themselves. Judge only once there is a
                // primary service; without one in 30 s the network is down and setting the proxy
                // again would change nothing (a later network change is handled as usual).
                var primary = true
                if proxyBeforeSleep, status.isAvailable, !status.hasSluiceProxy {
                    // Every quarter second: back by itself (done), or missing for two readings in a
                    // row with a primary service (configd publishes the proxies together with the
                    // primary address, so half a second is enough) — then it really changed and is
                    // set again at once, so the network is never up for long without Sluice.
                    primary = false
                    var watch = WakeProxyWatch()
                    for _ in 0..<120 {
                        guard !systemSleeping else { return }
                        let hasPrimary = await SystemProxy.hasPrimaryService()
                        status = await read()
                        let verdict = watch.observe(sluice: status.hasSluiceProxy, primary: hasPrimary)
                        if verdict == .restored { break }
                        if verdict == .changed { primary = true; break }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                guard !systemSleeping else { return }
                guard proxyBeforeSleep, primary, status.isAvailable, !status.hasSluiceProxy, isActive, state == .running else {
                    wakeRecoveryPending = false
                    refreshSystemProxy()
                    return
                }
                // Something replaced the system proxy while asleep. The core came through sleep
                // and is fine: point macOS at it again instead of restarting it (a restart drops
                // every connection, lifts and re-applies the kill switch and resets the guard).
                appendLog(level: "APP", message: "唤醒后系统代理已不是 Sluice，重新设置系统代理，内核继续运行")
                do {
                    try await HelperClient.ensureReady()
                    try await writeSystemProxy(true, using: .live)
                    wakeRecoveryPending = false
                    refreshSystemProxy()
                } catch {
                    appendLog(level: "APP", message: "重新设置系统代理失败（\(error.localizedDescription)），恢复接管")
                    resumeAfterWake = target
                    resumeSessionProxy(target)
                }
            }
            return
        }
        appendLog(level: "APP", message: "系统已唤醒，恢复代理")
        resumeSessionProxy(target)
    }

    private func resumeSessionProxy(_ target: TakeoverMode) {
        guard attachment == nil, !networkExtensionActive, networkRecoveryTask == nil else { return }
        runNetworkRecovery { [self] in
            // Let the physical path and DHCP settle before starting, but cap the
            // wait so a persistently-down network cannot starve the resume.
            var settle = 0
            while Date().timeIntervalSince(lastNetworkChangeAt) < 3 && settle < 40 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                settle += 1
            }
            while true {
                while !canToggleTakeover {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
                guard !Task.isCancelled, !systemSleeping else { return }
                let error = await recoverTakeover(to: target, forceRestart: target == .enhanced)
                guard !Task.isCancelled, !systemSleeping else { return }
                if let error {
                    let seconds = recoveryGate.noteFailure()
                    appendLog(level: "APP", message: "唤醒后恢复代理失败，\(Int(seconds)) 秒后重试：\(error)")
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                } else {
                    resumeAfterWake = nil
                    wakeRecoveryPending = false
                    return
                }
            }
        }
    }

    private func recoverTakeover(to target: TakeoverMode, forceRestart: Bool) async -> String? {
        // Sleep can cancel the retry loop. A transaction already in progress must
        // finish or roll back before the next wake attempts another switch.
        let id = networkRecoveryID
        let attempt = Task { () -> String? in
            guard networkRecoveryID == id, !systemSleeping else { return nil }
            return await changeTakeover(to: target, forceRestart: forceRestart, silent: true)
        }
        return await attempt.value
    }

    private func cancelNetworkRecovery() {
        networkRecoveryID = UUID()
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
    }

    private func resetProblemsForUserAction() {
        cancelNetworkRecovery()
        resumeAfterWake = nil
        wakeRecoveryPending = false
        recentProblems = [:]
    }

    private func runNetworkRecovery(_ recover: @escaping @MainActor () async -> Void) {
        let id = UUID()
        networkRecoveryID = id
        networkRecoveryTask = Task {
            defer { if networkRecoveryID == id { networkRecoveryTask = nil } }
            await recover()
        }
    }

    private func writeSystemProxy(_ on: Bool, using system: TakeoverSystem) async throws {
        let config = isActive ? (runningSummary ?? summary) : summary
        let http = SystemProxy.split(config.httpListen)
        let socks = SystemProxy.split(config.socksListen)
        guard !on || http != nil || socks != nil else { throw APIError(message: "配置中没有 http-listen 或 socks5-listen") }
        try await system.set(on, http, socks)
        var confirmed = await system.status(config.httpListen, config.socksListen, state == .running)
        let deadline = ContinuousClock.now + .seconds(2)
        while (!confirmed.isAvailable || (on ? !confirmed.isSluice : confirmed.hasSluiceProxy)), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            confirmed = await system.status(config.httpListen, config.socksListen, state == .running)
        }
        guard confirmed.isAvailable else { throw APIError(message: "无法确认系统代理状态，请检查系统网络设置") }
        systemProxyOn = confirmed.hasSluiceProxy
        otherSystemProxy = confirmed.otherProxy
        guard on ? confirmed.isSluice : !confirmed.hasSluiceProxy else { throw APIError(message: "系统代理状态与请求不一致，请检查系统网络设置") }
    }

    @Published private(set) var exportingDiagnostics = false

    /// Runs `sluice diag export` (logs, crash reports incl. the app's own from DiagnosticReports,
    /// redacted config, network snapshot) and reveals the zip in Finder.
    func exportDiagnostics() {
        guard !exportingDiagnostics else { return }
        guard let binary = coreBinary else {
            lastActionError = "导出诊断信息失败：找不到 Sluice 内核"
            return
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let out = Core.logDir.appendingPathComponent("Sluice-diag-\(stamp).zip")
        let args = ["diag", "export", out.path] + (FileManager.default.fileExists(atPath: configPath) ? [configPath] : [])
        exportingDiagnostics = true
        Task.detached {
            let result = Result { () throws -> String in
                let p = Process()
                p.executableURL = binary
                p.arguments = args
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let text = String(data: data, encoding: .utf8) ?? ""
                guard p.terminationStatus == 0 else { throw APIError(message: text.trimmingCharacters(in: .whitespacesAndNewlines)) }
                return text
            }
            await MainActor.run {
                self.exportingDiagnostics = false
                switch result {
                case .success:
                    self.lastActionError = nil
                    NSWorkspace.shared.activateFileViewerSelecting([out])
                case .failure(let error):
                    self.lastActionError = "导出诊断信息失败：\(error.localizedDescription)"
                }
            }
        }
    }

    /// The request list after a refresh. The core keeps only its latest few hundred, and a
    /// restarted core starts over from nothing: what it no longer has stays here (up to
    /// `limit`), so the list never empties itself. Requests from an earlier run of the core
    /// get negative ids (they can no longer be asked about).
    nonisolated static func mergedConnections(old: [Connection], fresh: [Connection], limit: Int) -> [Connection] {
        guard !fresh.isEmpty else { return old }
        let current = old.filter { $0.id > 0 }
        var byID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var kept = old.filter { $0.id < 0 }
        // A lower maximum can be a delayed/partial snapshot. Only a later request
        // reusing an ID, or later timestamps with reset IDs, establish a new run.
        let reusedID = fresh.contains { request in
            guard let previous = byID[request.id], previous.startMs > 0 else { return false }
            return request.startMs > previous.startMs
        }
        let resetIDs = (fresh.map(\.id).max() ?? 0) < (current.map(\.id).max() ?? 0)
            && (fresh.map(\.startMs).min() ?? 0) > (current.map(\.startMs).max() ?? 0)
        if reusedID || resetIDs {
            // A new core: everything shown so far belongs to the earlier one.
            var next = (kept.map(\.id).min() ?? 0) - 1
            for var connection in current {
                connection.id = next; connection.hasHTTP = false
                kept.append(connection); next -= 1
            }
            byID = [:]
        }
        // Update in place by identity; a snapshot's omissions never delete rows.
        for request in fresh {
            if let previous = byID[request.id], previous.startMs > request.startMs { continue }
            byID[request.id] = request
        }
        return Array((kept + byID.values.sorted { $0.id < $1.id }).suffix(limit))
    }

    func clearLogs() { logFlushTask?.cancel(); logFlushTask = nil; pendingLogs = []; logs = [] }
    func clearConnections() {
        if usesConnectionAPI { clearedConnectionIDs.formUnion(connections.map(\.id)) }
        connections = []
        connectionsLoaded = true
    }

    // MARK: output parsing

    private var startupError: String?

    private func ingest(_ text: String) {
        for line in outputLines.append(Data(text.utf8)) { parse(line) }
    }

    private static let logPattern = #/^\[(\S+)\s+(\w+)\s*\]\s(.*)$/#
    private static let connPattern = #/^(UDP )?(\S+) -> (.+) \[(.*)\] via (\S+)$/#

    private func parse(_ line: String) {
        guard !line.isEmpty else { return }
        if line.hasPrefix("error:") { startupError = line }
        guard let m = line.wholeMatch(of: Core.logPattern) else {
            appendLog(level: line.hasPrefix("error:") ? "ERROR" : "OUT", message: line, coalesce: !line.hasPrefix("error:"), recordEvent: false)
            return
        }
        guard !eventsConnected else { return }
        let (time, level, message) = (String(m.1), String(m.2), String(m.3))
        let log = appendLog(time: time, level: level, message: message, coalesce: level != "ERROR", recordEvent: false)
        if !usesConnectionAPI, let connection = connection(from: log) {
            connections.append(connection)
            if connections.count > maxLines { connections.removeFirst(connections.count - maxLines) }
        }
    }

    private func connection(from log: LogLine) -> Connection? {
        guard let c = log.message.wholeMatch(of: Core.connPattern) else { return nil }
        return Connection(id: log.id, time: log.time, proto: c.1 == nil ? "TCP" : "UDP",
                          target: String(c.2), policy: String(c.3), rule: String(c.4), outbound: String(c.5),
                          process: nil, src: nil)
    }

    @discardableResult
    func appendLog(time: String? = nil, level: String, message: String, coalesce: Bool = false, recordEvent: Bool = true) -> LogLine {
        // Per-connection failures belong to the high-frequency log. Only app
        // actions and resource/startup warnings enter the bounded event history.
        let resourceWarning = ["using stale cache", "using stale database cache", "startup cache refresh failed"]
            .contains { message.contains($0) }
        if AppEvents.needsImmediateAttention(message) {
            reportProblem(message)
        } else if ["WARN", "ERROR"].contains(level), recordEvent || resourceWarning {
            let error = FriendlyError.explain(message)
            events.post(level == "ERROR" ? .error : .warning,
                        title: error.headline, hint: error.hint, detail: message,
                        key: "problem." + (error.headline == "操作没有完成" ? message : error.headline))
        } else if level == "APP" || message.contains("proxy listening on") || message.contains("system routes and DNS restored") {
            let title: String
            if message.contains("proxy listening on") {
                title = message.replacingOccurrences(of: "HTTP proxy listening on ", with: "HTTP 代理服务已启动，监听于 ")
                    .replacingOccurrences(of: "SOCKS5 proxy listening on ", with: "SOCKS5 代理服务已启动，监听于 ")
            } else if message.contains("system routes and DNS restored") { title = "系统路由和 DNS 已恢复" }
            else if message.hasPrefix("started core as root") { title = "增强模式内核已启动" }
            else if message.hasPrefix("started core ") { title = "代理内核已启动" }
            else if message.hasPrefix("core exited with status 0") { title = "代理内核已停止" }
            else { title = message }
            events.post(.status, title: title, detail: title == message ? nil : message)
        }
        nextID += 1
        let t = time.map(Core.shortTime) ?? Core.clock.string(from: Date())
        let line = LogLine(id: nextID, time: t, level: level, message: message)
        pendingLogs.append(line)
        if pendingLogs.count > maxLines { pendingLogs.removeFirst(pendingLogs.count - maxLines) }
        if !coalesce { flushLogs() }
        else if logFlushTask == nil {
            logFlushTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.flushLogs()
            }
        }
        return line
    }

    func requestOrdinaryProxy() {
        _ = requestTakeover(.system, control: .systemProxy)
    }

    private func flushLogs() {
        logFlushTask?.cancel(); logFlushTask = nil
        guard !pendingLogs.isEmpty else { return }
        let next = Array((logs + pendingLogs).suffix(maxLines))
        pendingLogs = []
        logs = next
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// `2026-10-29T15:16:02Z` -> local `HH:mm:ss`.
    private static let isoClock = ISO8601DateFormatter()
    private static func shortTime(_ iso: String) -> String {
        return isoClock.date(from: iso).map { clock.string(from: $0) } ?? iso
    }
}

/// `1536` -> "1.5 KB".
/// Byte counts start at KB: "0 KB", "0.3 KB", "12 KB", "1.4 MB".
func formatBytes(_ n: Double) -> String {
    let units = ["KB", "MB", "GB", "TB"]
    var v = max(0, n.isFinite ? n : 0) / 1024
    var i = 0
    while v >= 1024 && i < units.count - 1 { v /= 1024; i += 1 }
    return String(format: v == 0 || v >= 10 ? "%.0f %@" : "%.1f %@", v, units[i])
}
