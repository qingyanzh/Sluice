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
                .init(id: 1, app: "com.apple.Safari", policy: "Proxy", chain: ["Proxy"], outbound: "HK", up: moved * 20_000, down: moved * 1_200_000, opened: start),
                .init(id: 2, app: "com.openai.chat", policy: "Proxy", chain: ["Proxy"], outbound: "HK", up: moved * 8_000, down: moved * 300_000, opened: start),
                .init(id: 3, app: "com.apple.Music", policy: "DIRECT", chain: ["DIRECT"], outbound: "DIRECT", up: moved * 2_000, down: moved * 150_000, opened: start),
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
