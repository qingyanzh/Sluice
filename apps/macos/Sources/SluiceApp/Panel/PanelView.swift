import SluiceMenuKit
import AppKit
import SwiftUI

/// The panel's six views: five looks at one live feed and the core's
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

/// The panel: one window, six views behind one view switch. Each view keeps its own
/// filters, sort, columns and selection, so a view once shown stays alive behind the current one
/// and only that one is active (its toolbar items, its live updates).
struct PanelView: View {
    @Environment(Core.self) var core
    @Environment(\.pageActive) private var pageActive
    /// A fixed view (snapshots); nil follows the remembered one.
    let pinned: RequestsViewKind?
    /// The view on screen, kept in memory while the panel is open and stored when it closes
    /// (`remember`). Not `@AppStorage`: a write to the app's store re-evaluates every view that
    /// reads any `@AppStorage` (the log view's wrapping, the privacy choice, the tables' columns),
    /// kept views behind the current one included, past the live gate that keeps them still: each
    /// switch recomputed the hidden log view's 2,000 lines and every request table.
    @State private var chosen: RequestsViewKind?
    @State private var opened: [RequestsViewKind] = []
    /// The panel's inspector column: the request views fill it with the selected request.
    /// One inspector per view, kept while the view is hidden: the window's column shows the
    /// current view's at once. With one shared inspector a request view gave it up when hidden and
    /// took it back only after rebuilding its rows, so returning to 最近 showed the table without
    /// its inspector for about two seconds and relaid it out three times.
    @State private var inspectors = Dictionary(uniqueKeysWithValues: RequestsViewKind.allCases.map { ($0, WindowInspector()) })
    /// The window's column, always this one object, showing the current view's inspector. Bound
    /// to the per-view objects directly, the column wrote its own hiding back into the view it was
    /// leaving and turned that view's inspector off for good.
    @State private var column = WindowInspector()
    /// The sidebar: the sources of 最近 and 活动, folded on the other views; people fold it with
    /// its switch (⌃⌘S), remembered.
    @State private var sidebar = SidebarState()
    @State private var sources = PanelSourcesSlot()
    /// The view on screen's toolbar items and what they do (`PanelToolbarItems`).
    @State private var commands = PanelCommands()
    @AppStorage("panel.sidebarFolded") private var sidebarFolded = false
    /// The search at the top of the sidebar: the view on screen's (`PageSearch`).
    @State private var search = WindowSearch()
    /// The width beside the inspector: the views fit their toolbar items to it, as the main
    /// window's pages do.
    @State private var contentWidth: CGFloat = .infinity

    init(pinned: RequestsViewKind? = nil) { self.pinned = pinned }

    /// Which outbounds to show.
    enum OutboundKind: Hashable { case all, proxy, direct, reject
        func admits(_ outbound: String) -> Bool {
            switch self {
            case .all: true
            case .proxy: !Outbound.isBuiltIn(outbound)
            case .direct: Outbound.isDirect(outbound)
            case .reject: Outbound.isReject(outbound)
            }
        }
    }

    private var current: RequestsViewKind {
        pinned ?? chosen ?? core.preferences.string(forKey: RequestsViewKind.storageKey).flatMap(RequestsViewKind.init(rawValue:)) ?? .recent
    }
    private var selection: Binding<RequestsViewKind> {
        Binding(get: { current }, set: { chosen = $0 })
    }

