import SwiftUI

struct ActiveRequestsView: View {
    /// Shown first in the control row (the Requests page's 最近 / 活动 switch).
    var leading: AnyView? = nil
    @EnvironmentObject var core: Core
    @State private var filter = ""
    @State private var selectedApplication: String?
    @State private var collapsedApplications: Set<String> = []
    @State private var kind = RequestsView.OutboundKind.all
    @State private var selection: UInt64?
    @State private var paused = false
    @State private var frozen: [ActiveConnection] = []
    @State private var frozenRates: [UInt64: DisplayedRates] = [:]
    @State private var confirmCloseAll = false

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        let source = paused ? frozen : core.activeConnections
        let rows = source.sorted(by: ActiveConnection.displayOrder).filter { kind.admits($0.outbound) && $0.matches(filter.trimmingCharacters(in: .whitespacesAndNewlines)) && ApplicationRequestFilter.admits($0.process, selected: selectedApplication) }
        let applications = RequestApplicationGroup.group(rows, process: { $0.process })
        VStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                AdaptiveToolbar(spacing: 12) { leading; kindPicker; appPicker; SearchField(prompt: "目标、进程或策略链", text: $filter, width: 200); Spacer(minLength: 0); actions }
                // The same two rows as 最近: what to show and the actions, then narrowing it down.
                VStack(alignment: .leading, spacing: 10) {
                    AdaptiveToolbar(spacing: 12) { leading; kindPicker; Spacer(); actions }
                    HStack(spacing: 12) { appPicker; SearchField(prompt: "目标、进程或策略链", text: $filter, width: nil) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let error = core.activeConnectionsError {
                Text(FriendlyError.explain(error).headline).font(DS.small).foregroundStyle(DS.warn).help(error)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(alignment: .top, spacing: DS.gap) {
                GeometryReader { geometry in
                    let columns = geometry.size.width >= ActiveConnectionRow.columnBreakpoint
                    VStack(spacing: 0) {
                        ActiveConnectionListHeader(showsTrafficColumns: columns)
                        Divider()
                        ScrollView {
                            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                                ForEach(applications) { application in
                                    Section {
                                        if !collapsedApplications.contains(application.id) {
                                            ForEach(application.rows) { connection in
                                                ActiveConnectionRow(connection: connection,
                                                                    rates: displayedRates(for: connection.id),
                                                                    selected: selection == connection.id,
                                                                    showsTrafficColumns: columns) { selection = connection.id }
                                                    .overlay {
                                                        RowContextMenu { [connection, core] in
                                                            let open = core.state == .running && core.activeConnections.contains { $0.id == connection.id }
                                                            return RequestMenu.nsMenu(RequestMenu.entries(for: RequestFacts(connection), policies: core.requestRulePolicies,
                                                                                                          canEditRules: core.canChangeProfile, canClose: open, guards: core.guardMenuTargets)) { intent in
                                                                core.perform(intent, filter: applyFilter)
                                                            }
                                                        }
                                                    }
                                            }
                                        }
                                    } header: {
                                        RequestApplicationHeader(name: application.id, process: application.rows.first?.process,
                                                                 count: application.rows.count,
                                                                 collapsed: collapsedApplications.contains(application.id)) {
                                            if !collapsedApplications.insert(application.id).inserted { collapsedApplications.remove(application.id) }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 6)
                        }
                        .overlay {
                            if rows.isEmpty {
                                if core.state != .running {
                                    EmptyState(icon: "arrow.up.arrow.down", title: "Sluice 未运行",
                                               detail: "启动后可查看活动连接", action: ("开启系统代理", { core.setSystemProxy(true) }))
                                } else if !core.activeConnectionsLoaded {
                                    if let error = core.activeConnectionsError {
                                        EmptyState(icon: "exclamationmark.triangle", title: "无法读取活动连接", detail: FriendlyError.explain(error).hint ?? "请稍后重试")
                                    } else {
                                        ProgressView("正在加载活动连接…").font(DS.small)
                                    }
                                } else if !filter.isEmpty || kind != .all || selectedApplication != nil {
                                    EmptyState(icon: "magnifyingglass", title: "没有匹配的活动连接", detail: "清除筛选查看全部连接",
                                               action: ("清除筛选", { filter = ""; kind = .all; selectedApplication = nil }))
                                } else {
                                    EmptyState(icon: "arrow.up.arrow.down", title: "没有活动连接", detail: "经过 Sluice 的连接和 UDP 会话会显示在这里")
                                }
                            }
                        }
                    }
                }
                .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
                .glass()
                ResizablePane(key: "requests.activeDetail", defaultWidth: 340, range: 260...620) {
                    detail(source.first { $0.id == selection })
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).glass()
                }
            }
            HStack(spacing: 6) {
                Circle().fill(paused ? DS.warn : core.state == .running ? DS.ok : DS.off).frame(width: 6, height: 6)
                Text(paused ? "列表已暂停 · 网络流量继续运行" : core.eventsConnected ? "实时事件流 · 活动连接" : "轮询更新 · 活动连接")
                Spacer()
            }.font(DS.caption).foregroundStyle(DS.ink2)
        }
        .padding(.horizontal, DS.gutter).padding(.bottom, 12)
        .confirmationDialog("断开全部活动连接？", isPresented: $confirmCloseAll) {
            Button("全部断开", role: .destructive) { core.closeAllConnections() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("所有当前打开的连接和 UDP 会话都会断开，正在传输的请求可能中断")
        }
        .onAppear { core.observeActiveConnections(true) }
        .onDisappear { core.observeActiveConnections(false) }
        .onChange(of: rows.map(\.id)) {
            if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
        }
    }

    private var kindPicker: some View {
        GlassSegmented(options: [(RequestsView.OutboundKind.all, "全部", nil), (.proxy, "代理", nil), (.direct, "直连", nil)], selection: $kind)
            .frame(width: 200)
    }

    private var appPicker: some View {
        ApplicationRequestPicker(processes: (paused ? frozen : core.activeConnections).map(\.process), selection: $selectedApplication)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                if !paused {
                    frozen = core.activeConnections
                    frozenRates = core.displayedConnectionRates
                }
                paused.toggle()
            } label: { Label(paused ? "继续更新" : "暂停更新", systemImage: paused ? "play.fill" : "pause") }
                .adaptiveAction(paused ? "继续更新" : "暂停更新", help: "仅暂停列表更新，网络流量继续运行")
            Button("全部断开", role: .destructive) { confirmCloseAll = true }
                .disabled(core.state != .running || core.activeConnections.isEmpty)
        }.glassButton()
    }

    private func canClose(_ id: UInt64) -> Bool {
        core.state == .running && core.activeConnections.contains { $0.id == id }
    }

    private func displayedRates(for id: UInt64) -> DisplayedRates {
        (paused ? frozenRates[id] : core.displayedConnectionRates[id]) ?? DisplayedRates()
    }

    /// Filters asked for from a row's menu or the inspector.
    private func applyFilter(_ intent: RequestIntent) {
        switch intent {
        case .filterHost(let host): filter = host
        case .filterApplication(let application): selectedApplication = application
        default: break
        }
    }

    @ViewBuilder private func detail(_ connection: ActiveConnection?) -> some View {
        if let connection {
            let live = displayedRates(for: connection.id)
            RequestInspector(facts: RequestFacts(connection), rates: (live.up.formatted.text, live.down.formatted.text), filter: applyFilter)
        } else {
            EmptyState(icon: "sidebar.right", title: "未选择连接", detail: "选择左侧的活动连接查看详情")
        }
    }
}

/// The header and every row share their traffic columns and responsive breakpoint.
struct ActiveConnectionListHeader: View {
    let showsTrafficColumns: Bool

