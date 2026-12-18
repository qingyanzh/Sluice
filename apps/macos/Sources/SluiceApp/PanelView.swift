import SluiceMenuKit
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
    /// The window's width (`PanelWindow`), which no view's inspector changes.
    @Environment(\.pageWidth) private var windowWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// Six segments while the busiest view (最近, its items beside a 300 pt inspector) keeps them.
    static let viewsFit = ToolbarFit(iconsOnly: 1000, withText: 1120)
    /// A fixed view (snapshots); nil follows the remembered one.
    let pinned: RequestsViewKind?
    @AppStorage(RequestsViewKind.storageKey) private var stored = RequestsViewKind.recent.rawValue
    @State private var opened: [RequestsViewKind] = []
    /// The panel's inspector column: the request views fill it with the selected request.
    /// One inspector per view, kept while the view is hidden: the window's column shows the
    /// current view's at once. With one shared inspector a request view gave it up when hidden and
    /// took it back only after rebuilding its rows, so returning to 最近 showed the table without
    /// its inspector for about two seconds and relaid it out three times (VM 12-16).
    @State private var inspectors = Dictionary(uniqueKeysWithValues: RequestsViewKind.allCases.map { ($0, WindowInspector()) })
    /// The window's column, always this one object, showing the current view's inspector. Bound
    /// to the per-view objects directly, the column wrote its own hiding back into the view it was
    /// leaving and turned that view's inspector off for good (VM 12-16).
    @State private var column = WindowInspector()
    /// The sidebar column the same way: each view's own (最近 and 活动 fill theirs with the app or
    /// host list, `PanelSidebar.swift`), the window's column showing the current view's.
    @State private var sidebars = Dictionary(uniqueKeysWithValues: RequestsViewKind.allCases.map { ($0, WindowInspector()) })
    @State private var sidebarColumn = WindowInspector()
    @State private var window = WindowHandle()
    /// What the system's split view shows. Its own state, never a computed binding: the split view
    /// kept the binding it was first given and wrote back through it with the values of that
    /// moment (the window's width still unknown), so people's choice was overwritten and a narrow
    /// window was never widened (VM 12-17). `wantedSidebar` is what it should show.
    @State private var sidebarShown = NavigationSplitViewVisibility.detailOnly
    /// The values the app itself gave the split view and has not seen arrive yet, so their arrival
    /// is not taken for people's choice (taken for theirs, folding it while the window widened
    /// turned their choice off; two writes in one update came back one by one, VM 12-17).
    @State private var sidebarWritten: [NavigationSplitViewVisibility] = []
    /// The width of the window's content, inspector included, measured here: whether the sidebar
    /// fits is this view's to know, not a value its host has to pass down (the snapshots render it
    /// without one).
    @State private var panelWidth: CGFloat = 0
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

    private var current: RequestsViewKind { pinned ?? RequestsViewKind(rawValue: stored) ?? .recent }
    private var selection: Binding<RequestsViewKind> {
        Binding(get: { current }, set: { stored = $0.rawValue })
    }

    var body: some View {
        let current = current
        let shown = opened.contains(current) ? opened : opened + [current]
        // The system's sidebar column, as the main window's (3.3): its glass, full height under the
        // window buttons, folded by the system's switch, which only a view with a list shows.
        NavigationSplitView(columnVisibility: $sidebarShown) {
            Group {
                if let content = sidebarColumn.content { content } else { Color.clear }
            }
            .navigationSplitViewColumnWidth(min: DS.sidebarMinWidth, ideal: DS.sidebarWidth, max: 320)
            // On the sidebar's own content, where the split view reads it (on the split view the
            // switch stayed over 日志, which has no sidebar; VM 12-17).
            .modifier(SidebarSwitch(visibility: $sidebarShown, inSidebar: true, available: sidebarColumn.owner != nil))
        } detail: {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                ForEach(shown) { kind in
                    view(kind)
                        .environment(\.windowInspector, inspectors[kind])
                        .environment(\.panelSidebar, sidebars[kind])
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .opacity(kind == current ? 1 : 0)
                        .allowsHitTesting(kind == current)
                        .accessibilityHidden(kind != current)
                        .environment(\.pageActive, pageActive && kind == current)
                }
            }
            .transaction { $0.animation = nil }
        }
        // The tables keep their own minimum (`DashboardRequestsView`); the panel's 680 pt holds
        // them beside the inspector.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .environment(\.pageWidth, contentWidth)
        // The view switch takes one form at a given window width in every view: each view used to
        // decide by its own width beside its own inspector, so at one width 最近 showed a menu and
        // DNS six segments, and the controls jumped on switching (VM 12-15).
        .environment(\.panelViewsExpanded, Self.viewsFit.fits(pageWidth: windowWidth, showsText: toolbarShowsText))
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { contentWidth = $0 }
        .modifier(SidebarSwitch(visibility: $sidebarShown, inSidebar: false, available: sidebarColumn.owner != nil))
        }
        .background(WindowHandleReader(handle: window))
        .themeButtons()
        .modifier(WindowInspectorColumn(inspector: column))
        // Outside the inspector column: the whole width the sidebar, table and inspector share.
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { panelWidth = $0 }
        .onChange(of: InspectorMirror(view: current, owner: inspectors[current]?.owner,
                                      presented: inspectors[current]?.isPresented ?? false), initial: true) {
            Self.mirror(inspectors[current], into: column)
        }
        .onChange(of: InspectorMirror(view: current, owner: sidebars[current]?.owner,
                                      presented: sidebars[current]?.isPresented ?? false), initial: true) {
            Self.mirror(sidebars[current], into: sidebarColumn)
        }
        // The app decides; the split view follows. A change from the split view that differs from
        // what the app wants is people's (the sidebar switch, ⌃⌘S): theirs to keep.
        .onChange(of: wantedSidebar, initial: true) { _, wanted in
            if sidebarShown != wanted { writeSidebar(wanted) }
        }
        .onChange(of: sidebarShown) { _, shown in
            if let mine = sidebarWritten.firstIndex(of: shown) {
                sidebarWritten.remove(at: mine)
                return
            }
            let wanted = wantedSidebar
            guard shown != wanted, sidebarColumn.owner != nil else {
                if sidebarColumn.owner == nil, shown != .detailOnly { writeSidebar(.detailOnly) }
                return
            }
            let show = shown != .detailOnly
            sidebarColumn.set(show)
            // Asked for where it does not fit: the window widens in the same pass, so the columns
            // are laid out once, in the wider window (VM 12-17: folding it back meanwhile fought the
            // split view's own opening, and the screen kept the squeezed columns until an event).
            if show { widenForSidebar() }
        }
        // ⌘K is the main window's palette (3.3: an entry to the panel's views too): from here it
        // brings the main window forward with the palette open (VM 12-12: nothing happened).
        .focusedSceneValue(\.windowCommands, CommandSet.one(.commandPalette) {
            core.requestedPalette = true
            AppWindows.showPane?(nil)
        })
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

    private struct InspectorMirror: Equatable {
        let view: RequestsViewKind
        let owner: String?
        let presented: Bool
    }

    /// The sidebar shows while the view has one, people keep it open and the window has room
    /// (`PanelSidebarRoom`): narrower, it folds by itself and their choice stays.
    private var wantedSidebar: NavigationSplitViewVisibility {
        sidebarColumn.owner != nil && sidebarColumn.isPresented
            && PanelSidebarRoom.fits(windowWidth: panelWidth, inspector: column.owner != nil && column.isPresented) ? .all : .detailOnly
    }

    /// Opened by people in a window too narrow for it, the window widens to fit the sidebar, as the
    /// system's sidebars do.
    /// The app's own change to the split view, told apart from people's when it arrives.
    private func writeSidebar(_ visibility: NavigationSplitViewVisibility) {
        guard sidebarShown != visibility else { return }
        sidebarWritten.append(visibility)
        sidebarShown = visibility
    }

    private func widenForSidebar() {
        let inspector = column.owner != nil && column.isPresented
        guard let window = window.window else { return }
        let width = window.contentLayoutRect.width
        guard !PanelSidebarRoom.fits(windowWidth: width, inspector: inspector) else { return }
        let frame = PanelSidebarRoom.widened(window.frame, windowWidth: width, inspector: inspector, screen: window.screen?.visibleFrame)
        // Known (VM 12-17): asked with ⌃⌘S the screen shows the wider window only at the next event.
        // Tried without effect: deferring (next turn, default run-loop mode, after the sidebar's
        // animation), drawing and flushing at once, posting an event. A click shows it at once.
        window.setFrame(frame, display: true)
    }

    /// The window's column takes the current view's: its content, whether people keep it open, and
    /// their choice back to that view when they toggle it. A view without one leaves it empty.
    private static func mirror(_ source: WindowInspector?, into column: WindowInspector) {
        guard let source, let owner = source.owner, let content = source.content else {
            if let shown = column.owner { column.detach(shown) }
            return
        }
        if column.owner != owner {
            if let shown = column.owner { column.detach(shown) }
            column.attach(owner, shown: source.isPresented, help: source.help) { [weak source] in source?.set($0) }
            column.show(owner, content)
        } else if column.isPresented != source.isPresented {
            column.isPresented = source.isPresented
        }
    }

    @ViewBuilder private func view(_ kind: RequestsViewKind) -> some View {
        switch kind {
        case .recent, .active: DashboardRequestsView(active: kind == .active, view: selection)
        case .dns: DNSCacheView(view: selection)
        case .clients: RequestsClientsView(view: selection)
        case .traffic: AppTrafficView(view: selection)
        case .logs: LogsView(view: selection)
        }
    }
}

