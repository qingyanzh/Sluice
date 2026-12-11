import SluiceMenuKit
import Combine
import Foundation
import SwiftUI

/// How each node has done over the last two weeks: every latency result the app receives
/// (automatic group checks, node and group tests) goes into an hourly bucket for that node.
/// Kept in `node-quality.json` beside the other app data; nodes are known by name, so a node
/// the provider renames starts a new history.
struct NodeQualityLedger: Codable, Equatable {
    struct Bucket: Codable, Equatable {
        /// Hours since 1970 (UTC).
        var hour: Int
        var samples = 0
        var failures = 0
        var totalMs = 0
        var minMs = Int.max
        var maxMs = 0
    }

    /// Two weeks of hours.
    static let keptHours = 14 * 24
    var nodes: [String: [Bucket]] = [:]

    /// Adds one result: a latency in milliseconds, or nil for a failed test.
    mutating func record(_ node: String, latency: Int?, at date: Date) {
        let hour = Int(date.timeIntervalSince1970 / 3600)
        var buckets = nodes[node] ?? []
        if buckets.last?.hour != hour { buckets.append(Bucket(hour: hour)) }
        var bucket = buckets.removeLast()
        bucket.samples += 1
        if let latency {
            bucket.totalMs += latency
            bucket.minMs = min(bucket.minMs, latency)
            bucket.maxMs = max(bucket.maxMs, latency)
        } else {
            bucket.failures += 1
        }
        buckets.append(bucket)
        nodes[node] = Array(buckets.drop { $0.hour <= hour - Self.keptHours })
    }

    /// Drops hours older than two weeks, and nodes with nothing left.
    mutating func prune(now: Date) {
        let oldest = Int(now.timeIntervalSince1970 / 3600) - Self.keptHours
        nodes = nodes.compactMapValues { buckets in
            let kept = buckets.filter { $0.hour > oldest }
            return kept.isEmpty ? nil : kept
        }
    }

    struct Summary: Equatable {
        var samples = 0
        var failures = 0
        var averageMs: Int?
        var availability: Double? { samples == 0 ? nil : Double(samples - failures) / Double(samples) }
        /// Presentation of the measured availability; the same thresholds in the badge and history.
        var verdict: Verdict {
            guard let availability else { return .neutral }
            return availability >= 0.95 ? .neutral : availability >= 0.8 ? .attention : .problem
        }
    }

    /// The node over the last `hours` hours.
    func summary(_ node: String, hours: Int, now: Date) -> Summary {
        let since = Int(now.timeIntervalSince1970 / 3600) - hours
        let buckets = (nodes[node] ?? []).filter { $0.hour > since }
        let samples = buckets.reduce(0) { $0 + $1.samples }, failures = buckets.reduce(0) { $0 + $1.failures }
        let ok = samples - failures, total = buckets.reduce(0) { $0 + $1.totalMs }
        return Summary(samples: samples, failures: failures, averageMs: ok > 0 ? total / ok : nil)
    }

    /// One summary per hour for the last `hours` hours, oldest first; an hour without a test has
    /// no samples. The node inspector's hourly bars read this.
    func hourly(_ node: String, hours: Int, now: Date) -> [Summary] {
        let current = Int(now.timeIntervalSince1970 / 3600)
        let byHour = Dictionary((nodes[node] ?? []).map { ($0.hour, $0) }, uniquingKeysWith: { _, last in last })
        return ((current - hours + 1)...current).map { hour in
            guard let bucket = byHour[hour] else { return Summary() }
            let ok = bucket.samples - bucket.failures
            return Summary(samples: bucket.samples, failures: bucket.failures, averageMs: ok > 0 ? bucket.totalMs / ok : nil)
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
            let ok = samples - failures, total = buckets.reduce(0) { $0 + $1.totalMs }
            return (start, Summary(samples: samples, failures: failures, averageMs: ok > 0 ? total / ok : nil))
        }
    }
}

/// Records what `Core.nodeLatencies` reports as it changes, and saves the ledger.
@MainActor final class NodeQualityHistory: ObservableObject {
    /// An attached test run (`E2ELaunch`) records into a file of its own, never the user's history.
    static let shared = NodeQualityHistory(file: E2ELaunch.current == nil ? nil
        : FileManager.default.temporaryDirectory.appendingPathComponent("sluice-test-node-quality.json"))
    @Published private(set) var ledger = NodeQualityLedger()
    private var watching: ObservationWatch?
    private var previous: [String: Int] = [:]
    private var saveScheduled = false
    private let file: URL

    init(file: URL? = nil) {
        self.file = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sluice/node-quality.json")
        if let data = try? Data(contentsOf: self.file), let saved = try? JSONDecoder().decode(NodeQualityLedger.self, from: data) {
            ledger = saved
            ledger.prune(now: Date())
        }
    }

    func start(core: Core) {
        guard watching == nil else { return }
        previous = core.nodeLatencies
        watching = .value({ [weak core] in core?.nodeLatencies ?? [:] }) { [weak self] latest in self?.receive(latest) }
    }

    /// A value that changed is a new measurement; the same value again cannot be told apart
    /// from the old one still on display, so it is not counted twice.
    func receive(_ latest: [String: Int], now: Date = Date()) {
        for (node, value) in latest where previous[node] != value {
            ledger.record(node, latency: value >= 0 ? value : nil, at: now)
        }
        previous = latest
        scheduleSave()
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveScheduled = false
                self.ledger.prune(now: Date())
                try? FileManager.default.createDirectory(at: self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(self.ledger) { try? data.write(to: self.file, options: .atomic) }
            }
        }
    }
}

/// “24 小时 98%”: the node's availability over the last day; the daily view on hover.
struct NodeQualityBadge: View {
    @ObservedObject private var history = NodeQualityHistory.shared
    let node: String
    @State private var showing = false

    var body: some View {
        let day = history.ledger.summary(node, hours: 24, now: Date())
        if let availability = day.availability {
            Text(L("24 小时") + " " + DisplayFormat.percent(availability, rounding: .down))
                .font(DS.body.monospacedDigit())
                .foregroundStyle(day.verdict.color)
                .onHover { showing = $0 }
                .solidPopover(isPresented: $showing, arrowEdge: .bottom) { NodeQualityDetail(node: node, ledger: history.ledger) }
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
            Text("近 14 天每天的可用率和平均延迟（基于 Sluice 收到的延迟测试结果）").font(DS.body).foregroundStyle(DS.ink2)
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
                            Text("未测试").font(DS.body).foregroundStyle(DS.ink3).gridCellColumns(3)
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