    var body: some View {
        let current = current
        let shown = opened.contains(current) ? opened : opened + [current]
        let fit = PanelToolbarFit.fitting(contentWidth, segments: PanelToolbarFit.segmentsWidth, sidebarFolded: sidebar.visibility == .detailOnly,
                                          inspectorHidden: column.owner != nil && !column.isPresented)
        // The system's sidebar column, as the main window's: the request view's apps or hosts
        // (`PanelSourcesColumn`); the six views are the toolbar's segments.
        NavigationSplitView(columnVisibility: $sidebar.visibility) {
            Group {
                if let model = sources.model { PanelSourcesColumn(model: model) } else { Color.clear }
            }
            .themeButtons()
            // Its full width always: squeezed by the table and the inspector it cut 全部请求 and
            // the apps' names.
            .navigationSplitViewColumnWidth(min: DS.sidebarWidth, ideal: DS.sidebarWidth, max: 300)
        } detail: {
            ZStack(alignment: .top) {
                // The views run under the glass sidebar, toolbar and inspector as one view did in
                // this tree: the host fills that whole area and is told the safe area it covers.
                GeometryReader { proxy in
                    ForEach(shown) { kind in
                        // Each view in its own AppKit host, hidden by AppKit (`PanelKeptHost`).
                        PanelKeptHost(kind: kind, shown: kind == current, safeArea: proxy.safeAreaInsets)
                            .environment(\.windowInspector, inspectors[kind])
                            // Inside the host as well: the views and their bar read it. Each view
                            // reads only its own, so a hidden view keeps no bell in the toolbar
                            // (`WindowTourTests`).
                            .environment(\.pageActive, pageActive && kind == current)
                    }
                    .ignoresSafeArea()
                }
            }
            .transaction { $0.animation = nil }
            .toolbar(removing: .title)
            .toolbar {
                // The views at the top, as Activity Monitor's; ⌘1–⌘6 while the panel is in front.
                // The segments name the view; a title beside them only took the room the view's
                // own items need. At the leading edge: centred, they moved sideways whenever the
                // trailing items hid or showed on a switch, under the pointer that chose them.
                ToolbarItem(placement: .navigation) {
                    let views = Picker(L("视图"), selection: selection) {
                        ForEach(RequestsViewKind.allCases) { kind in Text(L(kind.title)).tag(kind) }
                    }
                    Group {
                        if fit == .viewsMenu { views.pickerStyle(.menu) } else { views.pickerStyle(.segmented) }
                    }
                    .labelsHidden().fixedSize()
                    .help(L(current.destinationTitle))
                }
                // One set of items for every view, never rebuilt on a switch (`PanelCommands`).
                // The view's items at the trailing end, the segments staying at the leading one.
                ToolbarSpacer(.flexible, placement: .primaryAction)
                ToolbarItem(id: "panel.notices", placement: .primaryAction) {
                    NoticeStrip(events: core.events, toolbarButton: true).modifier(BandControls())
                }
                PanelToolbarItems(commands: commands, search: search, fit: fit)
                ToolbarItem(id: "panel.inspector", placement: .primaryAction) {
                    InspectorSwitchButton(inspector: column)
                }
                .hidden(column.owner == nil || column.isPresented)
            }
            .themeButtons()
            // The tables keep their own minimum (`DashboardRequestsView`).
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.pageWidth, contentWidth)
            .followsPageWidth($contentWidth)
        }
        // The split view's own buttons are the system's (see `MainView`).
        .buttonStyle(.automatic)
        // The sidebar's one width, set again whenever it may have come back (SwiftUI leaves it at
        // AppKit's 140 pt minimum: 全部请求 and the apps' names were cut).
        .background(SplitColumnsKeepWindow(generation: AnyHashable("\(current.rawValue)/\(sources.model != nil)/\(sidebar.visibility == .detailOnly)")))
        .modifier(WindowInspectorColumn(inspector: column, idealWidth: DS.panelInspectorWidth))
        .environment(\.windowSidebar, sidebar)
        .environment(\.windowSearch, search)
        .environment(\.panelSources, sources)
        .environment(\.panelCommands, commands)
        // Every view lists its sources there (apps, record types, log kinds, clients), so the
        // column stays: folding it on four of the six views moved the table and the toolbar's
        // segments sideways on each switch. People fold it with its switch.
        .onAppear { if sidebarFolded, sidebar.visibility != .detailOnly { sidebar.visibility = .detailOnly } }
        .onChange(of: sidebar.visibility) { _, shown in sidebarFolded = shown == .detailOnly }
        .onChange(of: InspectorMirror(view: current, owner: inspectors[current]?.owner,
                                      presented: inspectors[current]?.isPresented ?? false), initial: true) {
            Self.mirror(inspectors[current], into: column)
        }
        // ⌘K is the main window's palette (an entry to the panel's views too): from here it
        // brings the main window forward with the palette open (nothing happened).
        .focusedSceneValue(\.windowCommands, windowCommands)
        .onChange(of: current, initial: true) { _, now in
            PerformanceProbe.pageAppeared("panel.\(now.rawValue)")
            if !opened.contains(now) { opened.append(now) }
            Sidebar.handKeyboardOnAfterClick()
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
        // The view is stored once, as the panel closes or the app quits, not on each switch.
        .onDisappear { remember() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in remember() }
    }

