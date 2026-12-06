import AppKit
import Charts
import ServiceManagement
import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case activity, overview, requests, policy, subscriptions, nodes, rule, ruleSets, modules, scripts, rewrite, egressGuard, service, logs, dns, profile
    var id: String { rawValue }

    var title: String {
        switch self {
        case .activity: "活动"
        case .overview: "设置"
        case .requests: "请求"
        case .policy: "策略"
        case .subscriptions: "订阅"
        case .nodes: "节点"
        case .rule: "规则"
        case .ruleSets: "规则集"
        case .modules: "模块"
        case .scripts: "脚本"
        case .rewrite: "重写与解密"
        case .logs: "日志"
        case .dns: "DNS"
        case .profile: "配置"
        case .egressGuard: "出口守护"
        case .service: "代理服务"
        }
    }

    var icon: String {
        switch self {
        case .activity: "gauge.with.needle"
        case .overview: "gearshape"
        case .requests: "arrow.up.arrow.down.circle"
        case .policy: "signpost.right"
        case .subscriptions: "link"
        case .nodes: "globe.asia.australia"
        case .rule: "line.3.horizontal.decrease.circle"
        case .ruleSets: "tray.2"
        case .modules: "puzzlepiece.extension"
        case .scripts: "chevron.left.forwardslash.chevron.right"
        case .rewrite: "arrow.triangle.swap"
        case .logs: "doc.text"
        case .dns: "network"
        case .profile: "curlybraces.square"
        case .egressGuard: "lock.shield"
        case .service: "point.3.filled.connected.trianglepath.dotted"
        }
    }

    /// One line under the pane title saying what the pane is for.
    var subtitle: String {
        switch self {
        case .activity: "运行状态与实时流量"
        case .overview: "接管方式、启动、外观与入口"
        case .requests: ""
        case .policy: "出站模式与策略组"
        case .subscriptions: "节点来源、流量与到期（在「节点」页）"
        case .nodes: "全部可用节点与它们的订阅"
        case .rule: "自上而下匹配，命中即停止"
        case .ruleSets: "规则引用的规则集：条目、命中与更新"
        case .modules: "按配置启用，叠加在配置自己的规则前面"
        case .scripts: "脚本的来源、触发条件与执行结果"
        case .rewrite: "HTTPS 解密、请求与响应重写、本地响应"
        case .logs: "内核输出"
        case .dns: "DNS 服务器、静态域名与 DNS 规则"
        case .profile: ""
        case .egressGuard: "按出口 IP 校验节点，防止真实 IP 暴露"
        case .service: "本机与局域网设备怎样连到 Sluice"
        }
    }

    /// The main window's sidebar, in three named groups by how often people go there
    /// (docs/design-system.md 3.1): watch what happens (概览), route it (代理), and what a profile
    /// sets up once and rarely touches (高级, collapsible). The profile page is entered from the
    /// profile switcher above the list, 设置 from the row below it.
    static let sections: [(String, [Pane])] = [
        ("概览", [.activity, .requests, .logs]),
        // Subscriptions are a view of the nodes page (`.subscriptions` still opens it there).
        ("代理", [.policy, .nodes, .rule, .egressGuard]),
        ("高级", advanced),
    ]
    /// The collapsible group, in the order of the former 高级配置 window.
    static let advanced: [Pane] = [.ruleSets, .modules, .scripts, .rewrite, .dns, .service]
    /// The pages with ⌘1…⌘7: the two groups above 高级, in sidebar order.
    static let numbered: [Pane] = sections.filter { $0.0 != "高级" }.flatMap(\.1)
    /// 设置 sits apart at the bottom of the sidebar, above the status footer.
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
        case .direct: "arrow.left.and.right"
        case .global: "globe"
        case .rule: "arrow.triangle.branch"
        }
    }
    var explanation: String {
        switch self {
        case .direct: "所有请求直接连接，不经过任何代理"
        case .global: "所有请求都交给 FINAL 规则的策略处理"
        case .rule: "根据规则系统判定处理方式"
        }
    }
}