    var body: some View {
        HStack(spacing: ActiveConnectionRow.columnSpacing) {
            Text("目标与路由").frame(maxWidth: .infinity, alignment: .leading)
            if showsTrafficColumns {
                Text("↑ 上传").frame(width: ActiveConnectionRow.trafficColumnWidth, alignment: .trailing)
                Text("↓ 下载").frame(width: ActiveConnectionRow.trafficColumnWidth, alignment: .trailing)
            } else {
                Text("速率 / 累计")
            }
        }
        .font(DS.caption).foregroundStyle(DS.ink2)
        .padding(.horizontal, 20).padding(.vertical, 12)
    }
}

struct ActiveConnectionRow: View {
    static let columnBreakpoint: CGFloat = 620
    static let trafficColumnWidth: CGFloat = 104
    static let columnSpacing: CGFloat = 20

    let connection: ActiveConnection
    let rates: DisplayedRates
    let selected: Bool
    let showsTrafficColumns: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if showsTrafficColumns {
                    HStack(spacing: Self.columnSpacing) {
                        destination.frame(maxWidth: .infinity, alignment: .leading)
                        traffic(upload: true).frame(width: Self.trafficColumnWidth, alignment: .trailing)
                        traffic(upload: false).frame(width: Self.trafficColumnWidth, alignment: .trailing)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        destination
                        HStack(spacing: Self.columnSpacing) {
                            traffic(upload: true).frame(maxWidth: .infinity, alignment: .leading)
                            traffic(upload: false).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? DS.accentWash : hovering ? DS.well : .clear,
                        in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
                        .strokeBorder(DS.accent.opacity(0.3), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(connection.target).font(DS.labelStrong)
                    .foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                    .help(connection.target)
                Spacer(minLength: 0)
                // The tag's own tooltip names the node readably (source / name).
                OutboundTag(name: connection.outbound).frame(maxWidth: 140, alignment: .trailing)
            }
            HStack(spacing: 8) {
                ProtocolBadge(text: connection.network)
                RuleCell(type: connection.rule.split(separator: ",", maxSplits: 1).first.map(String.init) ?? connection.rule,
                         value: connection.rule.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? "")
                    .font(DS.caption).foregroundStyle(DS.ink3)
                if let process = connection.process {
                    Text("· " + AppNames.display(process)).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func traffic(upload: Bool) -> some View {
        let rate = upload ? rates.up : rates.down
        let bytes = formatBytes(Double(upload ? connection.up : connection.down))
        let title = upload ? "上传" : "下载"
        return VStack(alignment: showsTrafficColumns ? .trailing : .leading, spacing: 4) {
            HStack(spacing: 4) {
                if !showsTrafficColumns { Text(upload ? "↑" : "↓") }
                Text(rate.formatted.text)
            }
            .font(DS.smallStrong.monospacedDigit())
            .foregroundStyle(DS.ink2)
            Text("\(bytes) 累计").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，速率 \(rate.formatted.text)，累计 \(bytes)")
    }
}
