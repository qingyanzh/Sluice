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

    mutating func apply(_ intent: RequestIntent) {
        switch intent {
        case .filterHost(let host): kind = .all; grouping = .host; selectedGroup = host
        case .filterApplication(let application): kind = .all; grouping = .application; selectedGroup = application
        default: break
        }
    }
    mutating func reveal() { kind = .all; selectedGroup = nil; query = ""; failedOnly = false; rule = nil }

    func key(_ row: DashboardRequest) -> String { grouping == .application ? row.application : row.host }

    /// What the list shows of `source`: the rows passing the kind and search filters,
    /// grouped by application or host for the sidebar, and the selected group's rows sorted.
    func apply(to source: [DashboardRequest], sortedBy sortOrder: [KeyPathComparator<DashboardRequest>])
        -> (matching: [DashboardRequest], groups: [String: [DashboardRequest]], rows: [DashboardRequest]) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = source.filter { row in
            kind.admits(row.outbound) && row.matches(query) && (!failedOnly || DashboardRequestsView.isRefusedOrFailed(row))
                && (rule.map { RuleView.decided(reported: row.rule, key: $0) } ?? true)
        }
        let groups = Dictionary(grouping: matching, by: key)
        let selected = selectedGroup.map { groups[$0] ?? [] } ?? matching
        return (matching, groups, selected.sorted(using: sortOrder))
    }
}

/// Requests as a table with an app/host sidebar and the inspector on the right: the panel's 最近
/// and 活动 views.
struct DashboardRequestsView: View {
    typealias Grouping = DashboardRequestFilters.Grouping
    @Environment(Core.self) private var core
    let active: Bool
    /// The panel's view switch, at the left of this view's toolbar.
    let view: Binding<RequestsViewKind>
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
    /// The columns people chose from the header menu, their order and widths; each view keeps its own.
    @AppStorage private var savedColumns: Data
    @AppStorage private var savedColumnsWidth: Double
    /// The columns the window is too narrow for (`TableColumnFit`).
    @State private var fitted: Set<String> = []
    @State private var tableWidth: CGFloat = 0
    /// The width last measured, also while the view is hidden; applied only while it shows.
    @State private var measuredWidth: CGFloat = 0
    /// While the table is rebuilt for a new set of columns: the outgoing table writes back the
    /// widths it had stretched to, which must not reach the new one.
    @State private var settling = false
    /// Bumped to build the table again from the ideal widths (`dropStaleWidths`).
    @State private var tableGeneration = 0
    @AppStorage("dashboard.showDetails") private var showDetails = true
    /// The app list beside the table: nil follows the width (shown from 940 pt beside the inspector).
    @State private var showApplications: Bool?
    @State private var roomForApplications = true
    @State private var mitmShown = false
    /// The window's inspector column, and what it shows for this view (`RequestInspection`).
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    @State private var inspection = RequestInspection()

    init(active: Bool, view: Binding<RequestsViewKind>) {
        self.active = active; self.view = view
        _savedColumns = AppStorage(wrappedValue: Data(), "panel.\(active ? "active" : "recent").columns")
        _savedColumnsWidth = AppStorage(wrappedValue: 0, "panel.\(active ? "active" : "recent").columns.width")
    }

