import Foundation
import SluiceMenuKit

/// Open TCP connections and routed UDP flows; recent routing decisions use a separate ID namespace.
struct ActiveConnection: Decodable, Identifiable, Equatable {
    let id: UInt64
    let startMs: UInt64
    let network: String
    let target: String
    let src: String?
    let rule: String
    let policy: String
    let chain: [String]
    let outbound: String
    let process: String?
    let up: UInt64
    let down: UInt64
    let rateUp: UInt64
    let rateDown: UInt64
    var pid: Int? = nil
    var processPath: String? = nil
    var peakUp: UInt64 = 0
    var peakDown: UInt64 = 0

    enum CodingKeys: String, CodingKey {
        case id, network, target, src, rule, policy, chain, outbound, process, up, down, pid, ownRequest = "internal", hiddenOwner = "hidden_owner"
        case startMs = "start_ms", rateUp = "rate_up", rateDown = "rate_down", processPath = "process_path", peakUp = "peak_up", peakDown = "peak_down"
    }

    init(from decoder: Decoder) throws {
        let f = try decoder.container(keyedBy: CodingKeys.self)
        id = try f.decode(UInt64.self, forKey: .id); startMs = try f.decode(UInt64.self, forKey: .startMs)
        network = try f.decode(String.self, forKey: .network); target = try f.decode(String.self, forKey: .target)
        src = try f.decodeIfPresent(String.self, forKey: .src); rule = try f.decode(String.self, forKey: .rule)
        policy = try f.decode(String.self, forKey: .policy); chain = try f.decodeIfPresent([String].self, forKey: .chain) ?? []
        outbound = try f.decode(String.self, forKey: .outbound)
        up = try f.decode(UInt64.self, forKey: .up); down = try f.decode(UInt64.self, forKey: .down)
        rateUp = try f.decodeIfPresent(UInt64.self, forKey: .rateUp) ?? 0; rateDown = try f.decodeIfPresent(UInt64.self, forKey: .rateDown) ?? 0
        pid = try f.decodeIfPresent(Int.self, forKey: .pid)
        peakUp = try f.decodeIfPresent(UInt64.self, forKey: .peakUp) ?? 0
        peakDown = try f.decodeIfPresent(UInt64.self, forKey: .peakDown) ?? 0
        processPath = try f.decodeIfPresent(String.self, forKey: .processPath)
        process = AppNames.client(name: try f.decodeIfPresent(String.self, forKey: .process), path: processPath,
                                  ownRequest: try f.decodeIfPresent(Bool.self, forKey: .ownRequest) ?? false, src: src,
                                  hidden: try f.decodeIfPresent(Bool.self, forKey: .hiddenOwner) ?? false, pid: pid)
    }

    var policyChain: String { chain.map(subscriptionNodeLabel).joined(separator: " → ") }

