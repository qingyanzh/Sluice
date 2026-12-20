import SluiceMenuKit
import SwiftUI

/// The activity page's third row: the facts behind the flow, two cards of
/// one height: the subscriptions' traffic and this run's traffic by source. This Mac's network is
/// the inspector's “这台 Mac” since 12-18.
struct ActivityGlanceRow: View {
    @Environment(Core.self) private var core
    @Environment(\.pageActive) private var pageActive
    let stats: TrafficStats?
    /// nil until the first read: the first frame reads the addresses itself, so the card is not
    /// drawn once with “—” and again a moment later (a snapshot caught either).
    @State private var local: [LocalIPAddress]?
    /// The library's chain names, for 链路 in this run's traffic by source.
    @State private var chains: Set<String> = []
    /// What each source has shown this run: a total never goes back (direct is what the nodes did
    /// not carry, and the two are read a moment apart while connections are open).

    var body: some View {
        // Two sections of the usage page's rows under the exits, apart by space (12-18).
        VStack(alignment: .leading, spacing: 16) {
            // With nothing to list, the card is its title and why, in one line.
            UsageSection(title: L("订阅"), empty: core.realSubscriptions.isEmpty ? (core.hasNodes ? L("暂无订阅，节点均为手动添加") : L("暂无订阅")) : nil,
                         action: (L("在节点页查看"), { core.requestedPane = .nodes })) {
                subscriptionRows
            }
            UsageSection(title: L("本次流量"), empty: hasTraffic ? nil : L(core.state == .running ? "暂无流量" : "Sluice 运行后显示本次运行的流量与去向"),
                         action: (L("按应用查看"), { core.showPanel(.traffic) })) {
                trafficRows
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { chains = Set(NodeLibrary.contents(of: core.nodeLibrary.read()).chains.map(\.name)) }
        // Local addresses change only with the network: read on appearing and every half minute.
        .task(id: pageActive) {
            while pageActive, !Task.isCancelled {
                local = core.localAddresses()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// "HTTP 6152 · SOCKS 6153": the listeners' ports, here and in the inspector.
    static func ports(_ summary: ConfigSummary) -> String? {
        let parts = [summary.httpListen.map { "HTTP " + port($0) }, summary.socksListen.map { "SOCKS " + port($0) }].compactMap { $0 }
        return parts.isEmpty ? nil : readingLine(parts)
    }
    /// The verdict's colour only when the network is not fine (6.4).
    static func tone(_ severity: NetworkVerdictPresentation.Severity) -> Color {
        switch severity {
        case .normal, .confirming: DS.ink2
        case .waiting: Verdict.attention.color
        case .exitProblem: Verdict.problem.color
        }
    }
    static func port(_ listen: String) -> String { listen.split(separator: ":").last.map(String.init) ?? listen }

    // MARK: Usage rows

    /// At most this many rows a card; what is left out is counted under them, never dropped.
    static let rows = 4
    private var hasTraffic: Bool { stats.map { $0.up > 0 || $0.down > 0 } ?? false }

    @ViewBuilder private var subscriptionRows: some View {
        let list = SubscriptionHealth.byUrgency(core.realSubscriptions)
        ForEach(list.prefix(Self.rows)) { status in
            let health = SubscriptionHealth(status)
            let expiry: String? = health.verdict != .ok ? health.word : status.expiryDate.map { SubscriptionHealth.expiryText($0) }
            // The state in the line's own grey: the bar carries the colour (user 12-19: a red word
            // under a blue bar read badly), and the status card above already names the problem.
            let countText = Text(Localization.count("%lld 个节点", status.nodeCount))
            let detail = Text("\(countText)\(Text(verbatim: expiry.map { " · " + $0 } ?? ""))" as LocalizedStringKey)
            UsageRow(title: Text(verbatim: subscriptionShortLabel(status.group)), badge: UsageBadge(kind: .subscription(subscriptionShortLabel(status.group))), detail: detail,
                     fraction: status.remainingFraction.map { 1 - $0 },
                     tint: status.remainingFraction.map(DS.quotaTint(remaining:)),
                     value: Text(verbatim: status.remainingFraction == nil ? DisplayFormat.none
                                 : DisplayFormat.bytes(unsigned: status.used ?? 0) + " / " + DisplayFormat.bytes(unsigned: status.total ?? 0)))
        }
        if list.count > Self.rows {
            Text(String(format: L("另有 %lld 个订阅"), list.count - Self.rows)).font(DS.body).foregroundStyle(DS.ink2)
        }
    }

    @ViewBuilder private var trafficRows: some View {
        if let stats, hasTraffic {
            // The core counts a subscription's node by its reference (`@source/name`), the catalog's id.
            let sources = Dictionary(core.catalogNodes.map { ($0.id, $0.source) }, uniquingKeysWith: { first, _ in first })
            let shares = TrafficSourceShare.listed(TrafficSourceShare.make(stats, sources: sources, chains: chains), rows: Self.rows)
            let total = shares.reduce(UInt64(0)) { ByteCount.adding($0, $1.bytes) }
            ForEach(shares) { share in
                UsageRow(title: Text(verbatim: share.name), badge: UsageBadge(kind: share.badge, size: 22),
                         detail: share.detail.map { Text(verbatim: $0) },
                         fraction: total > 0 ? Double(share.bytes) / Double(total) : 0,
                         value: Text(verbatim: DisplayFormat.bytes(unsigned: share.bytes, precision: .detail)))
            }
        }
    }

}

/// Where this run's bytes went: one subscription, the hand-added nodes, or direct.
struct TrafficSourceShare: Identifiable, Equatable {
    enum Kind: Equatable { case subscription, manual, direct, other }
    let name: String
    let kind: Kind
    let bytes: UInt64
    /// What kind of source a node is (手动添加, 链路), under its name.
    var detail: String? = nil
    var id: String { name }
    /// A subscription wears its own badge, as in the card above; what is no subscription a grey one.
    var badge: UsageBadge.Kind {
        switch kind {
        case .subscription: .subscription(name)
        case .manual: .symbol("server.rack")
        case .direct: .symbol("arrow.left.and.right")
        case .other: .symbol("ellipsis")
        }
    }

    /// The first `rows` shares and, past them, the rest as one, so the rows add up to the total.
    static func listed(_ shares: [TrafficSourceShare], rows: Int) -> [TrafficSourceShare] {
        guard shares.count > rows else { return shares }
        let rest = shares.dropFirst(rows)
        return shares.prefix(rows) + [TrafficSourceShare(name: String(format: L("其他 %lld 项"), rest.count), kind: .other,
                                                         bytes: rest.reduce(UInt64(0)) { ByteCount.adding($0, $1.bytes) })]
    }

    /// Sums the core's per-node totals (both ways) by the subscription each node came from; direct
    /// is the core's own DIRECT counter. All from one read of the counters, so every figure only
    /// grows: direct used to be the run's total minus the nodes', two figures read at different
    /// times, and fell back while connections were open. Largest first, direct last among equals.
    static func make(_ stats: TrafficStats, sources: [String: String], chains: Set<String> = []) -> [TrafficSourceShare] {
        var bySource: [String: UInt64] = [:]
        // A node of no subscription (added by hand, or a chain) is its own source, by its name:
        // one 手动添加 row for many such nodes did not say which (user 12-19).
        var byNode: [String: UInt64] = [:]
        var direct: UInt64 = 0
        for node in stats.nodes where !Outbound.isReject(node.name) {
            let bytes = ByteCount.adding(node.up, node.down)
            if Outbound.isDirect(node.name) { direct = ByteCount.adding(direct, bytes); continue }
            if let source = sources[node.name] { bySource[source] = ByteCount.adding(bySource[source] ?? 0, bytes) }
            else { byNode[node.name] = ByteCount.adding(byNode[node.name] ?? 0, bytes) }
        }
        var out = bySource.map { TrafficSourceShare(name: subscriptionShortLabel($0.key), kind: .subscription, bytes: $0.value) }
        out += byNode.filter { $0.value > 0 }.map { TrafficSourceShare(name: $0.key, kind: .manual, bytes: $0.value, detail: L(chains.contains($0.key) ? "链路" : "手动添加")) }
        if direct > 0 { out.append(TrafficSourceShare(name: L("直连"), kind: .direct, bytes: direct)) }
        return out.sorted { ($0.bytes, $0.kind == .direct ? 0 : 1, $0.name) > ($1.bytes, $1.kind == .direct ? 0 : 1, $1.name) }
    }
}

/// A subscription's traffic: used of total as a bar, what is left, when it ends.
struct GlanceSubscription: View {
    let status: SubscriptionStatus
    /// The name first; off where the section's title already says it (the inspector).
    var titled = true
    var body: some View {
        let health = SubscriptionHealth(status)
        let remaining = status.remainingFraction
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if titled {
                    Text(verbatim: subscriptionShortLabel(status.group)).font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                }
                Text(Localization.count("%lld 个节点", status.nodeCount)).font(titled ? DS.footnote : DS.body).foregroundStyle(DS.ink2)
                Spacer(minLength: 8)
                if health.verdict != .ok {
                    Text(verbatim: health.word).font(DS.footnote).foregroundStyle(health.verdict.color)
                } else if let date = status.expiryDate {
                    Text(verbatim: SubscriptionHealth.expiryText(date)).font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
            if let remaining {
                QuotaBar(remaining: remaining, label: subscriptionShortLabel(status.group), fillsUsed: true)
                HStack {
                    Text(verbatim: DisplayFormat.bytes(unsigned: status.used ?? 0) + " / " + DisplayFormat.bytes(unsigned: status.total ?? 0))
                    Spacer()
                    Text(String(format: L("剩余 %@"), status.remainingPercent))
                }
                .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
            } else {
                Text(L("订阅未提供流量信息")).font(DS.footnote).foregroundStyle(DS.ink2)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
