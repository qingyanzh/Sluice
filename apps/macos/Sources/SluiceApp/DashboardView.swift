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
        case .filterHost(let host): grouping = .host; selectedGroup = host
        case .filterApplication(let application): grouping = .application; selectedGroup = application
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

/// Requests as a table with an app/host sidebar and a detail panel: the panel window's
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
    @AppStorage("dashboard.showDetails") private var showDetails = true
    /// The app list beside the table: nil follows the width (shown from 1000 pt).
    @State private var showApplications: Bool?
    @State private var roomForApplications = true
    @State private var mitmShown = false
    @AppStorage("dashboard.detailHeight") private var detailHeight = 300.0
    @State private var detailResize = PaneResize()

    private var source: [DashboardRequest] {
        paused ? frozen : active ? cache.active(core.activeConnections) : cache.recent(core.connections)
    }

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        let source = source
        let (matching, groups, rows) = filters.apply(to: source, sortedBy: sortOrder)
        VStack(spacing: 0) {
            let subtitle = rows.count == source.count ? "\(rows.count) 个\(active ? "连接" : "请求")" : "显示 \(rows.count) / \(source.count) 个"
            if let mode {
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
                .padding(.horizontal, 12).padding(.vertical, 10)
                Divider()
            }
            GeometryReader { geometry in
                HStack(spacing: DS.gap) {
                    // Narrow windows give the table the room; the list comes back with its button.
                    if showApplications ?? (mode == nil || roomForApplications) {
                        ResizablePane(key: "dashboard.applications", defaultWidth: 212,
                                      range: 160...max(160, min(320, geometry.size.width * 0.28)), edge: .trailing) {
                            applicationSidebar(groups: groups, total: matching.count)
                        }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    }
                    VStack(spacing: 0) {
                        requestsTable(rows)
                        Divider()
                        footer(count: rows.count)
                        if showDetails, let row = source.first(where: { $0.id == selection }) {
                            detailHandle(available: geometry.size.height)
                            DashboardDetailPanel(row: row, active: active, filter: applyFilter)
                                .id(row.id)
                                .frame(height: min(max(220, detailHeight), max(220, geometry.size.height - 180)))
                        }
                    }
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity).glass(radius: DS.smallRadius)
                }
                .onChange(of: geometry.size.width >= 1000, initial: true) { _, wide in roomForApplications = wide }
            }
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 12)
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
    /// Which outcomes to show: everything, proxied, direct or refused.
    private var kindPicker: some View {
        GlassSegmented(options: [(RequestsView.OutboundKind.all, "全部", nil), (.proxy, "代理", nil), (.direct, "直连", nil), (.reject, "拒绝", nil)],
                       selection: $filters.kind)
            .frame(maxWidth: .infinity)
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
                        Image(systemName: "sidebar.left").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(listShown ? DS.accent : DS.ink2)
                    }
                    .buttonStyle(RoundIconStyle())
                    .actionHelp(listShown ? "隐藏应用列表" : "显示应用列表", detail: "按应用或主机筛选请求的侧栏")
                    .accessibilityAddTraits(listShown ? .isSelected : [])
                }
                Button { withAnimation(DS.spring) { showDetails.toggle() } } label: {
                    Image(systemName: "rectangle.bottomhalf.inset.filled").font(.system(size: 12, weight: .medium))
                        .foregroundStyle(showDetails ? DS.accent : DS.ink2)
                }
                .buttonStyle(RoundIconStyle())
                .actionHelp(showDetails ? "隐藏详情" : "显示详情", detail: "显示或隐藏选中请求的详情面板")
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

    private func applicationSidebar(groups: [String: [DashboardRequest]], total: Int) -> some View {
        VStack(spacing: 8) {
            GlassSegmented(options: [(Grouping.application, "按应用", nil), (.host, "按主机", nil)], selection: Binding(get: { filters.grouping }, set: { filters.grouping = $0; filters.selectedGroup = nil; selection = nil }))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 4).padding(.top, 8)
            // What happened to them: all, proxied, direct, refused.
            kindPicker.padding(.horizontal, 4)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    filterRow("全部请求", process: nil, count: total, selected: filters.selectedGroup == nil) { filters.selectedGroup = nil }
                    Text(filters.grouping == .application ? "本机应用与客户端" : "目标主机")
                        .font(DS.smallStrong).foregroundStyle(DS.ink2).padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 4)
                    // By the name shown, so the list reads alphabetically (not by internal keys).
                    let name = { (key: String) in filters.grouping == .application ? AppNames.display(groups[key]?.first?.process) : key }
                    ForEach(groups.keys.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }, id: \.self) { key in
                        filterRow(key, process: filters.grouping == .application ? groups[key]?.first?.process : nil,
                                  count: groups[key]?.count ?? 0, selected: filters.selectedGroup == key) { filters.selectedGroup = key }
                    }
                }.padding(.horizontal, 2).padding(.bottom, 8)
            }.scrollBarRoom()
        }
    }

    private func filterRow(_ title: String, process: String?, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let process { Image(nsImage: AppNames.icon(process)).resizable().frame(width: 18, height: 18) }
                else { Image(systemName: title == "全部请求" ? "square.stack" : filters.grouping == .host ? "globe" : "app.dashed").frame(width: 22) }
                Text(verbatim: title == "未识别应用" || title == "全部请求" ? L(title) : title)
                    .font((selected ? DS.labelStrong : DS.label)).lineLimit(1).truncationMode(.tail)
                    .appHelp(title)
                Spacer(minLength: 4)
                Text("\(count)").font(DS.small.monospacedDigit())
            }
            .foregroundStyle(selected ? DS.accent : DS.ink2)
            .padding(.horizontal, 8).frame(height: 30)
            .rowHighlight(selected: selected, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Drag to resize the detail panel; the height is remembered.
    private func detailHandle(available: CGFloat) -> some View {
        Rectangle().fill(DS.hairline).frame(height: 1)
            .overlay(Capsule().fill(DS.ink3.opacity(0.45)).frame(width: 36, height: 4))
            .frame(height: 9).contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { value in
                detailHeight = detailResize.update(current: detailHeight, translation: -Double(value.translation.height),
                                                   range: 220...Double(max(220, available - 180)))
            }.onEnded { _ in detailResize.end() })
            .onDisappear { detailResize.end() }
            .accessibilityLabel(L("调整详情面板高度"))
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
    static let columns = TableColumnFit(columns: [
        .init(min: 76, ideal: 82),              // 时间
        .init(min: 92, ideal: 108, grow: 1),    // 客户端
        .init(min: 140, ideal: 190, grow: 4),   // URL
        .init(min: 100, ideal: 165, grow: 2, hide: 6), // 规则
        .init(min: 64, ideal: 90, grow: 1),     // 策略
        .init(min: 48, ideal: 52, hide: 4),     // 协议
        .init(min: 50, ideal: 58, hide: 5),     // 上传
        .init(min: 58, ideal: 68, hide: 2),     // 上传速率
        .init(min: 50, ideal: 58),              // 下载
        .init(min: 58, ideal: 68, hide: 1),     // 下载速率
        .init(min: 46, ideal: 52, hide: 3),     // 时长
    ])

    private func table(_ rows: [DashboardRequest]) -> some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            // Who, where, why, how, how much: the destination comes right after the client
            // so it stays in view at the narrowest window; figures sit together at the end.
            // The state dot leads the time; arrival order (the request number) sorts it, so the
            // default newest-first order is this column's. The number itself is in the details.
            TableColumn("时间", value: \.number) { row in
                HStack(spacing: 6) {
                    RequestStatusDot(row: row)
                    Text(row.time).monospacedDigit().cellForeground(DS.ink2, soft: true)
                }
                .appHelp(L("请求 #\(row.number)"))
            }.width(min: Self.columns.columns[0].min, ideal: Self.columns.columns[0].ideal)
            TableColumn("客户端", value: \.application) { ClientCell(process: $0.clientIdentity) }.width(min: Self.columns.columns[1].min, ideal: Self.columns.columns[1].ideal)
            TableColumn("URL", value: \.target) { URLText(text: $0.displayURL).appHelp($0.displayURL) }.width(min: Self.columns.columns[2].min, ideal: Self.columns.columns[2].ideal)
            TableColumn("规则", value: \.rule) { RuleCell(type: $0.ruleType, value: $0.ruleValue) }.width(min: Self.columns.columns[3].min, ideal: Self.columns.columns[3].ideal)
            TableColumn("策略", value: \.outbound) { OutboundTag(name: $0.outbound).appHelp($0.policy) }.width(min: Self.columns.columns[4].min, ideal: Self.columns.columns[4].ideal)
            TableColumn("协议", value: \.network) { ProtocolBadge(text: $0.protocolTag) }.width(min: Self.columns.columns[5].min, ideal: Self.columns.columns[5].ideal)
            // Each figure is followed by its current rate (open connections only).
            Group {
                TableColumn("上传", value: \DashboardRequest.up) { (row: DashboardRequest) in FigureText(text: formatBytes(Double(row.up))) }.width(min: 50, ideal: 58)
                TableColumn("上传速率", value: \DashboardRequest.rateUpSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.rateText(row.rateUp, open: row.open)) }.width(min: 58, ideal: 68)
                TableColumn("下载", value: \DashboardRequest.down) { (row: DashboardRequest) in FigureText(text: formatBytes(Double(row.down))) }.width(min: 50, ideal: 58)
                TableColumn("下载速率", value: \DashboardRequest.rateDownSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.rateText(row.rateDown, open: row.open)) }.width(min: 58, ideal: 68)
                TableColumn("时长", value: \DashboardRequest.durationSort) { (row: DashboardRequest) in FigureText(text: DashboardRequest.durationText(row.duration())) }.width(min: 46, ideal: 52)
            }
        }
        .font(DS.label).scrollContentBackground(.hidden).alternatingRowBackgrounds(rows.isEmpty ? .disabled : .enabled)
        .fittingColumns(Self.columns)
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

    private func footer(count: Int) -> some View {
        HStack(spacing: 8) {
            Circle().fill(paused ? DS.warn : core.eventsConnected ? DS.ok : DS.off).frame(width: 6, height: 6)
            Text(paused ? "列表已暂停 · 网络流量继续运行" : active ? "活动连接" : "仅记录最近 2000 条连接事件")
            Spacer()
            Text("\(count) 个请求").monospacedDigit()
        }.font(DS.caption).foregroundStyle(DS.ink2).padding(.horizontal, 10).padding(.vertical, 6)
    }
}

private struct DashboardTrafficView: View {
    @Environment(Core.self) private var core
    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "流量统计", subtitle: "累计流量 · 自内核启动", compact: true)
            Table(core.stats?.policies ?? []) {
                TableColumn("策略") { OutboundTag(name: $0.name) }
                TableColumn("上传") { Text(formatBytes(Double($0.up))).monospacedDigit() }
                TableColumn("下载") { Text(formatBytes(Double($0.down))).monospacedDigit() }
            }.font(DS.label).scrollContentBackground(.hidden).alternatingRowBackgrounds((core.stats?.policies ?? []).isEmpty ? .disabled : .enabled)
                .overlay { if core.stats?.policies.isEmpty != false { EmptyState(icon: "tablecells", title: "暂无流量统计", detail: "经过策略的流量会显示在这里") } }.glassPanel()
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
