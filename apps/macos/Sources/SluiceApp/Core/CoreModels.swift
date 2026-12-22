import Combine
import AppKit
import Foundation
import NetworkExtension
import ServiceManagement
import SluiceMenuKit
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

    /// Whether recovery acts at all: a core that runs enhanced mode follows the network; a
    /// stopped one is started again while the system proxy still names Sluice, or when enhanced
    /// mode ended without being asked to, since the kill switch keeps the Mac offline until it
    /// is back. Counting only the system proxy, enhanced mode on its own
    /// stayed down after its core ended.
    static func recovers(sluiceProxy: Bool, enhancedRunning: Bool, enhancedEndedUnexpectedly: Bool) -> Bool {
        sluiceProxy || enhancedRunning || enhancedEndedUnexpectedly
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
        // How long the step took, written as every duration in the inspector ("120 ms", "5.0秒").
        let took = DisplayFormat.elapsed(milliseconds: ms.map(Int64.init))
        switch kind {
        case "rule": return L("命中规则 \(detail ?? "")，使用 \(node)")
        case "connected": return L("经 \(node) 建立连接，耗时 \(took)")
        case "failed": return L("经 \(node) 连接失败（\(took)）：\(detail ?? "")")
        case "timeout": return L("经 \(node) 连接超时（\(took)）")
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
        guardWords(detail) ?? L("出口守护：\(detail)")
    }

    /// The words for a reason the core's guard gives (`src/router/guard.rs`), nil for one this
    /// table does not know; `GuardReasonWordsTests` walks every reason the core can write.
    static func guardWords(_ detail: String) -> String? {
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
        // The check's own error classified as the activity page does (`CoreErrorSummary`): the raw
        // English is the step's help, never the line (“received corrupt message…”).
        if let m = match("could not check the exit of ([^:]+): (.*)") { return L("出口守护拦截：无法检测 \(node(m[0])) 的出口：\(CoreErrorSummary.text(m[1]))") }
        if let m = match("the exit of (.+) is not checked yet") { return L("出口守护拦截：\(node(m[0])) 的出口未检测") }
        if let m = match("the check of (.+) expired") { return L("出口守护拦截：\(node(m[0])) 的检测已过期") }
        if detail.hasPrefix("guarded UDP is blocked") { return L("出口守护已拦截 UDP，应用将改用 TCP") }
        if detail.hasPrefix("guarded ICMP is blocked") { return L("出口守护已拦截 ICMP") }
        if detail.hasPrefix("guarded IPv6 is blocked") { return L("出口守护已拦截 IPv6：无允许的 IPv6 出口") }
        if let m = match("policy (.+) has no node") { return L("出口守护拦截：策略 \(m[0]) 无节点") }
        // The rules send a guarded service directly: no exit to verify (it showed the raw English).
        // A non-breaking space keeps "规则 FINAL" on one line.
        if let m = match("(.+) sends it directly \\(rule (.+)\\)") {
            // Chinese also breaks between any two characters: a word joiner keeps 规则 whole.
            return L("出口守护拦截：\(node(m[0])) 直连发出（规则 \(m[1])）")
                .replacingOccurrences(of: "规则\u{00A0}", with: "规\u{2060}则\u{00A0}") }
        if let m = match("UDP transport (.+); use TCP") {
            let why: String = switch m[0] {
            case "unsupported": L("节点不支持 UDP")
            case "disabled": L("节点已停用 UDP")
            case "quic_blocked": L("节点拦截 QUIC")
            default: L("节点不能转发 UDP")
            }
            return String(format: L("出口守护已拦截 UDP：%@，应用将改用 TCP"), why)
        }
        if detail == "guarded UDP permits only QUIC on port 443" { return L("出口守护拦截：只允许 443 端口的 QUIC") }
        if detail == "conflicting guarded origin and outer server names" { return L("出口守护拦截：加密握手的外层名称属于另一项守护") }
        if let m = match("(.+) is blocked in strict mode; the app uses the system DNS instead") {
            let what: String = switch m[0] {
            case "DNS over TLS/QUIC (port 853)": L("853 端口的加密 DNS")
            case "a public DNS-over-HTTPS address": L("公共 DoH 地址")
            default: L("公共 DoH 服务")
            }
            return String(format: L("出口守护拦截：严格模式下不允许%@，应用改用系统 DNS"), what)
        }
        return nil
    }
}