/// The main window's sidebar, on the system sidebar list (`List(selection:)`, docs/design-system.md
/// 3.1): the system gives keyboard navigation, the collapsible 高级 group and accessibility; the
/// rows and the selection keep the look the user kept (2f16c95, design-system.md 7). The profile
/// switcher above and the takeover switches and settings below stay put while the list scrolls.
struct Sidebar: View {
    @Environment(\.openWindow) private var openWindow
    @Binding var pane: Pane?
    /// The profile switcher's guard for unsaved text; nil hides the switcher.
    var draft: ConfigDraft?
    /// Collapsed until opened once; then as the user left it (design-system.md 3.6).
    @AppStorage(Sidebar.advancedExpandedKey) private var advancedExpanded = false
    static let advancedExpandedKey = "sidebar.advancedExpanded"
    @State private var settingsHovered = false
    @State private var panelHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let draft {
                // The profile row also carries whether Sluice is running; search is in the
                // toolbar (⌘K), so the sidebar holds only where to go.
                ProfileSwitcher(draft: draft, pane: $pane)
                    .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 8)
            }
            SidebarList(selection: $pane) {
                ForEach(Pane.sections, id: \.0) { title, panes in
                    if panes == Pane.advanced {
                        Section(isExpanded: $advancedExpanded) { rows(panes) } header: { SidebarHeader(title: title) }
                    } else {
                        Section { rows(panes) } header: { SidebarHeader(title: title) }
                    }
                }
            }
            // A page in the collapsed group is never hidden: a jump there (⌘K, a link, another
            // page) opens the group first, so the list can select and show its row.
            .onChange(of: pane, initial: true) { _, new in
                if let new, Pane.advanced.contains(new), !advancedExpanded { advancedExpanded = true }
            }
            // The takeover switches belong to the whole window: at the foot of the sidebar, the
            // same place on every page (docs/design-system.md 3, user decision 2026-12-04).
            if SidebarTakeover.shown {
                Divider().opacity(0.5).padding(.horizontal, 16)
                SidebarTakeover()
            }
            // The pages scroll above; the windows below stay put, set off by a hairline.
            Divider().opacity(0.5).padding(.horizontal, 16)
            VStack(spacing: 2) {
                // The panel window goes in the next step of the migration (design-system.md 3.5).
                Button { openWindow(id: "dashboard") } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.split.3x1")
                            .font(DS.body)
                            .foregroundStyle(DS.ink.opacity(0.78))
                            .frame(width: 20, height: 20)
                        Text("面板").font(DS.navigation).lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.forward.square").font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink3)
                    }
                    .foregroundStyle(DS.ink)
                    .padding(.leading, 12).padding(.trailing, 12).frame(height: DS.navigationRowHeight)
                    .background {
                        if panelHovered {
                            Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { panelHovered = inside } }
                .actionHelp("打开面板", detail: "在单独的窗口里查看请求、流量和策略，关闭主窗口后仍在")
                .accessibilityLabel("打开面板")
                // Settings open in their own window, as in every Mac app (⌘,).
                Button { openWindow(id: "settings") } label: {
                    HStack(spacing: 8) {
                        Image(systemName: Pane.pinned.icon).font(DS.body)
                            .foregroundStyle(DS.ink.opacity(0.78)).frame(width: 20, height: 20)
                        Text(Pane.pinned.title).font(DS.navigation).lineLimit(1)
                        Spacer(minLength: 0)
                        Text("⌘,").font(DS.footnote).foregroundStyle(DS.ink3)
                    }
                    .foregroundStyle(DS.ink)
                    .padding(.leading, 12).padding(.trailing, 12).frame(height: DS.navigationRowHeight)
                    .background {
                        if settingsHovered {
                            Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { settingsHovered = inside } }
                .accessibilityLabel("设置")
            }
            // Icons line up with the list rows above (the list insets its rows a little more).
            .padding(.leading, 16).padding(.trailing, 12).padding(.top, 8).padding(.bottom, 12)
        }
        .padding(.top, 4)
        // The page tone washed thinly over the system's glass sidebar, so the two read as one window.
        .background(DS.sidebarWash.ignoresSafeArea())
    }

    private func rows(_ panes: [Pane]) -> some View {
        ForEach(panes, id: \.self) { p in
            SidebarRow(icon: p.icon, title: p.title, on: pane == p)
                .appHelp(Pane.numbered.firstIndex(of: p).map { "\(p.title)  ⌘\($0 + 1)" } ?? p.title)
                .sidebarListRow(p)
        }
    }
}

