import AppKit
import Charts
import ServiceManagement
import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case activity, overview, policy, subscriptions, nodes, rule, ruleSets, modules, scripts, rewrite, egressGuard, service, dns, profile
    case tokenUsage, accounts
    var id: String { rawValue }

    var title: String {
        switch self {
        case .activity: "活动"
        case .overview: "设置"
        case .policy: "策略"
        case .subscriptions: "订阅"
        case .nodes: "节点"
        case .rule: "规则"
        case .ruleSets: "规则集"
        case .modules: "模块"
        case .scripts: "脚本"
        case .rewrite: "重写与解密"
        case .dns: "DNS"
        case .profile: "配置"
        case .egressGuard: "出口守护"
        case .service: "代理服务"
        case .tokenUsage: "Token 用量"
        case .accounts: "账号切换"
        }
    }

    var icon: String {
        switch self {
        case .activity: "gauge.with.needle"
        case .overview: "gearshape"
        case .policy: "signpost.right"
        case .subscriptions: "link"
        case .nodes: "point.3.connected.trianglepath.dotted"
        case .rule: Symbols.rule
        case .ruleSets: Symbols.ruleSet
        case .modules: "puzzlepiece.extension"
        case .scripts: "chevron.left.forwardslash.chevron.right"
        case .rewrite: "pencil.line"
        case .dns: "globe"
        case .profile: "doc.text"
        case .egressGuard: "checkmark.shield"
        case .service: "dot.radiowaves.left.and.right"
        case .tokenUsage: "chart.bar.xaxis"
        case .accounts: "person.2"
        }
    }

    /// One line under the pane title saying what the pane is for.
    var subtitle: String {
        switch self {
        case .activity: "运行状态与实时流量"
        case .overview: "接管方式、启动、外观与入口"
        case .policy: "出站模式与策略组"
        case .subscriptions: "节点来源、流量与到期（在「节点」页）"
        case .nodes: "全部可用节点及其订阅"
        case .rule: "自上而下匹配，命中第一条即停止"
        case .ruleSets: "规则引用的规则集：条目、命中与更新"
        case .modules: "按配置启用，位于配置自身规则之前"
        case .scripts: "脚本的来源、触发条件与执行结果"
        case .rewrite: "HTTPS 解密、请求与响应重写、本地响应"
        case .dns: "DNS 服务器、静态域名与 DNS 规则"
        case .profile: ""
        case .egressGuard: "按出口 IP 校验节点，防止真实 IP 暴露"
        case .service: "本机与局域网设备连接 Sluice 的方式"
        case .tokenUsage: "Codex 与 Claude Code 按日、周、月的 Token 用量"
        case .accounts: "ChatGPT 与 Claude 桌面端的账号、额度与切换"
        }
    }

    /// The main window's sidebar by how often people go there: the
    /// activity page alone at the top, untitled; the routing (代理); and what a profile sets up
    /// once and rarely touches (高级, collapsible). Requests and the log live in the panel window.
    /// The profile page is entered from the profile switcher above the list, 设置 from the row
    /// below it.
    static let sections: [(String, [Pane])] = [
        ("", [.activity]),
        // Subscriptions are a view of the nodes page (`.subscriptions` still opens it there).
        ("代理", [.policy, .nodes, .rule, .egressGuard]),
        // Optional extensions, each its own page, listed while it is turned on (设置 → 扩展).
        ("扩展", extensions),
        ("高级", advanced),
    ]
    static let extensions: [Pane] = [.tokenUsage, .accounts]
    /// The optional extension a page belongs to; nil for the proxy's own pages.
    var feature: OptionalFeature? {
        switch self {
        case .tokenUsage: .tokenUsage
        case .accounts: .accounts
        default: nil
        }
    }
    /// Whether the page is there now: an extension's page only while it is turned on.
    func isAvailable(_ defaults: UserDefaults = .standard) -> Bool { feature?.isOn(defaults) ?? true }
    /// The collapsible group, in the order of the former 高级配置 window.
    static let advanced: [Pane] = [.ruleSets, .modules, .scripts, .rewrite, .dns, .service]
    /// The pages with ⌘1…⌘5: everything above 高级, in sidebar order.
    static let numbered: [Pane] = sections.flatMap(\.1).filter { !advanced.contains($0) && !extensions.contains($0) }
    /// 设置: its own window from the app menu (⌘,), not a row of the sidebar.
    static let pinned: Pane = .overview
    /// Sidebar order; then the profile page (from the switcher) and settings.
    static let ordered: [Pane] = sections.flatMap(\.1) + [.profile, pinned]
}

