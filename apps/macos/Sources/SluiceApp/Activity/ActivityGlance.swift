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
            UsageSection(title: L("订阅"), detail: L("各订阅的流量余量与到期"), action: (L("在节点页查看"), { core.requestedPane = .nodes })) {
                subscriptionRows
            }
            UsageSection(title: L("本次流量"), detail: L("本次运行经各来源的流量"), action: (L("按应用查看"), { core.showPanel(.traffic) })) {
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

    @ViewBuilder private var cards: some View {
        GlancePart(title: L("订阅"), action: (L("在节点页查看"), { core.requestedPane = .nodes })) { subscriptions }
        Rectangle().fill(DS.hairline).frame(height: 1)
        GlancePart(title: L("本次流量"), action: (L("按应用查看"), { core.showPanel(.traffic) })) { traffic }
    }

    // MARK: This Mac's network

    @ViewBuilder private var network: some View {
        let local = local ?? core.localAddresses()
        let v4 = local.first { $0.family == .ipv4 }
        let v6 = local.first { $0.family == .ipv6 }
        GlanceRow(L("网络")) {
            Text(verbatim: core.networkVerdict.title).foregroundStyle(Self.tone(core.networkVerdict.severity))
        }
        GlanceRow(L("接口")) { Text(verbatim: v4?.displayName ?? DisplayFormat.none) }
        GlanceRow(L("本机 IPv4")) { Text(verbatim: v4?.address ?? DisplayFormat.none).font(DS.code).textSelection(.enabled) }
        GlanceRow(L("本机 IPv6")) {
            Text(verbatim: v6?.address ?? L("无")).font(v6 == nil ? DS.body : DS.code).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
        if let ports = proxyPorts {
            GlanceRow(L("代理端口")) { Text(verbatim: ports).font(DS.code) }
        }
    }

    private var proxyPorts: String? { Self.ports(core.summary) }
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

    private func openNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") { NSWorkspace.shared.open(url) }
    }

    // MARK: Usage rows

    @ViewBuilder private var subscriptionRows: some View {
        let list = SubscriptionHealth.byUrgency(core.realSubscriptions)
        if list.isEmpty {
            Text(core.hasNodes ? L("暂无订阅，节点均为手动添加") : L("暂无订阅")).font(DS.body).foregroundStyle(DS.ink2)
        }
        ForEach(list.prefix(4)) { status in
            let health = SubscriptionHealth(status)
            let expiry: String? = health.verdict != .ok ? health.word : status.expiryDate.map { SubscriptionHealth.expiryText($0) }
            let expiryText = Text(verbatim: expiry.map { " · " + $0 } ?? "").foregroundStyle(health.verdict == .ok ? DS.ink2 : health.verdict.color)
            let countText = Text(Localization.count("%lld 个节点", status.nodeCount))
            let detail = Text("\(countText)\(expiryText)" as LocalizedStringKey)
            UsageRow(title: Text(verbatim: subscriptionShortLabel(status.group)), detail: detail,
                     fraction: status.remainingFraction.map { 1 - $0 },
                     value: Text(verbatim: status.remainingFraction == nil ? DisplayFormat.none
                                 : DisplayFormat.bytes(unsigned: status.used ?? 0) + " / " + DisplayFormat.bytes(unsigned: status.total ?? 0)))
        }
    }

    @ViewBuilder private var trafficRows: some View {
        if let stats, stats.up > 0 || stats.down > 0 {
            let sources = Dictionary(core.catalogNodes.map { ($0.id, $0.source) }, uniquingKeysWith: { first, _ in first })
            let shares = TrafficSourceShare.make(stats, sources: sources, chains: chains)
            let total = shares.reduce(UInt64(0)) { ByteCount.adding($0, $1.bytes) }
            ForEach(shares.prefix(4)) { share in
                UsageRow(title: Text(verbatim: share.name),
                         fraction: total > 0 ? Double(share.bytes) / Double(total) : 0,
                         value: Text(verbatim: DisplayFormat.bytes(unsigned: share.bytes, precision: .detail)))
            }
        } else {
            Text(L(core.state == .running ? "暂无流量" : "内核运行后显示本次运行的流量与去向")).font(DS.body).foregroundStyle(DS.ink2)
        }
    }

    // MARK: Subscriptions

    @ViewBuilder private var subscriptions: some View {
        // Most urgent first (`SubscriptionHealth.byUrgency`): one ending tomorrow was hidden in
        // “另有 N 个” behind a larger plan (VM round 13).
        let list = SubscriptionHealth.byUrgency(core.realSubscriptions)
        if list.isEmpty {
            Text(core.hasNodes ? L("暂无订阅，节点均为手动添加") : L("暂无订阅")).font(DS.footnote).foregroundStyle(DS.ink2)
        }
        // Apart by more than their own lines are, so two plans do not read as one (review 12-18).
        VStack(alignment: .leading, spacing: 16) {
            ForEach(list.prefix(3)) { subscription in GlanceSubscription(status: subscription) }
        }
        if list.count > 3 {
            Text(String(format: L("另有 %lld 个订阅"), list.count - 3)).font(DS.footnote).foregroundStyle(DS.ink2)
        }
    }

    // MARK: Traffic

    /// This run's traffic by whose it was: the share of each
    /// subscription, the hand-added nodes and direct, so it reads beside the subscriptions' quotas.
    /// The total each way is the inspector's 本次运行, the rate the status bar's, per app the panel's.
    @ViewBuilder private var traffic: some View {
        if let stats, stats.up > 0 || stats.down > 0 {
            // The core counts a subscription's node by its reference (`@source/name`), the catalog's id.
            let sources = Dictionary(core.catalogNodes.map { ($0.id, $0.source) }, uniquingKeysWith: { first, _ in first })
            let shares = TrafficSourceShare.make(stats, sources: sources, chains: chains)
            let total = shares.reduce(UInt64(0)) { ByteCount.adding($0, $1.bytes) }
            ForEach(shares.prefix(3)) { share in TrafficSourceRow(share: share, total: total) }
            if shares.count > 3 {
                let rest = shares.dropFirst(3).reduce(UInt64(0)) { ByteCount.adding($0, $1.bytes) }
                TrafficSourceRow(share: TrafficSourceShare(name: String(format: L("其他 %lld 项"), shares.count - 3), kind: .other, bytes: rest), total: total)
            }
        } else {
            Text(L(core.state == .running ? "暂无流量" : "内核运行后显示本次运行的流量与去向")).font(DS.footnote).foregroundStyle(DS.ink2)
        }
    }
}

