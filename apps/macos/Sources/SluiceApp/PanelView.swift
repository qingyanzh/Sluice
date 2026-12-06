import AppKit
import SwiftUI

/// The panel's six views (docs/design-system.md 3.3): five looks at one live feed and the core's
/// log. The panel is their only home; the main window shows state and configuration.
enum RequestsViewKind: String, CaseIterable, Identifiable {
    case recent, active, dns, clients, traffic, logs
    var id: Self { self }
    var title: String {
        switch self {
        case .recent: "最近"
        case .active: "活动"
        case .dns: "DNS"
        case .clients: "客户端"
        case .traffic: "流量"
        case .logs: "日志"
        }
    }
    /// The view named as a destination (⌘K, menus): what it shows, not the switch's short word.
    var destinationTitle: String {
        switch self {
        case .recent: "最近请求"
        case .active: "活动连接"
        case .dns: "DNS 缓存"
        case .clients: "客户端"
        case .traffic: "流量统计"
        case .logs: "日志"
        }
    }
    /// The name each view watches the live feed under.
    var observer: String { "panel.\(rawValue)" }
    /// The panel remembers its view.
    static let storageKey = "panel.view"
}

/// The panel: one window, six views behind one view switch (3.3). Each view keeps its own
/// filters, sort, columns and selection, so a view once shown stays alive behind the current one
/// and only that one is active (its toolbar items, its live updates).
struct PanelView: View {
    @Environment(Core.self) var core
    @Environment(\.pageActive) private var pageActive
    /// A fixed view (snapshots); nil follows the remembered one.
    let pinned: RequestsViewKind?
    @AppStorage(RequestsViewKind.storageKey) private var stored = RequestsViewKind.recent.rawValue
    @State private var opened: [RequestsViewKind] = []

    init(pinned: RequestsViewKind? = nil) { self.pinned = pinned }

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

    private var current: RequestsViewKind { pinned ?? RequestsViewKind(rawValue: stored) ?? .recent }
    private var selection: Binding<RequestsViewKind> {
        Binding(get: { current }, set: { stored = $0.rawValue })
    }

    var body: some View {
        let current = current
        let shown = opened.contains(current) ? opened : opened + [current]
        VStack(spacing: 0) {
            if #available(macOS 26.1, *) {} else {
                // Before the toolbar items (macOS 26.1): the switch as the panel's first row.
                HStack {
                    GlassSegmented(options: RequestsViewKind.allCases.map { ($0, $0.title, nil) }, selection: selection)
                        .frame(maxWidth: 420)
                    Spacer()
                }.padding(.horizontal, 12).padding(.vertical, 8)
            }
            ZStack(alignment: .top) {
                ForEach(shown) { kind in
                    view(kind)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .opacity(kind == current ? 1 : 0)
                        .allowsHitTesting(kind == current)
                        .accessibilityHidden(kind != current)
                        .environment(\.pageActive, pageActive && kind == current)
                }
            }
            .transaction { $0.animation = nil }
        }
        .onChange(of: current, initial: true) { _, now in
            if !opened.contains(now) { opened.append(now) }
        }
        .onAppear {
            if let asked = core.requestedPanelView { core.requestedPanelView = nil; selection.wrappedValue = asked }
            if core.requestFocus != nil { selection.wrappedValue = .recent }
        }
        .onChange(of: core.requestedPanelView) { _, asked in
            guard let asked else { return }
            core.requestedPanelView = nil
            selection.wrappedValue = asked
        }
        .onChange(of: core.requestFocus) { _, focus in
            if focus != nil { selection.wrappedValue = .recent }
        }
    }

    @ViewBuilder private func view(_ kind: RequestsViewKind) -> some View {
        switch kind {
        case .recent, .active: DashboardRequestsView(active: kind == .active, view: selection)
        case .dns: DNSCacheView(view: selection)
        case .clients: RequestsClientsView(view: selection)
        case .traffic: RequestsTrafficView(view: selection)
        case .logs: LogsView(view: selection)
        }
    }
}

