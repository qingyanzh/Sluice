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
    @EnvironmentObject private var core: Core
    @AppStorage("appearance") private var appearance = Appearance.system
    @State private var tab = Tab.recent
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            AdaptiveToolbar(spacing: 16) {
                GlassSegmented(options: Tab.allCases.map { ($0, $0.title, $0.icon) }, selection: $tab)
                    .frame(width: 640)
                Spacer(minLength: 8)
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
        .background(DS.page).tint(DS.accent)
        .preferredColorScheme(appearance.scheme)
        .frame(minWidth: 960, minHeight: 560)
        .background(WindowVisibilityObserver { core.setWindowVisible($0, source: "dashboard") })
        .onDisappear {
            core.setWindowVisible(false, source: "dashboard")
            core.observeActiveConnections(false, source: "dashboard")
        }
    }
}

struct DashboardRequest: Identifiable, Equatable {
    let id: String
    let number: UInt64
    let time: String
    let process: String?
    let target: String
    let source: String
    let network: String
    let rule: String
    let policy: String
    let outbound: String
    let up: UInt64
    let down: UInt64
    var application: String { ApplicationRequestFilter.key(process) }
    var host: String { URLComponents(string: "tcp://" + target)?.host ?? target }
    static func clientAddress(_ source: String?) -> String {
        guard let source, !source.isEmpty else { return "—" }
        return URLComponents(string: "tcp://" + source)?.host ?? source
    }

