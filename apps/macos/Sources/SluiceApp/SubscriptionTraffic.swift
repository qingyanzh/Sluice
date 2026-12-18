import SluiceMenuKit
import SwiftUI

/// Traffic carried by each subscription's nodes, per calendar day.
///
/// The core reports per-node totals since it started; a subscription node is named
/// `@Source/Name`, so the totals add up per source. Each sample adds the growth since the
/// previous sample to today's count, and the ledger is kept in preferences for 30 days.
struct SubscriptionTrafficLedger: Codable, Equatable {
    /// "yyyy-MM-dd" → source → bytes (up + down).
    var days: [String: [String: UInt64]] = [:]
    /// Per-source totals at the last sample, and the core run they belong to.
    var lastTotals: [String: UInt64] = [:]
    var lastRun: String?
    // Keep raw counter baselines separate: old connections may keep reporting the
    // old namespace after a rename while new connections use the new namespace.
    var aliases: [String: String]?

    func canonicalSource(_ source: String) -> String { aliases?[source] ?? source }

    mutating func rename(_ old: String, to new: String) {
        guard old != new else { return }
        let old = canonicalSource(old)
        var renamed = aliases ?? [:]
        for (key, value) in renamed where value == old { renamed[key] = new }
        renamed.removeValue(forKey: new) // Renaming back must never create a cycle.
        renamed[old] = new
        aliases = renamed
        for day in Array(days.keys) {
            if let bytes = days[day]?.removeValue(forKey: old) {
                days[day, default: [:]][new] = ByteCount.adding(days[day]?[new] ?? 0, bytes)
            }
        }
    }

    /// A deleted subscription's days go with it (user 12-17: deleting left its traffic behind).
    /// The run's counter baseline stays, so connections still open count nothing twice.
    mutating func remove(_ source: String) {
        let source = canonicalSource(source)
        for day in Array(days.keys) {
            days[day]?.removeValue(forKey: source)
            if days[day]?.isEmpty == true { days.removeValue(forKey: day) }
        }
    }

    /// A day key a machine reads (`MachineFormat.dayKey`), never shown: a day people read is
    /// `DisplayFormat.date`.
    static func day(_ date: Date = Date()) -> String { MachineFormat.dayKey(date) }

    /// Adds the growth in `nodes` since the last sample. A new core run starts from zero.
    mutating func record(nodes: [TrafficTotal], run: String, now: Date = Date()) {
        // Aliases only cover connections opened before a rename, in that core run (the stored
        // history moved with the rename). A new run has none of those, and a later subscription
        // that takes the old name must count as itself.
        if lastRun != run { aliases = nil }
        var totals: [String: UInt64] = [:]
        for node in nodes {
            guard let source = PolicyOrganization.importedSource(of: node.name) else { continue }
            totals[source] = ByteCount.adding(totals[source] ?? 0, ByteCount.adding(node.up, node.down))
        }
        let previous = lastRun == run ? lastTotals : [:]
        let today = Self.day(now)
        for (source, total) in totals {
            let before = previous[source] ?? 0
            let delta = total >= before ? total - before : total
            if delta > 0 {
                let name = canonicalSource(source)
                days[today, default: [:]][name] = ByteCount.adding(days[today]?[name] ?? 0, delta)
             }
        }
        lastTotals = totals
        lastRun = run
        // Keep 30 days.
        let cutoff = Self.day(now.addingTimeInterval(-30 * 86400))
        days = days.filter { $0.key >= cutoff }
    }

    /// Keep the current core counters as a baseline, so clearing displayed
    /// history cannot make all previously transferred bytes reappear.
    mutating func reset(nodes: [TrafficTotal]? = nil, run: String? = nil, now: Date = Date()) {
        if let nodes, let run { record(nodes: nodes, run: run, now: now) }
        days.removeAll()
    }

    func today(_ source: String, now: Date = Date()) -> UInt64 { days[Self.day(now)]?[source] ?? 0 }

    /// The last `count` days, oldest first, for one source.
    func recent(_ source: String, count: Int = 7, now: Date = Date()) -> [UInt64] {
        (0..<count).reversed().map { offset in
            days[Self.day(now.addingTimeInterval(-Double(offset) * 86400))]?[source] ?? 0
        }
    }

    /// Sources seen in the last week, busiest today first.
    func sources(now: Date = Date()) -> [String] {
        let week = (0..<7).map { Self.day(now.addingTimeInterval(-Double($0) * 86400)) }
        let names = Set(week.flatMap { days[$0]?.keys.map { $0 } ?? [] })
        let todays = days[week[0]] ?? [:]
        return names.sorted { (todays[$0] ?? 0, $1) > (todays[$1] ?? 0, $0) }
    }
}
