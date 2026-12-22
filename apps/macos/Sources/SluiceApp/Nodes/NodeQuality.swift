import SluiceMenuKit
import Combine
import Foundation
import SwiftUI

/// How each node has done over the last two weeks, hour by hour: the core's record of every test
/// (`/v1/nodes/history`, kept by the core whoever asked and while the app was closed), bucketed
/// here for the inspectors. A passing test counts as available; its latency, when it had a round
/// trip, goes into the hour's average. Nodes are known by reference, as the app tests them.
struct NodeQualityLedger: Codable, Equatable {
    struct Bucket: Codable, Equatable {
        /// Hours since 1970 (UTC).
        var hour: Int
        var samples = 0
        var failures = 0
        /// Passing tests with a round trip: what `totalMs` averages over.
        var measured = 0
        var totalMs = 0
        var minMs = Int.max
        var maxMs = 0
    }

    /// Two weeks of hours.
    static let keptHours = 14 * 24
    var nodes: [String: [Bucket]] = [:]

    /// Adds one result: a latency in milliseconds, or nil for a failed test.
    mutating func record(_ node: String, latency: Int?, at date: Date) {
        record(node, passed: latency != nil, latency: latency, at: date)
    }

    /// Adds one result: `passed`, and its round trip when it had one.
    mutating func record(_ node: String, passed: Bool, latency: Int?, at date: Date) {
        let hour = Int(date.timeIntervalSince1970 / 3600)
        var buckets = nodes[node] ?? []
        if buckets.last?.hour != hour { buckets.append(Bucket(hour: hour)) }
        var bucket = buckets.removeLast()
        bucket.samples += 1
        if !passed {
            bucket.failures += 1
        } else if let latency {
            bucket.measured += 1
            bucket.totalMs += latency
            bucket.minMs = min(bucket.minMs, latency)
            bucket.maxMs = max(bucket.maxMs, latency)
        }
        buckets.append(bucket)
        nodes[node] = Array(buckets.drop { $0.hour <= hour - Self.keptHours })
    }

    /// One node's history rebuilt from the core's records: its hours (older than a day), then
    /// its tests one by one.
    mutating func replace(_ node: String, with records: [NodeTestRecord], hours: [NodeTestHour] = []) {
        nodes[node] = nil
        var buckets: [Bucket] = []
        for hour in hours.sorted(by: { $0.hourMs < $1.hourMs }) {
            let index = Int(hour.hourMs / 3_600_000)
            if buckets.last?.hour != index { buckets.append(Bucket(hour: index)) }
            buckets[buckets.count - 1].samples += Int(hour.tests)
            buckets[buckets.count - 1].failures += Int(hour.failures)
            buckets[buckets.count - 1].measured += Int(hour.rttCount)
            buckets[buckets.count - 1].totalMs += Int(hour.rttTotalMs)
        }
        if !buckets.isEmpty { nodes[node] = buckets }
        for entry in records.sorted(by: { $0.timeMs < $1.timeMs }) {
            record(node, passed: entry.ok, latency: entry.rttMs, at: Date(timeIntervalSince1970: Double(entry.timeMs) / 1000))
        }
    }

    /// Drops hours older than two weeks, and nodes with nothing left.
    mutating func prune(now: Date) {
        let oldest = Int(now.timeIntervalSince1970 / 3600) - Self.keptHours
        nodes = nodes.compactMapValues { buckets in
            let kept = buckets.filter { $0.hour > oldest }
            return kept.isEmpty ? nil : kept
        }
    }

    struct Summary: Equatable, Sendable {
        var samples = 0
        var failures = 0
        var averageMs: Int?
        var availability: Double? { samples == 0 ? nil : Double(samples - failures) / Double(samples) }
        /// Presentation of the measured availability; the same thresholds in the badge and history.
        var verdict: Verdict {
            guard let availability else { return .neutral }
            return availability >= 0.95 ? .ok : availability >= 0.8 ? .attention : .problem
        }
    }

    /// The node over the last `hours` hours.
    func summary(_ node: String, hours: Int, now: Date) -> Summary {
        let since = Int(now.timeIntervalSince1970 / 3600) - hours
        let buckets = (nodes[node] ?? []).filter { $0.hour > since }
        let samples = buckets.reduce(0) { $0 + $1.samples }, failures = buckets.reduce(0) { $0 + $1.failures }
        let measured = buckets.reduce(0) { $0 + $1.measured }, total = buckets.reduce(0) { $0 + $1.totalMs }
        return Summary(samples: samples, failures: failures, averageMs: measured > 0 ? total / measured : nil)
    }