    private var windowCommands: CommandSet {
        var set = CommandSet.one(.commandPalette) {
            core.requestedPalette = true
            AppWindows.showPane?(nil)
        }
        for view in RequestsViewKind.allCases { set.set(.panelView(view)) { selection.wrappedValue = view } }
        return set
    }

    private struct InspectorMirror: Equatable {
        let view: RequestsViewKind
        let owner: String?
        let presented: Bool
    }

    /// The window's column takes the current view's: its content, whether people keep it open, and
    /// their choice back to that view when they toggle it. A view without one leaves it empty.
    /// Stores the view on screen for the next time the panel opens.
    private func remember() {
        guard pinned == nil, let chosen, core.preferences.string(forKey: RequestsViewKind.storageKey) != chosen.rawValue else { return }
        core.preferences.set(chosen.rawValue, forKey: RequestsViewKind.storageKey)
    }

    private static func mirror(_ source: WindowInspector?, into column: WindowInspector) {
        guard let source, let owner = source.owner, let content = source.content else {
            if let shown = column.owner { column.detach(shown) }
            return
        }
        if column.owner != owner {
            column.attach(owner, shown: source.isPresented, help: source.help) { [weak source] in source?.set($0) }
            column.show(owner, content)
        } else if column.isPresented != source.isPresented {
            column.isPresented = source.isPresented
        }
    }

}

/// Opens the panel (⌥⌘R): the one panel window, brought to the front if it is open.
extension Core {
    /// Opens the panel on `view` (nil keeps the view it shows).
    func showPanel(_ view: RequestsViewKind? = nil) {
        if let view { requestedPanelView = view }
        // On the next turn: asked from a popover (the notices' 查看日志) or a sheet, raising the
        // panel at once lost to the popover closing, which brought its own window back to the
        // front (seen in the test VM).
        DispatchQueue.main.async { AppWindows.showPanel?() }
    }
}

/// The panel window: requests, DNS, clients, traffic and the log. One of
/// it; it keeps updating after the main window closes, and its jumps (rules, groups, nodes) open
/// the main window.
struct PanelWindow: View {
    static let id = "panel"
    /// A toolbar identifier of its own: toolbars sharing one are kept in step by AppKit.
    static let toolbarID = "panel"
    @Environment(Core.self) private var core
    @State private var pageWidth: CGFloat = .infinity
    var body: some View {
        PanelView()
            .environment(\.windowToolbarID, PanelWindow.toolbarID)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Backdrop())
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { pageWidth = $0 }
            .environment(\.pageWidth, pageWidth)
            .background(WindowVisibilityObserver { core.setWindowVisible($0, source: "panel") })
            .onDisappear { core.setWindowVisible(false, source: "panel") }
            .themeRoot()
            .tint(DS.accent)
            // The window's minimum is the panel's own, 680 × 480, never what its content reports:
            // the inspector's system split view (`WindowInspectorColumn`) at times keeps a split
            // it had (panes [680, 52] in a 680 pt split view, or the width it had before the
            // window narrowed) and reports it as its minimum, so the panel could not be narrowed
            // (`DashboardTests`, about half the runs on CI). Given the window's size, the
            // split view lays its panes out again.
            .modifier(PanelMinimumSize(width: 880, height: 480))
    }
}