/// Outbound modes, in display order.
enum OutboundMode: String, CaseIterable, Identifiable {
    case direct, global, rule
    var id: String { rawValue }
    var title: String {
        switch self {
        case .direct: "直接连接"
        case .global: "全局代理"
        case .rule: "规则判定"
        }
    }
    var icon: String {
        switch self {
        case .direct: Symbols.direct
        case .global: "globe"
        case .rule: "arrow.triangle.branch"
        }
    }
    var explanation: String {
        switch self {
        case .direct: "所有请求直连，不经过代理"
        case .global: "所有请求由最终规则的策略处理"
        case .rule: "按规则判定每个请求的处理方式"
        }
    }
}

/// The main window's sidebar, on the system sidebar list (`List(selection:)`): the system gives row metrics, selection, keyboard navigation, the collapsible 高级
/// group and accessibility. The profile page heads the 代理 group; the takeover switches stay
/// pinned below while the list scrolls.
struct Sidebar: View {
    /// The takeover bar's height, kept clear at the end of the list.
    @State private var takeoverHeight: CGFloat = 0
    @Environment(Core.self) private var core
    @Binding var pane: Pane?
    /// The profile page's draft; nil leaves out the profile row (snapshots of the list alone).
    var draft: ConfigDraft?
    /// Opens the command search (⌘K), from the search field on a page with nothing to search.
    var openCommands: (() -> Void)? = nil
    @Environment(\.windowSidebar) private var sidebar
    @Environment(\.windowSearch) private var search
    /// Open until the user closes it; then as the user left it. The system
    /// shows a group's disclosure button only while the pointer is over its title, so a group
    /// that started closed read as an empty 高级 title.
    @AppStorage(Sidebar.advancedExpandedKey) private var advancedExpanded = true
    static let advancedExpandedKey = "sidebar.advancedExpanded"

