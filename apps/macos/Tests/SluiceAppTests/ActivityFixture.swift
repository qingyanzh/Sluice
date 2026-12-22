import Foundation
@testable import SluiceApp

/// The activity page's state for snapshots, built from fixed inputs instead of the core's live
/// reads: draw it with `ActivityView(pane:nodesIntent:inspection:live: false)`, so the picture
/// does not depend on when the first reads, the IP lookup or the catalog land.
enum ActivityFixture {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Two apps through the default exit (香港 01 in Proxy) and one direct, read for `seconds`
    /// seconds at fixed times; one host failing on the default exit.
    /// `quality` and `services`: K1 and K3 by node, as the page passes them (`ExitFlowTracker.Input`).
    @MainActor static func inspection(seconds: Int = 4, guards: [ExitFlowModel.Guard] = [],
                                      failing: [ActivityFacts.FailingTarget]? = [.init(host: "api.example.com", count: 3, reason: .timedOut, outbound: "HK")],
                                      quality: [String: ConnectionQuality] = [:], services: [String: [ServiceProblem]] = [:])
        -> ActivityInspection {
        let inspection = ActivityInspection()
        var clock: TimeInterval = 0
        inspection.uptime = { clock }
        for second in 0..<seconds {
            let moved = UInt64(second + 1)
            let at = start.addingTimeInterval(Double(second))
            let connections: [ExitFlowTracker.Connection] = [
                .init(id: 1, app: "Safari", policy: "Proxy", chain: ["Proxy"], outbound: "HK", up: moved * 20_000, down: moved * 1_200_000, opened: start),
                .init(id: 2, app: "Mail", policy: "Proxy", chain: ["Proxy"], outbound: "HK", up: moved * 8_000, down: moved * 300_000, opened: start),
                .init(id: 3, app: "Music", policy: "DIRECT", chain: ["DIRECT"], outbound: "DIRECT", up: moved * 2_000, down: moved * 150_000, opened: start),
            ]
            var input = ExitFlowTracker.Input(now: at, measuredAt: at, connections: connections, guards: guards,
                                              defaultNode: "HK", defaultIP: "203.0.113.8", defaultGroup: "Proxy", names: ["HK": "🇭🇰 香港 01"])
            input.quality = quality
            input.services = services
            clock = Double(second)
            inspection.update(input, failing: failing, animated: false)
        }
        return inspection
    }

    /// K1–K4 together on the page: the default exit's real connections need attention and one
    /// service through it is region restricted; a host failing at the node by K4's code.
    @MainActor static func k1k4() -> ActivityInspection {
        inspection(failing: [.init(host: "api.example.com", count: 5, reason: .code(.init(code: .timeout, stage: .node)), outbound: "HK"),
                             .init(host: "10.77.0.3", count: 2, reason: .code(.init(code: .refused, stage: .target)), outbound: "DIRECT")],
                   quality: ["HK": ConnectionQuality(outbound: "HK", total: 24, success: 19, nodeFailures: 2, successRate: 0.904, connectMs: 420, verdict: "attention")],
                   services: ["HK": [ServiceProblem(name: "ChatGPT", restricted: true)]])
    }

    /// The “服务” group with each result the core can give.
    static let services: [CheckedService] = [
        .init(id: "chatgpt", name: "ChatGPT", guarded: true), .init(id: "claude", name: "Claude", guarded: true),
        .init(id: "gemini", name: "Gemini"), .init(id: "netflix", name: "Netflix"), .init(id: "youtube", name: "YouTube"),
    ]
    static var serviceResults: [String: ServiceCheckResult] {
        let at = Int64(Calendar.current.startOfDay(for: Date()).addingTimeInterval(9 * 3600 + 41 * 60).timeIntervalSince1970 * 1000)
        func r(_ name: String, _ status: ServiceCheckResult.Status, node: String = "HK", evidence: ServiceCheckResult.Evidence = .init(),
               skipped: String? = nil) -> ServiceCheckResult {
            ServiceCheckResult(name: name, url: "https://example.com/", status: status, route: .init(rule: "FINAL", policy: "Proxy", outbound: node),
                               evidence: evidence, checkedAt: skipped == nil ? at : nil, networkGeneration: 1, skipped: skipped)
        }
        return ["chatgpt": r("ChatGPT", .available),
                "claude": r("Claude", .regionRestricted, evidence: .init(httpStatus: 302, redirectTarget: "/unavailable", feature: "claude.unavailable_redirect")),
                "gemini": r("Gemini", .unavailable, node: "DIRECT", evidence: .init(failureCode: "connection.tls", failureStage: "target")),
                "netflix": r("Netflix", .timeout, evidence: .init(failureCode: "connection.timeout", failureStage: "node")),
                "youtube": r("YouTube", .unavailable, skipped: "capacity")]
    }

