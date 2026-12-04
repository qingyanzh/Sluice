import SwiftUI

/// A separate inspection window shares the core's snapshots and event stream.
/// Closing it never changes proxy state or the main window's navigation.
struct DashboardView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case recent, active, dns, clients, traffic, logs
        var id: Self { self }
        var title: String {
            switch self {
            case .recent: "最近请求"
            case .active: "活动连接"
            case .dns: "DNS 缓存"
            case .clients: "客户端"
            case .traffic: "流量统计"
            case .logs: "日志"
            }
        }
        var icon: String {
            switch self {
            case .recent: "clock"
            case .active: "arrow.up.arrow.down"
            case .dns: "globe"
            case .clients: "desktopcomputer"
            case .traffic: "tablecells"
            case .logs: "list.bullet.rectangle"
            }
        }
    }
    @Environment(Core.self) private var core
    @AppStorage("appearance") private var appearance = Appearance.system
    @State private var tab = Tab.recent
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            AdaptiveToolbar(spacing: 12) {
                GlassSegmented(options: Tab.allCases.map { ($0, $0.title, $0.icon) }, selection: $tab)
                    .frame(maxWidth: 640)
                Spacer(minLength: 8)
                AppEventsButton(events: core.events, showLogs: { tab = .logs })
                Button("显示主窗口", systemImage: "macwindow") { openWindow(id: "main") }
                    .adaptiveAction("显示主窗口", help: "打开 Sluice 主窗口，保留当前面板").glassButton()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            Group {
                switch tab {
                case .recent, .active: DashboardRequestsView(active: tab == .active).id(tab)
                case .dns: DNSView(compact: true)
                case .clients: DashboardClientsView()
                case .traffic: DashboardTrafficView()
                case .logs: LogsView(compact: true)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            if core.dashboardFocus != nil { tab = .recent }
            if let asked = core.dashboardTab.flatMap(Tab.init(rawValue:)) { tab = asked; core.dashboardTab = nil }
        }
        .onChange(of: core.dashboardTab) { _, asked in
            guard let asked = asked.flatMap(Tab.init(rawValue:)) else { return }
            tab = asked
            core.dashboardTab = nil
        }
        .onChange(of: core.dashboardFocus) { _, focus in if focus != nil { tab = .recent } }
        .background(Backdrop()).tint(DS.accent)
        // The title bar draws no band of its own: the page colour runs up behind it, as in the
        // main window, so the top of the window is one surface.
        .hidingSystemToolbarTitle()
        .sharpScrollEdges()
        .themeRoot()
        .frame(minWidth: 960, minHeight: 560)
        .background(WindowVisibilityObserver { core.setWindowVisible($0, source: "dashboard") })
        .onDisappear {
            core.setWindowVisible(false, source: "dashboard")
            core.observeActiveConnections(false, source: "dashboard")
            core.observeRecentRates(false, source: "dashboard")
        }
    }
}

struct DashboardRequestFilters {
    enum Grouping: String, CaseIterable { case application, host }
    var kind = RequestsView.OutboundKind.all
    var grouping = Grouping.application
    var selectedGroup: String?
    var query = ""

    mutating func apply(_ intent: RequestIntent) {
        switch intent {
        case .filterHost(let host): kind = .all; grouping = .host; selectedGroup = host
        case .filterApplication(let application): kind = .all; grouping = .application; selectedGroup = application
        default: break
        }
    }
    mutating func reveal() { kind = .all; selectedGroup = nil; query = "" }

    func key(_ row: DashboardRequest) -> String { grouping == .application ? row.application : row.host }

    /// What the list shows of `source`: the rows passing the kind and search filters,
    /// grouped by application or host for the sidebar, and the selected group's rows sorted.
    func apply(to source: [DashboardRequest], sortedBy sortOrder: [KeyPathComparator<DashboardRequest>])
        -> (matching: [DashboardRequest], groups: [String: [DashboardRequest]], rows: [DashboardRequest]) {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = source.filter { kind.admits($0.outbound) && $0.matches(query) }
        let groups = Dictionary(grouping: matching, by: key)
        let selected = selectedGroup.map { groups[$0] ?? [] } ?? matching
        return (matching, groups, selected.sorted(using: sortOrder))
    }
}