/// The system sidebar list both windows' sidebars sit on (docs/design-system.md 3.1, "实验结论").
/// Rows and the selection are Sluice's own (`SidebarRow`); the list behind them is the system's,
/// so arrows, Tab, collapsing, the window's focus and VoiceOver work as in any Mac sidebar. The
/// table's own selection highlight is turned off (`SidebarTableHighlight`), or it would draw the
/// system's grey bar around Sluice's.
struct SidebarList<Selection: Hashable, Content: View>: View {
    @Binding var selection: Selection?
    @ViewBuilder var content: Content

    var body: some View {
        ScrollViewReader { proxy in
            List(selection: $selection) { content }
                .listStyle(.sidebar)
                .environment(\.defaultMinListHeaderHeight, 0)
                // Header rows are only as tall as their text; navigation rows set their own height.
                .environment(\.defaultMinListRowHeight, 0)
                .scrollContentBackground(.hidden)
                // A short window scrolls the list; the indicator shows there is more below.
                .scrollIndicators(.automatic)
                .background(SidebarTableHighlight())
                .animation(DS.spring, value: selection)
                // A page chosen from a menu, ⌘K or a link may be out of view (or in a group that
                // only now opens): the table takes the selection only for a row it has made, so
                // bring the row into view, again once the group has opened.
                .onChange(of: selection, initial: true) { _, new in
                    guard let new else { return }
                    proxy.scrollTo(new)
                    DispatchQueue.main.async { proxy.scrollTo(new) }
                }
        }
    }
}

/// A sidebar group's title: the main window's 概览, 代理, 高级.
struct SidebarHeader: View {
    let title: String
    var body: some View {
        Text(title).font(DS.captionStrong).foregroundStyle(DS.ink3).lineLimit(1)
            // Near where 2f16c95 put the titles, over the rows' icons (2 pt left of it, on the
            // spacing grid): the system's section header starts 18 pt further left than its rows.
            .padding(.leading, 16)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One sidebar row: a bare symbol, the name and, when selected, the lifted selection.
struct SidebarRow: View {
    @Environment(\.colorScheme) private var scheme
    let icon: String
    let title: String
    let on: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            // Both styles draw bare symbols: the sidebar is for finding a page, and a column of
            // coloured tiles would compete with the content. The current page takes the accent.
            Image(systemName: icon)
                .symbolVariant(on && scheme == .dark ? .fill : .none)
                .font(DS.body)
                .foregroundStyle(on ? DS.accent : DS.ink.opacity(0.72))
                .frame(width: 20, height: 20)
                // VoiceOver would read the symbol's own name ("Gauge With A Needle") first.
                .accessibilityHidden(true)
            Text(title).font(on ? DS.navigationSelected : DS.navigation).lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(DS.ink)
        .padding(.leading, 12).padding(.trailing, 8).frame(height: DS.navigationRowHeight)
        .background {
            if on { SidebarSelection() }
            else if hovering {
                Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovering = inside } }
    }
}

extension View {
    /// A row of `SidebarList`: selectable as `value`, with the sidebar's insets.
    func sidebarListRow<Value: Hashable>(_ value: Value, insets: EdgeInsets = EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4)) -> some View {
        tag(value)
            .id(value)
            .listRowInsets(insets)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

/// Turns off the selection highlight of the table behind a sidebar `List`, so only Sluice's own
/// selection shows (registered in docs/design-system.md 6.3). AppKit's public
/// `NSTableView.selectionHighlightStyle`, but which table backs the list is SwiftUI's own
/// structure (macOS 27.2: `SwiftUIOutlineListView`); `SidebarTableTests` fails when it is gone.
/// Exit: a public SwiftUI way to not draw a list's selection, or the user accepting the system's.
struct SidebarTableHighlight: NSViewRepresentable {
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.apply() }

    final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }
        override func layout() {
            super.layout()
            apply()
        }
        func apply() {
            guard let table = SidebarTableHighlight.table(behind: self), table.selectionHighlightStyle != .none else { return }
            table.selectionHighlightStyle = .none
        }
    }

    /// The table whose scroll view lies under `marker` (the list's background): the window has
    /// other tables (logs, requests), so the first one found is not enough.
    static func table(behind marker: NSView) -> NSTableView? {
        guard let window = marker.window, let root = window.contentView?.superview ?? window.contentView else { return nil }
        let center = marker.convert(NSPoint(x: marker.bounds.midX, y: marker.bounds.midY), to: nil)
        var found: NSTableView?
        func walk(_ view: NSView) {
            guard found == nil else { return }
            if let table = view as? NSTableView, let scroll = table.enclosingScrollView,
               scroll.convert(scroll.bounds, to: nil).contains(center) {
                found = table
                return
            }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
    }
}