/// The view switch, at the far left of the panel's toolbar on every view (the panel has no title,
/// so it never moves as the views' own items come and go): the system's segmented control by name
/// while it fits, one menu below; two items with their own identifiers (design-system.md 6.1, 9.1).
/// Each view's are its own too: two views' items are in the toolbar together for a moment while
/// they swap.
struct RequestsViewChoice: CustomizableToolbarContent {
    let owner: RequestsViewKind
    let selection: Binding<RequestsViewKind>
    let expanded: Bool
    private var help: String { "最近的请求、仍打开的连接、DNS 缓存、按来源的客户端、按应用的流量或内核日志" }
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
                    // The view's name, not an icon: folded, the switch still says where one is
                    // (VM 12-15: an icon-only menu at the narrow width).
                    Text(LocalizedStringKey(selection.wrappedValue.title))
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
struct PanelToolbar<Items: CustomizableToolbarContent>: ViewModifier {
    let owner: RequestsViewKind
    let selection: Binding<RequestsViewKind>
    let expanded: Bool
    let items: Items
    /// The panel decides the switch's form once, for every view (`PanelView.viewsFit`).
    @Environment(\.panelViewsExpanded) private var panelExpanded
    func body(content: Content) -> some View {
        content.modifier(PageToolbar(items: PanelToolbarItems(owner: owner, selection: selection, expanded: panelExpanded ?? expanded, items: items)))
    }
}

private struct PanelViewsExpandedKey: EnvironmentKey { static let defaultValue: Bool? = nil }
extension EnvironmentValues {
    /// The panel's view switch as segments (true) or one menu, the same in every view; nil outside
    /// the panel (a view then decides by its own width).
    var panelViewsExpanded: Bool? {
        get { self[PanelViewsExpandedKey.self] }
        set { self[PanelViewsExpandedKey.self] = newValue }
    }
}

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
            // The window's minimum is the panel's own, 680 × 480, never what its content reports:
            // the inspector's system split view (`WindowInspectorColumn`) at times keeps a split
            // it had (panes [680, 52] in a 680 pt split view, or the width it had before the
            // window narrowed) and reports it as its minimum, so the panel could not be narrowed
            // (`DashboardTests`, about half the runs; CI 12-14/15). Given the window's size, the
            // split view lays its panes out again.
            .modifier(PanelMinimumSize(width: 680, height: 480))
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

