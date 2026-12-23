import SluiceMenuKit
import SwiftUI

struct DashboardRequestFilters: Equatable {
    enum Grouping: String, CaseIterable { case application, host }
    var kind = PanelView.OutboundKind.all
    var grouping = Grouping.application
    var selectedGroup: String?
    var query = ""
    /// Only refused or failed requests (the activity page's “正在失败的目标 → 查看”).
    var failedOnly = false
    /// Only the requests one rule decided (the rules page's “查看命中的请求”), compared as the
    /// rules page compares a reported rule with its own (`RuleView.decided`): a search for the
    /// rule's text misses GEOIP, rule sets and the final rule, which the core reports differently.
    var rule: String?
    /// What an HTTP request was; each narrows with the others. A connection the core did not read
    /// has none of the three and passes only while they are unset.
    var method: String?
    var status: StatusClass?
    var type: HTTPSummary.Kind?
    var narrowsHTTP: Bool { method != nil || status != nil || type != nil }

    enum StatusClass: String, CaseIterable { case success, redirect, client, server, failed
        var title: String {
            switch self {
            case .success: "2xx"
            case .redirect: "3xx"
            case .client: "4xx"
            case .server: "5xx"
            case .failed: "无响应"
            }
        }
        func admits(_ http: HTTPSummary) -> Bool {
            switch self {
            case .success: (200..<300).contains(http.status ?? 0)
            case .redirect: (300..<400).contains(http.status ?? 0)
            case .client: (400..<500).contains(http.status ?? 0)
            case .server: (http.status ?? 0) >= 500
            case .failed: http.status == nil && http.failed
            }
        }
    }
    static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]
    private func admitsHTTP(_ row: DashboardRequest) -> Bool {
        guard narrowsHTTP else { return true }
        guard let http = row.exchange else { return false }
        return (method.map { $0 == http.method.uppercased() } ?? true) && (status?.admits(http) ?? true) && (type.map { $0 == http.kind } ?? true)
    }

    mutating func apply(_ intent: RequestIntent) {
        switch intent {
        case .filterHost(let host): kind = .all; grouping = .host; selectedGroup = host
        case .filterApplication(let application): kind = .all; grouping = .application; selectedGroup = application
        default: break
        }
    }
    mutating func reveal() { kind = .all; selectedGroup = nil; query = ""; failedOnly = false; rule = nil; method = nil; status = nil; type = nil }

    func key(_ row: DashboardRequest) -> String { grouping == .application ? row.application : row.host }

    /// What the list shows of `source`: the rows passing the kind and search filters,
    /// grouped by application or host for the filter bar, and the selected group's rows sorted.
    func apply(to source: [DashboardRequest], sortedBy sortOrder: [KeyPathComparator<DashboardRequest>])
        -> (matching: [DashboardRequest], groups: [String: [DashboardRequest]], rows: [DashboardRequest]) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = source.filter { row in
            kind.admits(row.outbound) && admitsHTTP(row) && row.matches(query) && (!failedOnly || DashboardRequestsView.isRefusedOrFailed(row))
                && (rule.map { RuleView.decided(reported: row.rule, key: $0) } ?? true)
        }
        let groups = Dictionary(grouping: matching, by: key)
        let selected = selectedGroup.map { groups[$0] ?? [] } ?? matching
        return (matching, groups, selected.sorted(using: sortOrder))
    }
}