/// Reports a fixed minimum for its content and gives the content whatever room it is given: a
/// frame's `minWidth` only raises a minimum, it cannot lower one the content reports.
struct PanelMinimumSize: ViewModifier {
    let width: CGFloat
    let height: CGFloat
    func body(content: Content) -> some View {
        FixedMinimumLayout(width: width, height: height) { content }
    }
}

private struct FixedMinimumLayout: Layout {
    let width: CGFloat
    let height: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: max(width, proposal.width ?? width), height: max(height, proposal.height ?? height))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
        }
    }
}

/// One of the panel's kept views, compared by its kind alone. The panel's body is evaluated again
/// on every switch (the view chosen, the window's inspector and sidebar taking the new view's), and
/// each evaluation used to construct all six views anew: a request view's init makes its column
/// storage (`@AppStorage` with the view's own key), never equal to the last, so SwiftUI could
/// skip none of them and every switch recomputed every kept view's rows, sort and table several
/// times (`WindowTourTests.testPanelSwitchTimes`). Equal kinds here stop that at this view.
private struct PanelKeptView: View, Equatable {
    let kind: RequestsViewKind
    nonisolated static func == (a: Self, b: Self) -> Bool { a.kind == b.kind }
    var body: some View {
        switch kind {
        case .recent, .active: DashboardRequestsView(active: kind == .active)
        case .dns: DNSCacheView()
        case .clients: RequestsClientsView()
        case .traffic: AppTrafficView()
        case .logs: LogsView()
        }
    }
}

/// A kept view in an AppKit host of its own, which AppKit hides while another view shows.
///
/// Why not SwiftUI's own hiding: every way to put one of six kept views in front of the others
/// inside one SwiftUI tree (opacity, an offset off the page, z-order) changes the display list
/// around the views' AppKit tables, and SwiftUI then takes each table out of the window and puts
/// it back (`-[NSTableView _setWindow:]` for the view leaving and the view arriving), or, moved
/// off the page, retiles it as the scroll view's titlebar insets change. With 2,000 requests and
/// a live feed that was most of a switch (`WindowTourTests.testPanelSwitchTimes`).
/// `isHidden` leaves the tables where they are: the SwiftUI tree here never changes on a switch.
///
/// The host is a separate SwiftUI tree, so this view's whole environment is handed in (the core,
/// the app's store, the view's inspector, `pageActive`, the panel's slots, the theme); focused
/// values still reach the main menu (`testTheRequestMenuSeesTheSelectedRequest`).
private struct PanelKeptHost: NSViewRepresentable {
    let kind: RequestsViewKind
    let shown: Bool
    /// The safe area the panel's tree gives its content (the toolbar, the glass sidebar and
    /// inspector over it): the host fills the area beneath them and its content keeps clear of
    /// them, as when the views were in the panel's tree (their tables' insets and widths).
    let safeArea: EdgeInsets

    private func root(_ environment: EnvironmentValues) -> AnyView {
        AnyView(PanelKeptView(kind: kind).equatable().environment(\.self, environment))
    }
    func makeNSView(context: Context) -> KeptPageView {
        let page = KeptPageView()
        page.safeArea = safeArea
        page.root = root(context.environment)
        page.isHidden = !shown
        return page
    }
    func updateNSView(_ page: KeptPageView, context: Context) {
        page.safeArea = safeArea
        page.applySafeArea()
        page.root = root(context.environment)
        if page.isHidden == shown { page.isHidden = !shown }
    }