    var body: some View {
        SidebarList(selection: $pane) {
            ForEach(Pane.sections.map { ($0.0, $0.1.filter { $0.isAvailable(core.preferences) }) }.filter { !$0.1.isEmpty }, id: \.0) { title, panes in
                if panes == Pane.advanced {
                    Section(isExpanded: $advancedExpanded) { rows(panes) } header: { Text(L(title)) }
                } else if title.isEmpty {
                    Section { rows(panes) }
                } else if panes.contains(.policy) {
                    // The profile page heads the proxy's pages, an ordinary row.
                    Section {
                        if draft != nil {
                            SidebarRow(icon: Pane.profile.icon, title: Pane.profile.title, selected: pane == .profile)
                                .appHelp(String(format: L("当前配置「%@」决定策略组和规则，节点由所有配置共用。切换配置在“代理”菜单和菜单栏"),
                                                core.activeProfileName ?? core.profileNames.first ?? ""))
                                .sidebarListRow(Pane.profile)
                        }
                        rows(panes)
                    } header: { Text(L(title)) }
                } else {
                    Section { rows(panes) } header: { Text(L(title)) }
                }
            }
        }
        // A page in the collapsed group is never hidden: a jump there (⌘K, a link, another
        // page) opens the group first, so the list can select and show its row.
        .onChange(of: pane, initial: true) { _, new in
            if let new, Pane.advanced.contains(new), !advancedExpanded { advancedExpanded = true }
            Self.handKeyboardOnAfterClick()
        }
        // The takeover switches belong to the whole window: pinned at the foot of the sidebar,
        // the same place on every page, the list scrolling under them with the system's scroll
        // edge (no divider of our own). Settings are in the app menu (⌘,), not a row here.
        // The list can scroll its last row clear of the bar: the bar did not inset the list, and
        // at 692 pt tall 代理服务 stayed under 接管 even when selected.
        .contentMargins(.bottom, takeoverHeight, for: .scrollContent)
        .modifier(ListCutAtBar(height: takeoverHeight))
        // The system's hard edge at the bar: rows that pass under it are cut there. With the soft
        // edge, 代理服务 showed blurred through behind 接管 at the shortest height, reading as two
        // labels on one line.
        .scrollEdgeEffectStyle(.hard, for: .bottom)
        .scrollEdgeEffectStyle(.hard, for: .top)
        .safeAreaBar(edge: .bottom) {
            SidebarTakeover()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { takeoverHeight = $0 }
        }
        // The search at the top of the sidebar, under the toolbar.
        .safeAreaBar(edge: .top, spacing: 0) {
            if let search { SidebarSearchField(search: search, openCommands: openCommands) }
        }
        .modifier(NewProfileSheetHost())
    }

    /// A page chosen with the mouse takes the keyboard away from the list, as Finder does: the
    /// list then draws the system's unfocused selection (grey) instead of the focused one (the
    /// accent), which belongs to moving through the list with the arrow keys and stays for that. Only when the list holds the keyboard after a
    /// click: a page that took it, or a field being typed in, keeps it.
    static func handKeyboardOnAfterClick() {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown || event.type == .leftMouseUp,
              let window = event.window, window.firstResponder is NSTableView else { return }
        // In the same event, before the window draws: a turn later the focused (accent) selection
        // was drawn for a frame and flashed before turning grey.
        window.makeFirstResponder(nil)
    }

    private func rows(_ panes: [Pane]) -> some View {
        ForEach(panes, id: \.self) { p in
            SidebarRow(icon: p.icon, title: p.title, selected: pane == p)
                .appHelp(Pane.numbered.firstIndex(of: p).map { L(p.title) + "  ⌘\($0 + 1)" } ?? p.title)   // the title alone has its English
                .sidebarListRow(p)
        }
    }
}

/// The list is cut at the bar: macOS 26 draws no hard edge in a sidebar, and the hard edge of
/// macOS 27 still lets a blurred ghost of the row under it through beside 接管.
private struct ListCutAtBar: ViewModifier {
    let height: CGFloat

    func body(content: Content) -> some View {
        content.mask {
            Rectangle().padding(.bottom, height).ignoresSafeArea()
        }
    }
}

/// The shared system sidebar. Its row metrics, backgrounds and selection are untouched;
/// only selection coming from another entry point needs to be brought into view.
struct SidebarList<Selection: Hashable, Content: View>: View {
    @Binding var selection: Selection?
    @ViewBuilder var content: Content
    /// The row the list itself chose (a click, the arrow keys): it is in view already. Known from
    /// the list's own write, not guessed from `NSApp.currentEvent` when the change arrives, which
    /// by then was often another event, so a clicked row was scrolled to the middle and the
    /// sidebar moved under the pointer.
    @State private var chosenInList: Selection?

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: Binding(get: { selection }, set: { chosenInList = $0; selection = $0 })) { content }
                .listStyle(.sidebar)
                .background(SidebarStartsUnfocused())
                .background(SelectedRowStaysVisible(selection: selection.map(AnyHashable.init)))
                // A sidebar is a short list that just overruns the window: its bar ran nearly the
                // window's height, as the page bars did before
                // `pageScroll`. Scrolling still works; selection keeps the chosen row in view.
                .pageScroll()
                // A page chosen from a menu, ⌘K or a link may be out of view or in a group
                // that is only now opening. Scroll again once the list has made that row.
                .onChange(of: selection, initial: true) { _, new in
                    guard let new else { return }
                    // A row the list chose is in view already: leave the list still. Any other way
                    // there (launch, ⌘K, a menu, a link) brings the row to the middle, clear of the
                    // 接管 bar at the foot, where "into view" left 代理服务 at 692 pt tall.
                    if new == chosenInList { return }
                    proxy.scrollTo(new, anchor: .center)
                    DispatchQueue.main.async { proxy.scrollTo(new, anchor: .center) }
                }
        }
    }
}

