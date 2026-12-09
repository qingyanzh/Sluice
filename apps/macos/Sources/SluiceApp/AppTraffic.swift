import SluiceMenuKit
import SwiftUI

/// One row of the panel's traffic table (design-system.md 3.3, 2026-12-09): an app and the bytes it
/// moved, and through which exit, policy group and subscription. An app that used one exit is
/// one row; an app that used several is a parent row with one child row per exit.
struct AppTraffic: Identifiable, Equatable {
    /// The app's client key (`AppNames.client`), as every request list keys it; nil when unknown.
    let app: String?
    /// The node it left through, `DIRECT`; nil on a parent row that used several.
    let exit: String?
    /// The policy group that chose the exit; nil on a parent row that used several.
    let policy: String?
    /// Whose traffic it was: a subscription's name, `nil` for a hand-added node or a direct one.
    let source: String?
    let exits: Int
    let connections: Int
    let up: UInt64
    let down: UInt64
    /// Bytes per second over its connections still open.
    let rateDown: UInt64
    let rateUp: UInt64
    var children: [AppTraffic]?

    var id: String { (app ?? "") + "\u{1F}" + (exit ?? "*") }
    var total: UInt64 { ByteCount.adding(up, down) }
    /// Sort keys for the table (a parent with several exits sorts by its exit count).
    var appKey: String { app.map { ApplicationRequestFilter.key($0) } ?? "" }
    var exitKey: String { exit.map(subscriptionShortLabel) ?? "" }
    var sourceKey: String { source ?? "" }

    /// Sums the requests the core keeps by app, then by exit. Refused requests (REJECT) moved
    /// nothing and are a policy action, not traffic (6.4): left out. `sources` maps a node's name
    /// to the subscription it came from.
    static func make(_ requests: [Connection], sources: [String: String]) -> [AppTraffic] {
        var byApp: [String?: [String: [Connection]]] = [:]
        for request in requests where request.outbound != "REJECT" {
            byApp[request.process, default: [:]][request.outbound, default: []].append(request)
        }
        return byApp.map { app, byExit in
            let rows = byExit.map { exit, list in
                // The group named most often: one exit is reached through one group almost always.
                let policy = Dictionary(grouping: list, by: \.policy).max { $0.value.count < $1.value.count }?.key
                let open = list.filter { $0.endMs == nil }
                return AppTraffic(app: app, exit: exit, policy: policy, source: exit == "DIRECT" ? nil : sources[exit],
                                  exits: 1, connections: list.count,
                                  up: list.reduce(0) { ByteCount.adding($0, $1.up ?? 0) },
                                  down: list.reduce(0) { ByteCount.adding($0, $1.down ?? 0) },
                                  rateDown: open.reduce(0) { $0 + ($1.rateDown ?? 0) },
                                  rateUp: open.reduce(0) { $0 + ($1.rateUp ?? 0) })
            }.sorted { ($0.down, $0.exitKey) > ($1.down, $1.exitKey) }
            if rows.count == 1 { return rows[0] }
            return AppTraffic(app: app, exit: nil, policy: nil, source: nil, exits: rows.count,
                              connections: rows.reduce(0) { $0 + $1.connections },
                              up: rows.reduce(0) { ByteCount.adding($0, $1.up) },
                              down: rows.reduce(0) { ByteCount.adding($0, $1.down) },
                              rateDown: rows.reduce(0) { $0 + $1.rateDown }, rateUp: rows.reduce(0) { $0 + $1.rateUp },
                              children: rows)
        }
    }

