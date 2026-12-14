import Foundation

/// Readings the activity page derives from what the core already reports
/// (`docs/design-system.md` 7.4). Pure functions: the page only shows their results.
enum ActivityFacts {
    struct FailingTarget: Equatable {
        let host: String
        let count: Int
        /// Most of its failures were timeouts (else connection failures).
        var timedOut = false
        /// The exit most of them took (`DIRECT`, a node's reference).
        var outbound: String?
    }

    /// Hosts that failed at least `minimum` times in the last `window`, most failures first, at
    /// most `limit`. A failure is a connection the core noted as failed or timed out; a REJECT by
    /// rule (ad and tracker blocking) is the user's intent, never a failure, and neither is a
    /// connection the egress guard held back on purpose.
    static func failingTargets(_ connections: [Connection], now: Date, window: TimeInterval = 600,
                               minimum: Int = 2, limit: Int = 3) -> [FailingTarget] {
        let since = Int64((now.timeIntervalSince1970 - window) * 1000)
        var counts: [String: Int] = [:], timeouts: [String: Int] = [:], exits: [String: [String: Int]] = [:]
        for connection in connections where !Outbound.isReject(connection.outbound) {
            guard (connection.endMs ?? connection.startMs) >= since,
                  connection.notes.contains(where: { $0.kind == "failed" || $0.kind == "timeout" }) else { continue }
            let host = DashboardRequest.host(of: connection.target)
            counts[host, default: 0] += 1
            if connection.notes.contains(where: { $0.kind == "timeout" }) { timeouts[host, default: 0] += 1 }
            exits[host, default: [:]][connection.outbound, default: 0] += 1
        }
        return counts.filter { $0.value >= minimum }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(limit).map { host, count in
                let via = exits[host]?.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
                return FailingTarget(host: host, count: count, timedOut: (timeouts[host] ?? 0) * 2 > count, outbound: via)
            }
    }

    /// The failing targets the status band lists (7.4): rows are structure, so they change
    /// slowly while the counts in them change in place, as the exit flow's rows do. A target
    /// joins at the end (rows never reorder by count), stays until it has been out of the list
    /// for `hold` seconds, and a newcomer waits while all `limit` rows are taken. Read fresh each
    /// second over a sliding ten minutes, the list crossed its threshold of two back and forth
    /// and reordered by count: each time a row came or went the page below moved by one row.
    struct FailingHold {
        static let hold: TimeInterval = 60
        private(set) var shown: [FailingTarget] = []
        private var lastSeen: [String: Date] = [:]

        /// `current` from `failingTargets` (any length), or nil while the core is not running:
        /// nothing can be failing then, and the rows go at once.
        mutating func update(_ current: [FailingTarget]?, now: Date, limit: Int = 3) -> [FailingTarget] {
            guard let current else { shown = []; lastSeen = [:]; return shown }
            let byHost = Dictionary(current.map { ($0.host, $0) }, uniquingKeysWith: { a, _ in a })
            for target in current { lastSeen[target.host] = now }
            shown = shown.compactMap { row in
                if let fresh = byHost[row.host] { return fresh }
                return now.timeIntervalSince(lastSeen[row.host] ?? .distantPast) < Self.hold ? row : nil
            }
            for target in current where shown.count < limit && !shown.contains(where: { $0.host == target.host }) {
                shown.append(target)
            }
            let kept = Set(shown.map(\.host))
            lastSeen = lastSeen.filter { kept.contains($0.key) || byHost[$0.key] != nil }
            return shown
        }
    }

    /// Where an app's traffic goes: all through a proxy, all direct, or both.
    enum Route: Equatable { case proxy, direct, mixed }

    struct Flow {
        let app: String
        let outbound: String
        let rate: Double
    }

    struct AppUse: Equatable {
        let app: String
        let rate: Double
        let route: Route
    }

    /// The busiest apps by current rate, each with where its traffic goes. Rejected connections
    /// carry nothing and say nothing about the route, so they are left out.
    static func busiestApps(_ flows: [Flow], limit: Int = 3) -> [AppUse] {
        var rate: [String: Double] = [:]
        var proxied: Set<String> = [], direct: Set<String> = []
        for flow in flows {
            if Outbound.isReject(flow.outbound) { continue }
            rate[flow.app, default: 0] += max(0, flow.rate)
            if Outbound.isDirect(flow.outbound) { direct.insert(flow.app) } else { proxied.insert(flow.app) }
        }
        return rate.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(limit).map { app, rate in
                let route: Route = proxied.contains(app) && direct.contains(app) ? .mixed : direct.contains(app) ? .direct : .proxy
                return AppUse(app: app, rate: rate, route: route)
            }
    }
}
