import AppKit
import Charts
import ServiceManagement
import SwiftUI

struct RequestsView: View {
    @EnvironmentObject var core: Core
    @State private var filter = ""
    @State private var selectedApplication: String?
    @State private var collapsedApplications: Set<String> = []
    @State private var kind = OutboundKind.all
    @State private var selection: Connection.ID?
    @State private var paused = false
    @State private var frozen: [Connection] = []
    @State private var activity = E2ELaunch.current?.destination == "requests-active"

    /// Which outbounds to show.
    enum OutboundKind: Hashable { case all, proxy, direct, reject
        func admits(_ outbound: String) -> Bool {
            switch self {
            case .all: true
            case .proxy: outbound != "DIRECT" && outbound != "REJECT"
            case .direct: outbound == "DIRECT"
            case .reject: outbound == "REJECT"
            }
        }
    }

    var body: some View {
        let source = paused ? frozen : core.connections
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = source.sorted { $0.id > $1.id }.filter {
            kind.admits($0.outbound) && $0.matches(query) && ApplicationRequestFilter.admits($0.process, selected: selectedApplication)
        }
        let applications = RequestApplicationGroup.group(rows, process: { $0.process })
        let filtering = kind != .all || !filter.isEmpty || selectedApplication != nil
        VStack(spacing: 0) {
            // 最近 / 活动 leads the page's one control row, so there is no row for it alone.
            let modeSwitch = GlassSegmented(options: [(false, "最近", nil), (true, "活动", nil)], selection: $activity)
                .frame(width: 140)
            PaneHeader(title: "请求", subtitle: activity ? "\(core.activeConnections.count) 个活动连接" : filtering ? "显示 \(rows.count) / \(source.count) 个请求" : "\(source.count) 个请求")
            if activity {
                ActiveRequestsView(leading: AnyView(modeSwitch))
            } else {
                ViewThatFits(in: .horizontal) {
                    AdaptiveToolbar(spacing: 12) {
                        modeSwitch
                        kindPicker
                        ApplicationRequestPicker(processes: source.map(\.process), selection: $selectedApplication)
                        SearchField(prompt: "目标、进程、策略或出站", text: $filter, width: 200)
                        recentActions
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        AdaptiveToolbar(spacing: 12) { modeSwitch; kindPicker; Spacer(); recentActions }
                        HStack(spacing: 12) {
                            ApplicationRequestPicker(processes: source.map(\.process), selection: $selectedApplication)
                            SearchField(prompt: "目标、进程、策略或出站", text: $filter, width: 240)
                        }
                    }
                }
                .glassButton()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DS.gutter).padding(.bottom, 12)
                HStack(spacing: DS.gap) {
                    VStack(spacing: 0) {
                        ScrollView {
                            LazyVStack(spacing: 2, pinnedViews: [.sectionHeaders]) {
                                ForEach(applications) { application in
                                    Section {
                                        if !collapsedApplications.contains(application.id) {
                                            ForEach(application.rows) { c in
                                                RequestRow(connection: c, selected: c.id == selection) { selection = c.id }
                                                    .overlay {
                                                        RowContextMenu { [c] in
                                                            let menu = RowContextMenu.Menu()
                                                            menu.addAction("复制目标") { copyText(c.target) }
                                                            menu.addAction("复制匹配规则") { copyText(c.rule) }
                                                            return menu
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
                            .padding(6)
                        }
                        .overlay {
                            if rows.isEmpty {
                                if !core.isActive && core.connections.isEmpty {
                                    EmptyState(icon: "arrow.up.arrow.down", title: "Sluice 未运行",
                                               detail: "启动后，经过 Sluice 的连接会实时显示在这里", action: ("开启系统代理", { core.setSystemProxy(true) }))
                                } else if !core.connectionsLoaded {
                                    ProgressView("正在加载请求…").font(DS.small)
                                } else {
                                    EmptyState(icon: "arrow.up.arrow.down", title: core.connections.isEmpty ? "还没有请求" : "没有匹配的请求",
                                               detail: filtering ? "试试其他关键词，或清除筛选查看全部请求" : "经过 Sluice 的连接会实时显示在这里",
                                               action: filtering ? ("清除筛选", { filter = ""; kind = .all; selectedApplication = nil }) : nil)
                                }
                            }
                        }
                    }
                    .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
                    .glass().entrance(0)
                    ResizablePane(key: "requests.detail", defaultWidth: 340, range: 260...620) {
                        RequestDetail(connection: source.first { $0.id == selection })
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .glass()
                    }.entrance(1)
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, 8)
                HStack {
                    Circle().fill(paused ? DS.warn : core.state == .running ? DS.ok : DS.off).frame(width: 6, height: 6)
                    Text(paused ? "列表已暂停 · 网络流量继续运行" : "仅记录最近 2000 条连接事件")
                    Spacer()
                }.font(DS.caption).monospacedDigit().foregroundStyle(DS.ink2).padding(.horizontal, DS.gutter).padding(.bottom, 12)
            }
        }
        .onChange(of: rows.map(\.id)) {
            if let selection, !rows.contains(where: { $0.id == selection }) { self.selection = nil }
        }
    }
    private var kindPicker: some View {
        GlassSegmented(options: [(OutboundKind.all, "全部", nil), (.proxy, "代理", nil), (.direct, "直连", nil), (.reject, "拒绝", nil)], selection: $kind)
            .frame(width: 250)
    }
    private var recentActions: some View {
        HStack(spacing: 12) {
                    Button {
                        if !paused { frozen = core.connections }
                        paused.toggle()
                    } label: { Label(paused ? "继续更新" : "暂停更新", systemImage: paused ? "play.fill" : "pause") }
                        .adaptiveAction(paused ? "继续更新" : "暂停更新", help: paused ? "继续更新请求列表" : "暂停列表更新以查看请求，流量不受影响")
                    Button { core.clearConnections(); frozen = []; selection = nil } label: { Label("清除", systemImage: "trash") }
                        .adaptiveAction("清除", help: "清除最近请求记录，网络流量不受影响").disabled((paused ? frozen : core.connections).isEmpty)
        }
    }

}

/// Colour-coded outbound name: direct green, reject red, proxies in the accent colour.
/// An outbound as neutral text on a quiet well; only the dot carries the meaning:
/// green direct, red reject, blue any proxy or group.
struct OutboundTag: View {
    let name: String
    var body: some View {
        let color: Color = name == "REJECT" ? DS.fail : name == "DIRECT" ? DS.ok : DS.accent
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(subscriptionShortLabel(name)).font(DS.caption).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 9).frame(height: 22)
        .wellSurface(DS.well, in: Capsule())
        .help(subscriptionNodeLabel(name))
    }
}

/// Compact destination and transfer summary beneath an application section.
struct RequestRow: View {
    let connection: Connection
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                RequestDestinationIcon(outbound: connection.outbound)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(connection.target).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                            .help(connection.target)
                        Spacer(minLength: 4)
                        OutboundTag(name: connection.outbound)
                    }
                    HStack(spacing: 8) {
                        Text(connection.proto.uppercased())
                            .font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        // Fixed, right-aligned columns: figures line up row after row.
                        ForEach(connection.byteCounts, id: \.0) { label, bytes in
                            Text("\(label.prefix(1)) \(bytes)").font(DS.caption.monospacedDigit())
                                .foregroundStyle(DS.ink2).lineLimit(1)
                                .frame(width: 72, alignment: .trailing)
                        }
                        Text(connection.time).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                            .lineLimit(1).frame(width: 58, alignment: .trailing)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
                    .fill(selected ? DS.accentWash : hovering ? DS.well : .clear)
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.accent.opacity(0.3), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { hovering = $0 }
    }
}

/// A network destination; colour follows the outbound, without IP-derived initials.
struct RequestDestinationIcon: View {
    var outbound = "DIRECT"
    var body: some View {
        let tone: Color? = outbound == "REJECT" ? .red : outbound == "DIRECT" ? nil : DS.accent
        Image(systemName: "network")
            .font(DS.labelStrong)
            .foregroundStyle(tone ?? DS.ink2)
            .frame(width: 28, height: 28)
            .background((tone ?? .primary).opacity(tone == nil ? 0.07 : 0.12), in: RoundedRectangle(cornerRadius: 8.4, style: .continuous))
            .accessibilityLabel("网络目标")
    }
}


extension View {

    /// Reports whether a scroll view is scrolled to (within a few points of) its end (macOS 15+).
    @ViewBuilder func onScrollAtBottomChange(_ action: @escaping (Bool) -> Void) -> some View {
        if #available(macOS 15, *) {
            onScrollGeometryChange(for: Bool.self) { g in
                g.contentSize.height > g.containerSize.height
                    && g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 8
            } action: { _, bottom in action(bottom) }
        } else { self }
    }
}

extension View {
    /// A pop-up or button that fills its row. On macOS 26 system controls keep their intrinsic
    /// width inside a wider frame, so they are asked to size flexibly.
    @ViewBuilder func flexibleWidth() -> some View {
        if #available(macOS 26, *) { buttonSizing(.flexible).frame(maxWidth: .infinity) } else { frame(maxWidth: .infinity) }
    }

    /// A page-level alert: the content on the one alert surface (error, warning or info tone).
    func alertCard(tone: Color) -> some View {
        padding(.vertical, 12).padding(.leading, 16).padding(.trailing, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(AlertSurface(tone: tone))
    }
}





struct RequestDetail: View {
    let connection: Connection?
    var body: some View {
        if let c = connection {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        RequestDestinationIcon(outbound: c.outbound)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.target).font(DS.heading).lineLimit(2).textSelection(.enabled)
                            Text(c.proto).font(DS.caption).foregroundStyle(DS.ink2)
                        }
                    }
                    detailGroup("路由", [("规则", AnyView(Text(c.rule).textSelection(.enabled))),
                                         ("策略链", AnyView(Text(c.policyChain).textSelection(.enabled))),
                                         ("出站", AnyView(OutboundTag(name: c.outbound)))])
                    if !c.byteCounts.isEmpty {
                        detailGroup("流量", c.byteCounts.map { ($0.0, AnyView(Text($0.1).monospacedDigit())) })
                    }
                    detailGroup("请求", [("时间", AnyView(Text(c.time).monospacedDigit())),
                                         ("进程", AnyView(Text(verbatim: c.process.map(AppNames.display) ?? "—").textSelection(.enabled).help(c.process ?? ""))),
                                         ("来源", AnyView(Text(c.src ?? "—").textSelection(.enabled))),
                                         ("目标", AnyView(Text(c.target).textSelection(.enabled)))])
                }
                .padding(20)
            }.fadeScrollTop()
            .id(c.id)
            .transition(.opacity)
        } else {
            EmptyState(icon: "sidebar.right", title: "未选择请求", detail: "选择左侧的请求查看详情")
        }
    }

    private func detailGroup(_ title: String, _ rows: [(String, AnyView)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(DS.caption).foregroundStyle(DS.ink3)
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.0).font(DS.small).foregroundStyle(DS.ink2)
                        Spacer(minLength: 12)
                        row.1.font(DS.small).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 8)
                    if i < rows.count - 1 { Divider().opacity(0.5) }
                }
            }
            .padding(.horizontal, 12)
            .wellSurface(DS.well, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        }
    }
}

// MARK: rule
