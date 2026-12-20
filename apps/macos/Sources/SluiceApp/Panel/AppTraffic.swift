import SluiceMenuKit
import SwiftUI

/// One row of the panel's traffic table: an app and the bytes it
/// moved, and through which exit, policy group and subscription. An app that used one exit is
/// one row; an app that used several is a parent row with one child row per exit.
struct AppTraffic: Identifiable, Equatable {
    /// The app's client key (`AppNames.client`), as every request list keys it; nil when unknown.
    let app: String?
    /// The node it left through, `DIRECT`; nil on a parent row that used several.
    let exit: String?
    /// The policy group that chose the exit; nil on a parent row that used several.
    let policy: String?
    /// Whose traffic it was, written out (`source(exit:sources:chains:)`); nil on a parent row.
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
    var appKey: String { app.map { ApplicationRequestFilter.name($0) } ?? "" }
    var exitKey: String { exit.map(subscriptionShortLabel) ?? "" }
    var sourceKey: String { source ?? "" }

    /// Whose traffic it was, as the table writes it: the subscription the node came from,
    /// 链路 for a chain, 直连 for DIRECT, 手动添加 for a node of no subscription.
    static func source(exit: String, sources: [String: String], chains: Set<String>) -> String {
        if Outbound.isDirect(exit) { return Outbound.title(exit) }
        if let source = sources[exit] { return subscriptionShortLabel(source) }
        // The core names a subscription's node “@source/name” (VM 12-12: read as 手动添加).
        if exit.hasPrefix("@"), let slash = exit.firstIndex(of: "/") {
            let source = String(exit[exit.index(after: exit.startIndex)..<slash])
            return source.removingPercentEncoding ?? source
        }
        // The kind of source for a node of no subscription: the 出口 column beside it names the
        // node (naming it here too said one thing twice in a row, 12-19).
        return chains.contains(exit) ? L("链路") : L("手动添加")
    }