    private var source: [DashboardRequest] {
        paused ? frozen : active ? cache.active(core.activeConnections) : cache.recent(core.connections)
    }

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        let source = source
        let (matching, groups, rows) = filters.apply(to: source, sortedBy: sortOrder)
        // One map of app titles for the sidebar and the client column, over every row so a
        // search does not change how an app is called (`ApplicationRequestFilter.titles`).
        let titles = ApplicationRequestFilter.titles(source.lazy.map(\.owner))
        VStack(spacing: 0) {
            // The title alone; the controls are the window's toolbar items, as Finder's
            // (docs/design-system.md 7.3). The count is in the status line.
            Color.clear.frame(height: 0)
                .modifier(PanelToolbar(owner: kind, selection: view,
                                       expanded: Self.viewFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText),
                                       items: toolbarItems(source: source)))
            GeometryReader { geometry in
                HStack(spacing: flat ? 0 : DS.gap) {
                    // Narrow windows give the table the room; the list comes back with its button.
                    let listShown = showApplications ?? roomForApplications
                    if listShown {
                        ResizablePane(key: "dashboard.applications", defaultWidth: 212,
                                      range: 160...max(160, min(320, geometry.size.width * 0.28)), edge: .trailing) {
                            applicationSidebar(groups: groups, titles: titles, total: matching.count)
                        }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                        if flat { Divider() }
                    }
                    VStack(spacing: 0) {
                        // The table is built once its width is known, with only the columns that
                        // fit: a table first laid out wider keeps that width when columns hide.
                        Group {
                            if tableWidth > 0 { requestsTable(rows, titles: titles) } else { Color.clear }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // Fitted only while shown: hidden, the view lost its inspector, measured the
                        // wider room, rebuilt with more columns, and came back scrolled sideways for
                        // seconds while it refitted (VM 12-15).
                        .onTableWidthChange { width in
                            measuredWidth = width
                            if pageActive || tableWidth == 0 { tableWidth = width; refit() }
                        }
                        .onChange(of: pageActive) { _, active in
                            // Back on screen: refit at once only if the table would not fit (the
                            // window narrowed while it was hidden). A wider room is the moment
                            // before the inspector returns; refitting there rebuilt the 2,000-row
                            // table twice and kept the inspector out for up to 3 s (VM 12-16).
                            // The inspector's return changes the width, which refits as usual.
                            guard active, measuredWidth > 0, measuredWidth < tableWidth else { return }
                            tableWidth = measuredWidth; refit()
                        }
                        // Once the width has settled: widths the table recorded at another width are rebuilt.
                        .task(id: tableWidth) { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { dropStaleWidths() } }
                        .onChange(of: savedColumns) { refit() }
                        Divider()
                        footer(rows: rows, of: source.count)
                    }
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(RequestsSurface(card: !flat))
                }
                // The width beside the system inspector: the list shows when the table keeps about 700 pt.
                .onChange(of: geometry.size.width >= 940, initial: true) { _, wide in roomForApplications = wide }
            }
            // Edge to edge under Finder's toolbar; a card before macOS 26.1.
            .padding(.horizontal, flat ? 0 : 12).padding(.top, flat ? 0 : 10).padding(.bottom, flat ? 0 : 12)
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
        .onAppear { applyFocus(core.requestFocus) }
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
        // Esc clears the selection as on every table page (6.9 键盘; VM 12-12: it did not here).
        .escapeClearsSelection(selection != nil) { selection = nil }

        .onChange(of: rows.map(\.id)) {
            if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
        }
    }
    /// Under Finder's toolbar the table runs edge to edge, no card.
    private var flat: Bool {
        return true
    }
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// The width beside the inspector, as the page narrows: the search field shortens first, then
    /// the six views fold into a menu (the switch, the app list, pause and more, the search and the
    /// notices in the content's section of the toolbar, measured in the real window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 840, withText: 960)
    static let viewFits = ToolbarFit(iconsOnly: 700, withText: 820)
    /// Below this the two pane switches join the “更多” menu (Finder keeps view options there).
    static let panesFit = ToolbarFit(iconsOnly: 450, withText: 570)