/// Requests as a table with an app/host sidebar and the inspector on the right: the panel window's
/// 最近请求 and 活动连接, and the main window's 请求 page (`mode` set: it then switches
/// between recent and open requests itself, and its header is the page's).
struct DashboardRequestsView: View {
    typealias Grouping = DashboardRequestFilters.Grouping
    @Environment(Core.self) private var core
    let active: Bool
    var mode: Binding<Bool>? = nil
    @State private var filters = DashboardRequestFilters()
    /// Each window watches open connections under its own name, so closing one keeps the other live.
    private var observer: String { mode == nil ? "dashboard" : "requests" }
    @State private var selection: DashboardRequest.ID?
    @State private var pageVisible = false
    @State private var scrollTarget: DashboardRequest.ID?
    @State private var paused = false
    @State private var frozen: [DashboardRequest] = []
    @State private var cache = DashboardRows()
    @State private var sortOrder = [KeyPathComparator(\DashboardRequest.number, order: .reverse)]
    @State private var columnVisibility = TableColumnCustomization<DashboardRequest>()
    @State private var visibleColumns = ""
    @AppStorage("dashboard.showDetails") private var showDetails = true
    /// The app list beside the table: nil follows the width (shown from 1000 pt).
    @State private var showApplications: Bool?
    @State private var roomForApplications = true
    @State private var mitmShown = false
    @State private var hoveredSource: String?

