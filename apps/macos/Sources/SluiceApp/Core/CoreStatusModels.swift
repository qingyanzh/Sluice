import Foundation
import SluiceMenuKit
import SluiceHelperShared

// What the core says about itself and the network (`/v1/status`, `/v1/events`).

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
/// lowest failed layer. The app shows it and never recomputes it. The names are `resources/network-path.txt`; `NetworkPathContractTests`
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
        case "check/guard-routing": "出口守护：现有连接的出口"
        case "check/guard-sockets": "出口守护：绕过守护的连接"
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
        case "not_applicable": "无需检查"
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
    /// ("uid 501") stay in the hover help and the diagnostics bundle.
    var readableDetail: String? {
        guard let detail, !detail.isEmpty, !detail.contains("="), !detail.hasPrefix("uid ") else { return nil }
        return detail
    }
    /// States worth a second look: a fallback or an error (a fake-IP table that cannot be kept
    /// across restarts is one: apps that cached an answer lose it when the core restarts).
    var needsAttention: Bool { state == "error" || state == "degraded" || state == "unknown" || state == "in-process" || state == "memory" }
}