/// Requests as a table with its filters above it and the inspector on the right: the panel's 最近
/// and 活动 views.
struct DashboardRequestsView: View {
    typealias Grouping = DashboardRequestFilters.Grouping
    @Environment(Core.self) private var core
    /// Its only input, so the panel's re-evaluation skips a view whose kind is unchanged: a
    /// binding passed in (the view switch) is never equal to the last one, and every
    /// switch recomputed every kept request view, filters, sort and table, several times.
    let active: Bool
    @State private var filters = DashboardRequestFilters()
    private var kind: RequestsViewKind { active ? .active : .recent }
    /// Each view watches the feed under its own name.
    private var observer: String { kind.observer }
    @State private var selection: DashboardRequest.ID?
    @State private var pageVisible = false
    @State private var scrollTarget: DashboardRequest.ID?
    @State private var paused = false
    @State private var frozen: [DashboardRequest] = []
    @State private var cache = DashboardRows()
    @State private var sortOrder = [KeyPathComparator(\DashboardRequest.number, order: .reverse)]
    /// The columns people chose from the header menu; each view keeps its own (widths and order
    /// are the native table's, `NativeRequestTable.autosaveName`).
    @StoredData private var savedColumns: Data
    @AppStorage("dashboard.showDetails") private var showDetails = true
    /// What the filter bar above the table shows (`RequestFilterBar`).
    @State private var sources = RequestSources()
    @State private var mitmShown = false
    @State private var breakpointsShown = false
    @State private var shapingShown = false
    /// A HAR file being read.
    @State private var archive: HTTPArchive?
    /// What is about to be exported.
    @State private var exporting: HTTPArchive?
    /// The window's inspector column, and what it shows for this view (`RequestInspection`).
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    @Environment(\.panelSources) private var sourcesSlot
    @State private var inspection = RequestInspection()

    init(active: Bool) {
        self.active = active
        _savedColumns = StoredData("panel.\(active ? "active" : "recent").columns")
    }

    private var source: [DashboardRequest] {
        paused ? frozen : active ? cache.active(core.activeConnections) : cache.recent(core.connections)
    }

