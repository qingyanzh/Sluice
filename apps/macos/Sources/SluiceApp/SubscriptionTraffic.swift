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
                days[day, default: [:]][new, default: 0] += bytes
            }
        }
    }

    /// One formatter for every day key. Building a `DateFormatter` per call (the card's sort
    /// and its seven-day bars asked for dozens on every redraw) kept the main thread busy.
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func day(_ date: Date = Date()) -> String { dayFormatter.string(from: date) }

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
            if delta > 0 { days[today, default: [:]][canonicalSource(source), default: 0] += delta }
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

/// Today's traffic per subscription, with a seven-day bar for each.
struct SubscriptionTrafficCard: View {
    @EnvironmentObject var core: Core
    @State private var confirmReset = false

    var body: some View {
        let ledger = core.subscriptionTraffic
        let todays = ledger.days[SubscriptionTrafficLedger.day()] ?? [:]
        // Today's bytes looked up once per source, not once per comparison.
        let names = Array(Set(ledger.sources() + core.subscriptions.map { ledger.canonicalSource($0.group) }))
            .sorted { (todays[$0] ?? 0, $1) > (todays[$1] ?? 0, $0) }
        let total = names.map { todays[$0] ?? 0 }.reduce(0, +)
        DashboardCard(title: "订阅流量", icon: "chart.bar.xaxis", tint: DS.Hue.violet.color, note: "今日 · \(formatBytes(Double(total)))",
                      action: ("重置", "arrow.counterclockwise", { confirmReset = true }),
                      actionEnabled: !core.resettingSubscriptionTraffic) {
            if names.isEmpty {
                Spacer(minLength: 0)
                Text(core.state == .running ? "经过订阅节点的流量会按天统计在这里" : "启动后按天统计每个订阅的流量")
                    .font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 10) {
                    ForEach(names.prefix(4), id: \.self) { name in
                        row(name, today: todays[name] ?? 0, total: total, week: ledger.recent(name))
                    }
                }
                Spacer(minLength: 0)
                if names.count > 4 {
                    Text("另有 \(names.count - 4) 个订阅").font(DS.caption).foregroundStyle(DS.ink3)
                }
            }
        }
        .confirmationDialog("重置订阅流量统计？", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("重置", role: .destructive) {
                Task {
                    if let error = await core.resetSubscriptionTraffic() { core.lastActionError = "订阅流量没有重置：\(error)" }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空本机记录的订阅流量，随后重新累计，订阅套餐用量不会改变")
        }
    }

    private func row(_ name: String, today: UInt64, total: UInt64, week: [UInt64]) -> some View {
        let peak = max(week.max() ?? 0, 1)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(name).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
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