    func matches(_ query: String) -> Bool {
        query.isEmpty || ([target, src ?? "", rule, policy, outbound, subscriptionNodeLabel(outbound), process ?? ""] + chain + chain.map(subscriptionNodeLabel))
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func displayOrder(_ lhs: Self, _ rhs: Self) -> Bool {
        (lhs.startMs, lhs.id) < (rhs.startMs, rhs.id)
    }

    /// `list` (in display order) with this connection at its place: looked for from the end, where
    /// a new one nearly always goes. Sorting the whole list for each event took most of the main
    /// thread on a busy Mac (VM 12-19).
    static func placing(_ connection: Self, in list: [Self]) -> [Self] {
        var list = list
        if let known = list.lastIndex(where: { $0.id == connection.id }) { list.remove(at: known) }
        list.insert(connection, at: list.lastIndex { displayOrder($0, connection) }.map { $0 + 1 } ?? 0)
        return list
    }

    /// Open/close events received during a snapshot request take precedence over
    /// that response. Merge individual IDs so busy streams cannot starve refreshes.
    static func reconcile(_ snapshot: [Self], current: [Self], changedIDs: Set<UInt64>) -> [Self] {
        let currentByID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var merged = Dictionary(snapshot.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for id in changedIDs { merged[id] = currentByID[id] }
        return merged.values.sorted(by: displayOrder)
    }
}

struct NodeTestResult: Decodable, Equatable {
    let node: String
    let outbound: String?
    let ok: Bool
    /// Until the node took the request (`connect_ms`); not comparable across protocols.
    let connectMs: UInt64?
    /// `latency_ms`: the first response, the one figure of cores before the three readings.
    let latencyMs: Int?
    let status: Int?
    let error: String?
    var testURL: String? = nil
    var firstResponseMs: Int? = nil
    /// The round trip of a second request on the same connection: the app's “延迟”.
    var rttMs: Int? = nil
    /// Why a passing test has no round trip, in the core's words.
    var rttUnavailable: String? = nil

    enum CodingKeys: String, CodingKey {
        case node, outbound, ok, status, error
        case connectMs = "connect_ms", latencyMs = "latency_ms"
        case testURL = "test_url"
        case firstResponseMs = "first_response_ms", rttMs = "rtt_ms", rttUnavailable = "rtt_unavailable"
    }

    /// Whether the core gave the three readings (2026-12-11 on); before, `latency_ms` was all.
    private var hasReadings: Bool { firstResponseMs != nil || rttMs != nil || rttUnavailable != nil }

    /// The latency the app shows for this test (`LatencyValue`), the one place it is derived:
    /// the round trip; a pass without one is `noRoundTrip`, never the first response. An older
    /// core's single figure stands as it is.
    var shownLatency: Int {
        guard ok else { return LatencyValue.failed }
        guard hasReadings else { return latencyMs ?? LatencyValue.failed }
        return Self.shown(ok: true, rtt: rttMs) ?? LatencyValue.failed
    }

    static func shown(ok: Bool?, rtt: Int?) -> Int? {
        switch ok {
        case nil: nil
        case false?: LatencyValue.failed
        case true?: rtt ?? LatencyValue.noRoundTrip
        }
    }
}

extension NodeTestResult {
    /// A group test's answer for one option, as a test of that option.
    init(_ option: GroupOption, testURL: String?) {
        let passed = LatencyClassification(milliseconds: option.latencyMs).passed
        self.init(node: option.name, outbound: nil, ok: passed, connectMs: option.connectMs.map { UInt64(max(0, $0)) },
                  latencyMs: option.firstResponseMs ?? (passed ? option.latencyMs : nil), status: nil, error: option.error, testURL: testURL,
                  firstResponseMs: option.firstResponseMs, rttMs: option.latencyMs.flatMap { $0 >= 0 ? $0 : nil },
                  rttUnavailable: option.rttUnavailable)
    }

}

struct GroupTestResult: Decodable {
    let tested: String
    let selected: String
    let results: [GroupOption]
    var testURL: String? = nil
    enum CodingKeys: String, CodingKey { case tested, selected, results; case testURL = "test_url" }
}

struct TrafficEvent: Decodable {
    let timeMs: UInt64
    let up: UInt64
    let down: UInt64
    let policies: [PolicyRate]
    var nodes: [NodeRate]? = nil
    let totalUp: UInt64
    let totalDown: UInt64
    let active: Int

    enum CodingKeys: String, CodingKey {
        case up, down, policies, nodes, active
        case timeMs = "time_ms", totalUp = "total_up", totalDown = "total_down"
    }
}

struct LogEvent: Decodable {
    let timeMs: UInt64
    let level: String
    let message: String

    enum CodingKeys: String, CodingKey {
        case level, message
        case timeMs = "time_ms"
    }
}

struct SSEFrame: Equatable {
    let event: String
    let data: String
}

/// Incremental UTF-8 SSE parser. CR, LF and CRLF work across arbitrary byte chunks.
/// Only a blank line dispatches data; comments and incomplete frames are ignored.
struct SSEParser {
    private var line: [UInt8] = []
    private var event = ""
    private var data: [String] = []
    private var dataSize = 0
    private var skipLF = false
    private var firstLine = true

    mutating func append(_ byte: UInt8) throws -> SSEFrame? {
        if skipLF {
            skipLF = false
            if byte == 10 { return nil }
        }
        if byte == 13 || byte == 10 {
            skipLF = byte == 13
            return consumeLine()
        }
        // Bound memory even if a server sends an unterminated line or frame.
        guard line.count + dataSize < 1_048_576 else {
            throw APIError(message: "事件流帧过大")
        }
        line.append(byte)
        return nil
    }

    private mutating func consumeLine() -> SSEFrame? {
        var text = String(decoding: line, as: UTF8.self)
        line.removeAll(keepingCapacity: true)
        if firstLine {
            firstLine = false
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        }
        if text.isEmpty {
            let frame = data.isEmpty ? nil : SSEFrame(event: event.isEmpty ? "message" : event, data: data.joined(separator: "\n"))
            event = ""
            data = []
            dataSize = 0
            return frame
        }
        if text.hasPrefix(":") { return nil }
        let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        var value = parts.count == 2 ? String(parts[1]) : ""
        if value.hasPrefix(" ") { value.removeFirst() }
        switch parts[0] {
        case "event": event = value
        case "data": data.append(value); dataSize += value.utf8.count + 1
        default: break
        }
        return nil
    }
}