/// Keeps the chosen row clear of the bars over the list, however it was chosen and when the window
/// gets shorter. The list calls a row under the takeover bar visible, so one chosen with the arrow
/// keys, or half shown and clicked, stayed under it. Moves by what is covered and no more.
private struct SelectedRowStaysVisible: NSViewRepresentable {
    let selection: AnyHashable?
    func makeNSView(context: Context) -> Keeper { Keeper() }
    func updateNSView(_ view: Keeper, context: Context) { if view.selection != selection { view.selection = selection; view.check() } }

    final class Keeper: NSView {
        var selection: AnyHashable?
        private weak var table: NSTableView?
        private var resized: (any NSObjectProtocol)?

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil { check() } }
        /// After the list's own update and layout.
        func check() { DispatchQueue.main.async { [weak self] in self?.reveal() } }

        private func reveal() {
            guard let table = table ?? find(), let scroll = table.enclosingScrollView, table.selectedRow >= 0 else { return }
            let row = table.rect(ofRow: table.selectedRow), clip = scroll.contentView
            let top = clip.bounds.minY + scroll.contentInsets.top, bottom = clip.bounds.maxY - scroll.contentInsets.bottom
            let move = row.maxY > bottom ? row.maxY - bottom : row.minY < top ? row.minY - top : 0
            guard abs(move) > 0.5, bottom - top > row.height else { return }
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + move))
            scroll.reflectScrolledClipView(clip)
        }
        /// The list beside this view, in the nearest ancestor that holds one.
        private func find() -> NSTableView? {
            func list(in view: NSView) -> NSTableView? {
                if let table = view as? NSTableView { return table }
                return view.subviews.lazy.compactMap { list(in: $0) }.first
            }
            var parent = superview
            while let view = parent {
                if let found = list(in: view) {
                    table = found
                    if let clip = found.enclosingScrollView?.contentView {
                        clip.postsFrameChangedNotifications = true
                        resized = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                            MainActor.assumeIsolated { self?.check() }
                        }
                    }
                    return found
                }
                parent = view.superview
            }
            return nil
        }
        isolated deinit { if let resized { NotificationCenter.default.removeObserver(resized) } }
    }
}

/// The window's first key focus is not the sidebar: AppKit gave the list the keyboard when the
/// window first came forward, and its selection drew in the focused blue until a click turned it
/// grey (the main and settings windows). The focus goes where a click puts it.
private struct SidebarStartsUnfocused: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
    /// The window's initial first responder: an empty view that takes the keyboard, so AppKit does
    /// not hand it to the first key view, the list (resigning it afterwards came too late at launch,
    /// and the row drew blue). A click or the arrow keys still give the list the keyboard.
    final class Probe: NSView {
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.initialFirstResponder = self
            if window.firstResponder is NSTableView { window.makeFirstResponder(self) }
            // The search field over the list is the next key view: the window handed it the keyboard
            // as it first came forward, so the page opened with a focused filter and Esc was the
            // field's (activity page). Once, the first time; a click or ⌘F focuses it.
            guard firstKey == nil else { return }
            firstKey = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameKey() }
            }
        }
        private var firstKey: (any NSObjectProtocol)?
        private func becameKey() {
            guard let token = firstKey else { return }
            NotificationCenter.default.removeObserver(token)
            // After AppKit's own choice, made as the window becomes key.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, window.firstResponder is NSText || window.firstResponder is NSTableView else { return }
                window.makeFirstResponder(self)
            }
        }
        isolated deinit { if let firstKey { NotificationCenter.default.removeObserver(firstKey) } }
        override func drawFocusRingMask() {}
        override var focusRingMaskBounds: NSRect { .zero }
    }
}

