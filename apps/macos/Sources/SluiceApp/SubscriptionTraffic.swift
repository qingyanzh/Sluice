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

    /// One formatter for every day key. Building a `DateFormatter` per call (the card's sort
    /// and its seven-day bars asked for dozens on every redraw) kept the main thread busy.
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func day(_ date: Date = Date()) -> String { dayFormatter.string(from: date) }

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

    /// Only the active profile's subscriptions belong on the card. Keep other
    /// sources' history in the ledger so switching back can show it again.
    /// Every subscription (templates are rules, not subscriptions): the ones that need
    /// attention first (expired or used up, then expiring within a week or 90% used),
    /// then by today's traffic.
    func sources(for subscriptions: [SubscriptionStatus], now: Date = Date()) -> [String] {
        let todays = days[Self.day(now)] ?? [:]
        let real = subscriptions.filter { !$0.url.hasPrefix("sluice:") }
        let urgency = Dictionary(real.map { ($0.group, $0.urgency(now: now)) }, uniquingKeysWith: min)
        return Set(real.map(\.group)).sorted { a, b in
            let (ua, ub) = (urgency[a] ?? 2, urgency[b] ?? 2)
            if ua != ub { return ua < ub }
            let (ta, tb) = (todays[a] ?? 0, todays[b] ?? 0)
            return ta != tb ? ta > tb : a < b
        }
    }
}

/// Today's traffic per subscription, with a seven-day bar for each.
struct SubscriptionTrafficCard: View {
    @Environment(Core.self) var core
    @State private var confirmReset = false