/// The view switch, at the far left of the panel's toolbar on every view (the panel has no title,
/// so it never moves as the views' own items come and go): the system's segmented control by name
/// while it fits, one menu below; two items with their own identifiers (design-system.md 6.1, 9.1).
/// Each view's are its own too: two views' items are in the toolbar together for a moment while
/// they swap.
@available(macOS 26.1, *)
struct RequestsViewChoice: CustomizableToolbarContent {
    let owner: RequestsViewKind
    let selection: Binding<RequestsViewKind>
    let expanded: Bool
    private var help: String { "最近的请求、仍打开的连接、DNS 缓存、按来源的客户端、按策略的流量或内核日志" }
    var body: some CustomizableToolbarContent {
        if expanded {
            ToolbarItem(id: "panel.\(owner.rawValue).view.segments", placement: .navigation) {
                Picker("视图", selection: selection) { choices }
                    .pickerStyle(.segmented)
                    .actionHelp("视图", detail: help)
            }
        } else {
            ToolbarItem(id: "panel.\(owner.rawValue).view.menu", placement: .navigation) {
                Menu {
                    Picker("视图", selection: selection) { choices }.pickerStyle(.inline).labelsHidden()
                } label: {
                    Label(LocalizedStringKey(selection.wrappedValue.title), systemImage: "rectangle.3.group")
                }
                .toolbarMenu()
                .actionHelp("视图", detail: help)
            }
        }
    }
    @ViewBuilder private var choices: some View {
        ForEach(RequestsViewKind.allCases) { Text(LocalizedStringKey($0.title)).tag($0) }
    }
}

/// The panel's toolbar for one view: the view switch at the left, then the view's own items on
/// the right (each with its gap), the notices last. No title: the window is named 面板 for the
/// Window menu and Mission Control, and the switch says which view is shown.
@available(macOS 26.1, *)
struct PanelToolbar<Items: CustomizableToolbarContent>: ViewModifier {
    let owner: RequestsViewKind
    let selection: Binding<RequestsViewKind>
    let expanded: Bool
    let items: Items
    func body(content: Content) -> some View {
        content.modifier(PageToolbar(items: PanelToolbarItems(owner: owner, selection: selection, expanded: expanded, items: items)))
    }
}

@available(macOS 26.1, *)
private struct PanelToolbarItems<Items: CustomizableToolbarContent>: CustomizableToolbarContent {
    let owner: RequestsViewKind
    let selection: Binding<RequestsViewKind>
    let expanded: Bool
    let items: Items
    var body: some CustomizableToolbarContent {
        RequestsViewChoice(owner: owner, selection: selection, expanded: expanded)
        items
    }
}

/// Opens the panel (⌥⌘R): the one panel window, brought to the front if it is open.
extension Core {
    /// Opens the panel on `view` (nil keeps the view it shows).
    func showPanel(_ view: RequestsViewKind? = nil) {
        if let view { requestedPanelView = view }
        // On the next turn: asked from a popover (the notices' 查看日志) or a sheet, raising the
        // panel at once lost to the popover closing, which brought its own window back to the
        // front (seen in the test VM, 2026-12-06).
        DispatchQueue.main.async { AppWindows.showPanel?() }
    }
}

/// The panel window: requests, DNS, clients, traffic and the log (design-system.md 3.3). One of
/// it; it keeps updating after the main window closes, and its jumps (rules, groups, nodes) open
/// the main window.
struct PanelWindow: View {
    static let id = "panel"
    /// A toolbar identifier of its own: toolbars sharing one are kept in step by AppKit.
    static let toolbarID = "panel"
    @Environment(Core.self) private var core
    @State private var pageWidth: CGFloat = .infinity
    @State private var toolbarShowsText = false
    var body: some View {
        PanelView()
            .environment(\.windowToolbarID, PanelWindow.toolbarID)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Backdrop())
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { pageWidth = $0 }
            .environment(\.pageWidth, pageWidth)
            .environment(\.toolbarShowsText, toolbarShowsText)
            .background(ToolbarShowsTextReader(showsText: $toolbarShowsText))
            .background(WindowVisibilityObserver { core.setWindowVisible($0, source: "panel") })
            .onDisappear { core.setWindowVisible(false, source: "panel") }
            .navigationTitle("面板")
            .hidingSystemToolbarTitle()
            .themeRoot()
            .tint(DS.accent)
            .frame(minWidth: 680, minHeight: 480)
    }
}