    var body: some View {
        LiveScope(core.live) { liveBody }
    }
    @ViewBuilder private var liveBody: some View {
        let source = source
        let (matching, groups, rows) = filters.apply(to: source, sortedBy: sortOrder)
        // One map of app titles for the filter bar and the client column, over every row so a
        // search does not change how an app is called (`ApplicationRequestFilter.titles`).
        let titles = ApplicationRequestFilter.titles(source.lazy.map(\.owner))
        VStack(spacing: 0) {
            // The title alone; the controls are the window's toolbar items, as Finder's. The count is in the status line.
            Color.clear.frame(height: 0)
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "panel.\(kind.rawValue)", prompt: "应用、目标或策略", text: $filters.query))
            VStack(spacing: 0) {
                HeldBar { breakpointsShown = true }
                ShapingBar { shapingShown = true }
                table(rows, titles: titles)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                // What was asked and answered, under the list, for a request the core has read. Not
                // the system's `VSplitView`: with it the table never settled on a width.
                if let row = rows.first(where: { $0.id == selection }), row.httpID != nil {
                    BottomPane(key: "panel.exchange", defaultHeight: 320, minimum: 180) { ExchangeDetail(row: row) }
                }
                Divider()
                footer(rows: rows, of: source.count)
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            .modifier(RequestsSurface(card: !flat))
            // Edge to edge under Finder's toolbar; a card before macOS 26.1.
            .padding(.horizontal, flat ? 0 : 12).padding(.top, flat ? 0 : 10).padding(.bottom, flat ? 0 : 12)
        }
        // Its part of the panel's fixed toolbar (`PanelCommands`): pause, the outcome filter and more.
        .panelCommands(kind, signature: AnyHashable([paused ? 1 : 0, Self.kindIndex(filters.kind), filters.method.hashValue, filters.status.hashValue, filters.type.hashValue, source.isEmpty ? 1 : 0,
                                                     core.mitmSettings.active ? 1 : 0, core.state == .running && !core.reloading ? 1 : 0]),
                       toggle: .init(title: AppCommand.pauseUpdates.title, symbol: paused ? "play" : AppCommand.pauseUpdates.icon, on: paused,
                                     help: paused ? "列表已暂停；点按继续更新" : "仅暂停列表更新，流量照常转发") { togglePause(source) },
                       filter: .init(groups: filterGroups, help: "按出站方式、方法、状态与类型筛选，可同时使用") {
                           filters.kind = .all; filters.method = nil; filters.status = nil; filters.type = nil
                       },
                       more: [
                        .init(title: core.mitmSettings.active ? "HTTPS 解密（已开启）…" : "HTTPS 解密…", symbol: "lock.open") { mitmShown = true },
                        .init(title: "断点…", symbol: "pause.circle") { breakpointsShown = true },
                        .init(title: "弱网模拟…", symbol: "tortoise") { shapingShown = true },
                        .init(title: "导出 HAR…", symbol: "square.and.arrow.up", enabled: !active && rows.contains { $0.httpID != nil }, dividerBefore: true) {
                            Task { exporting = await HTTPArchive.collect(rows, core: core) }
                        },
                        .init(title: "打开 HAR…", symbol: "folder") { archive = HTTPArchive.open(core: core) },
                        .init(title: "清除请求", symbol: "trash", enabled: !active && !source.isEmpty, destructive: true, dividerBefore: true) {
                            Confirmation.ask(Self.clearQuestion) { clear() }
                        },
                        .init(title: "重载配置", symbol: "arrow.triangle.2.circlepath", enabled: core.state == .running && !core.reloading,
                              dividerBefore: true) { core.reload() },
                       ])
        .modifier(ArchiveExport(archive: $exporting))
        .background(HostWindow { if let window = $0 { core.breakpoints.window = window; core.shaping.window = window } })
        .sheet(isPresented: $shapingShown) { NetworkConditionsSheet(current: core.shaping.current).environment(core) }
        .sheet(isPresented: $breakpointsShown) {
            BreakpointsSheet(suggestion: source.first { $0.id == selection }?.url.map { String($0.prefix { $0 != "?" }) }).environment(core)
        }
        .sheet(isPresented: Binding(get: { archive != nil }, set: { if !$0 { archive = nil } })) {
            if let archive { ArchiveSheet(archive: archive).environment(core) }
        }
        .sheet(isPresented: $mitmShown) {
            // A sheet from the fixed toolbar's menu (a popover needs the item it opened from).
            VStack(alignment: .trailing, spacing: 12) {
                MitmPopover(settings: core.mitmSettings, suggestedHost: source.first(where: { $0.id == selection }).map(\.host)).environment(core)
                Button(L("完成")) { mitmShown = false }.keyboardShortcut(.defaultAction).glassButton(prominent: true)
            }
            .padding(16)
            .fittedSheet(width: 480)
        }
        // The selected request in the window's inspector (`WindowInspector`, on the panel's root
        // so its switch sits above it, as in the main window): one pane while this view shows,
        // its content from `inspection`, so the column never changes width as the selection does.
        .onChange(of: RequestInspectorKey(active: pageActive, row: source.first { $0.id == selection }), initial: true) { _, key in
            guard let inspector = windowInspector else { return }
            let owner = "panel.\(kind.rawValue)"
            // Hidden, the view keeps its inspector (one per view, `PanelView.inspectors`): the
            // window shows it again the moment the view returns.
            guard key.active else { return }
            if inspector.owner != owner {
                inspector.attach(owner, shown: showDetails, help: L("在右侧显示选中请求的决定链与详情")) { showDetails = $0 }
                inspection.active = active
                inspection.filter = applyFilter
                inspector.show(owner, RequestInspectorPane(model: inspection))
            }
            inspection.row = key.row
        }
        // The filter bar's list follows the rows, and its choices come back to this view's filters.
        .onChange(of: sourcesState(groups: groups, titles: titles, total: matching.count), initial: true) { _, state in
            sources.update(state)
        }
        // Its apps or hosts are the window's sidebar while it shows (`PanelSourcesColumn`).
        .onChange(of: pageActive, initial: true) { _, shown in
            if shown { sourcesSlot?.attach("panel.\(kind.rawValue)", sources) } else { sourcesSlot?.detach("panel.\(kind.rawValue)") }
        }
        .onAppear { connectFilters(); applyFocus(core.requestFocus) }
        .onPageVisibility { visible in
            pageVisible = visible
            core.observeActiveConnections(visible && active, source: observer)
            core.observeRecentRates(visible && !active, source: observer)
        }
        .onChange(of: active) { _, active in
            core.observeActiveConnections(pageVisible && active, source: observer)
            core.observeRecentRates(pageVisible && !active, source: observer)
        }
        .onChange(of: core.requestFocus) { _, focus in applyFocus(focus) }
        // The main menu's 请求 acts on the selected request, as its row's menu does.
        .focusedSceneValue(\.requestCommands, menuContext(rows: rows, source: source))
        // Esc clears the selection as on every table page (it did not here).
        .escapeClearsSelection(selection != nil) { selection = nil }

