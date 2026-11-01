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

    static func day(_ date: Date = Date()) -> String {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: date)
    }

    /// Adds the growth in `nodes` since the last sample. A new core run starts from zero.
    mutating func record(nodes: [TrafficTotal], run: String, now: Date = Date()) {
        var totals: [String: UInt64] = [:]
        for node in nodes {
            guard let source = PolicyOrganization.importedSource(of: node.name) else { continue }
            totals[source, default: 0] += node.up + node.down
        }
        let previous = lastRun == run ? lastTotals : [:]
        let today = Self.day(now)
        for (source, total) in totals {
            let before = previous[source] ?? 0
            let delta = total >= before ? total - before : total
            if delta > 0 { days[today, default: [:]][source, default: 0] += delta }
        }
        lastTotals = totals
        lastRun = run
        // Keep 30 days.
        let cutoff = Self.day(now.addingTimeInterval(-30 * 86400))
        days = days.filter { $0.key >= cutoff }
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
        return names.sorted { today($0, now: now) == today($1, now: now) ? $0 < $1 : today($0, now: now) > today($1, now: now) }
    }
}

/// Today's traffic per subscription, with a seven-day bar for each.
struct SubscriptionTrafficCard: View {
    @EnvironmentObject var core: Core

    var body: some View {
        let ledger = core.subscriptionTraffic
        let names = Array(Set(ledger.sources() + core.subscriptions.map(\.group))).sorted {
            ledger.today($0) == ledger.today($1) ? $0 < $1 : ledger.today($0) > ledger.today($1)
        }
        let total = names.map { ledger.today($0) }.reduce(0, +)
        DashboardCard(title: "订阅流量", icon: "chart.bar.xaxis", note: "今日 · \(formatBytes(Double(total)))") {
            if names.isEmpty {
                Spacer(minLength: 0)
                Text(core.state == .running ? "经过订阅节点的流量会按天统计在这里" : "启动后按天统计每个订阅的流量")
                    .font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 10) {
                    ForEach(names.prefix(4), id: \.self) { name in
                        row(name, today: ledger.today(name), total: total, week: ledger.recent(name))
                    }
                }
                Spacer(minLength: 0)
                if names.count > 4 {
                    Text("另有 \(names.count - 4) 个订阅").font(DS.caption).foregroundStyle(DS.ink3)
                }
            }
        }
    }

    private func row(_ name: String, today: UInt64, total: UInt64, week: [UInt64]) -> some View {
        let peak = max(week.max() ?? 0, 1)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(name).font(DS.label.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(formatBytes(Double(today))).font(DS.label.monospacedDigit())
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(DS.wellStrong)
                        Capsule().fill(DS.accent).frame(width: total > 0 ? g.size.width * CGFloat(today) / CGFloat(total) : 0)
                    }
                }.frame(height: 4)
            }
            // Last seven days, today on the right.
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(week.enumerated()), id: \.offset) { index, bytes in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(index == week.count - 1 ? DS.accent : DS.accent.opacity(0.35))
                        .frame(width: 6, height: max(2, 26 * CGFloat(bytes) / CGFloat(peak)))
                        .help("\(SubscriptionTrafficLedger.day(Date().addingTimeInterval(-Double(week.count - 1 - index) * 86400))) · \(formatBytes(Double(bytes)))")
                }
            }
            .frame(height: 26, alignment: .bottom)
            .accessibilityLabel(L("最近 7 天"))
        }
    }
}