/// Live connections summed by where they come from (this Mac, devices on the network).
private struct RequestsClientsView: View {
    @Environment(Core.self) private var core
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    let view: Binding<RequestsViewKind>
    @State private var query = ""
    @State private var sortOrder = [KeyPathComparator(\Client.id)]
    @State private var selection: Client.ID?
    struct Client: Identifiable {
        let id: String
        let count: Int
        let up: UInt64
        let down: UInt64
    }
    static let choiceFits = ToolbarFit(iconsOnly: 720, withText: 720)
    static let searchFits = ToolbarFit(iconsOnly: 640, withText: 680)

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let clients = Dictionary(grouping: core.activeConnections, by: { DashboardRequest.clientAddress($0.src) }).map { source, rows in
            Client(id: source, count: rows.count, up: rows.reduce(0) { $0 + $1.up }, down: rows.reduce(0) { $0 + $1.down })
        }.filter { trimmed.isEmpty || $0.id.localizedCaseInsensitiveContains(trimmed) }
        let total = Set(core.activeConnections.map { DashboardRequest.clientAddress($0.src) }).count
        VStack(spacing: 0) {
            if #available(macOS 26.1, *) {
                Color.clear.frame(height: 0)
                    .modifier(PanelToolbar(owner: .clients, selection: view, expanded: Self.choiceFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText), items: toolbarItems))
            } else {
                PaneHeader(title: "客户端", compact: true) {
                    SearchField(prompt: "来源地址", text: $query, width: 200)
                } trailing: {}
            }
            Table(clients.sorted(using: sortOrder), selection: $selection, sortOrder: $sortOrder) {
                TableColumn("来源", value: \.id)
                TableColumn("活动连接", value: \.count) { Text("\($0.count)").monospacedDigit() }
                TableColumn("上传", value: \.up) { Text(formatBytes(Double($0.up))).monospacedDigit() }
                TableColumn("下载", value: \.down) { Text(formatBytes(Double($0.down))).monospacedDigit() }
            }
            .font(DS.body).scrollContentBackground(.hidden).alternatingRowBackgrounds(clients.isEmpty ? .disabled : .enabled)
            .overlay {
                if clients.isEmpty {
                    if total > 0 {
                        EmptyState(icon: "magnifyingglass", title: "没有匹配的客户端", detail: "换个地址，或清除筛选查看全部",
                                   action: ("清除筛选", { query = "" }))
                    } else {
                        EmptyState(icon: "desktopcomputer", title: "没有活动客户端", detail: "建立连接后会按来源地址显示在这里")
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                Text(clients.count == total ? L("\(total) 个来源") : L("显示 \(clients.count) / \(total) 个来源")).monospacedDigit()
            }
            .font(DS.footnote).foregroundStyle(DS.ink2)
            .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
        }
        .onPageVisibility { visible in core.observeActiveConnections(visible, source: RequestsViewKind.clients.observer) }
    }

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageSearch(id: "panel.clients", prompt: "来源地址", text: $query,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }
}

/// Rates and totals by policy since the core started (the traffic view, no toolbar items of its own).
private struct RequestsTrafficView: View {
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    let view: Binding<RequestsViewKind>
    static let choiceFits = ToolbarFit(iconsOnly: 400, withText: 440)
    var body: some View {
        VStack(spacing: 0) {
            if #available(macOS 26.1, *) {
                Color.clear.frame(height: 0)
                    .modifier(PanelToolbar(owner: .traffic, selection: view, expanded: Self.choiceFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText), items: toolbarItems))
            }
            ScrollView { TrafficStatsView().padding(.horizontal, DS.gutter).padding(.vertical, 12) }.scrollBarRoom()
        }
    }

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        // No items of its own: only the switch and the notices.
        ToolbarSpacer(.fixed, placement: .primaryAction)
    }
}

/// The one outbound label, the same on every page (rules, requests, details):
/// a small dot in the route's colour (`Semantic.outbound`: DIRECT teal, REJECT red, proxies
/// sapphire) and the short name in regular 13 pt ink. Never bold: the name is a value in the
/// row, not its title. In a selected row both turn white.
struct OutboundTag: View {
    let name: String
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        let selected = prominence == .increased
        HStack(spacing: 8) {
            Circle().fill(selected ? Color.white : Semantic.outbound(name).opacity(0.85))
                .frame(width: 6, height: 6)
            // Node and group names are not cut in the middle (design-system.md 6.7); a column too
            // narrow for them hides first.
            Text(subscriptionShortLabel(name)).font(DS.body)
                .foregroundStyle(selected ? .white : DS.ink)
                .lineLimit(1).truncationMode(.tail)
        }
        .appHelp(subscriptionNodeLabel(name))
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
        padding(.vertical, 12).padding(.leading, 12).padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(AlertSurface(tone: tone))
    }
}