/// A system sidebar label: the list owns its text, hover, selection and the icon's colour
///: the selection is the system's, in the system accent,
/// and the icons are the system's monochrome grey, white on the focused selection. No colour of
/// ours: an explicit foreground or a fixed item tint stays blue on blue when selected.
struct SidebarRow: View {
    let icon: String
    let title: String
    var selected = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Label {
            Text(L(title))
        } icon: {
            Image(systemName: icon)
                .symbolVariant(selected && scheme == .dark ? .fill : .none)
                // The sidebar draws its icons a size up; as large as the title here (2.1.8's 13 pt).
                .font(DS.body).imageScale(.medium)
        }
        .listItemTint(.monochrome)
    }
}

extension View {
    /// The list's selection identity is also its scroll target; appearance stays with the list.
    func sidebarListRow<Value: Hashable>(_ value: Value) -> some View {
        tag(value).id(value)
    }
}

/// The app's own appearance setting, independent of the system's.
enum Appearance: String, CaseIterable {
    case system, light, dark
    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }
    var icon: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }
    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// A sheet another pane asks the nodes pane to open.
enum NodesIntent: Equatable { case node, subscription, chain }

/// Shows the chosen page once the frame with the chosen row is on screen (`MainView.selection`).
/// A modifier of its own so that the window's body reads neither the selection nor the request:
/// the first frame redraws the sidebar alone.
private struct PageFollowsSelection: ViewModifier {
    @Binding var selection: Pane?
    @Binding var pane: Pane?
    let windowInspector: WindowInspector
    @Environment(Core.self) private var core
    @Environment(\.openWindow) private var openWindow
    func body(content: Content) -> some View {
        content
        // A page asked for by the menu bar, ⌘K or another window: here too, not in the window's
        // body, which would otherwise rebuild the page being left in the first frame.
        .onChange(of: core.requestedPane) { _, requested in
            if let requested {
                selection = NodesPage.open(requested)
                core.requestedPane = nil
            }
        }
        .onChange(of: selection) { old, new in
            if let new { PerformanceProbe.selectionChanged(to: new.rawValue) }
            // Settings are a window of their own: asking for the settings page opens it and
            // leaves the page shown where it was (E2E screenshots still show the page).
            if let new, new == .overview, E2ELaunch.current == nil {
                openWindow(id: "settings")
                selection = old ?? .activity
                return
            }
            guard new != pane else { return }
            // After the run loop has committed this frame (it does so before it waits, and a
            // timer not yet due makes it wait): the row turns blue under the pointer at once.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(4)) {
                if selection == new { windowInspector.prepare(for: new.flatMap(MainView.inspectorOwner)); pane = new }
            }
        }
    }
}

/// The window's notices under a page's bar: a profile being switched, and the system proxy on
/// without a running core (not on 活动, whose summary says so with the same actions: one warning,
/// said once).
private struct WindowNotices: View {
    let page: Pane
    @Environment(Core.self) private var core
    var body: some View {
        VStack(spacing: 0) {
            if let progress = core.switchingProfile.map({ "正在切换到「\($0)」…" }) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(progress).font(DS.body).foregroundStyle(DS.ink2)
                    Spacer()
                }.padding(.horizontal, DS.gutter).padding(.vertical, 8)
            }
            if core.proxyWithoutCore && !core.takeoverBusy && page != .activity {
                Notice(tone: Verdict.attention.color, icon: Verdict.attention.mark, title: "系统代理已开启，但 Sluice 未运行",
                       detail: "代理服务未就绪，可重新开启系统代理，或关闭系统代理恢复直连") {
                    Button("关闭系统代理") { core.setSystemProxy(false) }.glassButton()
                    Button("重新开启系统代理") { core.setSystemProxy(true) }.glassButton(prominent: true)
                }
                .padding(.horizontal, DS.gutter).padding(.vertical, 8)
                .transition(.opacity)
            }
        }
    }
}