    private var source: [DashboardRequest] {
        paused ? frozen : active ? cache.active(core.activeConnections) : cache.recent(core.connections)
    }

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        let source = source
        let (matching, groups, rows) = filters.apply(to: source, sortedBy: sortOrder)
        VStack(spacing: 0) {
            let subtitle = rows.count == source.count ? "\(rows.count) 个\(active ? "连接" : "请求")" : "显示 \(rows.count) / \(source.count) 个"
            if let mode, #available(macOS 26.1, *) {
                // The title alone; the controls are the window's toolbar items, as Finder's
                // (docs/design-system.md 9.3). The count is in the status line.
                PaneHeader(title: "请求", inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems(mode: mode, source: source)))
            } else if let mode {
                PaneHeader(title: "请求", subtitle: subtitle) {
                    GlassSegmented(options: [(false, "最近", nil), (true, "活动", nil)], selection: mode).frame(width: 130)
                    SearchField(prompt: "应用、目标或策略", text: $filters.query, width: 156)
                } trailing: { actions(source: source) }
            } else {
                // The window's own navigation names the list; this row only counts and acts.
                AdaptiveToolbar(spacing: 8) {
                    Text(subtitle).font(DS.small).foregroundStyle(DS.ink2).monospacedDigit().lineLimit(1)
                    Spacer(minLength: 12)
                    SearchField(prompt: "应用、目标或策略", text: $filters.query, width: 210)
                    actions(source: source)
                }
                .glassButton()
                .padding(.horizontal, 12).padding(.vertical, 12)
                Divider()
            }
            GeometryReader { geometry in
                HStack(spacing: flat ? 0 : DS.gap) {
                    // Narrow windows give the table the room; the list comes back with its button.
                    let listShown = showApplications ?? (mode == nil || roomForApplications)
                    if listShown {
                        ResizablePane(key: "dashboard.applications", defaultWidth: 212,
                                      range: 160...max(160, min(320, geometry.size.width * 0.28)), edge: .trailing) {
                            applicationSidebar(groups: groups, total: matching.count)
                        }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                        if flat { Divider() }
                    }
                    VStack(spacing: 0) {
                        requestsTable(rows)
                        Divider()
                        footer(count: rows.count, of: source.count)
                    }
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(RequestsSurface(card: !flat))
                    // The selected request on the right, as an inspector (`docs/design-system.md` 5,
                    // template B). A pane of the page rather than the system `.inspector`: in this
                    // window the system one drops the toolbar's top inset, hiding the table header.
                    if showDetails {
                        if flat { Divider() }
                        // The table keeps room for the columns that never hide (time, client, URL).
                        ResizablePane(key: "requests.inspector", defaultWidth: 340,
                                      range: 260...max(260, min(520, geometry.size.width - 440 - (listShown ? DS.sidebarWidth : 0))), edge: .leading) {
                            inspector(source: source)
                        }
                        .modifier(RequestsSurface(card: !flat))
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .onChange(of: geometry.size.width >= (showDetails ? 1240 : 1000), initial: true) { _, wide in roomForApplications = wide }
            }
            // Edge to edge under Finder's toolbar; a card in the panel window.
            .padding(.horizontal, flat ? 0 : 12).padding(.top, flat ? 0 : 10).padding(.bottom, flat ? 0 : 12)
        }
        .onAppear { applyFocus(core.dashboardFocus) }
        .onPageVisibility { visible in
            pageVisible = visible
            core.observeActiveConnections(visible && active, source: observer)
            core.observeRecentRates(visible && !active, source: observer)
        }
        .onChange(of: active) { _, active in
            core.observeActiveConnections(pageVisible && active, source: observer)
            core.observeRecentRates(pageVisible && !active, source: observer)
        }
        .onChange(of: core.dashboardFocus) { _, focus in applyFocus(focus) }
        .onChange(of: rows.map(\.id)) {
            if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
        }
    }
    /// The main window's page under Finder's toolbar: the table runs edge to edge, no card.
    private var flat: Bool {
        guard mode != nil else { return false }
        if #available(macOS 26.1, *) { return true } else { return false }
    }
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// As the page narrows the search field shortens first, then the two views fold into a menu
    /// (measured in the running window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 560, withText: 700)
    static let modeFits = ToolbarFit(iconsOnly: 480, withText: 615)
    /// Below this the two pane switches join the “更多” menu (Finder keeps view options there).
    static let panesFit = ToolbarFit(iconsOnly: 450, withText: 570)

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private func toolbarItems(mode: Binding<Bool>, source: [DashboardRequest]) -> some CustomizableToolbarContent {
        let listShown = showApplications ?? roomForApplications
        PageChoice(id: "requests.mode", title: "显示", options: [(false, "最近"), (true, "活动")], selection: mode,
                   expanded: Self.modeFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText),
                   help: "最近的请求，或现在仍打开的连接", symbol: "list.bullet")
        PageItem("requests.pause") {
            PageStateButton(title: "暂停更新", symbol: "pause", on: paused,
                            help: paused ? "列表已暂停；点按继续更新" : "只暂停列表更新，网络流量继续运行") {
                if !paused { frozen = source }
                paused.toggle()
            }
        }
        let panes = Self.panesFit.fits(pageWidth: pageWidth, showsText: toolbarShowsText)
        if panes {
            PageItem("requests.applications") {
                PageStateButton(title: "应用列表", symbol: "sidebar.left", on: listShown, help: "按应用或主机筛选请求的侧栏") {
                    withAnimation(DS.spring) { showApplications = !listShown }
                }
            }
            PageItem("requests.details") {
                PageStateButton(title: "检查器", symbol: "sidebar.right", on: showDetails, help: "在右侧显示选中请求的决定链与详情") {
                    withAnimation(DS.spring) { showDetails.toggle() }
                }
            }
            PageItem("requests.more") { moreMenu(source: source, panes: false).menuIndicator(.hidden) }
        } else {
            PageItem("requests.more.panes") { moreMenu(source: source, panes: true).menuIndicator(.hidden) }
        }
        PageSearch(id: "requests", prompt: "应用、目标或策略", text: $filters.query,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }

    /// HTTPS decryption, clearing and reloading: occasional, so in one menu.
    private func moreMenu(source: [DashboardRequest], panes: Bool) -> some View {
        Menu {
            if panes {
                let listShown = showApplications ?? roomForApplications
                Toggle("应用列表", systemImage: "sidebar.left", isOn: Binding(get: { listShown }, set: { on in withAnimation(DS.spring) { showApplications = on } }))
                Toggle("检查器", systemImage: "sidebar.right", isOn: Binding(get: { showDetails }, set: { on in withAnimation(DS.spring) { showDetails = on } }))
                Divider()
            }
            Button(core.mitmSettings.active ? "HTTPS 解密（已开启）…" : "HTTPS 解密…", systemImage: core.mitmSettings.active ? "lock.open.fill" : "lock.open") { mitmShown = true }
            if !active {
                Divider()
                Button("清除请求", systemImage: "trash", role: .destructive) { core.clearConnections(); frozen = []; selection = nil }
                    .disabled(source.isEmpty)
            }
            Divider()
            Button("重载配置", systemImage: "arrow.triangle.2.circlepath") { core.reload() }
                .disabled(core.state != .running || core.reloading)
        } label: { Label("更多", systemImage: "ellipsis") }
            .toolbarMenu(indicator: false)
            .actionHelp("更多", detail: panes ? "应用列表、检查器、HTTPS 解密、清除请求与重载配置" : "HTTPS 解密、清除请求与重载配置")
            .solidPopover(isPresented: $mitmShown, arrowEdge: .bottom) {
                MitmPopover(settings: core.mitmSettings, suggestedHost: source.first(where: { $0.id == selection }).map(\.host)).environment(core)
            }
    }

    @ViewBuilder private func actions(source: [DashboardRequest]) -> some View {
                Button {
                    if !paused { frozen = source }
                    paused.toggle()
                } label: { Label(paused ? "继续更新" : "暂停更新", systemImage: paused ? "play.fill" : "pause") }
                    .adaptiveAction(paused ? "继续更新" : "暂停更新", help: "仅暂停列表更新，网络流量继续运行")
                // View toggles are drawn as icons that are tinted while their pane shows (as Mail
                // and Finder do), their names in the tooltip: the app list on the left, the
                // details panel at the bottom.
                let listShown = showApplications ?? roomForApplications
                if mode != nil {
                    Button { withAnimation(DS.spring) { showApplications = !listShown } } label: {
                        Image(systemName: "sidebar.left")
                            .foregroundStyle(listShown ? DS.accent : DS.ink2)
                    }
                    .buttonStyle(RoundIconStyle())
                    .actionHelp(listShown ? "隐藏应用列表" : "显示应用列表", detail: "按应用或主机筛选请求的侧栏")
                    .accessibilityAddTraits(listShown ? .isSelected : [])
                }
                Button { withAnimation(DS.spring) { showDetails.toggle() } } label: {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(showDetails ? DS.accent : DS.ink2)
                }
                .buttonStyle(RoundIconStyle())
                .actionHelp(showDetails ? "隐藏检查器" : "显示检查器", detail: "在右侧显示选中请求的决定链与详情")
                .accessibilityAddTraits(showDetails ? .isSelected : [])
                // The everyday action keeps its words; the occasional ones share one menu.
                Menu {
                    Button(core.mitmSettings.active ? "HTTPS 解密（已开启）…" : "HTTPS 解密…", systemImage: core.mitmSettings.active ? "lock.open.fill" : "lock.open") { mitmShown = true }
                    if !active {
                        Divider()
                        Button("清除请求", systemImage: "trash", role: .destructive) { core.clearConnections(); frozen = []; selection = nil }
                            .disabled(source.isEmpty)
                    }
                    Divider()
                    Button("重载配置", systemImage: "arrow.triangle.2.circlepath") { core.reload() }
                        .disabled(core.state != .running || core.reloading)
                } label: { Image(systemName: "ellipsis") }
                    .roundMenu()
                    .actionHelp("更多", detail: "HTTPS 解密、清除请求与重载配置")
                    .solidPopover(isPresented: $mitmShown, arrowEdge: .bottom) {
                        MitmPopover(settings: core.mitmSettings, suggestedHost: source.first(where: { $0.id == selection }).map(\.host)).environment(core)
                    }
    }

    /// The app or host list beside the table (`docs/design-system.md` 9.3, the user's plan C): its
    /// header is the app/host switch, level with the table's header; under it all requests, then
    /// each app or host with its count, a red dot only where requests were refused or failed;
    /// at its foot, level with the table's status line, which outcomes to show. Counts follow
    /// that filter and the search; names keep a fixed order so live updates never reshuffle them.
    private func applicationSidebar(groups: [String: [DashboardRequest]], total: Int) -> some View {
        let byApp = filters.grouping == .application
        let name = { (key: String) in byApp ? AppNames.display(groups[key]?.first?.process) : key }
        return VStack(spacing: 0) {
            GlassSegmented(options: [(Grouping.application, L("应用"), nil), (.host, L("主机"), nil)],
                           selection: Binding(get: { filters.grouping }, set: { filters.grouping = $0; filters.selectedGroup = nil; selection = nil }))
                .controlSize(.small).fixedSize()
                .frame(maxWidth: .infinity).frame(height: Self.edgeHeight)
                .overlay(alignment: .bottom) { Divider() }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    sourceRow(active ? L("全部连接") : L("全部请求"), icon: "tray.full", count: total, exception: false,
                              selected: filters.selectedGroup == nil) { filters.selectedGroup = nil; selection = nil }
                    ForEach(groups.keys.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }, id: \.self) { key in
                        let rows = groups[key] ?? []
                        sourceRow(key == "未识别应用" ? L(key) : name(key), icon: byApp ? nil : "globe", process: byApp ? rows.first?.process : nil,
                                  count: rows.count, exception: rows.contains(where: Self.isException),
                                  selected: filters.selectedGroup == key, cut: byApp ? .tail : .head) {
                            filters.selectedGroup = key; selection = nil
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 8)
            }
            .scrollBarRoom()
            GlassSegmented(options: [(RequestsView.OutboundKind.all, L("全部"), nil), (.proxy, L("代理"), nil), (.direct, L("直连"), nil), (.reject, L("拒绝"), nil)],
                           selection: $filters.kind)
                .controlSize(.small).fixedSize()
                .frame(maxWidth: .infinity).frame(height: Self.edgeHeight)
                .overlay(alignment: .top) { Divider() }
                .actionHelp("按处理结果筛选", detail: "全部、经代理、直接连接或被拒绝的请求")
        }
    }

    /// The height of the table's header and of its status line, which the list's two edges match.
    static let edgeHeight: CGFloat = 28

    /// A refused or failed request marks its app or host (the inspector's own verdict).
    private static func isException(_ row: DashboardRequest) -> Bool {
        switch RequestDecision.verdict(row, httpStatus: nil, httpFailed: false) {
        case .refused, .failed: true
        default: false
        }
    }

    /// A row like the main sidebar's: icon, name, count; the selection is the sidebar's own.
    private func sourceRow(_ title: String, icon: String? = nil, process: String? = nil, count: Int, exception: Bool, selected: Bool,
                           cut: Text.TruncationMode = .tail, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let process {
                    Image(nsImage: AppNames.icon(process)).resizable().interpolation(.high).frame(width: 16, height: 16).frame(width: 20)
                } else if let icon {
                    Image(systemName: icon).font(DS.body).foregroundStyle(DS.ink2).frame(width: 20)
                }
                Text(verbatim: title).font(selected ? DS.navigationSelected : DS.navigation).foregroundStyle(DS.ink)
                    .lineLimit(1).truncationMode(cut)
                Spacer(minLength: 4)
                if exception {
                    Circle().fill(DS.fail).frame(width: 6, height: 6).accessibilityLabel(L("有被拒绝或失败的请求"))
                }
                Text(verbatim: "\(count)").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
            }
            .padding(.leading, 12).padding(.trailing, 12).frame(height: DS.navigationRowHeight)
            .background {
                if selected { SidebarSelection() }
                else if hoveredSource == title {
                    Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .appHelp(exception ? title + L("：有被拒绝或失败的请求") : title)
        .onHover { inside in hoveredSource = inside ? title : (hoveredSource == title ? nil : hoveredSource) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func inspector(source: [DashboardRequest]) -> some View {
        if let row = source.first(where: { $0.id == selection }) {
            RequestInspector(row: row, active: active, filter: applyFilter).id(row.id)
        } else {
            EmptyState(icon: "sidebar.right", title: active ? L("未选择连接") : L("未选择请求"),
                       detail: L("选中一行，查看它经过的规则、策略组和节点"))
        }
    }

    /// Selects the request another page asked for (a refused request in the egress guard),
    /// clearing whatever would hide it; a record that rolled out is searched for by host.
    private func applyFocus(_ focus: DashboardFocus?) {
        guard !active, let focus else { return }
        core.dashboardFocus = nil
        paused = false; filters.reveal()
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

    private func requestsTable(_ rows: [DashboardRequest]) -> some View {
        ScrollViewReader { proxy in
            table(rows)
                .onChange(of: scrollTarget) { _, id in
                    guard let id else { return }
                    DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center); scrollTarget = nil }
                }
        }
    }

    /// The table's columns in order, as `fittingColumns` shrinks and hides them: rates go
    /// first, then the duration, the protocol and the upload total (all in the details panel).
    /// The columns' `customizationID`s, in `columns` order.
    static let columnIDs = ["time", "client", "url", "rule", "policy", "protocol", "up", "upRate", "down", "downRate", "duration"]
    static let columns = TableColumnFit(columns: [
        .init(min: 76, ideal: 82),              // 时间
        .init(min: 92, ideal: 108, grow: 1),    // 客户端
        .init(min: 140, ideal: 190, grow: 4),   // URL
        .init(min: 100, ideal: 165, grow: 2, hide: 6), // 规则
        .init(min: 88, ideal: 110, grow: 1, hide: 8), // 策略: node names stay whole (6.7); hidden last
        .init(min: 48, ideal: 52, hide: 4),     // 协议
        .init(min: 50, ideal: 58, hide: 5),     // 上传
        .init(min: 58, ideal: 68, hide: 2),     // 上传速率
        .init(min: 50, ideal: 58, hide: 7),     // 下载
        .init(min: 58, ideal: 68, hide: 1),     // 下载速率
        .init(min: 46, ideal: 52, hide: 3),     // 时长
    ])

    private func table(_ rows: [DashboardRequest]) -> some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder, columnCustomization: $columnVisibility) {
            // Who, where, why, how, how much: the destination comes right after the client
            // so it stays in view at the narrowest window; figures sit together at the end.
            // The state dot leads the time; arrival order (the request number) sorts it, so the
            // default newest-first order is this column's. The number itself is in the details.
            TableColumn("时间", value: \.number) { row in
                HStack(spacing: 8) {
                    RequestStatusDot(row: row)
                    Text(row.time).monospacedDigit().cellForeground(DS.ink2, soft: true)
                }
                .appHelp(L("请求 #\(row.number)"))
            }.width(min: Self.columns.columns[0].min, ideal: Self.columns.columns[0].ideal).customizationID("time")
            TableColumn("客户端", value: \.application) { ClientCell(process: $0.clientIdentity) }.width(min: Self.columns.columns[1].min, ideal: Self.columns.columns[1].ideal).customizationID("client")
            TableColumn("URL", value: \.target) { URLText(text: $0.displayURL).appHelp($0.displayURL) }.width(min: Self.columns.columns[2].min, ideal: Self.columns.columns[2].ideal).customizationID("url")
            TableColumn("规则", value: \.rule) { RuleCell(type: $0.ruleType, value: $0.ruleValue) }.width(min: Self.columns.columns[3].min, ideal: Self.columns.columns[3].ideal).customizationID("rule")
            TableColumn("策略", value: \.outbound) { OutboundTag(name: $0.outbound).appHelp($0.policy) }.width(min: Self.columns.columns[4].min, ideal: Self.columns.columns[4].ideal).customizationID("policy")
            TableColumn("协议", value: \.network) { Text(verbatim: $0.protocolTag).font(DS.footnote).cellForeground(DS.ink2, soft: true) }.width(min: Self.columns.columns[5].min, ideal: Self.columns.columns[5].ideal).customizationID("protocol")
            // Each figure is followed by its current rate (open connections only).
            Group {
                TableColumn("上传", value: \DashboardRequest.up) { (row: DashboardRequest) in FigureText(text: DashboardRequest.bytesText(row.up, of: row)) }.width(min: 50, ideal: 58).customizationID("up")
                TableColumn("上传速率", value: \DashboardRequest.rateUpSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.rateText(row.rateUp, open: row.open)) }.width(min: 58, ideal: 68).customizationID("upRate")
                TableColumn("下载", value: \DashboardRequest.down) { (row: DashboardRequest) in FigureText(text: DashboardRequest.bytesText(row.down, of: row)) }.width(min: 50, ideal: 58).customizationID("down")
                TableColumn("下载速率", value: \DashboardRequest.rateDownSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.rateText(row.rateDown, open: row.open)) }.width(min: 58, ideal: 68).customizationID("downRate")
                TableColumn("时长", value: \DashboardRequest.durationSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.durationText(row.duration())) }.width(min: 46, ideal: 52).customizationID("duration")
            }
        }
        .font(DS.label).scrollContentBackground(.hidden).alternatingRowBackgrounds(rows.isEmpty ? .disabled : .enabled)
        .fittingColumns(Self.columns) { hidden in
            // Visibility is the table's own; the fit says which columns do not fit.
            for (index, id) in Self.columnIDs.enumerated() {
                let visibility: Visibility = hidden.contains(index) ? .hidden : .automatic
                if columnVisibility[visibility: id] != visibility { columnVisibility[visibility: id] = visibility }
            }
            visibleColumns = hidden.sorted().map(String.init).joined(separator: ",")
        }
        // A new set of visible columns builds a new table: cells made for the old layout were
        // left clipped or blank when SwiftUI showed a column again (seen in the test VM).
        .id(visibleColumns)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                RequestMenuItems(entries: RequestMenu.entries(for: RequestFacts(dashboard: row), policies: core.requestRulePolicies,
                                                              canEditRules: core.canChangeProfile, canClose: core.state == .running, guards: core.guardMenuTargets)) { intent in
                    core.perform(intent, filter: applyFilter)
                }
            }
        }
        .overlay {
            if rows.isEmpty { emptyState.transition(.opacity) }
        }
    }

    /// Why the table is empty: nothing filtered out (the core is stopped, or nothing has passed
    /// through yet) reads differently from a filter that hides every row, which offers to clear it.
    @ViewBuilder private var emptyState: some View {
        if !source.isEmpty {
            EmptyState(icon: "magnifyingglass", title: L("没有匹配的\(active ? "连接" : "请求")"), detail: L("换个关键词，或清除筛选查看全部"),
                       action: (L("清除筛选"), { filters.reveal() }))
        } else if core.state != .running && !paused {
            EmptyState(icon: "power", title: core.state == .starting ? L("Sluice 启动中") : L("Sluice 未运行"),
                       detail: L("内核运行后，经过 Sluice 的\(active ? "连接" : "请求")会显示在这里"))
        } else if active {
            EmptyState(icon: "point.3.connected.trianglepath.dotted", title: L("暂无活动连接"), detail: L("当前没有经过 Sluice 的连接"))
        } else {
            EmptyState(icon: "network", title: L("暂无请求"), detail: L("经过 Sluice 的请求会显示在这里，可按应用或主机筛选"))
        }
    }
    /// Filters asked for from a row's menu or the inspector.
    private func applyFilter(_ intent: RequestIntent) {
        filters.apply(intent)
    }

    private func footer(count: Int, of total: Int) -> some View {
        let shown = count == total ? (active ? L("\(count) 个连接") : L("\(count) 个请求"))
            : (active ? L("显示 \(count) / \(total) 个连接") : L("显示 \(count) / \(total) 个请求"))
        // The count, and on the left only what is out of the ordinary: a paused list or a lost
        // live feed (design-system.md 6.7: no standing notes; how many are kept is in the help).
        let exception: (String, Color)? = paused ? (L("列表已暂停 · 网络流量继续运行"), DS.warn)
            : !core.eventsConnected && core.state == .running ? (L("实时更新已中断，正在重连"), DS.warn) : nil
        return HStack(spacing: 8) {
            if let exception {
                Circle().fill(exception.1).frame(width: 6, height: 6)
                Text(verbatim: exception.0)
            }
            Spacer()
            Text(verbatim: shown).monospacedDigit()
                .appHelp(active ? L("现在仍打开的连接") : L("仅记录最近 2000 条连接事件"))
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, flat ? DS.gutter : 12).frame(height: Self.edgeHeight)
    }
}