    init(_ request: Connection) {
        id = "recent:\(request.id)"; number = UInt64(max(0, request.id)); time = request.time
        process = request.process; target = request.target; source = request.src ?? "—"
        network = request.proto; rule = request.rule; policy = request.policyChain; outbound = request.outbound
        up = request.up ?? 0; down = request.down ?? 0
    }
    init(_ request: ActiveConnection) {
        id = "active:\(request.id)"; number = request.id
        time = Date(timeIntervalSince1970: Double(request.startMs) / 1000).formatted(date: .omitted, time: .standard)
        process = request.process; target = request.target; source = request.src ?? "—"
        network = request.network; rule = request.rule; policy = request.policyChain; outbound = request.outbound
        up = request.up; down = request.down
    }
    func matches(_ query: String) -> Bool {
        query.isEmpty || [target, application, process ?? "", policy, rule, outbound, source]
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

private struct DashboardRequestsView: View {
    enum Grouping: String, CaseIterable { case application, host }
    @EnvironmentObject private var core: Core
    let active: Bool
    @State private var grouping = Grouping.application
    @State private var selectedGroup: String?
    @State private var selection: DashboardRequest.ID?
    @State private var query = ""
    @State private var paused = false
    @State private var frozen: [DashboardRequest] = []
    @State private var sortOrder = [KeyPathComparator(\DashboardRequest.number, order: .reverse)]
    @State private var showDetails = true

    private var source: [DashboardRequest] {
        paused ? frozen : active ? core.activeConnections.map(DashboardRequest.init) : core.connections.map(DashboardRequest.init)
    }
    private func groupKey(_ row: DashboardRequest) -> String { grouping == .application ? row.application : row.host }

    var body: some View {
        let source = source
        let matching = source.filter { $0.matches(query.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let groups = Dictionary(grouping: matching, by: groupKey)
        let rows = matching.filter { selectedGroup == nil || groupKey($0) == selectedGroup }.sorted(using: sortOrder)
        VStack(spacing: 0) {
            PaneHeader(title: active ? "活动连接" : "最近请求", subtitle: "\(rows.count) 个请求", compact: true) {
                SearchField(prompt: "应用、目标或策略", text: $query, width: 260)
                Button {
                    if !paused { frozen = source }
                    paused.toggle()
                } label: { Label(paused ? "继续更新" : "暂停更新", systemImage: paused ? "play.fill" : "pause") }
                    .adaptiveAction(paused ? "继续更新" : "暂停更新", help: "仅暂停列表更新，网络流量继续运行")
                if !active {
                    Button { core.clearConnections(); frozen = []; selection = nil } label: { Label("清除请求", systemImage: "trash") }
                        .adaptiveAction("清除请求", help: "清除最近请求记录，网络流量不受影响").disabled(source.isEmpty)
                }
                Button { showDetails.toggle() } label: { Label("连接详情", systemImage: "sidebar.right") }
                    .adaptiveAction("连接详情", help: "显示或隐藏选中连接的详情").disabled(selection == nil)
            }
            Divider()
            GeometryReader { geometry in
                HStack(spacing: DS.gap) {
                    ResizablePane(key: "dashboard.applications", defaultWidth: 200,
                                  range: 160...max(160, min(260, geometry.size.width * 0.24)), edge: .trailing) {
                        applicationSidebar(groups: groups, total: matching.count)
                    }
                    VStack(spacing: 0) {
                        requestsTable(rows)
                        Divider()
                        footer(count: rows.count)
                    }.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity).surfaceFill(DS.surface)
                    if showDetails && selection != nil {
                        ResizablePane(key: "dashboard.inspector", defaultWidth: 280,
                                      range: 240...max(240, min(400, geometry.size.width * 0.32))) {
                            DashboardRequestDetail(request: source.first { $0.id == selection }, active: active)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        }
                    }
                }
            }
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
        .onAppear { if active { core.observeActiveConnections(true, source: "dashboard") } }
        .onDisappear { core.observeActiveConnections(false, source: "dashboard") }
        .onChange(of: grouping) { selectedGroup = nil; selection = nil }
        .onChange(of: rows.map(\.id)) {
            if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
        }
    }
    private func applicationSidebar(groups: [String: [DashboardRequest]], total: Int) -> some View {
        VStack(spacing: 8) {
            GlassSegmented(options: [(Grouping.application, "按应用", nil), (.host, "按主机", nil)], selection: $grouping)
                .padding(.horizontal, 4).padding(.top, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    filterRow("全部请求", process: nil, count: total, selected: selectedGroup == nil) { selectedGroup = nil }
                    Text(grouping == .application ? "本机应用与客户端" : "目标主机")
                        .font(DS.smallStrong).foregroundStyle(DS.ink2).padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 4)
                    ForEach(groups.keys.sorted(), id: \.self) { key in
                        filterRow(key, process: grouping == .application ? groups[key]?.first?.process : nil,
                                  count: groups[key]?.count ?? 0, selected: selectedGroup == key) { selectedGroup = key }
                    }
                }.padding(.horizontal, 2).padding(.bottom, 8)
            }
        }
    }

    private func filterRow(_ title: String, process: String?, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let process { Image(nsImage: AppNames.icon(process)).resizable().frame(width: 18, height: 18) }
                else { Image(systemName: title == "全部请求" ? "square.stack" : grouping == .host ? "globe" : "app.dashed").frame(width: 22) }
                Text(verbatim: title == "未识别应用" || title == "全部请求" ? L(title) : title)
                    .font((selected ? DS.labelStrong : DS.label)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(count)").font(DS.small.monospacedDigit())
            }
            .foregroundStyle(selected ? DS.accent : DS.ink2)
            .padding(.horizontal, 8).frame(height: 34)
            .background(selected ? DS.accentWash : .clear, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func requestsTable(_ rows: [DashboardRequest]) -> some View {
        Table(rows, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("目标", value: \.target).width(min: 170, ideal: 260)
            TableColumn("应用", value: \.application) { Text(verbatim: $0.application).lineLimit(1).help($0.process ?? "") }.width(min: 90, ideal: 120)
            TableColumn("策略", value: \.outbound) { Text(subscriptionShortLabel($0.outbound)).lineLimit(1).help($0.policy) }.width(min: 75, ideal: 100)
            TableColumn("上传", value: \.up) { Text(formatBytes(Double($0.up))).monospacedDigit() }.width(min: 60, ideal: 70)
            TableColumn("下载", value: \.down) { Text(formatBytes(Double($0.down))).monospacedDigit() }.width(min: 60, ideal: 70)
            TableColumn("时间", value: \.time).width(min: 65, ideal: 75)
            TableColumn("编号", value: \.number) { Text("\($0.number)").monospacedDigit() }.width(min: 40, ideal: 45)
        }
        .font(DS.label).scrollContentBackground(.hidden).alternatingRowBackgrounds(rows.isEmpty ? .disabled : .enabled)
        .contextMenu(forSelectionType: String.self) { ids in
            if let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                Button("复制目标") { copyText(row.target) }
                Button("复制策略链") { copyText(row.policy) }
                if active { Button("断开连接", role: .destructive) { core.closeConnection(row.number) } }
            }
        }
        .overlay {
            if rows.isEmpty { EmptyState(icon: "network", title: "没有匹配的请求", detail: "请求建立后会显示在这里，可按应用或主机筛选") }
        }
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

private struct DashboardRequestDetail: View {
    @EnvironmentObject private var core: Core
    let request: DashboardRequest?
    let active: Bool
    var body: some View {
        if let row = request {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 10) {
                        Image(nsImage: AppNames.icon(row.process)).resizable().frame(width: 32, height: 32)
                        Text(verbatim: row.application).font(DS.heading)
                    }
                    Text(row.target).font(DS.labelStrong).textSelection(.enabled)
                    fields("路由", [("规则", row.rule), ("策略链", row.policy), ("出站", subscriptionNodeLabel(row.outbound))])
                    fields("请求", [("时间", row.time), ("协议", row.network.uppercased()), ("进程", row.process ?? "—"), ("来源", row.source)])
                    fields("流量", [("上传", formatBytes(Double(row.up))), ("下载", formatBytes(Double(row.down)))])
                    if active { Button("断开连接", role: .destructive) { core.closeConnection(row.number) }.glassButton() }
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }.surfaceFill(DS.surface)
        } else { EmptyState(icon: "sidebar.right", title: "未选择请求", detail: "选择左侧的请求查看详情") }
    }
    private func fields(_ title: String, _ values: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(DS.labelStrong)
            ForEach(values.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 4) {
                    Text(values[index].0).font(DS.small).foregroundStyle(DS.ink2)
                    Text(verbatim: values[index].1).font(DS.small).textSelection(.enabled)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct DashboardTrafficView: View {
    @EnvironmentObject private var core: Core
    var body: some View {
        VStack(spacing: 0) {
            PaneHeader(title: "流量统计", subtitle: "累计流量 · 自内核启动", compact: true)
            Table(core.stats?.policies ?? []) {
                TableColumn("策略") { Text(subscriptionNodeLabel($0.name)) }
                TableColumn("上传") { Text(formatBytes(Double($0.up))).monospacedDigit() }
                TableColumn("下载") { Text(formatBytes(Double($0.down))).monospacedDigit() }
            }.font(DS.label).scrollContentBackground(.hidden).alternatingRowBackgrounds((core.stats?.policies ?? []).isEmpty ? .disabled : .enabled)
                .overlay { if core.stats?.policies.isEmpty != false { EmptyState(icon: "tablecells", title: "暂无流量统计", detail: "经过策略的流量会显示在这里") } }.glassPanel()
        }
    }
}

private struct DashboardClientsView: View {
    @EnvironmentObject private var core: Core
    struct Client: Identifiable {
        let id: String
        let count: Int
        let up: UInt64
        let down: UInt64
    }
    var body: some View {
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