    /// Builds the view's host at its first real size: built at zero, a table laid out its
    /// columns for no width and kept them (the traffic view's columns ran past the page).
    final class KeptPageView: NSView {
        private var host: NSHostingView<AnyView>?
        var root: AnyView? {
            didSet { if let root, let host { host.rootView = root } }
        }
        var safeArea = EdgeInsets() {
            didSet { if safeArea != oldValue { applySafeArea() } }
        }
        /// The panel's safe area, less what AppKit already gives this view where the host sits
        /// (the titlebar; the glass inspector once AppKit has laid it out). Measured on this view,
        /// which carries none of the host's additions, and again on every layout: read once, an
        /// inset AppKit added later was counted twice and the 最近 view lost the inspector's width.
        func applySafeArea() {
            guard let host else { return }
            let base = safeAreaInsets, added = host.additionalSafeAreaInsets
            let rtl = userInterfaceLayoutDirection == .rightToLeft
            let next = NSEdgeInsets(top: max(0, safeArea.top - base.top),
                                    left: max(0, (rtl ? safeArea.trailing : safeArea.leading) - base.left),
                                    bottom: max(0, safeArea.bottom - base.bottom),
                                    right: max(0, (rtl ? safeArea.leading : safeArea.trailing) - base.right))
            if !NSEdgeInsetsEqual(next, added) { host.additionalSafeAreaInsets = next }
        }
        override func layout() {
            super.layout()
            applySafeArea()
            guard host == nil, bounds.width > 0, bounds.height > 0, let root else { return }
            let host = NSHostingView(rootView: root)
            // The panel sizes it; its content never sizes the panel.
            host.sizingOptions = []
            host.frame = bounds
            host.autoresizingMask = [.width, .height]
            addSubview(host)
            self.host = host
            applySafeArea()
        }
    }
}

/// Live connections summed by where they come from (this Mac, devices on the network).
private struct RequestsClientsView: View {
    @Environment(Core.self) private var core
    @State private var query = ""
    @State private var sortKey = "source"
    @State private var selection: Set<Client.ID> = []
    @State private var inspected = PanelSelection<String>()
    /// 本机 or 局域网设备, chosen in the panel's sidebar; nil lists every source.
    @State private var place: String?
    @State private var placeList = RequestSources()
    static func isLocal(_ address: String) -> Bool { ["127.0.0.1", "::1", "—", "localhost"].contains(address) }
    struct Client: Identifiable {
        let id: String
        let count: Int
        let up: UInt64
        let down: UInt64
    }
    /// The columns people chose from the header menu.
    @StoredData("panel.clients.columns") private var savedColumns
    // The address takes the room; the figures keep a reading's width at the trailing edge, as
    // Activity Monitor's (four equal columns left wide gaps).
    private static let columns: [CardColumn<Client>] = [
        CardColumn("source", "来源", width: 160, min: 140, fills: true, sorts: true) { client in
            Text(verbatim: client.id).monospacedDigit().foregroundStyle(DS.ink).lineLimit(1).appHelp(client.id)
        },
        CardColumn("connections", "活动连接", width: 96, min: 76, max: 140, trailing: true, hide: 1, sorts: true, largestFirst: true) { figure("\($0.count)") },
        CardColumn("up", "上传", width: 96, min: 72, max: 160, trailing: true, hide: 2, sorts: true, largestFirst: true) { figure(DisplayFormat.bytes(unsigned: $0.up)) },
        CardColumn("down", "下载", width: 96, min: 72, max: 160, trailing: true, hide: 3, sorts: true, largestFirst: true) { figure(DisplayFormat.bytes(unsigned: $0.down)) },
    ]
    private static func figure(_ text: String) -> some View { Text(verbatim: text).monospacedDigit().foregroundStyle(DS.ink2).lineLimit(1) }
    /// By a column; sources that tie stay in the order of their addresses, so a row never moves
    /// without its figure having changed.
    private static func sorted(_ clients: [Client], by key: String) -> [Client] {
        let order: SortOrder = key.hasSuffix("-desc") ? .reverse : .forward
        let name = KeyPathComparator(\Client.id, comparator: .localizedStandard)
        switch key.replacingOccurrences(of: "-desc", with: "") {
        case "connections": return clients.sorted(using: [KeyPathComparator(\.count, order: order), name])
        case "up": return clients.sorted(using: [KeyPathComparator(\.up, order: order), name])
        case "down": return clients.sorted(using: [KeyPathComparator(\.down, order: order), name])
        default: return clients.sorted(using: KeyPathComparator(\Client.id, comparator: .localizedStandard, order: order))
        }
    }