    /// The rows: since the core started when it keeps per-app totals (`totals`), otherwise summed
    /// from the requests it keeps. Connection counts and rates are always the requests'. Refused
    /// traffic (REJECT) moved nothing and is a policy action, not traffic (6.4): left out.
    static func make(totals: [AppTrafficTotal]?, requests: [Connection], sources: [String: String], chains: Set<String> = []) -> [AppTraffic] {
        struct Sum { var policy: [String: Int] = [:]; var up: UInt64 = 0; var down: UInt64 = 0; var connections = 0; var rateUp: UInt64 = 0; var rateDown: UInt64 = 0 }
        var byApp: [String?: [String: Sum]] = [:]
        for request in requests where !Outbound.isReject(request.outbound) {
            var sum = byApp[request.process, default: [:]][request.outbound, default: Sum()]
            sum.connections += 1
            sum.policy[request.policy, default: 0] += 1
            if request.endMs == nil { sum.rateUp += request.rateUp ?? 0; sum.rateDown += request.rateDown ?? 0 }
            if totals == nil { sum.up = ByteCount.adding(sum.up, request.up ?? 0); sum.down = ByteCount.adding(sum.down, request.down ?? 0) }
            byApp[request.process, default: [:]][request.outbound] = sum
        }
        for total in totals ?? [] where !Outbound.isReject(total.outbound) && (total.up > 0 || total.down > 0) {
            let app = total.process.flatMap { AppNames.client(name: $0, path: nil, ownRequest: false) }
            var sum = byApp[app, default: [:]][total.outbound, default: Sum()]
            sum.up = ByteCount.adding(sum.up, total.up)
            sum.down = ByteCount.adding(sum.down, total.down)
            sum.policy[total.policy, default: 0] += 1
            byApp[app, default: [:]][total.outbound] = sum
        }
        // One app is one row: the core's totals name it by its process name and the requests by
        // their client key (its path for an app bundle), which listed the same app twice (user
        // 12-19: two “Claude” rows). Merged under the requests' key, which carries the icon.
        var named: [String: String] = [:]
        for key in byApp.keys { if let key { let name = ApplicationRequestFilter.name(key); if named[name] == nil || key.contains("/") { named[name] = key } } }
        var merged: [String?: [String: Sum]] = [:]
        for (app, byExit) in byApp {
            let key = app.map { named[ApplicationRequestFilter.name($0)] ?? $0 }
            for (exit, sum) in byExit {
                var into = merged[key, default: [:]][exit, default: Sum()]
                into.up = ByteCount.adding(into.up, sum.up); into.down = ByteCount.adding(into.down, sum.down)
                into.connections += sum.connections; into.rateUp += sum.rateUp; into.rateDown += sum.rateDown
                into.policy.merge(sum.policy, uniquingKeysWith: +)
                merged[key, default: [:]][exit] = into
            }
        }
        return merged.compactMap { app, byExit in
            let rows = byExit.compactMap { exit, sum -> AppTraffic? in
                if sum.up == 0 && sum.down == 0 && sum.connections == 0 { return nil }
                // The group named most often: one exit is reached through one group almost always.
                let policy = sum.policy.max { $0.value < $1.value }?.key
                return AppTraffic(app: app, exit: exit, policy: policy, source: source(exit: exit, sources: sources, chains: chains),
                                  exits: 1, connections: sum.connections, up: sum.up, down: sum.down,
                                  rateDown: sum.rateDown, rateUp: sum.rateUp)
            }.sorted { ($0.down, $0.exitKey) > ($1.down, $1.exitKey) }
            if rows.isEmpty { return nil }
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
    /// The app chosen in the panel's sidebar (`PanelSourcesColumn`); nil lists every app.
    @State private var app: String?
    @State private var sourceList = RequestSources()
    @State private var sortOrder = [KeyPathComparator(\AppTraffic.down, order: .reverse)]
    @State private var selection: AppTraffic.ID?
    @State private var inspected = PanelSelection<AppTraffic>()
    /// The library's chain names (read when the view shows), for 链路 in 流量来源.
    @State private var chains: Set<String> = []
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

    /// The columns people chose from the header menu (7.2 第 2 条).
    @AppStorage("panel.traffic.columns") private var savedColumns = Data()
    @ViewBuilder private var liveBody: some View {
        let sources = Dictionary(core.catalogNodes.map { ($0.name, $0.source) }, uniquingKeysWith: { first, _ in first })
        let all = AppTraffic.make(totals: core.stats?.apps, requests: core.connections, sources: sources, chains: chains)
        let rows = sorted(AppTraffic.filter(all, query.trimmingCharacters(in: .whitespacesAndNewlines)).filter { app == nil || ($0.app ?? "") == app })
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
                .modifier(PanelToolbar(owner: .traffic, selection: view, expanded: Self.choiceFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText), items: toolbarItems))
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "panel.traffic", prompt: "应用、出口或订阅", text: $query))
            Table(rows, children: \.children, selection: $selection, sortOrder: $sortOrder,
                  columnCustomization: StoredColumns.binding($savedColumns)) {
                TableColumn("应用", value: \.appKey) { row in
                    if row.app != nil || row.exit == nil || row.children != nil { ClientCell(process: row.app) } else { Text(verbatim: "") }
                }
                .width(min: 140, ideal: 200).customizationID("app").disabledCustomizationBehavior(.visibility)
                TableColumn("出口", value: \.exitKey) { row in
                    if let exit = row.exit { OutboundTag(name: exit) }
                    else { Text(String(format: L("%lld 个出口"), row.exits)).cellForeground(DS.ink2) }
                }
                .width(min: 100, ideal: 150).customizationID("exit").disabledCustomizationBehavior(.visibility)
                TableColumn("策略组") { row in Text(verbatim: row.policy.map { Outbound.isBuiltIn($0) ? Outbound.title($0) : subscriptionShortLabel($0) } ?? "").lineLimit(1).cellForeground(DS.ink2) }
                    .width(min: 70, ideal: 110).customizationID("policy")
                TableColumn("流量来源", value: \.sourceKey) { row in
                    Text(verbatim: row.source ?? "").lineLimit(1).cellForeground(DS.ink2)
                }
                .width(min: 70, ideal: 110).customizationID("source")
                TableColumn("连接", value: \.connections) { Text("\($0.connections)").monospacedDigit() }
                    .width(min: 40, ideal: 52).alignment(.trailing).customizationID("connections")
                TableColumn("上传", value: \.up) { Text(DisplayFormat.bytes(unsigned: $0.up)).monospacedDigit() }
                    .width(min: 60, ideal: 76).alignment(.trailing).customizationID("up")
                TableColumn("下载", value: \.down) { Text(DisplayFormat.bytes(unsigned: $0.down)).monospacedDigit() }
                    .width(min: 60, ideal: 76).alignment(.trailing).customizationID("down")
                TableColumn("当前速率", value: \.rateDown) { row in
                    // The larger direction, as the status menu and the exit cards write it.
                    Text(row.rateDown + row.rateUp == 0 ? DisplayFormat.none : flowReading(row.rateDown, row.rateUp))
                        .monospacedDigit().cellForeground(row.rateDown + row.rateUp == 0 ? DS.ink2 : DS.ink)
                }
                .width(min: 70, ideal: 96).alignment(.trailing).customizationID("rate")
            }
            .font(DS.body).alternatingRowBackgrounds(TableStripes.shown(rows.count))
            .overlay {
                if rows.isEmpty {
                    if core.state != .running {
                        EmptyState(icon: "chart.bar.doc.horizontal", title: core.state == .starting ? "Sluice 正在启动" : "Sluice 未运行",
                                   detail: "Sluice 运行后按应用统计流量用量、出口和来源订阅")
                    } else if !all.isEmpty {
                        EmptyState(icon: "magnifyingglass", title: "无匹配的应用", detail: "尝试其他应用、出口或订阅，或清除筛选查看全部",
                                   action: ("清除筛选", { query = "" }))
                    } else {
                        EmptyState(icon: "chart.bar.doc.horizontal", title: "暂无流量", detail: "应用联网后将显示在此处")
                    }
                }
            }
            Divider()
            statusBar(all)
        }
        .panelInspector(.traffic, help: "在右侧显示选中应用的流量与出口", shownKey: "panel.traffic.inspector") {
            TrafficInspectorPane(model: inspected)
        }
        .onChange(of: Self.inspected(selection, in: rows), initial: true) { _, row in inspected.row = row }
        .panelSources(.traffic, model: sourceList, state: Self.sources(all, selected: app)) { app = $0 }
        .onPageVisibility { visible in core.observeRecentRates(visible, source: RequestsViewKind.traffic.observer) }
        .task { chains = Set(NodeLibrary.contents(of: core.nodeLibrary.read()).chains.map(\.name)) }
    }

    /// The sidebar's list: every app by name, with its connections.
    static func sources(_ all: [AppTraffic], selected: String?) -> RequestSources.State {
        let entries = all.map { row in
            RequestSources.Entry(id: row.app ?? "", title: row.app.map { ApplicationRequestFilter.name($0) } ?? L("未识别的应用"),
                                 process: row.app, count: row.connections, failing: false)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return RequestSources.State(entries: entries, total: all.reduce(0) { $0 + $1.connections }, selected: selected,
                                    allTitle: L("全部应用"), groups: false)
    }

    /// The selected row's app, whole: a child row (one of its exits) shows its parent.
    static func inspected(_ id: AppTraffic.ID?, in rows: [AppTraffic]) -> AppTraffic? {
        guard let id else { return nil }
        for row in rows {
            if row.id == id { return row }
            if let children = row.children, children.contains(where: { $0.id == id }) { return row }
        }
        return nil
    }

    /// The count and the sum of what the table holds, and what it is counted from: since the core
    /// started when it keeps per-app totals, else the requests it keeps.
    private func statusBar(_ all: [AppTraffic]) -> some View {
        let up = all.reduce(0) { ByteCount.adding($0, $1.up) }
        let down = all.reduce(0) { ByteCount.adding($0, $1.down) }
        return HStack(spacing: 12) {
            Text(core.stats?.apps != nil ? L("本次运行以来") : L("按最近 \(core.connections.count) 条请求统计")).foregroundStyle(DS.ink2)
            Spacer()
            Text(L("\(all.count) 个应用")).monospacedDigit()
            Text(verbatim: readingLine(["↓ " + DisplayFormat.bytes(unsigned: down), "↑ " + DisplayFormat.bytes(unsigned: up)])).monospacedDigit()
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
    }

    @ViewBuilder private var toolbarItems: some View {
    }
}