    /// The columns people chose from the header menu (7.2 第 2 条).
    @AppStorage("panel.clients.columns") private var savedColumns = Data()
    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let clients = Dictionary(grouping: core.activeConnections, by: { DashboardRequest.clientAddress($0.src) }).map { source, rows in
            Client(id: source, count: rows.count, up: rows.reduce(0) { $0 + $1.up }, down: rows.reduce(0) { $0 + $1.down })
        }.filter { trimmed.isEmpty || $0.id.localizedCaseInsensitiveContains(trimmed) }
        let total = Set(core.activeConnections.map { DashboardRequest.clientAddress($0.src) }).count
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
                .modifier(PanelToolbar(owner: .clients, selection: view, expanded: Self.choiceFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText), items: toolbarItems))
            Table(clients.sorted(using: sortOrder), selection: $selection, sortOrder: $sortOrder,
                  columnCustomization: StoredColumns.binding($savedColumns)) {
                // The address takes the room; the figures keep a reading's width at the trailing
                // edge, as Activity Monitor's (VM 12-15: four equal columns left wide gaps).
                TableColumn("来源", value: \.id).width(min: 160).customizationID("source").disabledCustomizationBehavior(.visibility)
                TableColumn("活动连接", value: \.count) { Text("\($0.count)").monospacedDigit() }
                    .width(min: 72, ideal: 96, max: 140).alignment(.trailing).customizationID("connections")
                TableColumn("上传", value: \.up) { Text(DisplayFormat.bytes(unsigned: $0.up)).monospacedDigit() }
                    .width(min: 72, ideal: 110, max: 160).alignment(.trailing).customizationID("up")
                TableColumn("下载", value: \.down) { Text(DisplayFormat.bytes(unsigned: $0.down)).monospacedDigit() }
                    .width(min: 72, ideal: 110, max: 160).alignment(.trailing).customizationID("down")
            }
            .font(DS.body).alternatingRowBackgrounds(TableStripes.shown(clients.count))
            .overlay {
                if clients.isEmpty {
                    if total > 0 {
                        EmptyState(icon: "magnifyingglass", title: "无匹配的客户端", detail: "尝试其他地址，或清除筛选查看全部",
                                   action: ("清除筛选", { query = "" }))
                    } else {
                        EmptyState(icon: "desktopcomputer", title: "暂无活动客户端", detail: "连接将按来源地址显示在此处")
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

    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageSearch(id: "panel.clients", prompt: "来源地址", text: $query,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }
}

/// The one outbound label, the same on every page (rules, requests, details): the policy action's
/// short name in body ink, no colour and no symbol (`docs/design-system.md` 6.4: DIRECT, REJECT and
/// a proxy are actions, not verdicts; a red dot reads as "this rule is broken"). Never bold: the
/// name is a value in the row, not its title. A selected row gives it the system's selected colour.
/// DIRECT and REJECT read as people say them (`Outbound.title`: 直连, 拒绝), the keyword in the help.
struct OutboundTag: View {
    let name: String
    var body: some View {
        // Node and group names are not cut in the middle (design-system.md 6.7); a column too
        // narrow for them hides first.
        Text(Outbound.title(name)).font(DS.body)
            .cellForeground(DS.ink)
            .lineLimit(1).truncationMode(.tail)
            .appHelp(subscriptionNodeLabel(name))
    }
}


extension View {

}

extension View {
    /// A pop-up or button that fills its row. On macOS 26 system controls keep their intrinsic
    /// width inside a wider frame, so they are asked to size flexibly.
    @ViewBuilder func flexibleWidth() -> some View {
        buttonSizing(.flexible).frame(maxWidth: .infinity)
    }

}
