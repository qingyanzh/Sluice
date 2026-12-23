import Foundation

/// `/v1/stats`: totals are bytes since core start; history values are bytes/second.
struct TrafficStats: Decodable {
    let up: UInt64
    let down: UInt64
    let active: Int
    let policies: [TrafficTotal]
    let nodes: [TrafficTotal]
    /// Per client process, exit and policy since the core started; nil from a core before it.
    var apps: [AppTrafficTotal]? = nil
    let history: [TrafficStatsSample]
    /// Each outbound's real connections over five minutes (K1, `stats::quality`), keyed by the
    /// outbound's or the group's name; nil from a core before K1. Words only through
    /// `ConnectionQualityReading`.
    var quality: [String: ConnectionQuality]? = nil
    /// The same over every outbound's connections together; nil from a core before it.
    var qualityTotal: ConnectionQuality? = nil
    /// The whole run in equal spans, oldest first (the activity page's “本次” chart); empty from
    /// a core before it.
    var run: [TrafficRunSpan] = []

    func rates(for policy: String?) -> [TrafficRatePoint] {
        history.map { sample in
            let rates = policy.flatMap { name in sample.policies.first { $0.policy == name } }
            return TrafficRatePoint(
                time: Date(timeIntervalSince1970: Double(sample.timeMs) / 1000),
                up: Double(policy == nil ? sample.up : rates?.up ?? 0),
                down: Double(policy == nil ? sample.down : rates?.down ?? 0)
            )
        }
    }
}

extension TrafficStats {
    private enum CodingKeys: String, CodingKey { case up, down, active, policies, nodes, apps, history, quality, run, qualityTotal = "quality_total" }
    /// One entry of `quality`, read on its own: a shape a newer core adds drops that entry, never
    /// the whole read (the totals and history ride on the same answer).
    private struct LossyQuality: Decodable {
        let value: ConnectionQuality?
        init(from decoder: Decoder) throws { value = try? ConnectionQuality(from: decoder) }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(up: try c.decode(UInt64.self, forKey: .up), down: try c.decode(UInt64.self, forKey: .down),
                  active: try c.decode(Int.self, forKey: .active), policies: try c.decode([TrafficTotal].self, forKey: .policies),
                  nodes: try c.decode([TrafficTotal].self, forKey: .nodes), apps: try c.decodeIfPresent([AppTrafficTotal].self, forKey: .apps),
                  history: try c.decode([TrafficStatsSample].self, forKey: .history),
                  quality: ((try? c.decodeIfPresent([String: LossyQuality].self, forKey: .quality)) ?? nil)?.compactMapValues(\.value),
                  qualityTotal: (try? c.decodeIfPresent(LossyQuality.self, forKey: .qualityTotal))??.value,
                  run: (try? c.decodeIfPresent([TrafficRunSpan].self, forKey: .run)) ?? [])
    }
}

/// One outbound's real connections over the last five minutes, as the core judged them (K1).
/// The app never re-judges them: `verdict` is the core's, and the figures are readings.
struct ConnectionQuality: Decodable, Equatable {
    /// The leaf node this entry reads (a group's entry is its current node's).
    var outbound: String
    /// Attempts finished in the window, target failures included.
    var total: Int
    var success: Int
    var nodeFailures: Int
    /// success / (success + node failures); nil without such attempts.
    var successRate: Double?
    /// Median setup time of the successful connections, in ms; nil when unmeasured.
    var connectMs: Double?
    /// `ok`, `attention`, `problem`; nil below ten attempts, or a name a newer core added.
    var verdict: String?

    var targetFailures: Int { max(0, total - success - nodeFailures) }

    enum CodingKeys: String, CodingKey {
        case outbound, total, success, verdict
        case nodeFailures = "node_failures", successRate = "success_rate", connectMs = "connect_ms"
    }
}

extension ConnectionQuality {
    /// The summary over every outbound (`quality_total`) names none.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(outbound: try c.decodeIfPresent(String.self, forKey: .outbound) ?? "", total: try c.decode(Int.self, forKey: .total),
                  success: try c.decode(Int.self, forKey: .success), nodeFailures: try c.decode(Int.self, forKey: .nodeFailures),
                  successRate: try c.decodeIfPresent(Double.self, forKey: .successRate),
                  connectMs: try c.decodeIfPresent(Double.self, forKey: .connectMs), verdict: try c.decodeIfPresent(String.self, forKey: .verdict))
    }
}

