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
    /// 链路 for a chain, 手动添加 for a node of no subscription; a built-in outbound (直连, 本地应答)
    /// is no node and names itself.
    static func source(exit: String, sources: [String: String], chains: Set<String>) -> String {
        if Outbound.isBuiltIn(exit) { return Outbound.title(exit) }
        if let source = sources[exit] { return subscriptionShortLabel(source) }
        // The core names a subscription's node “@source/name” (read as 手动添加).
        if exit.hasPrefix("@"), let slash = exit.firstIndex(of: "/") {
            let source = String(exit[exit.index(after: exit.startIndex)..<slash])
            return source.removingPercentEncoding ?? source
        }
        // The kind of source for a node of no subscription: the 出口 column beside it names the
        // node (naming it here too said one thing twice in a row).
        return chains.contains(exit) ? L("链路") : L("手动添加")
    }

    /// The rows: since the core started when it keeps per-app totals (`totals`), otherwise summed
    /// from the requests it keeps. Connection counts and rates are always the requests'. Refused
    /// traffic (REJECT) moved nothing and is a policy action, not traffic: left out.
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
        // their client key (its path for an app bundle), which listed the same app twice (two
        // “Claude” rows). Merged under the requests' key, which carries the icon.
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
    @State private var query = ""
    /// The app chosen in the panel's sidebar (`PanelSourcesColumn`); nil lists every app.
    @State private var app: String?
    @State private var sourceList = RequestSources()
    @State private var sortKey = "down-desc"
    /// The apps whose exits are listed under them.
    @State private var opened: Set<AppTraffic.ID> = []
    @State private var selection: AppTraffic.ID?
    @State private var inspected = PanelSelection<AppTraffic>()
    /// The library's chain names (read when the view shows), for 链路 in 流量来源.
    @State private var chains: Set<String> = []

    var body: some View {
        LiveScope(core.live) { liveBody } 
    }

    /// A row as the table shows it: an app, or one of an open app's exits under it.
    struct Line: Identifiable {
        let row: AppTraffic
        let member: Bool
        /// Nil where there is nothing to open.
        let isOpen: Bool?
        var id: AppTraffic.ID { row.id }
    }
    /// The rows in a column's order, an app's exits in the same order under it. A search opens
    /// every app, or the exit it found would stay out of sight.
    static func lines(_ rows: [AppTraffic], by key: String, opened: Set<AppTraffic.ID>, searching: Bool) -> [Line] {
        sorted(rows, by: key).flatMap { row -> [Line] in
            guard let children = row.children else { return [Line(row: row, member: false, isOpen: nil)] }
            let open = searching || opened.contains(row.id)
            return [Line(row: row, member: false, isOpen: open)] + (open ? sorted(children, by: key).map { Line(row: $0, member: true, isOpen: nil) } : [])
        }
    }
    static func sorted(_ rows: [AppTraffic], by key: String) -> [AppTraffic] {
        let order: SortOrder = key.hasSuffix("-desc") ? .reverse : .forward
        let column: KeyPathComparator<AppTraffic> = switch key.replacingOccurrences(of: "-desc", with: "") {
        case "app": KeyPathComparator(\.appKey, comparator: .localizedStandard, order: order)
        case "exit": KeyPathComparator(\.exitKey, comparator: .localizedStandard, order: order)
        case "source": KeyPathComparator(\.sourceKey, comparator: .localizedStandard, order: order)
        case "connections": KeyPathComparator(\.connections, order: order)
        case "up": KeyPathComparator(\.up, order: order)
        case "rate": KeyPathComparator(\.rateDown, order: order)
        default: KeyPathComparator(\.down, order: order)
        }
        // Rows that tie stay where they are from one reading to the next.
        return rows.sorted(using: [column, KeyPathComparator(\.id)])
    }
    private func toggle(_ line: Line) {
        guard query.isEmpty, line.isOpen != nil else { return }
        if opened.remove(line.id) == nil { opened.insert(line.id) }
    }
    private var columns: [CardColumn<Line>] {
        func quiet(_ text: String) -> some View { Text(verbatim: text).monospacedDigit().foregroundStyle(DS.ink2).lineLimit(1) }
        return [
            CardColumn("app", "应用", width: 190, min: 140, fills: true, sorts: true, interactive: true) { line in
                HStack(spacing: 4) {
                    RowDisclosure(open: line.isOpen, member: line.member) { toggle(line) }
                    ClientCell(process: line.row.app)
                }
            },
            CardColumn("exit", "出口", width: 130, min: 90, sorts: true) { line in
                if let exit = line.row.exit { OutboundTag(name: exit) }
                else { quiet(String(format: L("%lld 个出口"), line.row.exits)) }
            },
            CardColumn("policy", "策略组", width: 100, min: 70, hide: 1) { line in
                quiet(line.row.policy.map { Outbound.isBuiltIn($0) ? Outbound.title($0) : subscriptionShortLabel($0) } ?? "")
            },
            CardColumn("source", "流量来源", width: 100, min: 70, hide: 3, sorts: true) { quiet($0.row.source ?? "") },
            CardColumn("connections", "连接", width: 64, min: 52, max: 120, trailing: true, hide: 2, sorts: true, largestFirst: true) { quiet("\($0.row.connections)") },
            CardColumn("up", "上传", width: 84, min: 68, max: 140, trailing: true, hide: 5, sorts: true, largestFirst: true) { quiet(DisplayFormat.bytes(unsigned: $0.row.up)) },
            CardColumn("down", "下载", width: 84, min: 68, max: 140, trailing: true, sorts: true, largestFirst: true) { quiet(DisplayFormat.bytes(unsigned: $0.row.down)) },
            CardColumn("rate", "当前速率", width: 104, min: 84, max: 160, trailing: true, hide: 4, sorts: true, largestFirst: true) { line in
                // The larger direction, as the status menu and the exit cards write it.
                quiet(line.row.rateDown + line.row.rateUp == 0 ? DisplayFormat.none : flowReading(line.row.rateDown, line.row.rateUp))
            },
        ]
    }

    /// The columns people chose from the header menu.
    @StoredData("panel.traffic.columns") private var savedColumns
    @ViewBuilder private var liveBody: some View {
        let sources = Dictionary(core.catalogNodes.map { ($0.name, $0.source) }, uniquingKeysWith: { first, _ in first })
        let all = AppTraffic.make(totals: core.stats?.apps, requests: core.connections, sources: sources, chains: chains)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = AppTraffic.filter(all, trimmed)
        let rows = found.filter { app == nil || ($0.app ?? "") == app }
        let lines = Self.lines(rows, by: sortKey, opened: opened, searching: !trimmed.isEmpty)
        let line = { (id: AppTraffic.ID?) -> Line? in id.flatMap { id in lines.first { $0.id == id } } }
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "panel.traffic", prompt: "应用、出口或订阅", text: $query))
            CardTable(name: "traffic", label: "流量", rows: lines, columns: columns,
                      selection: Binding(get: { selection.map { [$0] } ?? [] }, set: { selection = $0.first }), savedColumns: $savedColumns,
                      multiple: false, rowHeight: DS.panelRowHeight, sortKey: $sortKey,
                      typeSelect: \.row.appKey,
                      menu: { ids in
                          guard let row = line(ids.first)?.row else { return nil }
                          let path = AppNames.path(row.app).flatMap { $0.contains(".app/") ? $0 : nil }
                          var commands = CommandSet()
                          commands.set(.revealApp, enabled: path != nil) { if let path { core.perform(.reveal(path)) { _ in } } }
                          return ([.command(.revealApp)], commands)
                      },
                      open: { if let line = line($0.first) { toggle(line) } },
                      // ← and → as on the policy page: an app closes and opens; from an exit, ← goes to its app.
                      arrow: { id, opens in
                          guard let line = line(id) else { return false }
                          if let isOpen = line.isOpen { if isOpen != opens { toggle(line) }; return true }
                          guard !opens, line.member, let head = lines.last(where: { $0.row.children?.contains { $0.id == id } == true }) else { return false }
                          selection = head.id
                          return true
                      },
                      copy: { line(selection)?.row.appKey })
            .overlay {
                if rows.isEmpty {
                    if !all.isEmpty {
                        EmptyState.noMatch("无匹配的应用", detail: "尝试其他应用、出口或订阅，或清除筛选查看全部") { query = ""; app = nil }
                    } else if core.state != .running {
                        EmptyState.notRunning(core, detail: "Sluice 运行后按应用统计流量用量、出口和来源订阅")
                    } else {
                        EmptyState(icon: "chart.bar.doc.horizontal", title: "暂无流量", detail: "应用联网后将显示在此处")
                    }
                }
            }
            statusLine(rows, of: all.count)
        }
        .panelInspector(.traffic, help: "在右侧显示选中应用的流量与出口", shownKey: "panel.traffic.inspector") {
            TrafficInspectorPane(model: inspected)
        }
        .onChange(of: Self.inspected(selection, in: rows), initial: true) { _, row in inspected.row = row }
        .panelSources(.traffic, model: sourceList, state: Self.sources(found, selected: app)) { app = $0 }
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
    private func statusLine(_ rows: [AppTraffic], of total: Int) -> some View {
        let up = rows.reduce(0) { ByteCount.adding($0, $1.up) }
        let down = rows.reduce(0) { ByteCount.adding($0, $1.down) }
        // Narrow, the count of apps gives way: the sidebar lists them.
        return ViewThatFits(in: .horizontal) {
            statusLine(up: up, down: down, apps: Self.count(rows.count, of: total))
            statusLine(up: up, down: down, apps: nil)
        }
    }
    static func count(_ shown: Int, of total: Int) -> String {
        shown == total ? L("\(total) 个应用") : String(format: L("显示 %@ / %@ 个应用"), DisplayFormat.count(shown), DisplayFormat.count(total))
    }
    private func statusLine(up: UInt64, down: UInt64, apps: String?) -> some View {
        PanelStatusLine {
            Text(core.stats?.apps != nil ? L("本次运行以来") : L("按最近 \(core.connections.count) 条请求统计"))
        } trailing: {
            if let apps { Text(verbatim: apps) }
            Text(verbatim: readingLine(["↓ " + DisplayFormat.bytes(unsigned: down), "↑ " + DisplayFormat.bytes(unsigned: up)]))
        }
    }
}