/// The selected row of a sidebar, in the main window and the settings window alike: a soft lift
/// (frosted in dark mode) with a short accent marker on its leading edge. The marker turns grey
/// while the window is in the background, as the system's own selection loses its colour; the
/// lift stays (user decision 2026-12-05, design-system.md 7).
struct SidebarSelection: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.appearsActive) private var active
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
        let marker = active ? AnyShapeStyle(DS.accentGradient) : AnyShapeStyle(Color.secondary)
        if scheme == .dark {
            shape.fill(Color.white.opacity(0.10))
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.18), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
                .overlay(alignment: .leading) { Capsule().fill(marker).frame(width: 3, height: 16).padding(.leading, 4) }
        } else {
            Color.clear
                .wellSurface(DS.selectionOnPage, in: shape)
                .overlay(shape.strokeBorder(DS.rimTop, lineWidth: 0.5))
                .overlay(alignment: .leading) { Capsule().fill(marker).frame(width: 3, height: 16).padding(.leading, 4) }
                .shadow(color: .black.opacity(0.06), radius: 3, y: 1)
        }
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
enum NodesIntent: Equatable { case node, subscription }

struct MainView: View {
    @Environment(Core.self) var core
    @Environment(\.openWindow) private var openWindow
    @State private var pane: Pane? = .activity
    @StateObject private var configDraft = ConfigDraft()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chromeInset: CGFloat = 0
    @State private var pageWidth: CGFloat = .infinity
    /// The toolbar shows names under the icons (the user's right-click choice).
    @State private var toolbarShowsText = false
    @State private var nodesIntent: NodesIntent?
    @State private var paletteShown = false
    /// The page on screen has its own toolbar search (`PageHasToolbarSearch`).
    @State private var pageHasSearch = false
    /// The page on screen declares the whole toolbar row (`PageOwnsToolbar`).
    @State private var pageOwnsToolbar = false
    @State private var keptPanes: [Pane] = []
    @AppStorage("appearance") private var appearance = Appearance.system

    /// System Proxy and Enhanced Mode, each with its own control surface.
    private var topPills: some View {
        HStack(spacing: 12) {
            // Notices sit beside the modes, off the pages, so every page keeps one control row.
            // Below this width the words would push the modes into the overflow menu.
            if !pageHasSearch {
                Button { withAnimation(.easeOut(duration: 0.12)) { paletteShown = true } } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(SecondaryCapsuleStyle(compact: true))
                .actionHelp("搜索与命令", detail: "查找页面、策略组、节点和操作  ⌘K")
                .accessibilityLabel("搜索与命令")
            }
            NoticeStrip(events: core.events, compact: pageWidth < 1000)
                .frame(maxWidth: pageWidth < 1000 ? nil : 280, alignment: .trailing)
            modePills
        }
        // Ends where the page content ends (the gutter), as the title starts where it starts.
        .padding(.trailing, DS.gutter - 13)
    }