    var body: some View {
        LiveScope(core.live) { liveBody } 
    }
    @ViewBuilder private var liveBody: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let clients = Dictionary(grouping: core.activeConnections, by: { DashboardRequest.clientAddress($0.src) }).map { source, rows in
            Client(id: source, count: rows.count, up: rows.reduce(0) { $0 + $1.up }, down: rows.reduce(0) { $0 + $1.down })
        }.filter { trimmed.isEmpty || $0.id.localizedCaseInsensitiveContains(trimmed) }
            .filter { place == nil || (place == "local") == Self.isLocal($0.id) }
        let total = Set(core.activeConnections.map { DashboardRequest.clientAddress($0.src) }).count
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "panel.clients", prompt: "来源地址", text: $query))
            CardTable(name: "clients", rows: Self.sorted(clients, by: sortKey), columns: Self.columns, selection: $selection, savedColumns: $savedColumns,
                      rowHeight: DS.panelRowHeight, sortKey: $sortKey,
                      typeSelect: \.id,
                      menu: { ids in ids.isEmpty ? nil : ([.command(.copyLocation)], .one(.copyLocation) { copyText(ids.sorted().joined(separator: "\n")) }) },
                      copy: { selection.sorted().joined(separator: "\n") })
            .overlay {
                if clients.isEmpty {
                    if total > 0 {
                        EmptyState.noMatch("无匹配的客户端", detail: "尝试其他地址，或清除筛选查看全部") { query = ""; place = nil }
                    } else if core.state != .running {
                        EmptyState.notRunning(core, detail: "Sluice 运行后，连接将按来源地址显示在此处")
                    } else {
                        EmptyState(icon: "desktopcomputer", title: "暂无活动客户端", detail: "连接将按来源地址显示在此处")
                    }
                }
            }
            PanelStatusLine {
                Text(L("按打开的连接统计"))
            } trailing: {
                Text(clients.count == total ? L("\(total) 个来源") : L("显示 \(clients.count) / \(total) 个来源"))
            }
        }
        .panelSources(.clients, model: placeList, state: placesState) { place = $0 }
        .panelInspector(.clients, help: "在右侧显示选中来源的连接与应用", shownKey: "panel.clients.inspector") {
            ClientInspectorPane(model: inspected)
        }
        .onChange(of: selection, initial: true) { _, ids in inspected.row = ids.count == 1 ? ids.first : nil }
        .onPageVisibility { visible in core.observeActiveConnections(visible, source: RequestsViewKind.clients.observer) }
    }

    /// The sidebar's list: this Mac and the devices on the network, with their connections.
    private var placesState: RequestSources.State {
        let local = core.activeConnections.filter { Self.isLocal(DashboardRequest.clientAddress($0.src)) }.count
        let lan = core.activeConnections.count - local
        return RequestSources.State(entries: [
            RequestSources.Entry(id: "local", title: L("这台 Mac"), process: nil, count: local, failing: false, symbol: "laptopcomputer"),
            RequestSources.Entry(id: "lan", title: L("局域网设备"), process: nil, count: lan, failing: false, symbol: "desktopcomputer"),
        ], total: core.activeConnections.count, selected: place, allTitle: L("全部来源"), groups: false)
    }
}

/// The one outbound label, the same on every page (rules, requests, details): the policy action's
/// short name in body ink, no colour and no symbol. Never bold: the
/// name is a value in the row, not its title. A selected row gives it the system's selected colour.
/// DIRECT and REJECT read as people say them (`Outbound.title`: 直连, 拒绝), the keyword in the help.
struct OutboundTag: View {
    let name: String
    var body: some View {
        // Node and group names are not cut in the middle; a column too
        // narrow for them hides first.
        Text(Outbound.title(name)).font(DS.body)
            .cellForeground(DS.ink)
            .lineLimit(1).truncationMode(.tail)
            .appHelp(subscriptionNodeLabel(name))
    }
}

extension View {
    /// A pop-up or button that fills its row. On macOS 26 system controls keep their intrinsic
    /// width inside a wider frame, so they are asked to size flexibly.
    @ViewBuilder func flexibleWidth() -> some View {
        buttonSizing(.flexible).frame(maxWidth: .infinity)
    }

}