    /// Mail's grouping (docs/design-system.md 7.1): the app list's switch on its own; pausing and
    /// the occasional commands of the feed in one capsule; then the search. The inspector's switch
    /// is the window's, above the inspector.
    @ToolbarContentBuilder private func toolbarItems(source: [DashboardRequest]) -> some CustomizableToolbarContent {
        let listShown = showApplications ?? roomForApplications
        let prefix = "panel.\(kind.rawValue)"
        let panes = Self.panesFit.fits(pageWidth: pageWidth, showsText: toolbarShowsText)
        if panes {
            PageItem("\(prefix).applications") {
                PageStateButton(title: "应用列表", symbol: "sidebar.left", on: listShown, help: "按应用或主机筛选请求的侧栏") {
                    withAnimation(DS.spring) { showApplications = !listShown }
                }
            }
        }
        PageItem("\(prefix).pause", gap: false) {
            PageStateButton(title: AppCommand.pauseUpdates.title, symbol: AppCommand.pauseUpdates.icon, on: paused,
                            help: paused ? "列表已暂停；点按继续更新" : "仅暂停列表更新，流量照常转发") {
                togglePause(source)
            }
        }
        if panes {
            PageItem("\(prefix).more") { moreMenu(source: source, panes: false).menuIndicator(.hidden) }
        } else {
            PageItem("\(prefix).more.panes") { moreMenu(source: source, panes: true).menuIndicator(.hidden) }
        }
        // The short field says only 搜索: “App, destination or policy” was cut to “App, destinat”
        // at the minimum width (VM 12-15); what it searches is in its help.
        let fullSearch = Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText)
        PageSearch(id: prefix, prompt: fullSearch ? "应用、目标或策略" : "搜索", text: $filters.query, full: fullSearch)
    }

    /// HTTPS decryption, clearing and reloading: occasional, so in one menu.
    private func moreMenu(source: [DashboardRequest], panes: Bool) -> some View {
        Menu {
            if panes {
                let listShown = showApplications ?? roomForApplications
                Toggle("应用列表", systemImage: "sidebar.left", isOn: Binding(get: { listShown }, set: { on in withAnimation(DS.spring) { showApplications = on } }))
                Divider()
            }
            Button(core.mitmSettings.active ? "HTTPS 解密（已开启）…" : "HTTPS 解密…", systemImage: core.mitmSettings.active ? "lock.open.fill" : "lock.open") { mitmShown = true }
            if !active {
                Divider()
                Button(role: .destructive) { Confirmation.ask(Self.clearQuestion) { clear() } } label: { CommandLabel(.clearRequests) }
                    .disabled(source.isEmpty)
            }
            Divider()
            Button("重载配置", systemImage: "arrow.triangle.2.circlepath") { core.reload() }
                .disabled(core.state != .running || core.reloading)
        } label: { Label("更多", systemImage: "ellipsis") }
            .toolbarMenu(indicator: false)
            .actionHelp("更多", detail: panes ? "应用列表、HTTPS 解密、清除请求与重载配置" : "HTTPS 解密、清除请求与重载配置")
            .solidPopover(isPresented: $mitmShown, arrowEdge: .bottom) {
                MitmPopover(settings: core.mitmSettings, suggestedHost: source.first(where: { $0.id == selection }).map(\.host)).environment(core)
            }
    }

    /// The app or host list beside the table (`docs/design-system.md` 7.3, the user's plan C): its
    /// header is the app/host switch, level with the table's header; under it all requests, then
    /// each app or host with its count, a red dot only where requests were refused or failed;
    /// at its foot, level with the table's status line, which outcomes to show. Counts follow
    /// that filter and the search; names keep a fixed order so live updates never reshuffle them.
    private func applicationSidebar(groups: [String: [DashboardRequest]], titles: [String: String], total: Int) -> some View {
        let byApp = filters.grouping == .application
        let name = { (key: String) in
            byApp ? titles[key] ?? groups[key]?.first?.owner.name ?? key : key
        }
        return VStack(spacing: 0) {
            GlassSegmented(options: [(Grouping.application, L("应用"), nil), (.host, L("主机"), nil)],
                           selection: Binding(get: { filters.grouping }, set: { filters.grouping = $0; filters.selectedGroup = nil; selection = nil }))
                .controlSize(.small).fixedSize()
                .frame(maxWidth: .infinity).frame(height: Self.edgeHeight)
                .overlay(alignment: .bottom) { Divider() }
            List(selection: Binding<SourceSelection?>(get: {
                filters.selectedGroup.map(SourceSelection.group) ?? .all
            }, set: { choice in
                guard let choice else { return }
                switch choice {
                case .all: filters.selectedGroup = nil
                case .group(let key): filters.selectedGroup = key
                }
                selection = nil
            })) {
                sourceRow(active ? L("全部连接") : L("全部请求"), icon: "tray.full", count: total, exception: false)
                    .tag(SourceSelection.all)
                ForEach(groups.keys.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }, id: \.self) { key in
                    let rows = groups[key] ?? []
                    sourceRow(name(key), icon: byApp ? nil : "globe", process: byApp ? rows.first?.clientIdentity : nil,
                              count: rows.count, exception: rows.contains(where: Self.isFailure), cut: byApp ? .tail : .head)
                        .tag(SourceSelection.group(key))
                }
            }
            .listStyle(.sidebar)
            GlassSegmented(options: [(PanelView.OutboundKind.all, L("全部"), nil), (.proxy, L("代理"), nil), (.direct, L("直连"), nil), (.reject, L("拒绝"), nil)],
                           selection: $filters.kind)
                .controlSize(.small).fixedSize()
                .frame(maxWidth: .infinity).frame(height: Self.edgeHeight)
                .overlay(alignment: .top) { Divider() }
                .actionHelp("按处理结果筛选", detail: "全部、经代理、直连或被拒绝的请求")
        }
    }

    /// The height of the table's header and of its status line, which the list's two edges match.
    static let edgeHeight: CGFloat = 28

    /// A failed connection marks its app or host and is counted in the status line (the
    /// inspector's own verdict). A refused request is a policy action, not an exception (6.4).
    static func isFailure(_ row: DashboardRequest) -> Bool {
        RequestDecision.verdict(row, httpStatus: nil, httpFailed: false) == .failed
    }
    /// What the activity page's “正在失败的目标 → 查看” narrows to: the target refused or failing.
    static func isRefusedOrFailed(_ row: DashboardRequest) -> Bool {
        switch RequestDecision.verdict(row, httpStatus: nil, httpFailed: false) {
        case .refused, .failed: true
        default: false
        }
    }

    private enum SourceSelection: Hashable { case all, group(String) }

    /// A system list row: selection, focus, row height and keyboard navigation belong to List.
    private func sourceRow(_ title: String, icon: String? = nil, process: String? = nil, count: Int, exception: Bool,
                           cut: Text.TruncationMode = .tail) -> some View {
        HStack(spacing: 8) {
            if let process {
                Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high).frame(width: 16, height: 16)
            } else if let icon {
                Image(systemName: icon)
            }
            Text(verbatim: title).lineLimit(1).truncationMode(cut)
            Spacer(minLength: 4)
            if exception {
                Circle().fill(Verdict.problem.color).frame(width: 6, height: 6).accessibilityLabel(L("有连接失败的请求"))
            }
            Text(DisplayFormat.count(count)).monospacedDigit().foregroundStyle(.secondary)
        }
        .appHelp(exception ? title + L("：有连接失败的请求") : title)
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

    private func requestsTable(_ rows: [DashboardRequest], titles: [String: String]) -> some View {
        ScrollViewReader { proxy in
            table(rows, titles: titles)
                .onChange(of: scrollTarget) { _, id in
                    guard let id else { return }
                    DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center); scrollTarget = nil }
                }
        }
    }

    /// The table's columns and the order they give way (`docs/user-guide.md` 面板窗口, design-system.md
    /// 9.2): the rates first, then the duration, the protocol, the upload and download totals; the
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
        .init(id: "rule", ideal: 136, hide: 7),
        .init(id: "policy", ideal: 90, hide: 8),
        .init(id: "protocol", ideal: 56, hide: 4),
        .init(id: "up", ideal: 60, hide: 5),
        .init(id: "upRate", ideal: 72, hide: 2),
        .init(id: "down", ideal: 60, hide: 6),
        .init(id: "downRate", ideal: 72, hide: 1),
        .init(id: "duration", ideal: 64, hide: 3),
    ])
    /// The 活动 view answers “what is moving now” (3.3): the totals and the protocol give way
    /// before the live rates there (VM 12-12: the rates went first and the view showed totals).
    /// At the narrowest (680 pt beside the inspector) the start time gives way too, so the
    /// download rate stays (VM 12-12: only 时间 / 客户端 / URL were left).
    static let activeColumns = TableColumnFit(columns: columns.columns.map { column in
        var column = column
        switch column.id {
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
    private static func ideal(_ id: String) -> CGFloat { columns.columns.first { $0.id == id }?.ideal ?? 60 }

    private var fittedColumns: FittedColumns<DashboardRequest> {
        FittedColumns(stored: FittedColumns.decode(savedColumns), fitted: fitted)
    }
    /// The table's customization: people's, with what does not fit hidden on top.
    private var columnCustomization: Binding<TableColumnCustomization<DashboardRequest>> {
        Binding(get: { fittedColumns.shown },
                set: { if !settling { savedColumns = FittedColumns.encode(fittedColumns.receiving($0)); savedColumnsWidth = tableWidth } })
    }
    /// Widths recorded at another table width no longer fill it (`FittedColumns.isStale`).
    private func dropStaleWidths() {
        guard tableWidth > 0, FittedColumns<DashboardRequest>.isStale(recordedAt: savedColumnsWidth, width: tableWidth) else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(FittedColumns<DashboardRequest>.decode(savedColumns), ids: Self.columns.columns.map(\.id)))
        savedColumnsWidth = tableWidth
        tableGeneration += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }
    private func refit() {
        guard tableWidth > 0 else { return }
        let stored = FittedColumns<DashboardRequest>.decode(savedColumns)
        let next = fit.hidden(width: tableWidth) { stored[visibility: $0] }
        guard next != fitted else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(stored, ids: Self.columns.columns.map(\.id)))
        fitted = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }

    private func table(_ rows: [DashboardRequest], titles: [String: String]) -> some View {
        // Read here, outside the cells (6.9 崩溃): the guard page's name for each guarded service.
        let guardTitles = RuleReading.guardTitles(core)
        return Table(rows, selection: $selection, sortOrder: $sortOrder, columnCustomization: columnCustomization) {
            // Who, where, why, how, how much: the destination comes right after the client
            // so it stays in view at the narrowest window; figures sit together at the end.
            // A failed connection's dot leads the time; arrival order (the request number) sorts
            // it, so the default newest-first order is this column's. The number is in the help.
            TableColumn("时间", value: \.number) { row in
                HStack(spacing: 8) {
                    RequestStatusDot(row: row)
                    Text(row.time).monospacedDigit().cellForeground(DS.ink2, soft: true)
                }
                .appHelp(L("请求 #\(row.number)"))
            }.width(min: 76, ideal: Self.ideal("time")).customizationID("time").disabledCustomizationBehavior(.visibility)
            TableColumn("客户端", value: \.applicationSort) { ClientCell(process: $0.clientIdentity, title: titles[$0.application] ?? $0.owner.name) }
                .width(min: 80, ideal: Self.ideal("client")).customizationID("client").disabledCustomizationBehavior(.visibility)
            TableColumn("URL", value: \.target) { URLText(text: $0.displayURL).appHelp($0.displayURL) }
                .width(min: 120, ideal: fittedColumns.filling("url", in: fit, width: tableWidth)).customizationID("url").disabledCustomizationBehavior(.visibility)
            TableColumn("规则", value: \.rule) { RuleCell(reading: RuleReading(rule: $0.rule, position: nil, guardTitles: guardTitles)) }
                .width(min: 96, ideal: Self.ideal("rule")).customizationID("rule")
            TableColumn("策略", value: \.outbound) { OutboundTag(name: $0.outbound).appHelp($0.policy) }
                .width(min: 72, ideal: Self.ideal("policy")).customizationID("policy")
            TableColumn("协议", value: \.network) { Text(verbatim: $0.protocolTag).cellForeground(DS.ink2, soft: true) }
                .width(min: 48, ideal: Self.ideal("protocol")).customizationID("protocol")
            // Figures: right-aligned, monospaced digits (design-system.md 6.7).
            Group {
                TableColumn("上传", value: \DashboardRequest.up) { (row: DashboardRequest) in FigureText(text: DashboardRequest.bytesText(row.up, of: row)) }
                    .width(min: 48, ideal: Self.ideal("up")).alignment(.trailing).customizationID("up")
                TableColumn("上传速率", value: \DashboardRequest.rateUpSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.rateText(row.rateUp, open: row.open)) }
                    .width(min: 60, ideal: Self.ideal("upRate")).alignment(.trailing).customizationID("upRate")
                TableColumn("下载", value: \DashboardRequest.down) { (row: DashboardRequest) in FigureText(text: DashboardRequest.bytesText(row.down, of: row)) }
                    .width(min: 48, ideal: Self.ideal("down")).alignment(.trailing).customizationID("down")
                TableColumn("下载速率", value: \DashboardRequest.rateDownSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.rateText(row.rateDown, open: row.open)) }
                    .width(min: 60, ideal: Self.ideal("downRate")).alignment(.trailing).customizationID("downRate")
                TableColumn("时长", value: \DashboardRequest.durationSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.durationText(row.duration())) }
                    .width(min: 52, ideal: Self.ideal("duration")).alignment(.trailing).customizationID("duration")
            }
        }
        .font(DS.body).alternatingRowBackgrounds(rows.isEmpty ? .disabled : .enabled)
        // A new set of fitted columns builds a new table: cells made for the old layout were
        // left clipped or blank when SwiftUI showed a column again (seen in the test VM).
        .id(TableIdentity(fitted: fitted, generation: tableGeneration))
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                RequestMenuItems(entries: entries(for: row), hidesDisabled: true) { intent in
                    core.perform(intent, filter: applyFilter)
                }
            }
        }
        .overlay {
            if rows.isEmpty { emptyState.transition(.opacity) }
        }
    }

    /// Why the table is empty, in the system's empty view (`ContentUnavailableView`): nothing
    /// filtered out (the core is stopped, still loading, or nothing has passed through yet) reads
    /// differently from a filter that hides every row, which offers to clear it.
    @ViewBuilder private var emptyState: some View {
        if !source.isEmpty {
            ContentUnavailableView {
                Label(active ? L("暂无匹配的连接") : L("暂无匹配的请求"), systemImage: "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除筛选"))
            } actions: {
                Button(L("清除筛选")) { filters.reveal() }.glassButton()
            }
        } else if core.state != .running && !paused {
            ContentUnavailableView {
                Label(core.state == .starting ? L("Sluice 正在启动") : L("Sluice 未运行"), systemImage: "power")
            } description: {
                Text(active ? L("内核运行后，经过 Sluice 的连接将显示在此处") : L("内核运行后，经过 Sluice 的请求将显示在此处"))
            }
        } else if !active && !core.connectionsLoaded && !paused {
            ContentUnavailableView {
                Label { Text(L("正在载入请求")) } icon: { ProgressView().controlSize(.large) }
            }
        } else if active {
            ContentUnavailableView(L("暂无活动连接"), systemImage: "point.3.connected.trianglepath.dotted",
                                   description: Text(L("经过 Sluice 的连接将显示在此处")))
        } else {
            ContentUnavailableView(L("暂无请求"), systemImage: "network",
                                   description: Text(L("经过 Sluice 的请求将显示在此处，可按应用或主机筛选")))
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
    /// with no control of its own (design-system.md 4.3, 6.7: no standing notes).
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
                Circle().fill(Verdict.attention.color).frame(width: 6, height: 6)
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
                Label(model.active ? L("未选择连接") : L("未选择请求"), systemImage: "sidebar.right")
            } description: {
                Text(L("选择一行，查看其经过的规则、策略组和节点"))
            }
        }
    }
}