    private var modePills: some View {
        HStack(spacing: 8) {
            TogglePill(title: "系统代理", icon: "network", on: core.displayedSystemProxyOn,
                       warning: core.proxyWithoutCore, toolbar: true) { core.setSystemProxy(!core.displayedSystemProxyOn) }
                .disabled(!core.canRequestTakeover || (core.summary.httpListen == nil && core.summary.socksListen == nil))
                .actionHelp("系统代理", detail: core.proxyWithoutCore ? "系统代理已开启，但内核未运行：网络请求会失败" : "把系统的 HTTP/HTTPS/SOCKS 代理指向 Sluice")
                .guideAnchor(.systemProxy)
            EnhancedModePill()
        }
        .fixedSize()
    }

    /// Measured on a release build: opening activity took about 230 ms and requests 215 ms each
    /// time (built from scratch); kept alive, switching back to them takes about 100 ms. Other
    /// pages rebuild in 50–110 ms and are not worth the memory.
    static let keptAlive: Set<Pane> = [.activity, .requests]

    @ViewBuilder private func page(_ shown: Pane) -> some View {
                switch shown {
                case .activity: ActivityView(pane: $pane, nodesIntent: $nodesIntent)
                // Only E2E screenshots stay on this pane; everyone else gets the settings window.
                case .overview: SettingsWindow()
                case .requests: RequestsView()
                case .policy: PolicyView(draft: configDraft)
                case .subscriptions, .nodes: NodesPage(intent: $nodesIntent)
                case .rule: RuleView()
                case .ruleSets: RuleSetsView()
                case .modules: ModulesView()
                case .scripts: ScriptsView()
                case .rewrite: RewriteView()
                case .logs: LogsView()
                case .dns: DNSView()
                case .profile: ConfigView(draft: configDraft)
                case .egressGuard: EgressGuardPage()
                case .service: ProxyServicePage()
                }
    }