    /// The rows whose app, exit, group or subscription contains `query`; a parent stays with the
    /// children that match, or whole when the app itself matches.
    static func filter(_ rows: [AppTraffic], _ query: String) -> [AppTraffic] {
        guard !query.isEmpty else { return rows }
        func hit(_ row: AppTraffic) -> Bool {
            [row.appKey, row.exit ?? "", row.exitKey, row.policy ?? "", row.source ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        return rows.compactMap { row in
            if hit(row) { return row }
            guard let children = row.children?.filter(hit), !children.isEmpty else { return nil }
            var kept = row
            kept.children = children
            return kept
        }
    }
}

/// The panel's 流量 view: which app used how much, through which exit, whose traffic. A table
/// like the other views (activity monitor's density, sortable columns, a status bar), no chart:
/// the rate over time is the activity page's; here are the amounts.
struct AppTrafficView: View {
    @Environment(Core.self) private var core
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    let view: Binding<RequestsViewKind>
    @State private var query = ""
    @State private var sortOrder = [KeyPathComparator(\AppTraffic.down, order: .reverse)]
    @State private var selection: AppTraffic.ID?
    static let choiceFits = ToolbarFit(iconsOnly: 720, withText: 720)
    static let searchFits = ToolbarFit(iconsOnly: 640, withText: 680)

    var body: some View { LiveScope(core.live) { liveBody } }

    private func sorted(_ rows: [AppTraffic]) -> [AppTraffic] {
        rows.sorted(using: sortOrder).map { row in
            var row = row
            row.children = row.children.map { $0.sorted(using: sortOrder) }
            return row
        }
    }

    @ViewBuilder private var liveBody: some View {
        let sources = Dictionary(core.catalogNodes.map { ($0.name, $0.source) }, uniquingKeysWith: { first, _ in first })
        let all = AppTraffic.make(core.connections, sources: sources)
        let rows = sorted(AppTraffic.filter(all, query.trimmingCharacters(in: .whitespacesAndNewlines)))
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
                .modifier(PanelToolbar(owner: .traffic, selection: view, expanded: Self.choiceFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText), items: toolbarItems))
            Table(rows, children: \.children, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("应用", value: \.appKey) { row in
                    if row.app != nil || row.exit == nil || row.children != nil { ClientCell(process: row.app) } else { Text(verbatim: "") }
                }
                .width(min: 140, ideal: 200)
                TableColumn("出口", value: \.exitKey) { row in
                    if let exit = row.exit { OutboundTag(name: exit) }
                    else { Text(String(format: L("%lld 个出口"), row.exits)).cellForeground(DS.ink3) }
                }
                .width(min: 100, ideal: 150)
                TableColumn("策略组") { row in Text(verbatim: row.policy.map(subscriptionShortLabel) ?? "").lineLimit(1).cellForeground(DS.ink2) }
                    .width(min: 70, ideal: 110)
                TableColumn("流量来源", value: \.sourceKey) { row in
                    Text(verbatim: Self.source(row)).lineLimit(1).cellForeground(row.source == nil ? DS.ink3 : DS.ink2)
                }
                .width(min: 70, ideal: 110)
                TableColumn("连接", value: \.connections) { Text("\($0.connections)").monospacedDigit() }
                    .width(min: 40, ideal: 52).alignment(.trailing)
                TableColumn("上传", value: \.up) { Text(DisplayFormat.bytes(unsigned: $0.up)).monospacedDigit() }
                    .width(min: 60, ideal: 76).alignment(.trailing)
                TableColumn("下载", value: \.down) { Text(DisplayFormat.bytes(unsigned: $0.down)).monospacedDigit() }
                    .width(min: 60, ideal: 76).alignment(.trailing)
                TableColumn("当前速率", value: \.rateDown) { row in
                    Text(row.rateDown + row.rateUp == 0 ? DisplayFormat.none : "↓ " + DisplayFormat.bytes(unsigned: row.rateDown) + "/s")
                        .monospacedDigit().cellForeground(row.rateDown + row.rateUp == 0 ? DS.ink3 : DS.ink)
                }
                .width(min: 70, ideal: 96).alignment(.trailing)
            }
            .font(DS.body).alternatingRowBackgrounds(rows.isEmpty ? .disabled : .enabled)
            .overlay {
                if rows.isEmpty {
                    if core.state != .running {
                        EmptyState(icon: "chart.bar.doc.horizontal", title: core.state == .starting ? "Sluice 正在启动" : "Sluice 未运行",
                                   detail: "内核运行后按应用统计流量：用了多少、经哪个出口、来自哪个订阅")
                    } else if !all.isEmpty {
                        EmptyState(icon: "magnifyingglass", title: "没有匹配的应用", detail: "换个应用、出口或订阅，或清除筛选查看全部",
                                   action: ("清除筛选", { query = "" }))
                    } else {
                        EmptyState(icon: "chart.bar.doc.horizontal", title: "还没有流量", detail: "应用联网后会按应用显示在这里")
                    }
                }
            }
            Divider()
            statusBar(all)
        }
        .onPageVisibility { visible in core.observeRecentRates(visible, source: RequestsViewKind.traffic.observer) }
    }

    /// "魔戒" for a subscription's node, "直连" for DIRECT, "手动添加" for a node of no subscription.
    static func source(_ row: AppTraffic) -> String {
        if let source = row.source { return subscriptionShortLabel(source) }
        guard let exit = row.exit else { return "" }
        return exit == "DIRECT" ? L("直连") : L("手动添加")
    }

    /// The count and the sum of what the table holds, and what it is counted from: the requests the
    /// core keeps, not everything since it started (that total is in the activity page's 本次运行).
    private func statusBar(_ all: [AppTraffic]) -> some View {
        let up = all.reduce(0) { ByteCount.adding($0, $1.up) }
        let down = all.reduce(0) { ByteCount.adding($0, $1.down) }
        return HStack(spacing: 12) {
            Text(L("按最近 \(core.connections.count) 条请求统计")).foregroundStyle(DS.ink3)
            Spacer()
            Text(L("\(all.count) 个应用")).monospacedDigit()
            Text(verbatim: "↓ " + DisplayFormat.bytes(unsigned: down) + "  ↑ " + DisplayFormat.bytes(unsigned: up)).monospacedDigit()
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
    }

    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageSearch(id: "panel.traffic", prompt: "应用、出口或订阅", text: $query,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }
}