/// One app through one exit by one policy, since the core started (`/v1/stats` `apps`).
struct AppTrafficTotal: Decodable, Equatable {
    /// The client process's name; nil when the core never identified it.
    let process: String?
    let outbound: String
    let policy: String
    let up: UInt64
    let down: UInt64
    /// What is known of a client without a process, as a request's record says it; nil from a core
    /// before them, which counted all of these under no name.
    var ownRequest: Bool?
    var hiddenOwner: Bool?
    var src: String?

    /// The client these bytes are listed under, the same as its requests'.
    var client: String? { AppNames.client(name: process, path: nil, ownRequest: ownRequest ?? false, src: src, hidden: hiddenOwner ?? false) }

    enum CodingKeys: String, CodingKey {
        case process, outbound, policy, up, down, src
        case ownRequest = "internal", hiddenOwner = "hidden_owner"
    }
}

struct TrafficTotal: Decodable, Identifiable {
    let name: String
    let up: UInt64
    let down: UInt64
    var id: String { name }
}

struct TrafficStatsSample: Decodable {
    let timeMs: UInt64
    let up: UInt64
    let down: UInt64
    let policies: [PolicyRate]
    /// By node (`DIRECT` too), only those that moved data; nil from a core before it.
    var nodes: [NodeRate]? = nil

    enum CodingKeys: String, CodingKey {
        case timeMs = "time_ms"
        case up, down, policies, nodes
    }
}

struct NodeRate: Decodable, Equatable {
    let node: String
    let up: UInt64
    let down: UInt64
}

/// One span of the run (`/v1/stats` `run`): bytes moved in `secs` seconds from `timeMs`.
struct TrafficRunSpan: Decodable, Equatable {
    let timeMs: UInt64
    let secs: Double
    let up: UInt64
    let down: UInt64
    let nodes: [NodeRate]

    enum CodingKeys: String, CodingKey {
        case timeMs = "time_ms"
        case secs, up, down, nodes
    }
}

struct PolicyRate: Decodable {
    let policy: String
    let up: UInt64
    let down: UInt64
}

struct TrafficRatePoint: Identifiable {
    let time: Date
    let up: Double
    let down: Double
    var id: Date { time }
}

/// A memory-only, 600-second ring for older cores. Keep one observation per second
/// at most, using elapsed time between successful traffic reads (including idle reads).
/// Gaps remain gaps; a counter reset starts a new history rather than spiking a rate.
struct TrafficHistory {
    static let capacity = 600
    private var storage = [TrafficRatePoint?](repeating: nil, count: capacity)
    private var head = 0
    private var count = 0
    private var baseline: (traffic: Traffic, time: Date)?

    var samples: [TrafficRatePoint] {
        (0..<count).compactMap { storage[(head + $0) % Self.capacity] }
    }

    mutating func record(_ traffic: Traffic, at time: Date) {
        guard time.timeIntervalSince1970.isFinite else { return }
        guard let previous = baseline else {
            baseline = (traffic, time)
            return
        }
        let elapsed = time.timeIntervalSince(previous.time)
        guard elapsed > 0 else { return }
        if traffic.up < previous.traffic.up || traffic.down < previous.traffic.down {
            self = TrafficHistory()
            baseline = (traffic, time)
            return
        }
        guard elapsed >= 1 else { return }
        let sample = TrafficRatePoint(time: time,
                                      up: Double(traffic.up - previous.traffic.up) / elapsed,
                                      down: Double(traffic.down - previous.traffic.down) / elapsed)
        while count > 0, let oldest = storage[head], time.timeIntervalSince(oldest.time) >= 600 {
            storage[head] = nil
            head = (head + 1) % Self.capacity
            count -= 1
        }
        if count == Self.capacity {
            storage[head] = sample
            head = (head + 1) % Self.capacity
        } else {
            storage[(head + count) % Self.capacity] = sample
            count += 1
        }
        baseline = (traffic, time)
    }
}

/// Persisted byte counters saturate rather than trapping or wrapping after aggregation.
enum ByteCount {
    static func adding(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : value
    }
}