    /// The DNS group: some queries sent directly, with causes past three, system calls and Fake IP.
    static let dnsMixed = DNSPrivacy(verdict: "mixed", facts: .init(observed: true, complete: false, localQueries: 12, remoteQueries: 30,
                                                                     localTargetQueries: 9, localBootstrapQueries: 3, fakeIPAnswers: 41,
                                                                     systemResolverCalls: 2, causesTruncated: true, omittedCauseOccurrences: 5),
                                     localCauses: [.init(kind: "rule", name: "GEOIP,CN,DIRECT", purpose: "target", queries: 7),
                                                   .init(kind: "upstream", name: "223.5.5.5:53", purpose: "target", queries: 9),
                                                   .init(kind: "config", name: "dns-bootstrap-server", purpose: "bootstrap", queries: 3),
                                                   .init(kind: "host", name: "*.lan", purpose: "target", queries: 1)])
    static let dnsQuiet = DNSPrivacy(verdict: "proxied", facts: .init(observed: false), localCauses: [])
}

/// The approved design's sample (docs/design/activity/activity.html) in the app's own models:
/// four exits, nine apps, one figure for each fact, so the page can be laid beside the design.
extension ActivityFixture {
    private struct Line { let id: UInt64, app: String, policy: String, node: String, down: UInt64, up: UInt64, total: UInt64 }
    private static let hk = "🇭🇰 香港 01", us = "🇺🇸 美国 02", jp = "🇯🇵 日本 03"
    /// Rates in KB/s, this run's totals in tenths of a GB.
    private static let lines: [Line] = [
        .init(id: 1, app: "Google Chrome", policy: "Proxy", node: hk, down: 2310, up: 60, total: 56),
        .init(id: 2, app: "Slack", policy: "Proxy", node: hk, down: 420, up: 15, total: 7),
        .init(id: 3, app: "Mail", policy: "Proxy", node: hk, down: 210, up: 6, total: 4),
        .init(id: 4, app: "ChatGPT", policy: "AI", node: us, down: 860, up: 20, total: 12),
        .init(id: 5, app: "Claude", policy: "AI", node: us, down: 310, up: 10, total: 9),
        .init(id: 6, app: "Google Chrome", policy: "AI", node: us, down: 200, up: 4, total: 5),
        .init(id: 7, app: "YouTube", policy: "媒体", node: jp, down: 820, up: 21, total: 32),
        .init(id: 8, app: "WeChat", policy: "DIRECT", node: "DIRECT", down: 150, up: 4, total: 8),
        .init(id: 9, app: "Music", policy: "DIRECT", node: "DIRECT", down: 80, up: 1, total: 4),
        .init(id: 10, app: "Calendar", policy: "DIRECT", node: "DIRECT", down: 10, up: 1, total: 1),
    ]

    @MainActor static func design(problem: Bool = false) -> ActivityInspection {
        let inspection = ActivityInspection()
        var clock: TimeInterval = 0
        inspection.uptime = { clock }
        // Checked before and due again: the guard holds its requests until the check passes.
        let verdict = GuardNodeVerdict(kind: problem ? .recheck : .passed, word: problem ? "待重新核实" : "已核实")
        for second in 0..<6 {
            let at = start.addingTimeInterval(Double(second)), moved = UInt64(second + 1) * 1024
            let connections = lines.map { line in
                ExitFlowTracker.Connection(id: line.id, app: line.app, policy: line.policy, chain: [line.policy], outbound: line.node,
                                           up: moved * line.up, down: moved * line.down, opened: start)
            }
            var input = ExitFlowTracker.Input(now: at, measuredAt: at, connections: connections,
                                              guards: [.init(name: "chatgpt", policy: "AI", currentNode: us, exitIPs: [us: ["198.51.100.24"]], verdicts: [us: verdict])],
                                              defaultNode: hk, defaultIP: "203.0.113.18", defaultGroup: "Proxy")
            // Every app by name: the fixture's nine are more than the automatic list draws.
            input.mode = .all
            clock = Double(second)
            inspection.update(input, failing: problem ? [.init(host: "api.example.com", count: 5, reason: .code(.init(code: .timeout, stage: .node)), outbound: hk)] : [],
                              animated: false)
        }
        return inspection
    }