/// How one connection ended, the one rule the status band, the request inspector and the
/// panel's 仅显示失败 filter share: a core that classifies failures (K4) says it in `failure`
/// alone; an older core's notes stand in. A success counts only once established.
enum ConnectionOutcome {
    static func failed(classified: Bool, failure: ConnectionFailure?, notes: [ConnectionNote]) -> Bool {
        classified ? failure != nil : notes.contains { $0.tone == "fail" }
    }

    /// Reached its target: it has a setup time, or the core noted it connected. One the core
    /// listed on deciding its route, still connecting, is neither a success nor a failure yet.
    static func established(connectMs: Int?, notes: [ConnectionNote]) -> Bool {
        connectMs != nil || notes.contains { $0.kind == "connected" }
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
    /// What the list shows of the HTTP request; nil where the core did not read one.
    var exchange: HTTPSummary? = nil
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
    /// Current rates in bytes per second while it is open; nil once it ended.
    var rateUp: UInt64? = nil
    var rateDown: UInt64? = nil
    /// Rule matching (with DNS for IP rules) and opening the outbound, in milliseconds.
    var ruleMs: Int? = nil
    var connectMs: Int? = nil
    var notes: [ConnectionNote] = []
    /// Why it failed (K4); nil when it did not, or the core is older than K4.
    var failure: ConnectionFailure? = nil
    /// The core sent the `failure` key (K4 cores always do, `null` without one): then `failure`
    /// alone says whether it failed, never the notes (`ConnectionOutcome`).
    var classifiesFailures = false

    enum CodingKeys: String, CodingKey {
        case failure, failureStage = "failure_stage"
        case id, network, target, src, policy, rule, outbound, process, up, down, url, http, pid, remote, country, asn, notes, ownRequest = "internal", hiddenOwner = "hidden_owner"
        case exchange
        case endMs = "end_ms", processPath = "process_path", peakUp = "peak_up", peakDown = "peak_down", ruleMs = "rule_ms", connectMs = "connect_ms"
        case rateUp = "rate_up", rateDown = "rate_down"
        case timeMs = "time_ms"
    }

    var policyChain: String { policy == outbound ? subscriptionNodeLabel(policy) : "\(subscriptionNodeLabel(policy)) → \(subscriptionNodeLabel(outbound))" }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [target, policy, outbound, subscriptionNodeLabel(outbound), process ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

extension Connection {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(Int.self, forKey: .id)
        let timeMs = try fields.decode(Int64.self, forKey: .timeMs)
        startMs = timeMs
        // The time stamp column: a fixed 24-hour clock ("14:58:03"); the user's 12-hour
        // preference would otherwise turn it into "凌晨 h:mm:ss".
        time = DisplayFormat.timestamp(Date(timeIntervalSince1970: Double(timeMs) / 1000))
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
        rateUp = try fields.decodeIfPresent(UInt64.self, forKey: .rateUp)
        rateDown = try fields.decodeIfPresent(UInt64.self, forKey: .rateDown)
        ruleMs = try fields.decodeIfPresent(Int.self, forKey: .ruleMs)
        connectMs = try fields.decodeIfPresent(Int.self, forKey: .connectMs)
        notes = try fields.decodeIfPresent([ConnectionNote].self, forKey: .notes) ?? []
        // Read on its own: a shape a newer core adds never makes the whole list unreadable.
        classifiesFailures = fields.contains(.failure)
        if classifiesFailures, (try? fields.decodeNil(forKey: .failure)) == false {
            let code = (try? fields.decodeIfPresent(String.self, forKey: .failure)) ?? nil
            let stage = (try? fields.decodeIfPresent(String.self, forKey: .failureStage)) ?? nil
            failure = ConnectionFailure(code: code ?? "", stage: stage)
        }
        up = try fields.decodeIfPresent(UInt64.self, forKey: .up)
        down = try fields.decodeIfPresent(UInt64.self, forKey: .down)
        url = try fields.decodeIfPresent(String.self, forKey: .url)
        hasHTTP = try fields.decodeIfPresent(Bool.self, forKey: .http) ?? false
        exchange = try? fields.decodeIfPresent(HTTPSummary.self, forKey: .exchange)
    }
}

/// An HTTP request as the panel's list shows it (`/v1/connections` `exchange`).
struct HTTPSummary: Decodable, Equatable {
    let method: String
    let status: Int?
    /// The response's media type, without parameters.
    let type: String?
    let requestBytes: UInt64
    let responseBytes: UInt64
    let durationMs: Int?
    let failed: Bool
    enum CodingKeys: String, CodingKey {
        case method, status, type, failed, requestBytes = "request_bytes", responseBytes = "response_bytes", durationMs = "duration_ms"
    }

    /// The kinds people filter by; the raw type is in the inspector.
    enum Kind: String, CaseIterable { case json, html, script, style, image, media, font, text, binary, other
        var title: String {
            switch self {
            case .json: "JSON"
            case .html: "HTML"
            case .script: "JS"
            case .style: "CSS"
            case .image: L("图片")
            case .media: L("音视频")
            case .font: L("字体")
            case .text: L("文本")
            case .binary: L("二进制")
            case .other: L("其他")
            }
        }
    }
    static func kind(of type: String) -> Kind {
        if type.hasSuffix("json") || type.contains("+json") { return .json }
        if type.contains("html") { return .html }
        if type.contains("javascript") || type.contains("ecmascript") { return .script }
        if type == "text/css" { return .style }
        if type.hasPrefix("image/") { return .image }
        if type.hasPrefix("audio/") || type.hasPrefix("video/") || type.contains("mpegurl") { return .media }
        if type.hasPrefix("font/") || type.contains("font") { return .font }
        if type.hasPrefix("text/") || type.hasSuffix("xml") || type.contains("x-www-form-urlencoded") { return .text }
        if type.contains("octet-stream") || type.contains("protobuf") || type.contains("grpc") || type.contains("zip") || type.contains("pdf") { return .binary }
        return .other
    }
    var kind: Kind? { type.map(Self.kind) }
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
    /// `allow-lan`: the listeners also take this network's devices (their host becomes 0.0.0.0).
    var allowLan = false
    var gatewayMode = false
    private var tunSettings: [String: String] = [:]
    /// Nodes in [Proxy] and subscriptions in [Subscription].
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
            guard section == "General", let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "api-listen": apiListen = value; apiPort = Int(value.split(separator: ":").last ?? "")
            case "http-listen": httpListen = value
            case "socks5-listen": socksListen = value
            case "ipv6": ipv6Enabled = value == "true" || value == "1"
            case "enhanced-mode": enhancedMode = value == "true" || value == "1"
            case "allow-lan": allowLan = value == "true" || value == "1"
            case "gateway-mode": gatewayMode = value == "true" || value == "1"
            case "enhanced-backend": networkExtension = value == "network-extension"
            case "tun-mtu", "fake-ip-range", "dns-server", "tun-included-routes", "tun-excluded-routes": tunSettings[key] = value
            default: break
            }
        }
    }

    func requiresRestart(comparedTo running: ConfigSummary) -> Bool {
        apiListen != running.apiListen || httpListen != running.httpListen || allowLan != running.allowLan || gatewayMode != running.gatewayMode
            || socksListen != running.socksListen || enhancedMode != running.enhancedMode || networkExtension != running.networkExtension || tunSettings != running.tunSettings
    }
}

/// Whether a status change of the system tunnel means it ended without Sluice stopping it.
enum NetworkExtensionLiveness {
    static func ended(status: NEVPNStatus, active: Bool, stopping: Bool, running: Bool) -> Bool {
        active && running && !stopping && (status == .disconnected || status == .invalid)
    }
}