        .onChange(of: rows.map(\.id)) {
            if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
        }
    }
    /// Under Finder's toolbar the table runs edge to edge, no card.
    private var flat: Bool {
        return true
    }
    /// What the filter bar lists for these rows: all requests, then each app or host by name.
    private func sourcesState(groups: [String: [DashboardRequest]], titles: [String: String], total: Int) -> RequestSources.State {
        let byApp = filters.grouping == .application
        let name = { (key: String) in byApp ? titles[key] ?? groups[key]?.first?.owner.name ?? key : key }
        let entries = groups.keys.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }.map { key in
            let rows = groups[key] ?? []
            return RequestSources.Entry(id: key, title: name(key), process: byApp ? rows.first?.clientIdentity : nil,
                                        count: rows.count, failing: rows.contains(where: Self.isFailure))
        }
        return RequestSources.State(active: active, grouping: filters.grouping, entries: entries, total: total,
                                    selected: filters.selectedGroup, kind: filters.kind)
    }

    /// The toolbar's filter menu. 活动 has open connections, whose HTTP side is not read yet: the
    /// outbound alone narrows there.
    private var filterGroups: [PanelCommands.Filter.Group] {
        let outbound = PanelCommands.Filter.Group(title: "出站", options: [("all", "全部"), ("proxy", "代理"), ("direct", "直连"), ("reject", "拒绝")],
                                                  selected: ["all", "proxy", "direct", "reject"][Self.kindIndex(filters.kind)]) { id in
            filters.kind = [.all, .proxy, .direct, .reject][["all", "proxy", "direct", "reject"].firstIndex(of: id) ?? 0]
        }
        guard !active else { return [outbound] }
        return [outbound,
                .init(title: "方法", options: [("all", "全部")] + DashboardRequestFilters.methods.map { ($0, $0) }, selected: filters.method ?? "all") { filters.method = $0 == "all" ? nil : $0 },
                .init(title: "状态", options: [("all", "全部")] + DashboardRequestFilters.StatusClass.allCases.map { ($0.rawValue, $0.title) }, selected: filters.status?.rawValue ?? "all") { filters.status = .init(rawValue: $0) },
                .init(title: "类型", options: [("all", "全部")] + HTTPSummary.Kind.allCases.map { ($0.rawValue, $0.title) }, selected: filters.type?.rawValue ?? "all") { filters.type = .init(rawValue: $0) }]
    }

    private func connectFilters() {
        sources.change = { change in
            switch change {
            case .grouping(let grouping): filters.grouping = grouping; filters.selectedGroup = nil; selection = nil
            case .select(let key): filters.selectedGroup = key; selection = nil
            case .kind(let kind): filters.kind = kind
            }
        }
    }

    nonisolated static func kindIndex(_ kind: PanelView.OutboundKind) -> Int {
        switch kind { case .all: 0; case .proxy: 1; case .direct: 2; case .reject: 3 }
    }

    /// The height of a table's status line.
    static let edgeHeight: CGFloat = 28

    /// A failed connection marks its app or host and is counted in the status line (the
    /// inspector's own verdict). A refused request is a policy action, not an exception.
    nonisolated static func isFailure(_ row: DashboardRequest) -> Bool {
        RequestDecision.verdict(row, httpStatus: nil, httpFailed: false) == .failed
    }
    /// What the activity page's “正在失败的目标 → 查看” narrows to: the target refused or failing.
    nonisolated static func isRefusedOrFailed(_ row: DashboardRequest) -> Bool {
        switch RequestDecision.verdict(row, httpStatus: nil, httpFailed: false) {
        case .refused, .failed: true
        default: false
        }
    }

    /// Selects the request another page asked for (a refused request in the egress guard),
    /// clearing whatever would hide it; a record that rolled out is searched for by host.
    private func applyFocus(_ focus: RequestFocus?) {
        guard !active, let focus else { return }
        core.requestFocus = nil
        paused = false; filters.reveal(); filters.failedOnly = focus.failedOnly
        // A rule's requests are filtered by the rule itself, never by its text in the search.
        if let rule = focus.rule {
            filters.rule = rule; selection = nil
            return
        }
        if let id = focus.rowID, core.connections.contains(where: { "recent:\($0.id)" == id }) {
            filters.query = ""; selection = id; showDetails = true
            scrollTarget = id
        } else {
            // Not fetched yet, or already rolled out: narrow to the host, and select the row
            // if it arrives.
            filters.query = focus.host; selection = focus.rowID; showDetails = focus.rowID != nil || showDetails
            scrollTarget = focus.rowID
        }
    }

    /// The table's columns and the order they give way: the rates first, then the duration, the protocol, the upload and download totals; the
    /// rule second to last and the policy last, since troubleshooting reads request → rule → group →
    /// node. Time, client and URL never hide; the client's name is cut (`.tail`), never widening
    /// its column. The ideal widths let the panel at 1100 pt with the inspector show the rule and
    /// both totals (seven columns in about 820 pt).
    static let columns = TableColumnFit(columns: [
        .init(id: "time", ideal: 76),
        // The three that never hide fit the narrowest table (the panel at 680 pt with the
        // inspector open leaves it about 380 pt): a table first laid out wider keeps scrolling.
        .init(id: "client", ideal: 90),
        // Leave space for a legacy scroller beside the inspector at the panel's 680 pt minimum.
        // `filling` grows this column when there is room; its base must fit the narrow case.
        .init(id: "url", ideal: 120),
        // What an HTTP request was, where the core reads one: before the routing figures give way.
        .init(id: "method", ideal: 56, hide: 11),
        .init(id: "status", ideal: 48, hide: 12),
        .init(id: "type", ideal: 60, hide: 9),
        .init(id: "size", ideal: 64, hide: 10),
        .init(id: "wait", ideal: 76, hide: 5),
        .init(id: "rule", ideal: 136, hide: 7),
        .init(id: "policy", ideal: 90, hide: 8),
        .init(id: "protocol", ideal: 56, hide: 4),
        .init(id: "up", ideal: 60, hide: 5),
        .init(id: "upRate", ideal: 72, hide: 2),
        .init(id: "down", ideal: 60, hide: 6),
        .init(id: "downRate", ideal: 72, hide: 1),
        .init(id: "duration", ideal: 64, hide: 3),
    ])
    /// The 活动 view answers “what is moving now”: the totals and the protocol give way
    /// before the live rates there (the rates went first and the view showed totals).
    /// At the narrowest (680 pt beside the inspector) the start time gives way too, so the
    /// download rate stays (only 时间 / 客户端 / URL were left).
    static let activeColumns = TableColumnFit(columns: columns.columns.map { column in
        var column = column
        switch column.id {
        // Open connections: their HTTP side is in 最近, once the core has read it.
        case "method", "status", "type", "size", "wait": column.hide = 0
        case "up": column.hide = 2
        case "down": column.hide = 1
        case "protocol": column.hide = 3
        case "duration": column.hide = 4
        case "time": column.hide = 5
        case "upRate": column.hide = 6
        case "rule": column.hide = 7
        case "policy": column.hide = 8
        case "downRate": column.hide = nil
        default: break
        }
        return column
    })
    private var fit: TableColumnFit { active ? Self.activeColumns : Self.columns }

    private func table(_ rows: [DashboardRequest], titles: [String: String]) -> some View {
        NativeRequestTable(rows: rows, titles: titles, guardTitles: RuleReading.guardTitles(core), fit: fit,
                           selection: $selection, sortOrder: $sortOrder, scrollTarget: $scrollTarget, savedColumns: $savedColumns,
                           autosaveName: "SluiceRequests.\(kind.rawValue).v2",
                           entries: { entries(for: $0) }, perform: { core.perform($0, filter: applyFilter) })
            .overlay {
                if rows.isEmpty { emptyState.transition(.opacity) }
            }
    }

    /// Why the table is empty, in the system's empty view (`ContentUnavailableView`), title in
    /// `ink` and reason in `ink2` (over the table the system drew both grey): nothing
    /// filtered out (the core is stopped, still loading, or nothing has passed through yet) reads
    /// differently from a filter that hides every row, which offers to clear it.
    @ViewBuilder private var emptyState: some View {
        if !source.isEmpty {
            ContentUnavailableView {
                EmptyLabel(active ? L("暂无匹配的连接") : L("暂无匹配的请求"), "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除筛选")).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("清除筛选")) { filters.reveal() }.glassButton()
            }
        } else if core.state != .running && !paused {
            ContentUnavailableView {
                EmptyLabel(core.state == .starting ? L("Sluice 正在启动") : L("Sluice 未运行"), "power")
            } description: {
                Text(active ? L("Sluice 运行后，连接将显示在此处") : L("Sluice 运行后，请求将显示在此处")).foregroundStyle(DS.ink2)
            }
        } else if !active && !core.connectionsLoaded && !paused {
            ContentUnavailableView {
                Label { Text(L("正在载入请求")).foregroundStyle(DS.ink) } icon: { ProgressView().controlSize(.large) }
            }
        } else if active {
            ContentUnavailableView {
                EmptyLabel(L("暂无活动连接"), "point.3.connected.trianglepath.dotted")
            } description: {
                Text(L("经过 Sluice 的连接将显示在此处")).foregroundStyle(DS.ink2)
            }
        } else {
            ContentUnavailableView {
                EmptyLabel(L("暂无请求"), "network")
            } description: {
                Text(L("经过 Sluice 的请求将显示在此处，可按应用或主机筛选")).foregroundStyle(DS.ink2)
            }
        }
    }
    /// The row's menu, the inspector's and the main menu's 请求: one list.
    private func entries(for row: DashboardRequest) -> [RequestMenuEntry] {
        RequestMenu.entries(for: RequestFacts(dashboard: row), policies: core.requestRulePolicies,
                            canEditRules: core.canChangeProfile, canClose: core.state == .running, guards: core.guardMenuTargets)
    }

    static let clearQuestion = Confirmation.Question(title: L("清除请求记录"), message: L("将清除面板中的全部请求记录，此操作无法撤销"), button: L("清除"))

    private func menuContext(rows: [DashboardRequest], source: [DashboardRequest]) -> RequestMenuContext {
        var commands = CommandSet()
        commands.set(.pauseUpdates, checked: paused) { togglePause(source) }
        if !active { commands.set(.clearRequests, enabled: !source.isEmpty, confirm: .alert(Self.clearQuestion)) { clear() } }
        let row = selection.flatMap { id in rows.first { $0.id == id } }
        return RequestMenuContext(entries: row.map(entries(for:)) ?? [], perform: { core.perform($0, filter: applyFilter) }, commands: commands)
    }

    private func togglePause(_ source: [DashboardRequest]) {
        if !paused { frozen = source }
        paused.toggle()
    }

    private func clear() { core.clearConnections(); frozen = []; selection = nil }

    /// Filters asked for from a row's menu or the inspector.
    private func applyFilter(_ intent: RequestIntent) {
        filters.apply(intent)
    }

    /// The status line, as Activity Monitor's: the count, then the exceptions (failed
    /// connections); on the left only what is out of the ordinary, a lost live feed or a filter
    /// with no control of its own.
    private func footer(rows: [DashboardRequest], of total: Int) -> some View {
        let count = rows.count
        let (shownCount, shownTotal) = (DisplayFormat.count(count), DisplayFormat.count(total))
        var shown = count == total ? (active ? L("\(shownCount) 个连接") : L("\(shownCount) 个请求"))
            : active ? L("显示 \(shownCount) / \(shownTotal) 个连接") : L("显示 \(shownCount) / \(shownTotal) 个请求")
        let failures = rows.filter(Self.isFailure).count
        if failures > 0 { shown += " · " + L("\(DisplayFormat.count(failures)) 个失败") }
        let interrupted = !paused && !core.eventsConnected && core.state == .running
        return HStack(spacing: 8) {
            if interrupted {
                Circle().fill(Verdict.attention.fill).frame(width: 6, height: 6)
                Text(L("实时更新已中断，正在重连"))
            } else if paused {
                Text(L("列表已暂停 · 流量照常转发"))
            } else if let rule = filters.rule {
                Text(verbatim: String(format: L("仅显示规则 %@ 命中的请求"), RuleReading(rule: rule, position: nil, guardTitles: RuleReading.guardTitles(core)).title))
                    .lineLimit(1).truncationMode(.middle).appHelp(rule)
                Button(L("显示全部")) { filters.rule = nil }.glassButton().controlSize(.small)
            } else if filters.failedOnly {
                Text(L("仅显示被拒绝或失败的请求"))
                Button(L("显示全部")) { filters.failedOnly = false }.glassButton().controlSize(.small)
            }
            Spacer()
            Text(verbatim: shown).monospacedDigit()
                .appHelp(active ? L("当前打开的连接") : L("仅记录最近 2000 条连接事件"))
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, flat ? DS.gutter : 12).frame(height: Self.edgeHeight)
    }
}