    static func designStats() throws -> TrafficStats {
        let gb: UInt64 = 1 << 30
        func rate(_ second: Int, _ index: Int) -> Double {
            // A minute with a dip in it, ending at the rates above.
            let wave = 1 + 0.18 * sin(Double(second) / 7 + Double(index)) - (32...41 ~= second ? 0.28 : 0)
            return second >= 57 ? 1 : wave * 0.92
        }
        func nodes(_ second: Int, seconds: UInt64) -> [[String: Any]] {
            [hk, us, jp, "DIRECT"].enumerated().map { index, node in
                let down = lines.filter { $0.node == node }.reduce(UInt64(0)) { $0 + $1.down }, up = lines.filter { $0.node == node }.reduce(UInt64(0)) { $0 + $1.up }
                return ["node": node, "up": up * 1024 * seconds, "down": UInt64(Double(down * 1024 * seconds) * rate(second % 60, index))]
            }
        }
        func sum(_ nodes: [[String: Any]], _ key: String) -> UInt64 { nodes.reduce(0) { $0 + ($1[key] as? UInt64 ?? 0) } }
        // Now, not `start`: the run's length counts from the real clock.
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        let history: [[String: Any]] = (0..<600).map { i in
            let part = nodes(i, seconds: 1)
            return ["time_ms": now - UInt64(599 - i) * 1000, "up": sum(part, "up"), "down": sum(part, "down"), "policies": [Any](), "nodes": part]
        }
        let run: [[String: Any]] = (0..<100).map { i in
            let part = nodes(i, seconds: 80)
            return ["time_ms": now - UInt64(100 - i) * 80_000, "secs": 80.0, "up": sum(part, "up"), "down": sum(part, "down"), "nodes": part]
        }
        let apps: [[String: Any]] = lines.map { ["process": $0.app, "outbound": $0.node, "policy": $0.policy, "up": 0, "down": $0.total * gb / 10] }
        let totals: [[String: Any]] = [hk, us, jp, "DIRECT"].map { node in
            ["name": node, "up": 0, "down": lines.filter { $0.node == node }.reduce(UInt64(0)) { $0 + $1.total * gb / 10 }]
        }
        let body: [String: Any] = ["up": 0, "down": lines.reduce(UInt64(0)) { $0 + $1.total * gb / 10 }, "active": 23, "policies": [Any](), "nodes": totals, "apps": apps,
                                   "history": history, "run": run, "quality": [String: Any](),
                                   "quality_total": ["total": 857, "success": 845, "node_failures": 12, "success_rate": 0.986, "connect_ms": 82, "verdict": "ok"]]
        return try JSONDecoder().decode(TrafficStats.self, from: JSONSerialization.data(withJSONObject: body))
    }

    /// `core` as a running Mac with the design's traffic; `problem`: its subscription ends in three days.
    @MainActor static func fill(_ core: Core, problem: Bool) throws {
        core.state = .running
        core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
        core.systemProxyOn = true
        try (String(contentsOfFile: core.configPath, encoding: .utf8) + "\n[Proxy]\nHK = socks5, 127.0.0.1, 1080\n").write(toFile: core.configPath, atomically: true, encoding: .utf8)
        core.refreshSummary()
        core.receiveCoreNetwork(connectivity: nil, path: NetworkPathTests.path(verdict: .init(layer: nil, state: .ok)))
        core.stats = try designStats()
        core.catalogNodes = [hk, us, jp].enumerated().map { SubscriptionNode(id: $1, name: $1, source: "魔戒", kind: "Trojan", server: "n\($0).example.net", port: 443) }
        core.nodeLatencies = [hk: 42, us: 168, jp: 88]
        core.localAddresses = { [LocalIPAddress(interface: "en0", address: "192.168.1.20", interfaceName: "Wi-Fi", interfaceSymbol: "wifi")] }
        core.ipLookup = { _ in throw URLError(.cannotConnectToHost) }
        let day = 86_400, now = Int(Date().timeIntervalSince1970)
        core.subscriptions = try JSONDecoder().decode([SubscriptionStatus].self, from: Data(#"""
        [{"group":"魔戒","url":"x","download":200000000000,"total":352000000000,"expire":\#(now + 40 * day),"node_count":28},
         {"group":"RESIP","url":"y","download":\#(problem ? 49_392_123_904 : 10_000_000_000),"total":53687091200,"expire":\#(now + (problem ? 3 : 60) * day - 3600),"node_count":6}]
        """#.utf8))
        core.activeConnections = try JSONDecoder().decode([ActiveConnection].self, from: Data(("[" + (0..<23).map {
            let line = lines[$0 % lines.count]
            return #"{"id":\#($0),"start_ms":0,"network":"tcp","target":"example.com:443","rule":"MATCH","policy":"\#(line.policy)","chain":["\#(line.policy)"],"outbound":"\#(line.node)","process":"\#(line.app)","up":0,"down":0,"rate_up":0,"rate_down":0}"#
        }.joined(separator: ",") + "]").utf8))
    }
}