struct MainView: View {
    @Environment(Core.self) var core
    @Environment(\.openWindow) private var openWindow
    /// The row chosen in the sidebar (or by ⌘1…⌘5, ⌘K, a request): drawn at once.
    @State private var selection: Pane? = .activity
    /// The page on screen. It follows `selection` once the frame with the new row has been drawn:
    /// building a page and its toolbar items takes 150–350 ms (the toolbar's share is the
    /// system's, about 18 ms an item, whether the items are new, reused or hidden; measured
    ///), and in one update the click showed nothing until all of it was done.
    @State private var pane: Pane? = .activity
    @StateObject private var configDraft = ConfigDraft()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pageNarrow = false
    /// The toolbar shows names under the icons (the user's right-click choice).
    @State private var nodesIntent: NodesIntent?
    @State private var paletteShown = false
    /// The window's inspector column, filled by the page on screen (`WindowInspector`).
    @State private var windowInspector = WindowInspector()
    @State private var keptPanes: [Pane] = []
    /// The sidebar shown or folded (its switch at the right of its band, ⌃⌘S).
    @State private var sidebar = SidebarState()
    /// The search at the top of the sidebar: the page on screen's (`PageSearch`).
    @State private var search = WindowSearch()

    /// The nodes page: with its native table, coming back to it took a quarter less time
    /// kept than built again (debug build, `WindowTourTests.testMainPageSwitchTimes`); most of what
    /// is left is the system changing the toolbar's items.
    /// Measured on a release build: opening activity took about 230 ms and requests 215 ms each
    /// time (built from scratch); kept alive, switching back to them takes about 100 ms. Other
    /// pages rebuild in 50–110 ms and are not worth the memory.
    static let keptAlive: Set<Pane> = [.activity, .nodes]

    @ViewBuilder private func page(_ shown: Pane) -> some View {
                switch shown {
                case .activity: ActivityView(pane: $selection, nodesIntent: $nodesIntent)
                // Only E2E screenshots stay on this pane; everyone else gets the settings window.
                case .overview: SettingsWindow()
                case .policy: PolicyView(draft: configDraft)
                case .subscriptions, .nodes: NodesPage(intent: $nodesIntent)
                case .rule: RuleView()
                case .ruleSets: RuleSetsView()
                case .modules: ModulesView()
                case .scripts: ScriptsView()
                case .rewrite: RewriteView()
                case .dns: DNSView()
                case .profile: ConfigView(draft: configDraft)
                case .egressGuard: EgressGuardPage()
                case .service: ProxyServicePage()
                case .tokenUsage: ExtensionPageView(part: .tokens)
                case .accounts: ExtensionPageView(part: .accounts)
                }
    }

    /// The window inspector's owner name of each page that has one (`WindowInspector.attach`).
    static func inspectorOwner(_ pane: Pane) -> String? {
        switch pane {
        case .activity: "activity"
        case .egressGuard: "guard"
        case .nodes, .subscriptions: "nodes"
        case .policy: "policy"
        case .ruleSets: "ruleSets"
        case .rule: "rules"
        case .scripts: "scripts"
        default: nil
        }
    }