    var body: some View {
        NavigationSplitView {
            Sidebar(pane: $pane, draft: configDraft)
                .navigationSplitViewColumnWidth(min: DS.sidebarMinWidth, ideal: DS.sidebarWidth, max: DS.sidebarWidth + 40)
                .background {
                    // ⌘1…⌘7 jump to the pages above 高级, in sidebar order (design-system.md 3.1).
                    ForEach(Array(Pane.numbered.enumerated()), id: \.element) { i, p in
                        Button("") { withAnimation(DS.spring) { pane = p } }
                            .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                    }
                    Button("") { withAnimation(.easeOut(duration: 0.12)) { paletteShown.toggle() } }
                        .keyboardShortcut("k", modifiers: .command)
                        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                }
        } detail: {
            VStack(spacing: 0) {
                if let progress = core.switchingProfile.map({ "正在切换到「\($0)」…" }) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(progress).font(DS.body).foregroundStyle(DS.ink2)
                        Spacer()
                    }.padding(.horizontal, DS.gutter).padding(.top, 8)
                }
                if core.proxyWithoutCore && !core.takeoverBusy && (pane ?? .activity) != .activity {
                    // Inconsistent and harmful: the system sends traffic to a port nobody listens on.
                    // Not on the activity page, whose hero already says so with the same actions:
                    // one warning, said once.
                    Notice(tone: DS.warn, icon: "exclamationmark.triangle.fill", title: "系统代理已开启，但内核未运行",
                           detail: "代理服务未就绪，重新开启系统代理，或关闭代理恢复直接上网") {
                        Button("关闭系统代理") { core.setSystemProxy(false) }.glassButton()
                        Button("重新开启系统代理") { core.setSystemProxy(true) }.glassButton(prominent: true)
                    }
                    .padding(.horizontal, DS.gutter).padding(.top, 8)
                    .transition(.opacity)
                }
                // The heaviest, most visited pages stay alive once opened and are only shown or
                // hidden: rebuilding them took most of a page switch. Hidden ones pause their live
                // updates (`pageActive`). Every other page is rebuilt when opened, as before.
                let current = pane ?? .activity
                let kept = keptPanes + (Self.keptAlive.contains(current) && !keptPanes.contains(current) ? [current] : [])
                ZStack(alignment: .top) {
                    ForEach(kept, id: \.self) { kept in
                        page(kept)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .opacity(kept == current ? 1 : 0)
                            .allowsHitTesting(kept == current)
                            .accessibilityHidden(kept != current)
                            .environment(\.pageActive, kept == current)
                    }
                    if !Self.keptAlive.contains(current) {
                        page(current)
                            .id(current)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            // No transition: SwiftUI keeps a removed page on screen for the whole
                            // animation, so two pages would overlap. The new page fades itself in.
                            .modifier(PaneAppear())
                    }
                }
                .onChange(of: current, initial: true) {
                    ActionHelpPresenter.shared.hide()
                    if Self.keptAlive.contains(current) && !keptPanes.contains(current) { keptPanes.append(current) }
                }
                // The sidebar switches panes inside withAnimation; the swap itself is never animated.
                .transaction { $0.animation = nil }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            // No clip: a page's scroll view passes under the toolbar, where the system draws its
            // scroll-edge effect (`DesignTokenLintTests.testMainWindowPagesAreNotClippedAtTheToolbar`).
            .background(Backdrop().ignoresSafeArea())
            // Each control in the system's own toolbar chrome, the takeover switches last, at the
            // far right (docs/design-system.md 6.1); a page with its own items declares the row.
            .modifier(MainWindowToolbar(pageOwnsToolbar: pageOwnsToolbar, commandSearch: !pageHasSearch,
                                        takeover: (pane ?? .activity) == .activity,
                                        openCommands: { withAnimation(.easeOut(duration: 0.12)) { paletteShown = true } },
                                        legacy: AnyView(topPills)))
            .onPreferenceChange(PageChromeInset.self) { if chromeInset != $0 { chromeInset = $0 } }
            .onPreferenceChange(PageHasToolbarSearch.self) { if pageHasSearch != $0 { pageHasSearch = $0 } }
            .onPreferenceChange(PageOwnsToolbar.self) { if pageOwnsToolbar != $0 { pageOwnsToolbar = $0 } }
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { pageWidth = $0 }
            .environment(\.pageWidth, pageWidth)
            .environment(\.toolbarShowsText, toolbarShowsText)
            .background(ToolbarShowsTextReader(showsText: $toolbarShowsText))
        }
        .overlay { UndoToast() }
        .overlay { if paletteShown { CommandPalette(shown: $paletteShown, pane: $pane) } }
        .background(WindowVisibilityObserver { core.setWindowVisible($0) })
        .hidingSystemToolbarTitle()
        .themeRoot()
        .tint(DS.accent)
        .transaction { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .frame(minWidth: 900, minHeight: 640)
        // Settings are a window of their own: asking for the settings page opens it and
        // leaves the page shown where it was (E2E screenshots still show the page).
        .onChange(of: pane) { old, new in
            guard let new, E2ELaunch.current == nil else { return }
            if new == .overview {
                openWindow(id: "settings")
                pane = old ?? .activity
            }
        }
        .background(WindowGlass(vivid: false))
        .onReceive(NotificationCenter.default.publisher(for: .sluiceOpenSettings)) { _ in openWindow(id: "settings") }
        .onReceive(NotificationCenter.default.publisher(for: .sluiceOpenFlow)) { _ in openWindow(id: "policy-flow") }
        .onAppear {
            if let requested = core.requestedPane {
                pane = NodesPage.open(requested)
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
        .onChange(of: core.requestedNodesIntent) { _, intent in
            guard let intent else { return }
            core.requestedNodesIntent = nil
            nodesIntent = intent
            pane = NodesPage.open(.nodes)
        }
        .onChange(of: core.requestedPane) { _, requested in
            if let requested {
                pane = NodesPage.open(requested)
                core.requestedPane = nil
            }
        }
        .sheet(item: Binding(get: { core.problemNotice }, set: { core.problemNotice = $0 })) { notice in
            ProblemNoticeView(notice: notice, dismiss: { core.problemNotice = nil }, showLogs: {
                core.problemNotice = nil
                pane = .logs
            })
        }
    }
}

// MARK: shared bits