    var body: some View {
        let ledger = core.subscriptionTraffic
        let todays = ledger.days[SubscriptionTrafficLedger.day()] ?? [:]
        // Only the subscriptions the running profile draws nodes from; before its groups load,
        // every subscription.
        let used = Set(core.policyGroups.flatMap { $0.options.map(\.name) }.compactMap(PolicyFlowLayout.source(of:)))
        let names = ledger.sources(for: core.subscriptions).filter { used.isEmpty || used.contains($0) }
        let total = names.reduce(0.0) { $0 + Double(todays[$1] ?? 0) }
        DashboardCard(title: "订阅流量", icon: "chart.bar.xaxis", tint: DS.Hue.violet.color, note: "今日 · \(formatBytes(Double(total)))",
                      action: ("重置", "arrow.counterclockwise", { confirmReset = true }),
                      actionEnabled: !core.resettingSubscriptionTraffic) {
            if names.isEmpty {
                Spacer(minLength: 0)
                Text(core.state == .running ? "经过订阅节点的流量会按天统计在这里" : "启动后按天统计每个订阅的流量")
                    .font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity)
                Spacer(minLength: 0)
            } else {
                SubscriptionTrafficLayout(items: names.map { name in
                    SubscriptionTrafficLayout.Item(name: name, status: core.subscriptions.first { $0.group == name },
                                                   today: todays[name] ?? 0, week: ledger.recent(name))
                }) { core.requestedPane = .subscriptions }
            }
        }
        .confirmationDialog("重置订阅流量统计", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("重置", role: .destructive) {
                Task {
                    if let error = await core.resetSubscriptionTraffic() { core.fail(L("重置订阅流量"), message: error) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空本机记录的订阅流量，随后重新累计，订阅套餐用量不会改变")
        }
    }

}

/// Subscription traffic laid out for how many subscriptions there are, inside the card's fixed
/// height: one gets the whole card; two sit side by side; three are compact rows; four or more
/// are a two-by-two grid, the last cell saying how many more there are (it opens the list).
struct SubscriptionTrafficLayout: View {
    struct Item {
        let name: String
        let status: SubscriptionStatus?
        let today: UInt64
        let week: [UInt64]
    }
    let items: [Item]
    var showAll: () -> Void = {}

    var body: some View {
        switch items.count {
        case 0: EmptyView()
        case 1: single(items[0])
        case 2:
            HStack(alignment: .center, spacing: 12) {
                column(items[0])
                Divider().opacity(0.5)
                column(items[1])
            }
            .frame(maxHeight: .infinity)
        case 3:
            VStack(spacing: 8) { ForEach(items.indices, id: \.self) { row(items[$0], ring: 40) } }
                .frame(maxHeight: .infinity)
        default:
            let shown = items.count > 4 ? Array(items.prefix(3)) : items
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible())], spacing: 10) {
                ForEach(shown.indices, id: \.self) { tile(shown[$0]) }
                if items.count > 4 {
                    Button(action: showAll) {
                        HStack(spacing: 6) {
                            Text(String(format: L("另有 %lld 个订阅"), items.count - 3)).font(DS.smallStrong)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(DS.accent)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.75))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func remaining(_ item: Item) -> Double? { item.status?.usedFraction.map { max(0, min(100, (1 - $0) * 100)) } }

    private func ring(_ item: Item, size: CGFloat, line: CGFloat, font: Font) -> some View {
        let left = remaining(item)
        let tint = left.map { DS.quotaTint(remaining: $0) } ?? DS.ink3
        return ZStack {
            Circle().stroke(left == nil ? DS.hairline : DS.quotaTrack, lineWidth: line)
            if let left {
                Circle().trim(from: 0, to: (100 - left) / 100)
                    .stroke(tint, style: StrokeStyle(lineWidth: line, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            Text(left.map { "\(Int((100 - $0).rounded()))%" } ?? "—").font(font.monospacedDigit()).foregroundStyle(left == nil ? DS.ink3 : tint)
        }
        .frame(width: size, height: size)
        .appHelp(left == nil ? L("服务商未提供流量信息") : L("套餐已用"))
    }

    private func plan(_ item: Item) -> String {
        if let used = item.status?.used, let total = item.status?.total, total > 0 {
            return "\(SubscriptionFormat.bytes(used)) / \(SubscriptionFormat.bytes(total))"
        }
        return L("未提供套餐用量")
    }

    /// Two subscriptions: a ring above its name, plan and today, each in its own half.
    private func column(_ item: Item) -> some View {
        VStack(spacing: 8) {
            ring(item, size: 64, line: 7, font: DS.smallStrong)
            VStack(spacing: 2) {
                Text(item.name).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                Text(plan(item)).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink2).lineLimit(1)
                Text(L("今日 ") + formatBytes(Double(item.today))).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// Four or more: a small ring, the name and the plan.
    private func tile(_ item: Item) -> some View {
        HStack(spacing: 10) {
            ring(item, size: 38, line: 4, font: .system(size: 10, weight: .semibold))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(DS.smallStrong).lineLimit(1).truncationMode(.middle)
                Text(plan(item)).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 48)
    }

    /// The only subscription, given the whole card: a large ring of what is used (coloured by
    /// what is left), the plan in
    /// figures, and the last seven days as a small chart.
    private func single(_ item: Item) -> some View {
        let (name, today, week, status) = (item.name, item.today, item.week, item.status)
        let peak = max(week.max() ?? 0, 1)
        let remaining = status?.usedFraction.map { max(0, min(100, (1 - $0) * 100)) }
        let tint = remaining.map { DS.quotaTint(remaining: $0) } ?? DS.ink3
        return HStack(alignment: .center, spacing: 16) {
            ZStack {
                Circle().stroke(remaining == nil ? DS.hairline : DS.quotaTrack, lineWidth: 9)
                if let remaining {
                    Circle().trim(from: 0, to: (100 - remaining) / 100)
                        .stroke(tint, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 0) {
                    Text(remaining.map { "\(Int((100 - $0).rounded()))" } ?? "—").font(DS.figure(26)).monospacedDigit()
                        .liveFigure(remaining.map { (100 - $0).rounded() } ?? -1)
                        .foregroundStyle(remaining == nil ? DS.ink3 : tint)
                    Text(remaining == nil ? "" : "% 已用").font(DS.caption).foregroundStyle(DS.ink3)
                }
            }
            .frame(width: 108, height: 108)
            .animation(DS.spring, value: remaining)
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                    if let used = status?.used, let plan = status?.total, plan > 0 {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(SubscriptionFormat.bytes(used)).font(DS.figure(18)).monospacedDigit().liveFigure(Double(used))
                            Text("/ \(SubscriptionFormat.bytes(plan))").font(DS.small.monospacedDigit()).foregroundStyle(DS.ink2)
                        }
                        Text(used >= plan ? L("已用完") : L("剩余 \(SubscriptionFormat.bytes(plan - used))"))
                            .font(DS.caption.monospacedDigit()).foregroundStyle(used >= plan ? DS.fail : DS.ink3)
                    } else {
                        Text("服务商未提供套餐用量").font(DS.caption).foregroundStyle(DS.ink3)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .bottom, spacing: 5) {
                        ForEach(Array(week.enumerated()), id: \.offset) { index, bytes in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(index == week.count - 1 ? tint : tint.opacity(0.28))
                                .frame(width: 12, height: max(2, 30 * CGFloat(bytes) / CGFloat(peak)))
                                .appHelp("\(SubscriptionTrafficLedger.day(Date().addingTimeInterval(-Double(week.count - 1 - index) * 86400))) · \(formatBytes(Double(bytes)))")
                        }
                    }
                    .frame(height: 30, alignment: .bottom)
                    .accessibilityLabel(L("最近 7 天"))
                    Text(L("近 7 天 · 今日 ") + formatBytes(Double(today))).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
    }

    /// One subscription: what is used of its plan as a ring, coloured by what is left (green with
    /// plenty left, blue from half, red under a fifth), its used / total, and today's traffic
    /// beside the last seven days.
    private func row(_ item: Item, ring: CGFloat = 46) -> some View {
        let (name, today, week, status) = (item.name, item.today, item.week, item.status)
        let peak = max(week.max() ?? 0, 1)
        let remaining = status?.usedFraction.map { max(0, min(100, (1 - $0) * 100)) }
        let tint = remaining.map { DS.quotaTint(remaining: $0) } ?? DS.ink3
        return HStack(spacing: 12) {
            ZStack {
                Circle().stroke(remaining == nil ? DS.hairline : DS.quotaTrack, lineWidth: 5)
                if let remaining {
                    Circle().trim(from: 0, to: (100 - remaining) / 100)
                        .stroke(tint, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                Text(remaining.map { "\(Int((100 - $0).rounded()))%" } ?? "—")
                    .font(DS.captionStrong.monospacedDigit()).foregroundStyle(remaining == nil ? DS.ink3 : tint)
            }
            .frame(width: ring, height: ring)
            .appHelp(remaining == nil ? L("服务商未提供流量信息") : L("套餐已用"))
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                if let used = status?.used, let plan = status?.total, plan > 0 {
                    Text("\(SubscriptionFormat.bytes(used)) / \(SubscriptionFormat.bytes(plan))")
                        .font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink2).lineLimit(1)
                } else {
                    Text("未提供套餐用量").font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                // Last seven days, today on the right, in the plan's colour.
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(Array(week.enumerated()), id: \.offset) { index, bytes in
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(index == week.count - 1 ? tint : tint.opacity(0.3))
                            .frame(width: 5, height: max(2, 20 * CGFloat(bytes) / CGFloat(peak)))
                            .appHelp("\(SubscriptionTrafficLedger.day(Date().addingTimeInterval(-Double(week.count - 1 - index) * 86400))) · \(formatBytes(Double(bytes)))")
                    }
                }
                .frame(height: 20, alignment: .bottom)
                .accessibilityLabel(L("最近 7 天"))
                Text(L("今日 ") + formatBytes(Double(today))).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
            }
        }
    }
}