    /// One summary per hour for the last `hours` hours, oldest first; an hour without a test has
    /// no samples. The node inspector's hourly bars read this.
    func hourly(_ node: String, hours: Int, now: Date) -> [Summary] {
        let current = Int(now.timeIntervalSince1970 / 3600)
        let byHour = Dictionary((nodes[node] ?? []).map { ($0.hour, $0) }, uniquingKeysWith: { _, last in last })
        return ((current - hours + 1)...current).map { hour in
            guard let bucket = byHour[hour] else { return Summary() }
            return Summary(samples: bucket.samples, failures: bucket.failures, averageMs: bucket.measured > 0 ? bucket.totalMs / bucket.measured : nil)
        }
    }

    /// One summary per day for the last `days` days, oldest first (local days).
    func daily(_ node: String, days: Int, now: Date, calendar: Calendar = .current) -> [(day: Date, summary: Summary)] {
        let today = calendar.startOfDay(for: now)
        return (0..<days).reversed().compactMap { back -> (Date, Summary)? in
            guard let start = calendar.date(byAdding: .day, value: -back, to: today),
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            let (from, to) = (Int(start.timeIntervalSince1970 / 3600), Int(end.timeIntervalSince1970 / 3600))
            let buckets = (nodes[node] ?? []).filter { $0.hour >= from && $0.hour < to }
            let samples = buckets.reduce(0) { $0 + $1.samples }, failures = buckets.reduce(0) { $0 + $1.failures }
            let measured = buckets.reduce(0) { $0 + $1.measured }, total = buckets.reduce(0) { $0 + $1.totalMs }
            return (start, Summary(samples: samples, failures: failures, averageMs: measured > 0 ? total / measured : nil))
        }
    }
}

/// One node's tests in one hour, as the core folded them (`/v1/nodes/history`): older than a day,
/// or with `by=hour` the last day too.
struct NodeTestHour: Decodable, Equatable {
    /// The node, when several were asked for.
    var node: String? = nil
    let hourMs: UInt64
    let tests: UInt64
    let failures: UInt64
    let rttCount: UInt64
    let rttTotalMs: UInt64

    enum CodingKeys: String, CodingKey {
        case node, tests, failures
        case hourMs = "hour_ms", rttCount = "rtt_count", rttTotalMs = "rtt_total_ms"
    }
}

/// One test as the core recorded it (`/v1/nodes/history`).
struct NodeTestRecord: Decodable, Equatable {
    let timeMs: UInt64
    let node: String
    let ok: Bool
    let rttMs: Int?

    enum CodingKeys: String, CodingKey {
        case node, ok
        case timeMs = "time_ms", rttMs = "rtt_ms"
    }
}

/// The core's test records, loaded per node when an inspector shows it and again after each test
/// result the app sees (`Core.latencyRevision`). Nothing is recorded here: the core keeps every
/// test (manual, background, script, API, command line), failures and equal readings included.
/// While the core does not run there are no records to read, and the inspectors say so.
@MainActor final class NodeTestHistory: ObservableObject {
    static let shared = NodeTestHistory()
    @Published private(set) var ledger = NodeQualityLedger()
    /// The latency revision each node was last loaded at.
    private var loaded: [String: Int] = [:]

    /// The app's own history from before the core kept one (`node-quality.json`): recorded only
    /// when a shown value changed, and in the old reading (the first response). It is not mixed in:
    /// it is set aside as `node-quality.legacy.json`, shown nowhere, and deleted in the next release.
    nonisolated static func setAsideLegacyHistory(in folder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Sluice")) {
        let old = folder.appendingPathComponent("node-quality.json"), kept = folder.appendingPathComponent("node-quality.legacy.json")
        guard FileManager.default.fileExists(atPath: old.path) else { return }
        try? FileManager.default.removeItem(at: kept)
        try? FileManager.default.moveItem(at: old, to: kept)
    }