/// Where this run's bytes went: one subscription, the hand-added nodes, or direct.
struct TrafficSourceShare: Identifiable, Equatable {
    enum Kind: Equatable { case subscription, manual, direct, other }
    let name: String
    let kind: Kind
    let bytes: UInt64
    var id: String { name }

    /// Sums the core's per-node totals (both ways) by the subscription each node came from; direct
    /// is the core's own DIRECT counter. All from one read of the counters, so every figure only
    /// grows: direct used to be the run's total minus the nodes', two figures read at different
    /// times, and fell back while connections were open. Largest first, direct last among equals.
    static func make(_ stats: TrafficStats, sources: [String: String], chains: Set<String> = []) -> [TrafficSourceShare] {
        var bySource: [String: UInt64] = [:]
        var manual: UInt64 = 0
        var chained: UInt64 = 0
        var direct: UInt64 = 0
        for node in stats.nodes where !Outbound.isReject(node.name) {
            let bytes = ByteCount.adding(node.up, node.down)
            if Outbound.isDirect(node.name) { direct = ByteCount.adding(direct, bytes); continue }
            if let source = sources[node.name] { bySource[source] = ByteCount.adding(bySource[source] ?? 0, bytes) }
            else if chains.contains(node.name) { chained = ByteCount.adding(chained, bytes) }
            else { manual = ByteCount.adding(manual, bytes) }
        }
        var out = bySource.map { TrafficSourceShare(name: subscriptionShortLabel($0.key), kind: .subscription, bytes: $0.value) }
        if manual > 0 { out.append(TrafficSourceShare(name: L("手动添加"), kind: .manual, bytes: manual)) }
        if chained > 0 { out.append(TrafficSourceShare(name: L("链路"), kind: .manual, bytes: chained)) }
        if direct > 0 { out.append(TrafficSourceShare(name: L("直连"), kind: .direct, bytes: direct)) }
        return out.sorted { ($0.bytes, $0.kind == .direct ? 0 : 1, $0.name) > ($1.bytes, $1.kind == .direct ? 0 : 1, $1.name) }
    }
}

/// A share of this run's traffic: its name, the bytes and the percent, a small bar below.
struct TrafficSourceRow: View {
    let share: TrafficSourceShare
    let total: UInt64
    var body: some View {
        let fraction = total > 0 ? Double(share.bytes) / Double(total) : 0
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: share.name).font(DS.body).foregroundStyle(share.kind == .subscription ? DS.ink : DS.ink2).lineLimit(1)
                Spacer(minLength: 8)
                Text(verbatim: DisplayFormat.bytes(unsigned: share.bytes, precision: .detail)).font(DS.body).foregroundStyle(DS.ink2).monospacedDigit()
                Text(verbatim: DisplayFormat.percent(fraction, rounding: .down)).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
                    .frame(minWidth: 32, alignment: .trailing)
            }
            ShareBar(fraction: fraction).accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A part of the facts card: its title, a quiet action at its right, its rows.
struct GlancePart<Content: View>: View {
    let title: String
    var action: (String, () -> Void)?
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: title).font(DS.heading)
                Spacer(minLength: 8)
                if let action {
                    Button(action.0, action: action.1).buttonStyle(.plain).font(DS.footnote).foregroundStyle(.tint)
                }
            }
            .padding(.bottom, 4)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One of the third row's cards: a title, a quiet action at its right, rows of facts.
struct GlanceCard<Content: View>: View {
    let title: String
    var action: (String, () -> Void)?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: title).font(DS.heading)
                Spacer(minLength: 8)
                if let action {
                    Button(action.0, action: action.1).buttonStyle(.plain).font(DS.footnote).foregroundStyle(.tint)
                }
            }
            .padding(.bottom, 4)
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .activityCard()
    }
}

/// A fact in a glance card: its name at the left, its value at the right.
struct GlanceRow<Value: View>: View {
    let name: String
    @ViewBuilder var value: Value
    init(_ name: String, @ViewBuilder value: () -> Value) { self.name = name; self.value = value() }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(verbatim: name).font(DS.body).foregroundStyle(DS.ink2)
            Spacer(minLength: 8)
            value.font(DS.body).foregroundStyle(DS.ink2).lineLimit(1)
        }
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