/// The requests table's surface: a card in the panel window, none under Finder's toolbar.
private struct RequestsSurface: ViewModifier {
    let card: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if card { content.glass(radius: DS.smallRadius) } else { content }
    }
}

private struct DashboardTrafficView: View {
    @Environment(Core.self) private var core
    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        // The per-policy rates and totals moved here from the activity page (design-system.md 9.4):
        // the panel is where traffic is watched; the activity page answers whether all is well.
        VStack(spacing: 0) {
            PaneHeader(title: "流量统计", subtitle: "策略速率与累计流量 · 自内核启动", compact: true)
            ScrollView { TrafficStatsView().padding(.bottom, 12) }.scrollBarRoom()
        }
    }
}

private struct DashboardClientsView: View {
    @Environment(Core.self) private var core
    struct Client: Identifiable {
        let id: String
        let count: Int
        let up: UInt64
        let down: UInt64
    }
    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        let clients = Dictionary(grouping: core.activeConnections, by: { DashboardRequest.clientAddress($0.src) }).map { source, rows in
            Client(id: source, count: rows.count, up: rows.reduce(0) { $0 + $1.up }, down: rows.reduce(0) { $0 + $1.down })
        }.sorted { $0.id < $1.id }
        VStack(spacing: 0) {
            PaneHeader(title: "客户端", subtitle: "按连接来源查看活动连接", compact: true)
            Table(clients) {
                TableColumn("来源", value: \.id)
                TableColumn("活动连接") { Text("\($0.count)").monospacedDigit() }
                TableColumn("上传") { Text(formatBytes(Double($0.up))).monospacedDigit() }
                TableColumn("下载") { Text(formatBytes(Double($0.down))).monospacedDigit() }
            }.font(DS.label).scrollContentBackground(.hidden).alternatingRowBackgrounds(clients.isEmpty ? .disabled : .enabled)
                .overlay { if clients.isEmpty { EmptyState(icon: "desktopcomputer", title: "没有活动客户端", detail: "建立连接后会按来源地址显示在这里") } }.glassPanel()
        }
        .onAppear { core.observeActiveConnections(true, source: "dashboard") }
        .onDisappear { core.observeActiveConnections(false, source: "dashboard") }
    }
}