    /// Loads `node`'s last two weeks unless already loaded at this revision.
    func load(_ node: String, core: Core) async {
        guard core.state == .running, let api = core.api else { return }
        let revision = core.latencyRevision
        guard loaded[node] != revision else { return }
        let since = UInt64(max(0, Date().addingTimeInterval(-Double(NodeQualityLedger.keptHours) * 3600).timeIntervalSince1970 * 1000))
        guard let span = try? await api.nodeHistory(node: node, sinceMs: since) else { return }
        loaded[node] = revision
        var next = ledger
        next.replace(node, with: span.records, hours: span.hours)
        if next != ledger { ledger = next }
    }

    /// What the inspectors write when a node has no record in the last day.
    nonisolated static func noRecordHelp(coreRunning: Bool) -> String {
        coreRunning ? L("近 24 小时没有延迟测试记录") : L("Sluice 未运行，读不到测试记录")
    }
}

/// A node's last day as the nodes table shows it: its 24 hours, oldest first, and their sum.
struct NodeDay: Equatable, Sendable {
    static let hours = 24
    var hours = [NodeQualityLedger.Summary](repeating: .init(), count: NodeDay.hours)
    var total = NodeQualityLedger.Summary()

    init() {}
    /// The day of one node's ledger (the inspector's, which reaches two weeks back).
    init(_ ledger: NodeQualityLedger, node: String, now: Date) {
        hours = ledger.hourly(node, hours: Self.hours, now: now)
        total = ledger.summary(node, hours: Self.hours, now: now)
    }

    /// Every node's last day, from the hours the core counted. A core that does not count the last
    /// day by the hour lists its tests one by one; they are counted here.
    static func fold(hours: [NodeTestHour], records: [NodeTestRecord] = [], now: Date) -> [String: NodeDay] {
        var ledger = NodeQualityLedger()
        let nodes = Set(hours.compactMap(\.node)).union(records.map(\.node))
        let byNode = Dictionary(grouping: hours) { $0.node ?? "" }, testsByNode = Dictionary(grouping: records, by: \.node)
        var out: [String: NodeDay] = [:]
        for node in nodes {
            ledger.replace(node, with: testsByNode[node] ?? [], hours: byNode[node] ?? [])
            let day = NodeDay(ledger, node: node, now: now)
            if day.total.samples > 0 { out[node] = day }
        }
        return out
    }
}

/// Every node's last day, for the nodes table: read from the core as the page shows, again after
/// new results and once a minute (the hours move on). While the core does not run what was read
/// stays; nothing is recorded here.
@Observable @MainActor final class NodeDayHistory {
    static let shared = NodeDayHistory()
    var days: [String: NodeDay] = [:]

    func load(core: Core) async {
        guard core.state == .running, let api = core.api, let next = try? await api.nodeDays(now: Date()) else { return }
        if next != days { days = next }
    }

    /// Reads now and then every minute until cancelled.
    func follow(core: Core) async {
        // Results of a test of many nodes arrive one by one: read once they pause.
        try? await Task.sleep(for: .milliseconds(300))
        while !Task.isCancelled {
            await load(core: core)
            try? await Task.sleep(for: .seconds(60))
        }
    }
}

struct NodeQualityDetail: View {
    let node: String
    let ledger: NodeQualityLedger

    var body: some View {
        let days = ledger.daily(node, days: 14, now: Date())
        VStack(alignment: .leading, spacing: 8) {
            Text(node).font(DS.body)
            Text("近 14 天每天的可用率和平均延迟（内核记录的每次测试；延迟为往返延迟）").font(DS.body).foregroundStyle(DS.ink2)
            // Date columns size to the interface language, including the year at New Year.
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(Array(days.enumerated()), id: \.offset) { _, entry in
                    GridRow {
                        Text(DisplayFormat.date(entry.day)).font(DS.body.monospacedDigit()).fixedSize()
                        if let availability = entry.summary.availability {
                            ProgressView(value: availability).frame(width: 96)
                            Text(DisplayFormat.percent(availability, rounding: .down))
                                .font(DS.body.monospacedDigit()).foregroundStyle(entry.summary.verdict.color)
                                .gridColumnAlignment(.trailing)
                            Text(DisplayFormat.latency(milliseconds: entry.summary.averageMs))
                                .font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2).fixedSize()
                        } else {
                            Text("未测试").font(DS.body).foregroundStyle(DS.ink2).gridCellColumns(3)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(minWidth: 320)
        .fixedSize(horizontal: true, vertical: false)
    }
}