/// The requests table's surface: a card before macOS 26.1, none under Finder's toolbar.
private struct RequestsSurface: ViewModifier {
    let card: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if card { content.glass(radius: DS.smallRadius) } else { content }
    }
}

/// The request view's part of the window's inspector: which row, and from which view.
private struct RequestInspectorKey: Equatable {
    let active: Bool
    let row: DashboardRequest?
}

/// What the panel's inspector shows for the request view on screen: the selected row, from the
/// recent or the open connections, and how a jump from the inspector filters the table.
@Observable @MainActor final class RequestInspection {
    var row: DashboardRequest?
    var active = false
    @ObservationIgnored var filter: ((RequestIntent) -> Void)?
}

/// The inspector column's content for the request views: always this one view (the system resets
/// the column to its ideal width when the view is swapped), the request in it.
struct RequestInspectorPane: View {
    let model: RequestInspection
    var body: some View {
        if let row = model.row {
            RequestInspector(row: row, active: model.active, filter: model.filter).id(row.id)
        } else {
            ContentUnavailableView {
                EmptyLabel(model.active ? L("未选择连接") : L("未选择请求"), "sidebar.right")
            } description: {
                // The inspector's root ink would reach the system's description: colour it here.
                Text(L("选择一行，查看其经过的规则、策略组和节点")).foregroundStyle(DS.ink2)
            }
        }
    }
}