    private var windowCommands: CommandSet {
        var set = CommandSet()
        for target in Pane.numbered + Pane.extensions + Pane.advanced where target.isAvailable() {
            set.set(.page(target)) { selection = target }
        }
        set.set(.commandPalette) { withMotion(DS.highlight) { paletteShown.toggle() } }
        set.set(.inspector, enabled: windowInspector.owner != nil,
                title: windowInspector.owner != nil && windowInspector.isPresented ? "隐藏检查器" : "显示检查器") {
            withMotion(DS.spring) { windowInspector.toggle() }
        }
        return set
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $sidebar.visibility) {
            Sidebar(pane: $selection, draft: configDraft,
                    openCommands: { withMotion(DS.highlight) { paletteShown = true } })
                .themeButtons()
                .navigationSplitViewColumnWidth(DS.sidebarWidth)
                // One width: with a range the split view squeezed the sidebar under its minimum
                // when the window was made narrow and never gave it back ("Egress Gu…", "Syst…").
                // The page takes every change of the window's width.
        } detail: {
            VStack(spacing: 0) {
                // The heaviest, most visited pages stay alive once opened and are only shown or
                // hidden: rebuilding them took most of a page switch. Hidden ones pause their live
                // updates (`pageActive`). Every other page is rebuilt when opened, as before.
                let current = pane ?? .activity
                let kept = keptPanes + (Self.keptAlive.contains(current) && !keptPanes.contains(current) ? [current] : [])
                ZStack(alignment: .top) {
                    ForEach(kept, id: \.self) { kept in
                        page(kept)
                            // Its own width stays its own: a kept page wider in English widened the
                            // page on screen, whose footer was cut at the window's narrowest.
                            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .modifier(PageBarHost(window: AnyView(WindowBarItems(core: core, takeover: true)), notices: AnyView(WindowNotices(page: kept)), title: kept.title))
                            .opacity(kept == current ? 1 : 0)
                            .allowsHitTesting(kept == current)
                            .accessibilityHidden(kept != current)
                            .environment(\.pageActive, kept == current)
                    }
                    if !Self.keptAlive.contains(current) {
                        page(current)
                            .id(current)
                            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .modifier(PageBarHost(window: AnyView(WindowBarItems(core: core, takeover: true)), notices: AnyView(WindowNotices(page: current)), title: current.title))
                            // No transition and no fade: the page is swapped at once, as the
                            // system's split views (System Settings, Finder) do and as the page
                            // kept alive above already was; one page fading and another not read
                            // as two kinds of switch.
                    }
                }
                .onChange(of: current, initial: true) {
                    PerformanceProbe.pageAppeared(current.rawValue)
                    ActionHelpPresenter.shared.hide()
                    if Self.keptAlive.contains(current) && !keptPanes.contains(current) { keptPanes.append(current) }
                }
                // The sidebar switches panes inside withAnimation; the swap itself is never animated.
                .transaction { $0.animation = nil }
            }
            // The page keeps the room its table needs: with the inspector open as well the split
            // view makes the window wider (AppKit's minimum), it never squeezes the page under the
            // inspector (a table scrolled sideways, its disclosure triangles out of sight).
            .frame(minWidth: DS.pageColumnMinWidth, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            // No clip: a page's scroll view passes under the toolbar, where the system draws its
            // scroll-edge effect (`DesignTokenLintTests.testMainWindowPagesAreNotClippedAtTheToolbar`).
            // Each control in the system's own toolbar chrome, the takeover switches last, at the
            // far right; a page with its own items declares the row.
            .onGeometryChange(for: Bool.self) { $0.size.width < DS.pageNarrowBelow } action: { pageNarrow = $0 }
            .environment(\.pageNarrow, pageNarrow)
            .environment(\.overlayShown, paletteShown)
            .themeButtons()
        }
        // The split view's own buttons are the system's: with the theme's style (`themeRoot`) its
        // sidebar switch was a capsule with words, “隐藏边栏”.
        .buttonStyle(.automatic)
        // The inspector on the split view itself: a trailing column the full height of the window,
        // its own section of the toolbar above it, where its switch sits (Apple's inspector
        // guidance). On the detail column instead, the toolbar over it stayed the page's.
        .modifier(WindowInspectorColumn(inspector: windowInspector))
        .environment(\.windowSidebar, sidebar)
        .environment(\.windowSearch, search)
        .overlay { UndoToast(page: pane) }
        // 显示 → the pages (⌘1…⌘5, 高级) and 命令面板 (⌘K) turn this window.
        .focusedSceneValue(\.windowCommands, windowCommands)
        .modifier(UndoMenuBridge())
        .overlay { if paletteShown { CommandPalette(shown: $paletteShown, pane: $selection) } }
        // The inspector is the page's on screen: another page's leaves with it.
        // With the page itself, not with its row a moment earlier: between two pages that both have
        // one the column closed and opened again.
        .onChange(of: pane) { _, pane in windowInspector.keep(only: pane.flatMap(Self.inspectorOwner)) }
        .onChange(of: core.requestedPalette, initial: true) { _, asked in
            guard asked else { return }
            core.requestedPalette = false
            withMotion(DS.highlight) { paletteShown = true }
        }
        .background(WindowVisibilityObserver { core.setWindowVisible($0) })
        .background(SplitColumnsKeepWindow(generation: AnyHashable(pane)) { windowInspector.matchColumn() })
        .themeRoot()
        .tint(DS.accent)
        .transaction { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        // The window's least width is fixed and the
        // window keeps it itself (`.windowResizability(.contentSize)` on the scene). They never
        // follow the inspector: limits that changed with it made AppKit resize the window as a
        // page with an inspector was left, and the split view gave the sidebar a new width
        //; limits the window did not keep left the content
        // centred in a wider window with blank sides (“宽窗口时两边怎么是空白”). The minimum
        // has room for the sidebar, the page's minimum and the inspector, so opening it never
        // widens the window; it takes its width from the page.
        .frame(minWidth: DS.windowMinWidth, maxWidth: .infinity, minHeight: 640, maxHeight: .infinity)
        // Settings are a window of their own: asking for the settings page opens it and
        // leaves the page shown where it was (E2E screenshots still show the page).
        .modifier(PageFollowsSelection(selection: $selection, pane: $pane, windowInspector: windowInspector))
        .onReceive(NotificationCenter.default.publisher(for: .sluiceOpenSettings)) { _ in openWindow(id: "settings") }
        .onReceive(NotificationCenter.default.publisher(for: .sluiceOpenFlow)) { _ in openWindow(id: "policy-flow") }
        .onAppear {
            if let requested = core.requestedPane {
                // The first page as asked, without the activity page shown for a frame before it.
                selection = NodesPage.open(requested); pane = selection
                core.requestedPane = nil
            }
            core.refreshSystemProxy()
            core.enableAutomaticLatencyTesting()
            // A new Sluice build refreshes its helper first, so the takeover below finds it ready.
            if E2ELaunch.current == nil {
                // Nodes kept in each profile move to the shared node library once, before the core starts.
                Task { await HelperUpgrade.refreshAfterAppUpdate(); core.requestAutoStart() }
            } else { core.requestAutoStart() }
        }
        // The nodes page's sheets asked from the main menu or ⌘K (rules and groups take theirs themselves).
        .onChange(of: core.requestedPageAction, initial: true) { _, action in
            let intent: NodesIntent? = switch action {
            case .addNode: .node
            case .addSubscription: .subscription
            case .newChain: .chain
            default: nil
            }
            guard let intent else { return }
            core.requestedPageAction = nil
            nodesIntent = intent
            selection = NodesPage.open(.nodes)
        }
        .sheet(item: Binding(get: { core.problemNotice }, set: { core.problemNotice = $0 })) { notice in
            ProblemNoticeView(notice: notice, dismiss: { core.problemNotice = nil }, showLogs: {
                core.problemNotice = nil
                core.showPanel(.logs)
            })
        }
    }
}

// MARK: shared bits
