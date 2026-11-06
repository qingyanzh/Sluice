import AppKit
import Charts
import ServiceManagement
import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case activity, overview, requests, policy, subscriptions, nodes, rule, logs, dns, profile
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
        case .logs: "日志"
        case .dns: "DNS 缓存"
        case .profile: "配置"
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
        case .logs: "doc.text"
        case .dns: "network"
        case .profile: "curlybraces.square"
        }
    }

    /// One line under the pane title saying what the pane is for.
    var subtitle: String {
        switch self {
        case .activity: "运行状态与实时流量"
        case .overview: "接管方式、代理服务、启动与外观"
        case .requests: ""
        case .policy: "出站模式与策略组"
        case .subscriptions: "节点来源、流量与到期"
        case .nodes: "全部可用节点"
        case .rule: "自上而下匹配，命中即停止"
        case .logs: "内核输出"
        case .dns: "缓存的域名解析与剩余有效期"
        case .profile: ""
        }
    }

    /// Sidebar sections, INI-style: an untitled top group, then titled groups.
    static let sections: [(String?, [Pane])] = [
        (nil, [.activity]),
        ("代理", [.requests, .policy, .subscriptions, .nodes, .rule]),
        ("工具", [.logs, .dns, .profile]),
    ]
    /// 设置 sits apart at the bottom of the sidebar, above the status footer.
    static let pinned: Pane = .overview
    /// Sidebar order, which is also the ⌘1…⌘9 order.
    static let ordered: [Pane] = sections.flatMap(\.1) + [pinned]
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

/// The sidebar sits on the page colour with no divider, so it reads as part of the
/// window rather than a separate panel. Selection is a white pill that slides.
struct Sidebar: View {
    @Environment(\.openWindow) private var openWindow
    @Binding var pane: Pane?
    @Namespace private var ns

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The system sidebar list (native glass sidebar, collapsing, resizing), with Sluice's
            // own rows: same icons, type, spacing and sliding selection pill as before.
            List {
                ForEach(Pane.sections, id: \.1) { title, panes in
                    Section {
                        ForEach(panes) { p in
                            row(p)
                                .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                    } header: {
                        if let title {
                            Text(title).font(DS.smallStrong).foregroundStyle(DS.ink3)
                                .padding(.leading, 10).padding(.top, 14).padding(.bottom, 2)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.never)
            Button { openWindow(id: "dashboard") } label: {
                HStack(spacing: 10) {
                    Image(systemName: "rectangle.split.3x1").frame(width: 24)
                    Text("面板").font(DS.navigation)
                    Spacer()
                    Image(systemName: "arrow.up.right.square").font(DS.small)
                }
                .foregroundStyle(DS.ink2).padding(.horizontal, 12).frame(height: DS.navigationRowHeight)
            }.buttonStyle(.plain).padding(.horizontal, 14).padding(.bottom, 8)
            row(Pane.pinned).padding(.horizontal, 14).padding(.bottom, 8)
            StatusFooter().padding(.horizontal, 14).padding(.bottom, 14)
        }
        .padding(.top, 4)
    }

    @State private var hovered: Pane?

    private func row(_ p: Pane) -> some View {
        let on = pane == p
        return Button {
            withAnimation(DS.spring) { pane = p }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: p.icon)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(on ? DS.accent : DS.ink.opacity(0.78))
                    .frame(width: 24, height: 24)
                Text(p.title).font((on ? DS.navigationSelected : DS.navigation))
                Spacer()
            }
            .foregroundStyle(DS.ink)
            .padding(.leading, 12).padding(.trailing, 14).frame(height: DS.navigationRowHeight)
            .background {
                if on {
                    Color.clear
                        .wellSurface(DS.selection, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.rimTop, lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
                        .matchedGeometryEffect(id: "selection", in: ns)
                } else if hovered == p {
                    RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).fill(DS.well)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .help(p == .overview ? "设置  ⌘," : "\(p.title)  ⌘\((Pane.ordered.firstIndex(of: p) ?? 0) + 1)")
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovered = inside ? p : (hovered == p ? nil : hovered) } }
    }
}

/// The sidebar's surface: translucent glass with a light rim and a soft drop shadow.
struct SidebarPanel: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let dark = scheme == .dark
        Group {
            if #available(macOS 26, *) {
                // Tinted toward the page so the panel shares the window's tone; the rim and the
                // shadow, not a brighter fill, set it apart.
                shape.fill(DS.page.opacity(dark ? 0.55 : 0.72))
                    .glassEffect(.regular.tint(DS.page.opacity(0.35)), in: shape)
            } else {
                shape.fill(.regularMaterial)
            }
        }
        .overlay(shape.strokeBorder(LinearGradient(colors: [DS.rimTop, DS.rimBottom], startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
        .shadow(color: .black.opacity(dark ? 0.35 : 0.06), radius: 14, y: 4)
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
enum NodesIntent { case node, subscription }

struct MainView: View {
    @EnvironmentObject var core: Core
    @State private var pane: Pane? = .activity
    @StateObject private var configDraft = ConfigDraft()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chromeInset: CGFloat = 0
    @State private var nodesIntent: NodesIntent?
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage(GlassAmount.key) private var glassAmount = GlassAmount.standard

    /// System Proxy and Enhanced Mode, in their own glass pill group.
    private var topPills: some View {
                HStack(spacing: 8) {
                    TogglePill(title: "系统代理", icon: "network", on: core.displayedSystemProxyOn,
                               warning: core.pendingTakeover == nil && core.systemProxyOn && core.state != .running && core.state != .starting) { core.setSystemProxy(!core.displayedSystemProxyOn) }
                        .disabled(!core.canRequestTakeover || (core.summary.httpListen == nil && core.summary.socksListen == nil))
                        .help(core.systemProxyOn && core.pendingTakeover == nil && core.state != .running ? "系统代理已开启，但内核未运行：网络请求会失败" : "把系统的 HTTP/HTTPS/SOCKS 代理指向 Sluice")
                    EnhancedModePill()
                }
                .fixedSize()
                .padding(3)
                .liquidGlass(in: RoundedRectangle(cornerRadius: DS.controlRadius + 3, style: .continuous))
    }

    var body: some View {
        NavigationSplitView {
            Sidebar(pane: $pane)
                .navigationSplitViewColumnWidth(min: DS.sidebarWidth, ideal: DS.sidebarWidth, max: DS.sidebarWidth + 40)
                .background {
                    // ⌘1…⌘9 jump to panes in sidebar order.
                    ForEach(Array(Pane.ordered.prefix(9).enumerated()), id: \.element) { i, p in
                        Button("") { withAnimation(DS.spring) { pane = p } }
                            .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                    }
                    Button("") { withAnimation(DS.spring) { pane = .overview } }
                        .keyboardShortcut(",", modifiers: .command)
                        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                }
        } detail: {
            VStack(spacing: 0) {
                if let err = core.lastActionError {
                    ErrorBanner(message: err) { core.lastActionError = nil }
                }
                UpdateAvailableBanner()
                if let other = core.otherSystemProxy, !core.displayedSystemProxyOn {
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(DS.warn)
                        Text("系统代理正由其他程序使用").font(DS.smallStrong).foregroundStyle(DS.ink)
                        // "其他代理 (Surge, 127.0.0.1:6152)" -> "Surge, 127.0.0.1:6152"
                        Text(other.replacingOccurrences(of: "其他代理", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " ()（）")))
                            .font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                    }
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(DS.warn.opacity(0.10), in: Capsule())
                    .overlay(Capsule().strokeBorder(DS.warn.opacity(0.28), lineWidth: 0.5))
                    .liquidGlass(in: Capsule())
                    .help("开启 Sluice 的系统代理会替换它")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, DS.gutter).padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                if let progress = core.switchingProfile.map({ "正在切换到「\($0)」…" }) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(progress).font(DS.small).foregroundStyle(DS.ink2)
                        Spacer()
                    }.padding(.horizontal, DS.gutter).padding(.top, 8)
                }
                if core.systemProxyOn && !core.takeoverBusy && core.state != .running && core.state != .starting {
                    // Inconsistent and harmful: the system sends traffic to a port nobody listens on.
                    Notice(tone: DS.warn, icon: "exclamationmark.triangle.fill", title: "系统代理已开启，但内核未运行",
                           detail: "代理服务未就绪，重新开启系统代理，或关闭代理恢复直接上网") {
                        Button("关闭系统代理") { core.setSystemProxy(false) }.glassButton()
                        Button("重新开启系统代理") { core.setSystemProxy(true) }.glassButton(prominent: true)
                    }
                    .padding(.horizontal, DS.gutter).padding(.top, 8)
                }
                Group {
                switch pane ?? .activity {
                case .activity: ActivityView(pane: $pane, nodesIntent: $nodesIntent)
                case .overview: OverviewView()
                case .requests: RequestsView()
                case .policy: PolicyView(draft: configDraft)
                case .subscriptions: SubscriptionsView()
                case .nodes: NodesView(intent: $nodesIntent)
                case .rule: RuleView(pane: $pane, draft: configDraft)
                case .logs: LogsView()
                case .dns: DNSView()
                case .profile: ConfigView(draft: configDraft)
                }
                }
                .id(pane)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                // No transition: SwiftUI keeps a removed page on screen for the whole animation,
                // so two pages would overlap. The new page fades itself in instead.
                .modifier(PaneAppear())
                // The sidebar switches panes inside withAnimation, which would fade the old
                // page out over the new one; the swap itself is never animated.
                .transaction { $0.animation = nil }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .clipped()
            .background(Backdrop().ignoresSafeArea())
            // The window toolbar holds only System Proxy and Enhanced Mode, in their own pill
            // style; no system title, and no extra shared toolbar capsule around them.
            .removingToolbarTitle()
            .toolbar {
                if #available(macOS 26, *) {
                    // Pushed to the trailing edge, where they sat before.
                    ToolbarSpacer(.flexible)
                    ToolbarItem(placement: .primaryAction) { topPills }.sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .primaryAction) { topPills }
                }
            }
            .onPreferenceChange(PageChromeInset.self) { if chromeInset != $0 { chromeInset = $0 } }
        }
        .background(WindowVisibilityObserver { core.setWindowVisible($0) })
        .preferredColorScheme(appearance.scheme)
        .tint(DS.accent)
        .transaction { if reduceMotion { $0.animation = nil; $0.disablesAnimations = true } }
        .frame(minWidth: 900, minHeight: 640)
        .background(WindowGlass(vivid: true))
        .environment(\.glassAmount, glassAmount)
        .onAppear {
            if let requested = core.requestedPane {
                pane = requested
                core.requestedPane = nil
            }
            core.refreshSystemProxy()
            core.enableAutomaticLatencyTesting()
            core.requestAutoStart()
        }
        .onChange(of: core.requestedPane) { _, requested in
            if let requested {
                pane = requested
                core.requestedPane = nil
            }
        }
        .sheet(item: $core.problemNotice) { notice in
            ProblemNoticeView(notice: notice, dismiss: { core.problemNotice = nil }, showLogs: {
                core.problemNotice = nil
                pane = .logs
            })
        }
    }
}

// MARK: shared bits

struct StatusDot: View {
    let state: Core.State
    var color: Color { state.tone }
    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .background {
                // A soft halo breathes while the core is running.
                if state == .running {
                    Circle().fill(color.opacity(0.35)).frame(width: 8, height: 8)
                        .phaseAnimator([1.0, 2.2]) { v, scale in v.scaleEffect(scale).opacity(2.4 - scale) }
                            animation: { _ in .easeInOut(duration: 1.4) }
                }
            }
            .animation(.smooth, value: color)
    }
}

extension Core.State {
    /// The state colour grammar applied to the core: green running, orange starting, grey stopped, red failed.
    var tone: Color {
        switch self {
        case .running: DS.ok
        case .starting: DS.warn
        case .stopped: DS.off
        case .failed: DS.fail
        }
    }
}

/// The hero status mark: a soft tinted disc holding a symbol, with a breathing
/// ring while running.
struct StatusOrb: View {
    let state: Core.State
    private var color: Color { state.tone }
    private var symbol: String {
        switch state {
        case .running: "checkmark"
        case .starting: "ellipsis"
        case .stopped: "power"
        case .failed: "exclamationmark"
        }
    }
    var body: some View {
        ZStack {
            Circle().fill(color.opacity(0.12))
            if state == .running {
                Circle().strokeBorder(color.opacity(0.35), lineWidth: 1.5)
                    .phaseAnimator([1.0, 1.35]) { v, k in v.scaleEffect(k).opacity(1.6 - k) } animation: { _ in .easeInOut(duration: 1.6) }
            }
            Image(systemName: symbol).font(.system(size: 15, weight: .bold)).foregroundStyle(color)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: 44, height: 44)
        .animation(DS.spring, value: symbol)
    }
}

/// The one icon container used everywhere (sidebar, cards, rows): an SF Symbol in a
/// continuous rounded square. At rest it is a quiet grey tile; when on, it fills with
/// the accent and the glyph turns white and filled.
struct IconTile: View {
    let symbol: String
    var on = false
    var size: CGFloat = 30
    /// Fill when on; the accent unless the tile marks a warning or an error.
    var tone: Color = DS.accentSolid
    var body: some View {
        Color.clear
            .wellSurface(on ? tone : DS.wellStrong, in: RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .overlay {
                Image(systemName: symbol)
                    .symbolVariant(on ? .fill : .none)
                    .font(.system(size: size * 0.5, weight: .medium))
                    .foregroundStyle(on ? Color.white : DS.ink2)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: size, height: size)
            .animation(DS.spring, value: on)
            // Decorative: the label next to it already says what it is.
            .accessibilityHidden(true)
    }
}

/// The one status chip used everywhere: a dot and a short label in a tinted capsule.
struct StatusBadge: View {
    let text: String
    var tone: Color = .secondary
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tone).frame(width: 6, height: 6)
            Text(text).font(DS.caption).lineLimit(1).truncationMode(.middle)
                .contentTransition(.opacity)
        }
        .foregroundStyle(tone == .secondary ? DS.ink2 : tone)
        .padding(.horizontal, 9).frame(height: 22)
        .background(tone.opacity(tone == .secondary ? 0.08 : 0.10), in: Capsule())
        .animation(.easeOut(duration: 0.2), value: text)
    }
}

/// Toolbar capsule with a status dot, for the System Proxy / Enhanced Mode buttons.
struct TogglePill: View {
    let title: String
    var icon = "circle"
    let on: Bool
    /// On, but not doing its job (e.g. system proxy set while the core is stopped).
    var warning = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let tone: Color = warning ? DS.warn : on ? DS.ok : DS.ink2
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                    .symbolEffect(.bounce, value: on)
                Text(title).font(DS.smallStrong)
                Circle().fill(on || warning ? tone : DS.ink3.opacity(0.5)).frame(width: 6, height: 6).frame(width: 10, height: 10)
            }
            .foregroundStyle(on || warning ? tone : DS.ink)
            .padding(.horizontal, 10).frame(height: DS.compactControlHeight)
            .background(on || warning ? tone.opacity(hovering ? 0.18 : 0.12) : Color.primary.opacity(hovering ? 0.08 : 0.05),
                        in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
                .strokeBorder(on || warning ? tone.opacity(0.35) : DS.stroke.opacity(0.6), lineWidth: 0.5))
            .opacity(enabled ? 1 : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .animation(DS.spring, value: on)
            .animation(.easeOut(duration: 0.15), value: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct EnhancedModePill: View {
    @EnvironmentObject var core: Core
    var body: some View {
        TogglePill(title: "增强模式", icon: "shield.lefthalf.filled", on: core.displayedEnhancedModeOn) {
            core.requestEnhancedMode(!core.displayedEnhancedModeOn)
        }
        .disabled(!core.canRequestTakeover)
        .help("增强模式以 root 运行内核以接管不遵循系统代理的应用（首次需批准辅助程序）")
    }
}

struct StatusFooter: View {
    @EnvironmentObject var core: Core
    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text("Sluice").font(DS.labelStrong).lineLimit(1)
                    if core.displayedEnhancedModeOn {
                        Image(systemName: "shield.lefthalf.filled").font(DS.caption).foregroundStyle(DS.accent)
                            .help("增强模式").accessibilityLabel("增强模式")
                    }
                }
                HStack(spacing: 4) {
                    StatusDot(state: core.displayedCoreState)
                    Text(core.displayedCoreState.label).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(1)
                }.fixedSize(horizontal: true, vertical: false)
            }.frame(maxWidth: .infinity, alignment: .leading).layoutPriority(1)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .wellSurface(DS.surface.opacity(0.65), in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
    }
}

struct SystemProxyButton: View {
    @EnvironmentObject var core: Core
    var body: some View {
        Button { core.setSystemProxy(!core.displayedSystemProxyOn) } label: {
            Label(core.displayedSystemProxyOn ? "关闭代理" : "开启系统代理", systemImage: core.displayedSystemProxyOn ? "power" : "network")
        }
        .disabled(!core.canRequestTakeover)
        .help(core.displayedSystemProxyOn ? "关闭系统代理" : "开启系统代理，自动启动代理服务")
    }
}

struct AnyButtonStyle: ButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: ButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

struct AnyLabelStyle: LabelStyle {
    private let make: (Configuration) -> AnyView
    init<S: LabelStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void
    var body: some View {
        let error = FriendlyError.explain(message)
        HStack(alignment: .center, spacing: 12) {
            AlertBadge(tone: DS.fail, icon: "exclamationmark")
            VStack(alignment: .leading, spacing: 2) {
                Text(error.headline).font(DS.labelStrong).foregroundStyle(DS.ink)
                if let hint = error.hint { Text(hint).font(DS.small).foregroundStyle(DS.ink2) }
            }
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .help(error.detail ?? "")
            if let detail = error.detail {
                Button("复制详情") { copyText(detail) }.buttonStyle(.link).font(DS.small)
            }
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(RoundIconStyle())
                .accessibilityLabel("关闭")
        }
        .padding(.vertical, 10).padding(.leading, 18).padding(.trailing, 10)
        .modifier(AlertSurface(tone: DS.fail))
        .padding(.horizontal, DS.gutter).padding(.top, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

func latencyStyle(_ latency: Int?) -> (String, Color) {
    let color: Color
    switch LatencyClassification(milliseconds: latency) {
    case .untested: color = DS.ink3
    case .good: color = DS.ok
    case .ok: color = DS.warn
    case .slow, .timeout: color = DS.fail
    }
    return (latencyText(latency), color)
}

/// Latency as quiet text: a small dot and the figure in the state colour, no fill.
/// Untested reads as a faint dash so a grid of untested nodes stays calm.
struct LatencyBadge: View {
    let latency: Int?
    var testing = false
    var body: some View {
        let (text, color) = latencyStyle(latency)
        let untested = latency == nil
        HStack(spacing: 5) {
            if !untested { Circle().fill(color).frame(width: 5, height: 5) }
            Text(untested ? "—" : text).font(DS.caption.monospacedDigit())
                .foregroundStyle(untested ? DS.ink3.opacity(0.7) : color)
                .contentTransition(.numericText())
        }
        .animation(.smooth(duration: 0.4), value: text)
        .frame(width: 64, alignment: .trailing)
        .opacity(testing ? 0.5 : 1)
        .accessibilityLabel(testing ? "\(text)，正在重新测试" : text)
    }
}

/// Both panes share the same test state, including progress across pane changes.
struct TestAllLatencyButton: View {
    @EnvironmentObject private var core: Core

    var body: some View {
        Button { core.testAll() } label: {
            HStack(spacing: 6) {
                if core.isMeasuringLatency {
                    ProgressView().controlSize(.small)
                    Text(core.automaticLatencyTotal > 0 ? "测试中… \(core.automaticLatencyTotal - core.automaticLatencyRemaining)/\(core.automaticLatencyTotal)" : "测试中…")
                        .monospacedDigit().frame(minWidth: 100, alignment: .trailing)
                } else {
                    Label("测试全部", systemImage: "speedometer")
                }
            }
        }
        .glassButton()
        .disabled(!core.canTestNodes || core.isMeasuringLatency)
        .help("测试当前配置的节点延迟，每次最多同时测试 4 个节点")
    }
}

/// Shared layout, colour, type and motion tokens for the macOS interface.
/// See docs/design-language.md for the rules that use them.
enum DS {
    static let gutter: CGFloat = 28
    static let gap: CGFloat = 16
    static let cardPadding: CGFloat = 20
    static let sectionGap: CGFloat = 24
    static let sidebarWidth: CGFloat = 212
    static let navigationRowHeight: CGFloat = 44
    static let dashboardCardHeight: CGFloat = 224
    static let radius: CGFloat = 16
    static let smallRadius: CGFloat = 11
    /// Buttons, fields and segmented controls: macOS-style rounded rectangles.
    static let controlRadius: CGFloat = 9
    /// Control heights: fields, segmented tabs and buttons share one height per size,
    /// so controls standing in a row line up and none reads as squashed.
    static let controlHeight: CGFloat = 34
    static let compactControlHeight: CGFloat = 28
    static let largeControlHeight: CGFloat = 36
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.82)
    /// Entrance: cards rise into place one after another.
    static let entrance = Animation.spring(response: 0.5, dampingFraction: 0.86)

    // MARK: Sapphire palette
    //
    // One brand blue taken from the app icon, cool-tinted neutrals in fixed steps, and
    // muted state colours tuned to sit beside it. Every colour has a light and a dark value.
    //
    //   layer      light      dark
    //   page       #F8F9FB    #111318   window background
    //   surface    #FDFDFE    #1B1E25   cards, lists, sheets
    //   well       ink 4%     ink 5%    tiles and fields inside a card
    //   ink        #14171F    #F2F4F8   titles, labels, important text
    //   ink2       #3E4555    #C9CED9   supporting text
    //   ink3       #7A8294    #8E95A3   hints, placeholders
    //   accent     #2F5BD3    #6C9BFF   action, selection, current page, proxy traffic
    //   solid      #2F5BD3    #3D6FE0   accent fills under white text
    //   ok         #2E8A63    #5BC795   working, direct
    //   warn       #B86E00    #F5AA32   amber warning, readable on light and dark surfaces
    //   fail       #C24A52    #F07A80   failure, reject
    //   info       #1F7F99    #5CC6DB   informational, distinct from the accent
    //
    // State colours are muted so they sit beside the accent instead of competing with it;
    // they colour text and dots, and fill a surface only for a real alert.

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let c = a.bestMatch(from: [.darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }
    private static func hex(_ v: UInt32) -> (CGFloat, CGFloat, CGFloat) {
        (CGFloat((v >> 16) & 0xFF) / 255, CGFloat((v >> 8) & 0xFF) / 255, CGFloat(v & 0xFF) / 255)
    }

    /// Sapphire from the app icon, for text, icons and selection.
    static let accent = dynamic(light: hex(0x2F5BD3), dark: hex(0x6C9BFF))
    /// The accent as a solid fill under white text (primary buttons, badges): the dark-mode
    /// accent is bright for text on black, too light to carry white text.
    static let accentSolid = dynamic(light: hex(0x2F5BD3), dark: hex(0x3D6FE0))
    /// Text inks: ink is titles, labels and every important word — a deep ink, not the
    /// system's translucent label colour; ink2 is helper text; ink3 is the faintest text
    /// allowed (placeholders, hints).
    static let ink = dynamic(light: hex(0x14171F), dark: hex(0xF2F4F8))
    static let ink2 = dynamic(light: hex(0x3E4555), dark: hex(0xC9CED9))
    static let ink3 = dynamic(light: hex(0x7A8294), dark: hex(0x8E95A3))
    /// Border of secondary buttons and fields: visible enough to read as clickable.
    static let stroke = Color.primary.opacity(0.14)

    /// State colour grammar. Blue (accent) is action, selection, current page and proxy
    /// traffic; green is confirmed working or direct; orange is attention; red is failure
    /// or reject; grey is off, unconfigured or no data.
    static let ok = dynamic(light: hex(0x2E8A63), dark: hex(0x5BC795))
    static let warningColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 245 / 255, green: 170 / 255, blue: 50 / 255, alpha: 1)
            : NSColor(srgbRed: 184 / 255, green: 110 / 255, blue: 0, alpha: 1)
    }
    static let warn = Color(nsColor: warningColor)
    static let fail = dynamic(light: hex(0xC24A52), dark: hex(0xF07A80))
    static let off = ink2
    /// Inset fills: one quiet well for tiles and fields, one stronger for hover and pressed.
    static let well = Color.primary.opacity(0.045)
    static let wellStrong = Color.primary.opacity(0.08)
    /// Accent backgrounds: a wash behind guidance and selection, a fill behind icons and chips.
    static let accentWash = accent.opacity(0.07)
    static let accentFill = accent.opacity(0.12)
    /// Informational accents: a calm cyan, distinct from the sapphire action colour.
    static let info = dynamic(light: hex(0x1F7F99), dark: hex(0x5CC6DB))
    /// Logic and port rules: a rose tint, kept apart from the orange of attention.
    static let amber = dynamic(light: hex(0xC2417F), dark: hex(0xFF8CC0))
    /// Rule-family tints, so a list of rules reads at a glance.
    static let violet = dynamic(light: hex(0x6B44B8), dark: hex(0xB89CFF))

    static let page = dynamic(light: hex(0xF9FAFB), dark: hex(0x17191E))
    /// Under a card's glass: a hair lighter than the page, so cards differ by depth, not colour.
    static let cardTint = dynamic(light: hex(0xFCFCFD), dark: hex(0x1E2026))
    /// The bottom of the window backdrop: a touch deeper than `page`.
    static let pageDeep = dynamic(light: hex(0xF5F6F8), dark: hex(0x141619))
    /// The light edge along the top of glass surfaces.
    static let rim = dynamic(light: (1, 1, 1), dark: (1, 1, 1))
    /// How strong that edge is: crisp on light glass, faint on dark.
    static let rimTop = Color(nsColor: NSColor(name: nil) { a in
        NSColor.white.withAlphaComponent(a.bestMatch(from: [.darkAqua]) == .darkAqua ? 0.16 : 0.75)
    })
    static let rimBottom = Color(nsColor: NSColor(name: nil) { a in
        NSColor.white.withAlphaComponent(a.bestMatch(from: [.darkAqua]) == .darkAqua ? 0.03 : 0.15)
    })
    /// The selected sidebar row: a white card on light, a lifted tint on dark.
    static let selection = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.10) : NSColor(srgbRed: 0.992, green: 0.992, blue: 0.996, alpha: 1)
    })
    static let surface = dynamic(light: hex(0xFDFDFE), dark: hex(0x1B1E25))

    /// Typography hierarchy: semibold titles, medium emphasis, regular body and
    /// supporting text. Views choose a role instead of overriding its weight.
    static let title = Font.system(size: 22, weight: .semibold)
    static let sheetTitle = Font.system(size: 18, weight: .semibold)
    static let display = Font.system(size: 20, weight: .semibold)
    static let heading = Font.system(size: 15, weight: .semibold)
    static let navigation = Font.system(size: 14, weight: .medium)
    static let navigationSelected = Font.system(size: 14, weight: .semibold)
    static let label = Font.system(size: 14, weight: .regular)
    static let labelStrong = Font.system(size: 14, weight: .medium)
    static let small = Font.system(size: 13, weight: .regular)
    static let smallStrong = Font.system(size: 13, weight: .medium)
    static let caption = Font.system(size: 12, weight: .regular)
    static let code = Font.system(size: 12, weight: .regular, design: .monospaced)
    static let codeStrong = Font.system(size: 12, weight: .medium, design: .monospaced)
    static func figure(_ size: CGFloat) -> Font { .system(size: size, weight: .medium).monospacedDigit() }
}

/// Solid page colour: a quiet off-white in light mode, deep graphite in dark mode.
/// The window background: the page colour lit by two very soft glows, so glass surfaces
/// have something to refract and the layers read apart. Static, so it costs nothing to draw.
struct Backdrop: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage(GlassAmount.key) private var amount = GlassAmount.standard
    var body: some View {
        // The desktop under the window's blur, under a wash of the page: opaque at 0; at 1 the
        // wash is gone and the blur is half strength, so the desktop shows clearly.
        ZStack {
            BehindWindowBlur().opacity(GlassAmount.windowBlur(amount))
            solid.opacity(GlassAmount.windowWash(amount))
        }
        .ignoresSafeArea()
    }

    private var solid: some View {
        let dark = scheme == .dark
        return LinearGradient(colors: [DS.page, DS.pageDeep], startPoint: .top, endPoint: .bottom)
            .overlay {
                // The faintest trace of the accent at the top, spread across the whole window.
                GeometryReader { g in
                    RadialGradient(colors: [DS.accent.opacity(dark ? 0.035 : 0.02), .clear], center: UnitPoint(x: 0.5, y: 0),
                                   startRadius: 0, endRadius: max(g.size.width, g.size.height))
                }
            }
            .ignoresSafeArea()
    }
}

/// Keeps every scroll view in its window on thin overlay scrollers, even with a mouse attached:
/// the always-visible legacy scroller draws its own grey track down the side of the page.
final class OverlayScrollerHost: NSView {
    var vivid = true
    private var observer: NSObjectProtocol?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        guard let window else { return }
        // Configure the window the moment the view joins it, before it is first drawn, so it never
        // flashes the system's opaque white background.
        Self.configure(window, vivid: vivid)
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak window] _ in
            MainActor.assumeIsolated {
                guard let root = window?.contentView?.superview else { return }
                Self.apply(root)
            }
        }
        Self.apply(window.contentView?.superview ?? self)
    }
    static func configure(_ window: NSWindow, vivid: Bool) {
        // A sheet's frame draws the system's opaque sheet frost under its content; hide it so
        // the sheet's own glass (see SheetSurface) is what shows.
        if vivid, window.isSheet, let frame = window.contentView?.superview {
            for case let effect as NSVisualEffectView in frame.subviews { effect.isHidden = true }
        }
        if window.isOpaque == vivid { window.isOpaque = !vivid }
        let background: NSColor = vivid ? .clear : .windowBackgroundColor
        if window.backgroundColor != background { window.backgroundColor = background }
    }
    private static func apply(_ view: NSView) {
        if let scroll = view as? NSScrollView, scroll.scrollerStyle != .overlay {
            // Switching the scroller style relays out the clip view; keep the reading position.
            let origin = scroll.contentView.bounds.origin
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        for child in view.subviews { apply(child) }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

/// Makes the hosting window transparent for the vivid glass style, opaque otherwise.
struct WindowGlass: NSViewRepresentable {
    var vivid: Bool
    func makeNSView(context: Context) -> OverlayScrollerHost {
        let host = OverlayScrollerHost(); host.vivid = vivid; return host
    }
    func updateNSView(_ view: OverlayScrollerHost, context: Context) {
        view.vivid = vivid
        if let window = view.window { OverlayScrollerHost.configure(window, vivid: vivid) }
    }
}





extension View {
    /// A page's scroll area fades out over its top few points, so content scrolling up under
    /// the page header melts away instead of stopping on a hard line.
    func fadeScrollTop(_ height: CGFloat = 18) -> some View { modifier(FadeScrollTop(height: height)) }
}

struct FadeScrollTop: ViewModifier {
    let height: CGFloat
    func body(content: Content) -> some View {
        content.mask {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0), .black], startPoint: .top, endPoint: .bottom).frame(height: height)
                Color.black
            }
        }
    }
}

extension View {
    /// No system window title in the toolbar (macOS 15+); pages carry their own titles.
    @ViewBuilder
    func removingToolbarTitle() -> some View {
        if #available(macOS 15, *) { toolbar(removing: .title) } else { navigationTitle("") }
    }
}

/// Apple's GlassEffectContainer around a page: its glass surfaces render together, so they
/// share one sampling of the backdrop and blend where they meet (macOS 26; plain before).
struct GlassGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: 16) { content }
        } else {
            content
        }
    }
}

/// The window's own frosted glass over the desktop and other windows.
struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .underWindowBackground
        view.state = .followsWindowActiveState
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// A search field shaped like the other glass controls.
struct SearchField: View {
    @FocusState private var focused: Bool
    let prompt: String
    @Binding var text: String
    var width: CGFloat = 240
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(DS.ink2)
            ZStack(alignment: .leading) {
                if text.isEmpty { Text(prompt).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail).allowsHitTesting(false) }
                TextField("", text: $text).textFieldStyle(.plain)
                    .focused($focused).accessibilityLabel(L(prompt))
                    .onExitCommand { text = ""; focused = false }
            }
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(DS.ink3) }
                    .buttonStyle(.plain).accessibilityLabel("清除搜索")
            }
        }
        .background {
            Button("") { focused = true }.keyboardShortcut("f").hidden().accessibilityHidden(true)
        }
        .font(DS.label)
        .padding(.horizontal, 12)
        .frame(width: width, height: DS.controlHeight)
        .liquidGlass(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        // While it filters, a ring says the list is narrowed.
        .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
            .strokeBorder(!text.isEmpty ? DS.accent.opacity(0.7) : focused ? DS.accent.opacity(0.45) : Color.clear, lineWidth: 1.5))
        .animation(DS.spring, value: text.isEmpty)
        .animation(.easeOut(duration: 0.18), value: focused)
    }
}

/// Segmented control: a Liquid Glass track whose selected segment is a tinted glass
/// thumb that slides between options.
struct GlassSegmented<T: Hashable>: View {
    let options: [(T, String, String?)]
    @Binding var selection: T
    @Namespace private var ns
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title, icon in
                let on = value == selection
                Button { withAnimation(DS.spring) { selection = value } } label: {
                    HStack(spacing: 5) {
                        if let icon { Image(systemName: icon).font(.system(size: 12, weight: .semibold)) }
                        Text(title)
                    }
                    .font((on ? DS.smallStrong : DS.small))
                    .foregroundStyle(on ? DS.accent : DS.ink)
                    .frame(maxWidth: .infinity).frame(height: DS.controlHeight - 4)
                    .background {
                        if on {
                            Color.clear.wellSurface(DS.surface, in: RoundedRectangle(cornerRadius: DS.controlRadius - 2, style: .continuous))
                                .shadow(color: .black.opacity(0.08), radius: 1.5, y: 0.5)
                                .glassSurface(RoundedRectangle(cornerRadius: DS.controlRadius - 2, style: .continuous))
                                .matchedGeometryEffect(id: "thumb", in: ns)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: DS.controlRadius - 2, style: .continuous))
                }
                .buttonStyle(PressableStyle())
            }
        }
        .padding(2)
        .wellSurface(DS.wellStrong, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        .glassSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
    }
}

extension View {
    /// Header above the pane's content; content scrolls under nothing, so headers stay crisp on glass.
    func paneHeader<H: View>(@ViewBuilder _ header: () -> H) -> some View {
        VStack(spacing: 0) { header(); self }.alignPageScrollContent()
    }

    /// Content surface. On macOS 26 a Liquid Glass card over a light surface tint, so text keeps
    /// its contrast; before that a crisp card with a hairline and a soft shadow. `material: false`
    /// keeps the plain card for long scrolling tables, where live glass would cost frames.
    func glass(radius: CGFloat = DS.radius, highlighted: Bool = false, material: Bool = true) -> some View {
        modifier(CardSurface(radius: radius, highlighted: highlighted, material: material))
    }

    /// Liquid Glass for the control layer (macOS 26+), frosted material before that.
    @ViewBuilder
    func liquidGlass<S: Shape>(in shape: S, interactive: Bool = false) -> some View {
        if #available(macOS 26, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }

    /// Liquid Glass behind a control that already draws its own fill (macOS 26); nothing before.
    /// The fill stays underneath, so the control keeps its colour and contrast while the glass
    /// adds the refraction, highlight and press response.
    @ViewBuilder
    func glassSurface<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false, enabled: Bool = true, clear: Bool = false) -> some View {
        if #available(macOS 26, *), enabled {
            // `clear` is the see-through variant, for surfaces on the glass window itself.
            let kind = clear ? Glass.clear : Glass.regular
            let base = tint.map { kind.tint($0) } ?? kind
            glassEffect(interactive ? base.interactive() : base, in: shape)
        } else {
            self
        }
    }

    /// Apple's clear Liquid Glass tinted with `tint` (a plain fill before macOS 26).
    func liquidSurface<S: Shape>(_ shape: S, tint: Color, interactive: Bool = false) -> some View {
        modifier(LiquidSurface(shape: shape, tint: tint, interactive: interactive))
    }

    /// A solid surface (panel, thumb, bar) whose fill follows the glass slider.
    func surfaceFill<S: Shape>(_ color: Color, in shape: S) -> some View {
        modifier(SurfaceFill(color: color, shape: shape))
    }
    /// A rectangular fill inside a rounded card (table headers, panels). Plain colour on the
    /// slider's curve rather than glass: glass renders outside its parent's clip, so it would
    /// poke square corners out of the card it sits in.
    func surfaceFill(_ color: Color) -> some View {
        modifier(PlainFill(color: color))
    }

    /// A well, tile or selection fill that follows the glass slider.
    func wellSurface<S: Shape>(_ fill: Color, in shape: S) -> some View {
        modifier(WellSurface(fill: fill, shape: shape))
    }

    /// Glass push button; `prominent` tints it with the accent colour.
    @ViewBuilder
    func glassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if prominent { buttonStyle(PrimaryCapsuleStyle()) } else { buttonStyle(SecondaryCapsuleStyle()) }
        } else {
            if prominent { buttonStyle(PrimaryCapsuleStyle()) } else { buttonStyle(SecondaryCapsuleStyle()) }
        }
    }

    /// A glass container for tables, lists and editors, inset by the gutter.
    func glassPanel() -> some View {
        scrollContentBackground(.hidden)
            .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
            .glass(material: false)
            .entrance(0)
            .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
    }
}


/// A 26pt round icon button: accent when it starts something, quiet grey otherwise.
struct RoundIconStyle: ButtonStyle {
    var prominent = false
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(prominent ? Color.white : DS.ink2)
            .frame(width: 30, height: 30)
            .background(prominent ? AnyShapeStyle(DS.accent.gradient) : AnyShapeStyle(Color.primary.opacity(hovering ? 0.13 : 0.08)), in: Circle())
            .scaleEffect(configuration.isPressed ? 0.9 : hovering ? 1.06 : 1)
            .animation(DS.spring, value: configuration.isPressed)
            .animation(DS.spring, value: hovering)
            .onHover { hovering = $0 }
    }
}

/// Every plain, tappable surface (rows, tiles, segments) sinks slightly while pressed.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(DS.spring, value: configuration.isPressed)
    }
}

/// The one filled button: a soft accent capsule with white text.
struct PrimaryCapsuleStyle: ButtonStyle {
    /// The page's main action (start/stop on the home page) is one size up.
    var large = false
    /// Stretch to the container's width (a form's main action).
    var fill = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(large ? DS.labelStrong : DS.smallStrong)
            .lineLimit(1).fixedSize(horizontal: !fill, vertical: true)
            .foregroundStyle(.white)
            .padding(.horizontal, large ? 18 : 14).padding(.vertical, 4)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: large ? DS.largeControlHeight : DS.controlHeight)
            .background(DS.accentSolid.opacity(enabled ? 1 : 0.4), in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .glassSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), tint: enabled ? DS.accentSolid : nil, interactive: enabled)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(DS.spring, value: configuration.isPressed)
    }
}

/// The secondary button: surface fill, a visible border and full-strength text, so it
/// reads as clickable next to helper text. Disabled is clearly faded (say why in `.help`).
struct SecondaryCapsuleStyle: ButtonStyle {
    var large = false
    /// Stretch to the container's width (dialog actions).
    var fill = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.glassAmount) private var amount
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(large ? DS.labelStrong : DS.smallStrong)
            .lineLimit(1).fixedSize(horizontal: !fill, vertical: true)
            .foregroundStyle(DS.ink)
            .padding(.horizontal, large ? 18 : 14).padding(.vertical, 4)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: large ? DS.largeControlHeight : DS.controlHeight)
            .liquidSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous),
                           tint: (hovering && enabled ? DS.wellStrong : DS.surface).opacity(GlassAmount.tint(amount)), interactive: enabled)
            .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).strokeBorder(DS.stroke, lineWidth: 1))
            .glassSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), interactive: enabled)
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.55)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(DS.spring, value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

/// Big pane title with optional trailing controls, at the top of every pane.
struct PaneHeader<Trailing: View>: View {
    let title: String
    var subtitle: String?
    var compact = false
    @ViewBuilder var trailing: Trailing
    var body: some View {
        if compact {
            HStack(spacing: 12) {
                Text(title).font(DS.labelStrong)
                if let subtitle { Text(subtitle).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1) }
                Spacer(minLength: 8)
                HStack(spacing: 8) { trailing }.glassButton()
            }.padding(.horizontal, 14).padding(.vertical, 10)
        } else {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 16) {
                heading
                Spacer(minLength: 12)
                HStack(spacing: 8) { trailing }.glassButton().fixedSize()
            }
            VStack(alignment: .leading, spacing: 12) {
                heading
                HStack(spacing: 8) { trailing }.glassButton()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, DS.gutter).padding(.top, 18).padding(.bottom, 22)
        .alignedWithPageScroll()
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 2) {
                Text(title).font(DS.title).tracking(-0.3)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(DS.small).monospacedDigit().foregroundStyle(DS.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
        }
    }
}

extension PaneHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, compact: Bool = false) { self.init(title: title, subtitle: subtitle, compact: compact) { EmptyView() } }
}

/// Rounded card on the pane background.
struct CardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(DS.cardPadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .glass()
    }
}

extension View {
    func card() -> some View { modifier(CardModifier()) }
}

/// A page fades and rises a few points into place when it opens.
struct PaneAppear: ViewModifier {
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 8)
            .scaleEffect(shown ? 1 : 0.992, anchor: .top)
            .onAppear { withAnimation(.smooth(duration: 0.2)) { shown = true } }
    }
}

/// Content rises into place when a pane opens, each piece a beat after the last.
struct Entrance: ViewModifier {
    let index: Int
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 14)
            .onAppear { withAnimation(DS.entrance.delay(Double(min(index, 12)) * 0.045)) { shown = true } }
    }
}

extension View {
    func entrance(_ index: Int) -> some View { modifier(Entrance(index: index)) }
}


/// Card caption with a tinted symbol, e.g. "↑ 上传".
struct CardTitle: View {
    let text: String
    let icon: String
    var body: some View {
        Label {
            Text(text).font(DS.heading).foregroundStyle(DS.ink2)
        } icon: {
            Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(DS.ink3)
        }
        .labelStyle(BadgeLabelStyle())
    }
}

struct BadgeLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) { configuration.icon; configuration.title }
    }
}

/// Section heading in the System Settings manner: small, secondary, above a group of cards.
struct SectionTitle: View {
    let text: String
    var color: Color = .secondary
    var body: some View {
        Text(text).font(DS.heading).monospacedDigit().foregroundStyle(DS.ink2)
            .padding(.top, 8).padding(.bottom, 2).padding(.leading, 1)
    }
}

/// A figure with its unit set right after it ("9.3 MB/s"). The pair reserves `width`
/// so neighbours don't shift as digits change, but the unit always hugs the number.
struct BigNumber: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: String
    var unit: String = ""
    var width: CGFloat = 120
    var size: CGFloat = 24
    var body: some View {
        // Figure and unit stay within a 3:2 size ratio so the unit reads as part of the value.
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            AnimatedMetricNumber(value: Double(value) ?? 0, decimals: value.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first?.count ?? 0)
                .id(unit).font(DS.figure(size)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65)
            if !unit.isEmpty {
                Text(unit).font(DS.labelStrong).foregroundStyle(DS.ink2).fixedSize()
            }
        }
        .frame(width: width, alignment: .leading)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.65), value: value)
    }
}

/// The displayed number interpolates between samples. A unit change starts a new
/// number view, so KB and MB are never interpolated as if they were the same unit.
struct AnimatedMetricNumber: View, Animatable {
    var value: Double
    var decimals = 0
    var animatableData: Double {
        get { value }
        set { value = newValue }
    }
    var body: some View {
        Text(String(format: "%.*f", max(0, min(decimals, 2)), value.isFinite ? max(0, value) : 0))
    }
}

/// "12.3 KB/s" split into number and unit for big displays.
func splitRate(_ bytes: Double) -> (String, String) {
    let s = formatBytes(bytes)
    let parts = s.split(separator: " ")
    return (String(parts.first ?? ""), parts.count > 1 ? "\(parts[1])/s" : "KB/s")
}

func splitBytes(_ bytes: Double) -> (String, String) {
    let parts = formatBytes(bytes).split(separator: " ")
    return (String(parts.first ?? ""), parts.count > 1 ? String(parts[1]) : "KB")
}

// MARK: activity

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

// MARK: overview

struct OverviewView: View {
    @EnvironmentObject var core: Core


    /// The group at the top of the viewport; setting it scrolls there.
    @State private var section: SettingsSection?

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.sectionGap) {
                    SettingsGroup(title: "账户与授权") {
                        AccountSettingsCard()
                    }.entrance(0).id(SettingsSection.account)
                    SettingsGroup(title: "网络接管") {
                        FeatureCard(icon: "network", title: "系统代理",
                                    detail: "接管遵循系统代理设置的应用，适合日常使用",
                                    isOn: Binding(get: { core.displayedSystemProxyOn }, set: { core.setSystemProxy($0) }),
                                    status: core.pendingTakeover != nil
                                        ? (core.displayedSystemProxyOn ? "系统代理正在接管" : "未设置为系统代理") : core.systemProxyOn
                                        ? (core.state == .running ? "系统代理正在接管" : "已开启，内核未运行")
                                        : (core.otherSystemProxy ?? "未设置为系统代理"),
                                    statusOn: core.displayedSystemProxyOn && core.displayedCoreState == .running,
                                    statusTone: core.pendingTakeover == nil && core.systemProxyOn && core.state != .running ? DS.warn : nil)
                            .disabled(!core.canRequestTakeover || (core.summary.httpListen == nil && core.summary.socksListen == nil))
                        FeatureCard(icon: "shield.lefthalf.filled", title: "增强模式",
                                    detail: "同时接管不遵循系统代理的应用，需要管理员授权",
                                    isOn: Binding(get: { core.displayedEnhancedModeOn }, set: { core.requestEnhancedMode($0) }),
                                    status: core.displayedEnhancedModeOn ? "增强模式与系统代理已激活" : "未启用",
                                    statusOn: core.displayedEnhancedModeOn)
                            .disabled(!core.canRequestTakeover)
                        HelperSettingsCard()
                    }.entrance(0).id(SettingsSection.network)
                    SettingsGroup(title: "代理服务") {
                        FeatureCard(icon: "server.rack", title: "HTTP & SOCKS5 代理",
                                    detail: "为其他应用提供本机 HTTP 和 SOCKS5 代理",
                                    status: [core.summary.httpListen.map { "HTTP :\(SystemProxy.split($0).map { String($0.1) } ?? $0)" },
                                         core.summary.socksListen.map { "SOCKS5 :\(SystemProxy.split($0).map { String($0.1) } ?? $0)" }]
                                        .compactMap { $0 }.joined(separator: " · ").ifEmpty("已禁用"),
                                    statusOn: core.state == .running && (core.summary.httpListen != nil || core.summary.socksListen != nil),
                                    accessory: AnyView(copyAddressButtons))
                        FeatureCard(icon: "terminal", title: "控制 API",
                                    detail: "用于切换策略、读取流量和测试规则",
                                    status: core.summary.apiPort.map { "127.0.0.1:\($0)" } ?? "未配置（应用需要它）",
                                    statusOn: core.state == .running && core.summary.apiPort != nil)
                        SettingsRow(icon: "doc.text", title: "当前配置", detail: core.activeProfileName ?? URL(fileURLWithPath: core.configPath).deletingPathExtension().lastPathComponent) {
                            Button("显示文件") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) }
                                .glassButton().help(core.configPath)
                        }
                    }.entrance(2).id(SettingsSection.service)
                    SettingsGroup(title: "通用") {
                        FeatureCard(icon: "power", title: "打开应用时开启代理",
                                    detail: "自动开启上次使用的系统代理或增强模式",
                                    isOn: $core.autoStart,
                                    status: core.autoStart ? "已启用" : "已禁用", statusOn: core.autoStart)
                        LoginItemCard()
                        UpdateSettingsCard()
                    }.entrance(2).id(SettingsSection.general)
                    SettingsGroup(title: "外观与语言") {
                        AppearanceCard()
                        GlassStyleCard()
                        LanguageCard()
                    }.entrance(3).id(SettingsSection.appearance)
                    SettingsGroup(title: "应用入口") {
                        ApplicationVisibilitySettingsCard()
                    }.id(SettingsSection.entry)
                    SettingsGroup(title: "菜单栏") {
                        MenuBarSettingsCard()
                    }.entrance(4).id(SettingsSection.menuBar)
                    SettingsGroup(title: "诊断") {
                        DiagnosticsSettingsCard()
                    }.entrance(5).id(SettingsSection.diagnostics)
                }
                .scrollTargetLayout()
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
            }.fadeScrollTop()
            .scrollPosition(id: $section, anchor: .top)
            .paneHeader {
                VStack(alignment: .leading, spacing: 0) {
                    PaneHeader(title: Pane.overview.title, subtitle: Pane.overview.subtitle)
                    SettingsJumpBar(current: section) { target in
                        withAnimation(.smooth(duration: 0.45)) { section = target }
                    }
                    .padding(.horizontal, DS.gutter).padding(.top, -10).padding(.bottom, 12)
                }
            }
            .task {
                if E2ELaunch.current?.destination == "settings-maintenance" {
                    try? await Task.sleep(for: .seconds(2))
                    section = .general
                }
            }
        }
    }
}

extension OverviewView {
    /// Icon buttons that copy the proxy addresses for use in other apps.
    @ViewBuilder var copyAddressButtons: some View {
        HStack(spacing: 6) {
            if let listen = core.summary.httpListen, let (host, port) = SystemProxy.split(listen) {
                Button { copyText("http://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(port)") } label: {
                    Label("HTTP", systemImage: "doc.on.doc")
                }.glassButton().help("复制 HTTP 代理地址")
            }
            if let listen = core.summary.socksListen, let (host, port) = SystemProxy.split(listen) {
                Button { copyText("socks5://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(port)") } label: {
                    Label("SOCKS5", systemImage: "doc.on.doc")
                }.glassButton().help("复制 SOCKS5 代理地址")
            }
        }
    }
}

/// How strong Sluice's Liquid Glass is, from 0 to 1, set with the slider in Settings › Appearance.
/// Every property follows the slider linearly, so the change is even across its whole range:
///   0  flat — cards are the page colour, no rim, no shadow; the window is opaque.
///   1  glass — the window is clear frosted glass over the desktop, and cards and every other
///      component are transparent Liquid Glass on it.
enum GlassAmount {
    static let key = "glassAmount"
    static let standard = 0.5

    /// Every surface's tint over its glass, and the page colour over the desktop: both run
    /// from solid at 0 to a thin veil at 1 along the same straight line, so the whole window
    /// changes together.
    static func tint(_ a: Double) -> Double { 1 - 0.88 * a }
    static func windowWash(_ a: Double) -> Double { 1 - a }
    /// The window's own blur of the desktop: full at 0, half at 1.
    static func windowBlur(_ a: Double) -> Double { 1 - 0.5 * a }
    /// Rim highlight and drop shadow.
    static func depth(_ a: Double) -> Double { 0.12 + 0.88 * a }
    static func label(_ a: Double) -> String { a < 0.34 ? "清晰" : a < 0.67 ? "通透" : "玻璃" }
}

private struct GlassAmountKey: EnvironmentKey { static let defaultValue = GlassAmount.standard }
extension EnvironmentValues {
    var glassAmount: Double {
        get { self[GlassAmountKey.self] }
        set { self[GlassAmountKey.self] = newValue }
    }
}

/// A card on the glass curve. Low on the slider it is the page colour itself, so cards and
/// background are one surface; going up its fill thins out and Liquid Glass, a light rim and a
/// soft shadow take over, until at the top it is clear glass on the glass window. Hovering
/// brightens the rim and lifts it a little; highlighted cards get an accent glow.
private struct CardSurface: ViewModifier {
    let radius: CGFloat
    let highlighted: Bool
    let material: Bool
    @Environment(\.glassAmount) private var amount
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let dark = scheme == .dark
        // Long scrolling tables keep a floor of tint so rows stay readable.
        let tint = material ? GlassAmount.tint(amount) : max(0.6, GlassAmount.tint(amount))
        let depth = GlassAmount.depth(amount)
        content
            // The page's own colour, so at the flat end card and page are one tone.
            // At the flat end a layer of the page colour sits over the glass, so the card is the
            // page tone exactly (tinted glass alone renders a shade darker); it fades as the
            // slider rises and the glass shows through.
            .background(DS.page.opacity(material ? GlassAmount.windowWash(amount) : 0), in: shape)
            // Content such as table headers keeps to the card's rounded corners.
            .clipShape(shape)
            .liquidSurface(shape, tint: DS.page.opacity(tint))
            .overlay {
                // Specular rim: bright along the top, fading down the sides.
                shape.strokeBorder(LinearGradient(colors: [DS.rimTop.opacity(depth * (hovering ? 1.2 : 1)), DS.rimBottom.opacity(depth)],
                                                  startPoint: .top, endPoint: .bottom), lineWidth: 0.9)
                if highlighted {
                    shape.strokeBorder(DS.accent.opacity(0.75), lineWidth: 1.5)
                        .shadow(color: DS.accent.opacity(0.3), radius: 8)
                }
            }
            .shadow(color: .black.opacity((dark ? 0.32 : 0.07) * depth + (hovering ? 0.025 : 0)),
                    radius: 3 + 11 * depth + (hovering ? 4 : 0), y: 1 + 2.5 * depth)
            .scaleEffect(hovering ? 1.002 : 1)
            .onHover { inside in withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { hovering = inside } }
    }
}

/// Apple's Liquid Glass surface: one clear glass layer tinted with the surface's own colour.
/// The glass keeps its lensing, edge highlights and press response at every slider position;
/// only the tint thins out, so transparency changes without the material changing kind.
/// Before macOS 26 the tint is drawn as a plain fill.
private struct LiquidSurface<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color
    var interactive = false
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(interactive ? Glass.clear.tint(tint).interactive() : Glass.clear.tint(tint), in: shape)
        } else {
            content.background(tint, in: shape)
        }
    }
}

/// Any solid surface — panel, thumb, bar — on the same curve, as tinted glass.
private struct SurfaceFill<S: Shape>: ViewModifier {
    let color: Color
    let shape: S
    @Environment(\.glassAmount) private var amount
    func body(content: Content) -> some View {
        content.liquidSurface(shape, tint: color.opacity(GlassAmount.tint(amount)))
    }
}

private struct PlainFill: ViewModifier {
    let color: Color
    @Environment(\.glassAmount) private var amount
    func body(content: Content) -> some View {
        content.background(color.opacity(GlassAmount.tint(amount)))
    }
}

/// Wells, tiles and selections: their own colour as the glass tint, on the same curve, with a
/// fine highlight along the edge.
private struct WellSurface<S: Shape>: ViewModifier {
    let fill: Color
    let shape: S
    @Environment(\.glassAmount) private var amount
    func body(content: Content) -> some View {
        content
            .liquidSurface(shape, tint: fill.opacity(GlassAmount.tint(amount)))
            .overlay(shape.stroke(DS.rimTop.opacity(0.25 + 0.45 * amount), lineWidth: 0.6))
    }
}

/// Glass strength: a slider from calm to the window itself turning to glass.
struct GlassStyleCard: View {
    @AppStorage(GlassAmount.key) private var amount = GlassAmount.standard
    var body: some View {
        SettingsRow(icon: "drop.circle", title: "玻璃效果",
                    detail: amount >= 0.67 ? "窗口和卡片都是透明玻璃，透出桌面" : amount >= 0.34 ? "卡片和控件呈半透明玻璃质感" : "卡片与背景融为一体，最清晰") {
            HStack(spacing: 10) {
                Image(systemName: "square.fill").font(.system(size: 11)).foregroundStyle(DS.ink3)
                Slider(value: $amount, in: 0...1)
                    .frame(width: 180)
                    .tint(DS.accent)
                Image(systemName: "drop.halffull").font(.system(size: 13)).foregroundStyle(DS.accent)
                Text(L(GlassAmount.label(amount))).font(DS.smallStrong).foregroundStyle(DS.ink2)
                    .frame(width: 34, alignment: .leading)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.15), value: GlassAmount.label(amount))
            }
            .frame(width: 260)
        }
    }
}

/// A new version found in the background, said once at the top of the window: glass pill,
/// a button to see what's new, and a close button that hides it until the next version.
struct UpdateAvailableBanner: View {
    @ObservedObject private var updater = Updater.shared
    @AppStorage("update.dismissedVersion") private var dismissed = ""
    var body: some View {
        if let version = updater.availableVersion, version != dismissed {
            HStack(spacing: 9) {
                Image(systemName: "sparkles").foregroundStyle(DS.accent)
                    .symbolEffect(.bounce, value: version)
                Text(updater.availableReady ? String(format: L("Sluice %@ 已下载，退出时自动安装"), version) : String(format: L("Sluice %@ 已发布"), version))
                    .font(DS.smallStrong).foregroundStyle(DS.ink)
                Button(updater.availableReady ? "立即安装" : "查看更新") { updater.showAvailable() }
                    .glassButton(prominent: true).controlSize(.small)
                Button { withAnimation(DS.spring) { dismissed = version } } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(DS.ink3)
                }
                .buttonStyle(.plain).help("暂不提示这个版本")
            }
            .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 4)
            .background(DS.accent.opacity(0.08), in: Capsule())
            .overlay(Capsule().strokeBorder(DS.accent.opacity(0.25), lineWidth: 0.5))
            .liquidGlass(in: Capsule())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DS.gutter).padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// The groups of the settings page, in order, for the jump bar.
enum SettingsSection: String, CaseIterable, Hashable {
    case account, network, service, general, appearance, entry, menuBar, diagnostics
    var title: String {
        switch self {
        case .account: "账户"
        case .network: "网络接管"
        case .service: "代理服务"
        case .general: "通用"
        case .appearance: "外观"
        case .entry: "应用入口"
        case .menuBar: "菜单栏"
        case .diagnostics: "诊断"
        }
    }
    var icon: String {
        switch self {
        case .account: "person.crop.circle"
        case .network: "network"
        case .service: "server.rack"
        case .general: "gearshape"
        case .appearance: "paintbrush"
        case .entry: "dock.rectangle"
        case .menuBar: "menubar.rectangle"
        case .diagnostics: "stethoscope"
        }
    }
}

/// Jumps to a settings group and shows which one is on screen. The capsules sit on Liquid
/// Glass (macOS 26; frosted before); the highlight slides between them.
struct SettingsJumpBar: View {
    /// The group currently at the top of the page.
    var current: SettingsSection?
    var jump: (SettingsSection) -> Void
    @Namespace private var highlight

    var body: some View {
        // Full names when they fit, icons alone (with tooltips) in a narrow window.
        ViewThatFits(in: .horizontal) {
            bar(labels: true)
            bar(labels: false)
        }
    }

    private func bar(labels: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(SettingsSection.allCases, id: \.self) { section in
                let on = (current ?? .account) == section
                Button { jump(section) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: section.icon).font(.system(size: 11.5, weight: .semibold))
                        if labels { Text(L(section.title)).lineLimit(1).fixedSize() }
                    }
                    .font(on ? DS.smallStrong : DS.small)
                    .foregroundStyle(on ? DS.accent : DS.ink2)
                    .padding(.horizontal, labels ? 11 : 9).frame(height: 28)
                    .background {
                        if on {
                            Capsule().fill(DS.accent.opacity(0.12))
                                .overlay(Capsule().strokeBorder(DS.accent.opacity(0.22), lineWidth: 0.5))
                                .matchedGeometryEffect(id: "selection", in: highlight)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(PressableStyle())
                .help(L(section.title))
                .accessibilityLabel(L(section.title))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .surfaceFill(DS.surface.opacity(0.6), in: Capsule())
        .liquidGlass(in: Capsule())
        .animation(DS.spring, value: current)
        .fixedSize()
    }
}

/// One settings row: icon, title and one-line explanation on the left; status, actions and
/// the switch on the right. Rows sit in a SettingsGroup, like macOS System Settings.
struct FeatureCard: View {
    var icon: String = "circle"
    let title: String
    let detail: String
    var isOn: Binding<Bool>?
    let status: String
    let statusOn: Bool
    var statusTone: Color? = nil
    /// Small actions shown before the switch (e.g. copy buttons).
    var accessory: AnyView?

    var body: some View {
        SettingsRow(icon: icon, title: title, detail: detail) {
            HStack(spacing: 12) {
                StatusBadge(text: status, tone: statusTone ?? (statusOn ? DS.ok : .secondary))
                    // Shrinks (and truncates) before the buttons beside it do, so narrow windows
                    // never push the row's controls off the card.
                    .frame(minWidth: 60, maxWidth: 210, alignment: .trailing).layoutPriority(-1).help(status)
                if let accessory { accessory.fixedSize() }
                if let isOn { Toggle(title, isOn: isOn).toggleStyle(.switch).labelsHidden().tint(DS.accent) }
            }
        }
    }
}

/// A single alignment system for every settings group. Descriptions wrap on the
/// left; switches, pickers and actions keep their trailing edge on the right.
struct SettingsRow<Controls: View>: View {
    let icon: String
    let title: String
    let detail: String
    @ViewBuilder var controls: Controls
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            IconTile(symbol: icon, size: 30)
                .scaleEffect(hovering ? 1.06 : 1)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(DS.labelStrong)
                if !detail.isEmpty {
                    Text(detail).font(DS.small).foregroundStyle(DS.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(minWidth: 130, idealWidth: 130, maxWidth: .infinity, alignment: .leading)
            controls
        }
        .padding(.horizontal, DS.cardPadding).padding(.vertical, 16)
        .frame(minHeight: 80)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        // A quiet hover wash marks the row under the pointer, so it's clear which control
        // belongs to which explanation.
        .background {
            RoundedRectangle(cornerRadius: DS.radius - 4, style: .continuous)
                .fill(DS.well.opacity(hovering ? 1 : 0))
                .padding(4)
        }
        .onHover { inside in withAnimation(.easeOut(duration: 0.16)) { hovering = inside } }
    }
}

/// A titled card of settings rows with hairlines between them.
struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(DS.heading).foregroundStyle(DS.ink2).padding(.leading, 4)
            VStack(spacing: 0) {
                _VariadicView.Tree(DividedRows()) { content }
            }
            .glass()
        }
    }
}

private struct DividedRows: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        ForEach(children) { child in
            child
            if child.id != last { Divider().padding(.leading, DS.cardPadding + 40).opacity(0.6) }
        }
    }
}

struct AppearanceCard: View {
    @AppStorage("appearance") private var appearance = Appearance.system
    var body: some View {
        SettingsRow(icon: appearance.icon, title: "外观", detail: "Sluice 窗口使用的颜色模式") {
            GlassSegmented(options: Appearance.allCases.map { ($0, $0.title, $0.icon) }, selection: $appearance)
                .frame(width: 260)
        }
    }
}

/// Interface language. Applying it relaunches Sluice so every window and menu switches.
struct LanguageCard: View {
    @State private var pending: AppLanguage?
    private let current = AppLanguage.current
    var body: some View {
        SettingsRow(icon: "globe", title: "语言", detail: "界面语言，切换后重新打开 Sluice") {
            GlassSegmented(options: AppLanguage.allCases.map { ($0, $0.title, nil) },
                           selection: Binding(get: { pending ?? current }, set: { if $0 != current { pending = $0 } }))
                .frame(width: 260)
        }
        .confirmationDialog("切换语言需要重新打开 Sluice", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible) {
            Button("立即重新打开") { pending?.apply() }
            Button("取消", role: .cancel) { pending = nil }
        } message: { Text("代理会短暂断开；重新打开后，按「打开应用时开启代理」的设置恢复") }
    }
}

struct MenuBarSettingsCard: View {
    @AppStorage("menuBarDisplayMode") private var displayMode = MenuBarDisplayMode.iconAndSpeed
    @AppStorage("menuBarShowOutboundMode") private var showOutboundMode = true
    @AppStorage("menuBarDimWhenNotProxying") private var dimWhenNotProxying = true

    var body: some View {
        VStack(spacing: 0) {
            SettingsRow(icon: "menubar.rectangle", title: "显示内容", detail: "选择顶部状态栏显示的内容") {
                Picker("菜单栏显示", selection: $displayMode) {
                    ForEach(MenuBarDisplayMode.allCases) { Text($0.title).tag($0) }
                }.labelsHidden().controlSize(.large).frame(width: 220)
            }
            Divider().padding(.leading, 64)
            SettingsRow(icon: "arrow.triangle.branch", title: "出站模式", detail: "显示当前的出站模式") {
                Toggle("显示当前的出站模式", isOn: $showOutboundMode).labelsHidden().toggleStyle(.switch)
            }
            Divider().padding(.leading, 64)
            SettingsRow(icon: "circle.lefthalf.filled", title: "停用时变灰", detail: "未启用系统代理和增强模式时，将图标显示为灰色") {
                Toggle("未启用系统代理和增强模式时，将图标显示为灰色", isOn: $dimWhenNotProxying)
                    .labelsHidden().toggleStyle(.switch).disabled(!displayMode.showsIcon)
            }
        }.tint(DS.accent)
    }
}

/// "Open at login" via SMAppService; only works for the bundled app (dist/Sluice.app).
struct LoginItemCard: View {
    @State private var enabled = SMAppService.mainApp.status == .enabled
    @State private var error: String?
    var body: some View {
        FeatureCard(icon: "person.crop.circle", title: "登录时打开",
                    detail: SMAppService.mainApp.status == .requiresApproval
                        ? "请在 系统设置 › 通用 › 登录项 中允许 Sluice" : "登录 macOS 时自动打开 Sluice",
                    isOn: Binding(get: { enabled }, set: set),
                    status: error ?? (enabled ? "已启用" : "已禁用"), statusOn: enabled,
                    statusTone: error == nil ? nil : DS.fail)
    }
    private func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        enabled = SMAppService.mainApp.status == .enabled
    }
}

// MARK: policy

/// A policy group with every option laid out, so the current choice, latency and
/// availability compare at a glance. Manual groups switch by clicking an option.
struct GroupSection: View {
    @EnvironmentObject var core: Core
    let group: PolicyGroup
    var expanded: Binding<Bool> = .constant(true)
    var filter = ""
    var interactive = true
    var usage: String? = nil
    var onEdit: (() -> Void)? = nil
    var onCopy: (() -> Void)? = nil
    var onDefault: (() -> Void)? = nil
    var onRule: (() -> Void)? = nil
    var onReferences: (() -> Void)? = nil

    static func kindLabel(_ type: String) -> String {
        switch type {
        case "select": "手动选择"
        case "url-test": "自动测试"
        case "fallback": "故障转移"
        case "load-balance": "负载均衡"
        case "smart": "智能策略"
        case "subnet", "ssid": "网络环境"
        default: type
        }
    }

    private var kindIcon: String {
        switch group.type {
        case "select": "hand.tap"
        case "url-test": "bolt"
        case "fallback": "arrow.uturn.down"
        case "load-balance": "scale.3d"
        case "smart": "sparkles"
        case "subnet", "ssid": "network"
        default: "square.stack"
        }
    }

    var body: some View {
        let failed = group.options.filter { ($0.latencyMs ?? 0) < 0 }.count
        let tested = group.options.filter { $0.latencyMs != nil }.count
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(DS.spring) { expanded.wrappedValue.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                            .font(DS.caption).foregroundStyle(DS.ink2)
                        IconTile(symbol: kindIcon, size: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(subscriptionShortLabel(group.group)).font(DS.heading).lineLimit(1)
                                if let source = PolicyOrganization.importedSource(of: group.group) {
                                    Text(source).font(DS.caption).foregroundStyle(DS.ink2)
                                        .padding(.horizontal, 7).frame(height: 18)
                                        .wellSurface(DS.wellStrong, in: Capsule())
                                }
                            }
                            Text(group.isSelectable ? "\(Self.kindLabel(group.type)) · \(!interactive ? "只读预览" : core.state == .running ? "点击选项切换" : "点击选项测速")" : "\(Self.kindLabel(group.type)) · \(group.selectionDescription)")
                                .font(DS.caption).foregroundStyle(DS.ink2)
                            if group.isSelectable && !expanded.wrappedValue {
                                Text("当前：\(subscriptionShortLabel(group.selected)) · \(group.options.count) 个选项")
                                    .font(DS.caption).foregroundStyle(DS.accent).lineLimit(1)
                            }
                            if let usage { Text(usage).font(DS.caption).foregroundStyle(usage.contains("默认出口") ? DS.accent : DS.ink3) }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(expanded.wrappedValue ? "折叠" : "展开")策略组 \(subscriptionNodeLabel(group.group))")
                .help(expanded.wrappedValue ? "折叠成员列表" : "展开成员列表")
                Spacer(minLength: 8)
                if onEdit != nil || onCopy != nil || onDefault != nil || onRule != nil || onReferences != nil {
                    Menu {
                        if let onEdit { Button("编辑策略组", action: onEdit) }
                        if let onCopy { Button("复制为我的组…", action: onCopy) }
                        if let onDefault { Button("设为默认出口", action: onDefault) }
                        if let onRule { Button("关联专用规则…", action: onRule) }
                        if let onReferences { Divider(); Button("查看引用与执行链", action: onReferences) }
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("\(subscriptionNodeLabel(group.group)) 的操作")
                }
                if tested > 0 {
                    Text(failed == 0 ? "\(tested) 个可用" : "\(tested - failed) 个可用 · \(failed) 个失败")
                        .font(DS.caption).monospacedDigit().foregroundStyle(failed == 0 ? DS.ink2 : failed == tested ? DS.fail : DS.warn)
                }
                if interactive && core.testingGroups.contains(group.group) { ProgressView().controlSize(.small).accessibilityLabel("正在测试") }
                Button(interactive && core.testingGroups.contains(group.group) ? "测试中…" : "测试") { core.test(group: group.group) }.glassButton()
                    .disabled(!interactive || !core.canTestNodes || !core.testingNodes.isEmpty || core.testingGroups.contains(group.group))
                    .help("测试这个策略组里每个选项的延迟")
            }
            if expanded.wrappedValue {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 8)], spacing: 8) {
                    ForEach(group.options.filter { filter.isEmpty || subscriptionNodeLabel(group.group).localizedCaseInsensitiveContains(filter) || subscriptionNodeLabel($0.name).localizedCaseInsensitiveContains(filter) }, id: \.name) { OptionChip(group: group, option: $0, interactive: interactive) }
                }
            }
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
    }
}

/// A node's latency and current selection; automatic groups remain read-only.
struct OptionChip: View {
    @EnvironmentObject var core: Core
    let group: PolicyGroup
    let option: GroupOption
    var interactive = true
    @State private var hovering = false

    var body: some View {
        optionContent.contextMenu {
            Button(core.testingNodes.contains(option.name) ? "测试中…" : "测试节点") { core.test(node: option.name) }
                .disabled(!interactive || !core.canTestNodes || core.testingNodes.contains(option.name))
        }
    }

    @ViewBuilder private var optionContent: some View {
        if !interactive { content }
        else if core.state != .running {
            Button { core.test(node: option.name) } label: { content }
                .buttonStyle(PressableStyle()).disabled(!core.canTestNodes || core.isTesting(node: option.name))
                .help(option.error ?? "点击测试节点；启动代理后可切换选择")
        } else if group.isSelectable {
            Button {
                if group.selected != option.name { core.select(group: group.group, option: option.name) }
            } label: { content }
            .buttonStyle(PressableStyle())
            .disabled(core.reloading || core.restarting)
            .help(option.error ?? (group.selected == option.name ? "当前选择" : "切换到 \(subscriptionNodeLabel(option.name))"))
        } else {
            content
                .help(option.error ?? "自动选择 · 当前：\(subscriptionNodeLabel(group.selected))")
        }
    }

    private var content: some View {
        let chosen = group.selected == option.name
        return HStack(spacing: 8) {
            if chosen { Image(systemName: "checkmark").font(DS.caption).foregroundStyle(DS.accent) }
            Text(subscriptionShortLabel(option.name)).font((chosen ? DS.labelStrong : DS.label))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            LatencyBadge(latency: option.latencyMs, testing: interactive && (core.testingGroups.contains(group.group) || core.testingNodes.contains(option.name)))
        }
        .padding(.horizontal, 12).frame(height: 36)
        .background(chosen ? DS.accentWash : hovering && group.isSelectable ? DS.wellStrong : DS.well,
                    in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .overlay {
            if chosen {
                RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.accent.opacity(0.35), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(DS.spring, value: chosen)
    }
}

// MARK: nodes

/// Header shared by every sheet: an accent tile, a title and one line on what to do.
struct SheetHeader: View {
    let icon: String
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: icon, on: true, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(DS.sheetTitle)
                Text(detail).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A labelled input on a soft well, used inside sheets.
struct SheetField: View {
    let label: String
    let prompt: String
    @Binding var text: String
    var multiline = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(DS.caption).foregroundStyle(DS.ink2)
            Group {
                if multiline {
                    ZStack(alignment: .topLeading) {
                        if text.isEmpty { Text(prompt).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail).allowsHitTesting(false) }
                        TextField("", text: $text, axis: .vertical).lineLimit(4...8)
                            .font(.system(size: 12.5, design: .monospaced))
                    }
                } else {
                    ZStack(alignment: .leading) {
                        if text.isEmpty { Text(prompt).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail).allowsHitTesting(false) }
                        TextField("", text: $text)
                    }
                }
            }
            .textFieldStyle(.plain)
            .font(DS.label)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .wellSurface(DS.well, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.wellStrong, lineWidth: 0.5))
        }
    }
}

/// Sheet footer: an error line if any, then cancel and the primary action.
struct SheetFooter: View {
    let error: String?
    var example: String?
    let primary: String
    let enabled: Bool
    let cancel: () -> Void
    let action: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error { ErrorText(raw: error, example: example) }
            HStack(spacing: 8) {
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction).glassButton()
                Button(primary, action: action).disabled(!enabled).glassButton(prominent: true)
            }
        }
    }
}

struct AddNodeSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "server.rack", title: "添加节点",
                        detail: "支持 SOCKS5、HTTP(S)、SS、Trojan、VMess、VLESS、AnyTLS 和 Hysteria2 分享链接或代理配置")
            SheetField(label: "分享链接或代理行", prompt: "例如 HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=…",
                       text: $input, multiline: true)
            SheetFooter(error: error, example: "HK = ss, hk.example.com, 8388, encrypt-method=aes-256-gcm, password=你的密码",
                        primary: busy ? "检查中…" : "添加", enabled: !busy && !input.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.addNode(input)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).resizableSheet(width: 540, minHeight: 420, idealHeight: 560)
    }
}

struct AddSubscriptionSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var filter = ""
    @State private var userAgent = ""
    @State private var intervalHours = 24
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "link", title: "添加订阅", detail: "只导入节点与流量、到期信息")
            SheetField(label: "订阅地址", prompt: "https://…", text: $url)
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "名称", prompt: "Subscription", text: $name)
                SheetField(label: "节点过滤（正则，可选）", prompt: "例如 香港|HK", text: $filter)
            }
            HStack(alignment: .top, spacing: 12) {
                SheetField(label: "User-Agent（可选）", prompt: "留空使用默认值", text: $userAgent)
                SubscriptionIntervalPicker(hours: $intervalHours)
            }
            SheetFooter(error: error, primary: busy ? "下载中…" : "添加", enabled: !busy && !url.isEmpty, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.addSubscription(name: name, url: url, filter: filter, userAgent: userAgent, intervalHours: intervalHours)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(28).resizableSheet(width: 560, minHeight: 480, idealHeight: 620)
    }
}

// MARK: requests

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
            PaneHeader(title: "请求", subtitle: activity ? "\(core.activeConnections.count) 个活动连接" : filtering ? "显示 \(rows.count) / \(source.count) 个请求" : "\(source.count) 个请求") {
                GlassSegmented(options: [(false, "最近", nil), (true, "活动", nil)], selection: $activity)
                    .frame(width: 140)
            }
            if activity {
                ActiveRequestsView()
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        kindPicker
                        ApplicationRequestPicker(processes: source.map(\.process), selection: $selectedApplication)
                        SearchField(prompt: "目标、进程、策略或出站", text: $filter, width: 200)
                        recentActions
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack { kindPicker; Spacer(); recentActions }
                        HStack(spacing: 12) {
                            ApplicationRequestPicker(processes: source.map(\.process), selection: $selectedApplication)
                            SearchField(prompt: "目标、进程、策略或出站", text: $filter, width: 240)
                        }
                    }
                }
                .glassButton()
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
                        .labelStyle(.iconOnly).help(paused ? "继续更新请求列表" : "暂停列表更新以查看请求，流量不受影响")
                    Button { core.clearConnections(); frozen = []; selection = nil } label: { Label("清除", systemImage: "trash") }
                        .labelStyle(.iconOnly).disabled((paused ? frozen : core.connections).isEmpty)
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

/// An inline call-out: what is wrong or missing, why it matters, and the fix.
/// The one alert surface: a light wash of the state colour, a matching hairline, a 4 pt
/// leading bar and the icon in a solid badge — clearly an alert, never a slab of colour.
struct AlertSurface: ViewModifier {
    let tone: Color
    @Environment(\.glassAmount) private var amount
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.radius, style: .continuous)
        content
            .background { shape.fill(tone.opacity(0.09)) }
            .liquidSurface(shape, tint: DS.cardTint.opacity(GlassAmount.tint(amount)))
            .overlay(alignment: .leading) {
                UnevenRoundedRectangle(topLeadingRadius: DS.radius, bottomLeadingRadius: DS.radius, style: .continuous)
                    .fill(tone).frame(width: 4)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(tone.opacity(0.32), lineWidth: 1))
            .shadow(color: tone.opacity(0.10), radius: 8, y: 2)
    }
}

/// The state icon in a solid round badge, white glyph.
struct AlertBadge: View {
    let tone: Color
    let icon: String
    var body: some View {
        Image(systemName: icon).font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(tone, in: Circle())
    }
}

struct Notice<Actions: View>: View {
    let tone: Color
    let icon: String
    let title: String
    let detail: String
    @ViewBuilder var actions: Actions
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            AlertBadge(tone: tone, icon: icon.replacingOccurrences(of: ".triangle.fill", with: "").replacingOccurrences(of: ".fill", with: ""))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(DS.heading).foregroundStyle(DS.ink)
                Text(detail).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions }
        }
        .padding(.vertical, 12).padding(.leading, 18).padding(.trailing, 14)
        .modifier(AlertSurface(tone: tone))
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

/// A failure told the way people need it: the first line says what went wrong in plain
/// Chinese; any lines after it are the core's own message, folded under 详细信息.
/// Format errors also show a correct example to copy.
struct ErrorText: View {
    let raw: String
    var example: String?
    @State private var open = false
    var body: some View {
        let error = FriendlyError.explain(raw)
        VStack(alignment: .leading, spacing: 6) {
            Label(error.headline, systemImage: "exclamationmark.triangle.fill")
                .font(DS.smallStrong).foregroundStyle(DS.fail)
                .fixedSize(horizontal: false, vertical: true)
            if let hint = error.hint {
                Text(hint).font(DS.small).foregroundStyle(DS.ink2).padding(.leading, 22)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let example, raw.contains("格式不正确") {
                HStack(spacing: 8) {
                    Text(example).font(DS.code).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(example, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(RoundIconStyle()).help("复制示例").accessibilityLabel("复制示例")
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .wellSurface(DS.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if let detail = error.detail, detail != error.headline {
                DisclosureGroup("详细信息", isExpanded: $open) {
                    Text(detail).font(DS.code).foregroundStyle(DS.ink2)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(DS.caption).foregroundStyle(DS.ink2).padding(.leading, 22)
            }
        }
    }
}

/// The one empty-state component: an illustration, what is missing and why, one primary
/// action (and at most one secondary). Used by every empty pane and list.
struct EmptyState: View {
    let icon: String
    let title: String
    var detail: String = ""
    /// Optional next step, e.g. enabling the system proxy.
    var action: (String, () -> Void)?
    var secondary: (String, () -> Void)?
    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().fill(DS.well).frame(width: 56, height: 56)
                Image(systemName: icon).font(.system(size: 22, weight: .regular)).foregroundStyle(DS.ink3)
            }
            .padding(.bottom, 6)
            .accessibilityHidden(true)
            Text(title).font(DS.heading).foregroundStyle(DS.ink)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if !detail.isEmpty {
                Text(detail).font(DS.small).foregroundStyle(DS.ink2).multilineTextAlignment(.center)
                    .frame(maxWidth: 360).fixedSize(horizontal: false, vertical: true)
            }
            if action != nil || secondary != nil {
                HStack(spacing: 8) {
                    if let action { Button(action.0, action: action.1).glassButton(prominent: true) }
                    if let secondary { Button(secondary.0, action: secondary.1).glassButton() }
                }
                .padding(.top, 8)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

struct RuleRow: Identifiable, Sendable, Equatable {
    let id: Int
    let type: String
    let value: String
    /// How the core names this rule in route results: "TYPE,value", or just "FINAL".
    var matchKey: String { value.isEmpty ? type.uppercased() : "\(type.uppercased()),\(value)" }
    let policy: String
    let options: String
}

struct RuleView: View {
    @EnvironmentObject var core: Core
    @Binding var pane: Pane?
    @ObservedObject var draft: ConfigDraft
    @AppStorage("tableColumnShares") private var columnData = Data()
    @State private var rules: [RuleRow] = []
    @State private var rulesLoaded = false
    @State private var loadedPath = ""
    @State private var rulesLoadError: String?
    @State private var filter = ""
    @State private var target = "www.google.com"
    @State private var result: RouteResult?
    @State private var offline = false
    @State private var error: String?
    @State private var testing = false

    var body: some View {
        let rows = rules.filter {
            filter.isEmpty || $0.value.localizedCaseInsensitiveContains(filter) || $0.policy.localizedCaseInsensitiveContains(filter)
                || $0.type.localizedCaseInsensitiveContains(filter)
        }
        GeometryReader { _ in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.gap) {
                    routeTest.entrance(0)
                    if let rulesLoadError { ErrorText(raw: rulesLoadError) }
                    HStack(alignment: .lastTextBaseline) {
                        SectionTitle(text: filter.isEmpty ? "规则 (\(rules.count))" : "规则 (\(rows.count) / \(rules.count))")
                        Spacer()
                        Text("添加、编辑和排序请在配置中修改").font(DS.small).foregroundStyle(DS.ink3)
                    }
                    // The list is only as tall as its rules: a short list stays short.
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            if !rulesLoaded && rulesLoadError == nil {
                                ProgressView("正在加载规则…").font(DS.small).frame(height: 180)
                            } else if rulesLoaded && rows.isEmpty {
                                EmptyState(icon: "line.3.horizontal.decrease.circle", title: rules.isEmpty ? "没有规则" : "没有匹配的规则",
                                           detail: rules.isEmpty ? "在配置的 [Rule] 中添加规则" : "")
                                    .frame(height: 180)
                            }
                            ForEach(rows) { rule in
                                ruleRow(rule)
                                if rule.id != rows.last?.id { Divider().padding(.horizontal, 16).opacity(0.5) }
                            }
                        } header: { rulesHeader }
                    }
                    .glass()
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
            }.fadeScrollTop()
        }
        .paneHeader {
            PaneHeader(title: "规则", subtitle: Pane.rule.subtitle) {
                SearchField(prompt: "搜索规则", text: $filter)
                Button { draft.editorMode = "规则"; pane = .profile } label: { Label("在配置中编辑", systemImage: "square.and.pencil") }
                    .glassButton()
            }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") {
            guard !core.reloading else { return }
            if loadedPath != core.configPath {
                rules = []; rulesLoaded = false; rulesLoadError = nil
                loadedPath = core.configPath
            }
            await load()
            result = nil; error = nil
        }
        .onChange(of: target) { result = nil; error = nil; offline = false }
    }

    private let defaultColumns: [CGFloat] = [0.06, 0.20, 0.50, 0.24]
    private var ruleColumns: [CGFloat] { ColumnSizing.shares(in: columnData, key: "RulesBrowser", fallback: defaultColumns) }

    private var rulesHeader: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 32 - 36)
            HStack(spacing: 12) {
                ForEach(Array(["序号", "类型", "匹配目标 / 选项", "出站策略"].enumerated()), id: \.offset) { index, title in
                    Text(title).font(DS.caption).foregroundStyle(DS.ink2)
                        .frame(width: width * ruleColumns[index], alignment: .leading)
                        .overlay(alignment: .trailing) {
                            if index < 3 {
                                ColumnResizeHandle { delta in
                                    columnData = ColumnSizing.saving(ColumnSizing.resize(ruleColumns, divider: index, delta: delta, available: width), key: "RulesBrowser", in: columnData)
                                } reset: {
                                    columnData = ColumnSizing.saving(defaultColumns, key: "RulesBrowser", in: columnData)
                                }.offset(x: 12)
                            }
                        }
                }
            }.padding(.horizontal, 16).frame(height: 36)
        }.frame(height: 36)
        // A pinned header draws on its own layer, outside the card's clip, so it carries the
        // card's rounded top corners itself.
        .surfaceFill(DS.surface, in: UnevenRoundedRectangle(topLeadingRadius: DS.radius, topTrailingRadius: DS.radius, style: .continuous))
    }

    private func ruleRow(_ rule: RuleRow) -> some View {
        let hit = result.map { $0.rule.caseInsensitiveCompare(rule.matchKey) == .orderedSame } ?? false
        return GeometryReader { geometry in
            let width = max(0, geometry.size.width - 32 - 36)
            HStack(spacing: 12) {
                Text("\(rule.id)").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                    .frame(width: width * ruleColumns[0], alignment: .leading)
                // One neutral style for every type: the words tell them apart, not colours.
                Text(rule.type.uppercased()).font(DS.codeStrong)
                    .foregroundStyle(DS.ink2).lineLimit(1)
                    .padding(.horizontal, 8).frame(height: 22)
                    .wellSurface(DS.well, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .frame(width: width * ruleColumns[1], alignment: .leading).clipped()
                VStack(alignment: .leading, spacing: 2) {
                    Text(rule.value.ifEmpty("其余所有请求")).font((hit ? DS.labelStrong : DS.label))
                        .foregroundStyle(rule.value.isEmpty ? DS.ink2 : Color.primary)
                        .lineLimit(1).truncationMode(.middle).help(rule.value)
                    if !rule.options.isEmpty { Text(rule.options).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1) }
                }.frame(width: width * ruleColumns[2], alignment: .leading)
                HStack(spacing: 4) {
                    if hit { Text("命中").font(DS.caption).foregroundStyle(DS.accent) }
                    OutboundTag(name: rule.policy)
                }.frame(width: width * ruleColumns[3], alignment: .leading).clipped()
            }
            .padding(.horizontal, 16).frame(height: 52)
            .background(hit ? DS.accentWash : .clear)
        }.frame(height: 52)
    }

    /// The rule test as one compact toolbar row; its answer sits on the same line.
    private var routeTest: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "scope").font(.system(size: 12, weight: .semibold)).foregroundStyle(DS.ink2)
                    .accessibilityHidden(true)
                ZStack(alignment: .leading) {
                    if target.isEmpty { Text("测试主机，如 www.google.com").foregroundStyle(DS.ink3).allowsHitTesting(false) }
                    TextField("", text: $target).textFieldStyle(.plain).font(DS.label).onSubmit(check)
                        .accessibilityLabel("测试主机")
                }
                    .padding(.horizontal, 10).frame(height: DS.controlHeight)
                    .surfaceFill(DS.surface, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).strokeBorder(DS.stroke, lineWidth: 1))
                    .frame(minWidth: 180, maxWidth: .infinity)
                Button(testing ? "测试中…" : "测试", action: check).glassButton(prominent: true).disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testing)
                    .help(target.isEmpty ? "先输入要测试的主机" : "查看目标会匹配哪条规则，不会真正建立连接")
                Spacer(minLength: 8)
                Text(core.state == .running ? "内核判定" : "离线匹配")
                    .font(DS.caption).foregroundStyle(DS.ink2)
                    .help(core.state == .running ? "由运行中的内核判定" : "内核未运行：按配置自上而下离线匹配，策略组的实际选择以运行时为准")
            }
                if let result {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink3)
                        Text(result.rule).font(DS.smallStrong).lineLimit(1).truncationMode(.middle)
                        Text("·").foregroundStyle(DS.ink3)
                        Text(result.policy).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1)
                        OutboundTag(name: result.outbound)
                    }
                    .transition(.opacity)
                }
            if offline {
                Text("离线预览会跳过 GEOSITE、GEOIP、规则集和需要 DNS 解析的规则；实际路由以启动后的内核结果为准")
                    .font(DS.caption).foregroundStyle(DS.warn).fixedSize(horizontal: false, vertical: true)
            }
            if let error, result == nil { ErrorText(raw: error) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glass()
        .animation(DS.spring, value: result?.rule)
    }

    private func load() async {
        let path = core.configPath
        do {
            let loaded = try await RulePageLoader.shared.load(path: path)
            guard !Task.isCancelled, core.configPath == path else { return }
            rules = loaded
            rulesLoaded = true
            rulesLoadError = nil
        } catch {
            guard !Task.isCancelled, core.configPath == path else { return }
            rulesLoadError = "无法读取规则：\(error.localizedDescription)"
        }
    }

    private func check() {
        guard !testing else { return }
        let submitted = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !submitted.isEmpty else { return }
        result = nil
        error = nil
        if core.state != .running {
            testing = true
            let path = core.configPath
            Task {
                defer { testing = false }
                await load()
                guard core.configPath == path, target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted else { return }
                offline = true
                guard rulesLoadError == nil else { error = rulesLoadError; return }
                if let hit = RuleMatcher.match(submitted, in: rules) {
                    result = RouteResult(target: submitted, rule: hit.matchKey, policy: hit.policy, outbound: hit.policy)
                } else { error = "没有规则命中这个目标，且配置里没有 FINAL 规则" }
            }
            return
        }
        offline = false
        testing = true
        Task {
            defer { testing = false }
            do {
                let answer = try await core.route(submitted)
                if target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted { result = answer; error = nil }
            } catch {
                if target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted { result = nil; self.error = "规则测试失败\n\(error.localizedDescription)" }
            }
        }
    }
}

/// Offline rule matching for the common rule types, used while the core is stopped.
/// Types it can't judge without the core (GEOIP, PROCESS-NAME, …) are skipped.
enum RuleMatcher {
    static func match(_ target: String, in rules: [RuleRow]) -> RuleRow? {
        let host = hostPart(target).lowercased()
        for r in rules {
            let v = r.value.lowercased()
            switch r.type.uppercased() {
            case "DOMAIN": if host == v { return r }
            case "DOMAIN-SUFFIX": if host == v || host.hasSuffix("." + v) { return r }
            case "DOMAIN-KEYWORD": if host.contains(v) { return r }
            case "IP-CIDR": if let ip = ipv4(host), let (net, bits) = cidr(v), bits <= 32, bits == 0 || (ip ^ net) >> (32 - bits) == 0 { return r }
            case "FINAL": return r
            default: continue
            }
        }
        return nil
    }

    private static func hostPart(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("["), let end = t.firstIndex(of: "]") { return String(t[t.index(after: t.startIndex)..<end]) }
        if t.filter({ $0 == ":" }).count == 1, let c = t.lastIndex(of: ":"), Int(t[t.index(after: c)...]) != nil {
            return String(t[..<c]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func ipv4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let p = parts.compactMap { UInt32($0) }
        guard p.count == 4, p.allSatisfy({ $0 < 256 }) else { return nil }
        return p.reduce(0) { $0 << 8 | $1 }
    }

    private static func cidr(_ s: String) -> (UInt32, UInt32)? {
        let parts = s.split(separator: "/")
        guard parts.count == 2, let ip = ipv4(String(parts[0])), let bits = UInt32(parts[1]) else { return nil }
        return (ip, bits)
    }
}

// MARK: logs

struct LogsView: View {
    @EnvironmentObject var core: Core
    var compact = false
    @State private var filter = ""
    @State private var follow = true
    @State private var problemsOnly = false

    var body: some View {
        let problems = core.logs.filter { LogSeverity(level: $0.level) != .normal }.count
        let lines = core.logs.filter {
            (!problemsOnly || LogSeverity(level: $0.level) != .normal)
                && (filter.isEmpty || $0.message.localizedCaseInsensitiveContains(filter) || $0.level.localizedCaseInsensitiveContains(filter))
        }
        VStack(spacing: 0) {
            PaneHeader(title: "日志", subtitle: problems == 0 ? "内核输出 · 没有警告" : "内核输出 · \(problems) 条警告或错误", compact: compact) {
                GlassSegmented(options: [(false, "全部", nil), (true, "问题", "exclamationmark.triangle")], selection: $problemsOnly)
                    .frame(width: 170)
                SearchField(prompt: "搜索", text: $filter)
                Toggle(isOn: $follow) { Label("跟随最新", systemImage: "arrow.down.to.line") }.toggleStyle(.button)
                    .labelStyle(.iconOnly).help(follow ? "正在跟随最新日志" : "跟随最新日志")
                Button { exportLogs(lines) } label: { Label("导出", systemImage: "square.and.arrow.up") }
                    .labelStyle(.iconOnly).help("导出当前筛选的日志").disabled(lines.isEmpty)
                Button { core.clearLogs() } label: { Label("清除日志", systemImage: "trash") }
                    .labelStyle(.iconOnly).help("清除日志")
            }
            NativeLogTable(lines: lines, follow: follow)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if lines.isEmpty {
                        EmptyState(icon: "doc.text.magnifyingglass", title: core.logs.isEmpty ? "还没有日志" : "没有匹配的日志",
                                   detail: core.logs.isEmpty ? "内核输出和应用操作会显示在这里" : "调整搜索或关闭问题筛选查看其他日志",
                                   action: core.logs.isEmpty ? nil : ("清除筛选", { filter = ""; problemsOnly = false }))
                    }
                }
                .glassPanel()
            HStack {
                Text("显示 \(lines.count) / \(core.logs.count) 条 · 最多保留 2000 条")
                Spacer()
                Text(follow ? "跟随最新" : "自由浏览")
            }.font(DS.caption).monospacedDigit().foregroundStyle(DS.ink2).padding(.horizontal, DS.gutter).padding(.bottom, 12)
        }
    }

    private func exportLogs(_ lines: [LogLine]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Sluice.log"
        panel.message = "导出当前显示的 \(lines.count) 条日志"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try lines.map { "[\($0.time)] \($0.level) \($0.message)" }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch { core.lastActionError = "日志导出失败：\(error.localizedDescription)" }
    }


}

// MARK: profile

/// The config's structure as the path traffic takes: subscriptions supply nodes,
/// groups choose among them, rules hand traffic to groups, FINAL catches the rest.
/// Each step opens its editor below; 文本 is the whole file.
struct ConfigFlow: View {
    let document: StructuredConfig
    @Binding var selection: String

    var body: some View {
        let rules = document.rules.filter { !$0.value.isFinal }.count
        let fallback = document.rules.first { $0.value.isFinal }?.value.policy
        // Always one row that fits the pane: steps share the width, and when it runs short the
        // icon tiles drop away and labels truncate, instead of the row scrolling sideways.
        ViewThatFits(in: .horizontal) {
            row(rules: rules, fallback: fallback, compact: false)
            row(rules: rules, fallback: fallback, compact: true)
        }
        .frame(height: 48)
    }

    private func row(rules: Int, fallback: String?, compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            step("订阅", icon: "link", value: "\(document.subscriptionNames.count) 个", note: "提供节点", tab: "订阅", compact: compact)
            arrow
            step("策略组", icon: "square.stack.3d.up", value: "\(document.strategyGroups.count) 个", note: "挑选节点", tab: "策略组", compact: compact)
            arrow
            step("规则", icon: "list.bullet", value: "\(rules) 条", note: "分配流量", tab: "规则", compact: compact)
            arrow
            step("默认出口", icon: "flag.checkered", value: fallback.map(subscriptionShortLabel) ?? "未设置", note: "未命中规则时", tab: "规则", compact: compact)
            Spacer(minLength: compact ? 6 : 12)
            Button { withAnimation(DS.spring) { selection = "文本" } } label: {
                Label("文本", systemImage: "doc.plaintext")
            }
            .glassButton(prominent: false)
            .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).strokeBorder(selection == "文本" ? DS.accent : .clear, lineWidth: 1.5))
            .help("直接编辑整个配置文件")
            .fixedSize()
        }
    }

    private var arrow: some View {
        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(DS.ink3)
    }

    private func step(_ title: String, icon: String, value: String, note: String, tab: String, compact: Bool) -> some View {
        let on = selection == tab && (title != "默认出口")
        return Button { withAnimation(DS.spring) { selection = tab } } label: {
            HStack(spacing: 10) {
                if !compact {
                    Image(systemName: icon).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(on ? .white : DS.accent)
                        .frame(width: 28, height: 28)
                        .background(on ? DS.accent : DS.accentFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(DS.caption).foregroundStyle(DS.ink2)
                    Text(value).font(DS.labelStrong.monospacedDigit()).lineLimit(1).truncationMode(.middle)
                }
            }
            .padding(.horizontal, 10).frame(height: 44)
            .frame(minWidth: compact ? 72 : 118, maxWidth: compact ? .infinity : nil, alignment: .leading)
            .wellSurface(on ? DS.accentWash : DS.well, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(on ? DS.accent.opacity(0.4) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(title)：\(note)")
    }
}

struct ConfigView: View {
    @EnvironmentObject var core: Core
    @ObservedObject var draft: ConfigDraft
    @State private var confirmRestore = false
    @State private var pendingSwitch: String?
    @State private var pendingDelete: String?
    @State private var profileEdit: ProfileEdit?
    @State private var importingProfile = false
    @State private var managingProfiles = false

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                let name = URL(fileURLWithPath: core.configPath).lastPathComponent
                PaneHeader(title: "配置", subtitle: draft.text == draft.saved ? "\(name) · 已保存" : "\(name) · 有未保存的修改") {
                    Button("导入配置…") { importingProfile = true }.glassButton().disabled(draft.busy)
                        .help("导入配置文件或地址，创建一份新的本地配置")
                    Button("新建配置…") { profileEdit = .create }.glassButton().disabled(draft.busy)
                        .help("复制当前配置为一份新配置，便于分场景切换")
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) }.glassButton()
                }
                if draft.changedOnDisk {
                    Notice(tone: DS.warn, icon: "doc.badge.ellipsis", title: "磁盘上的配置已更新", detail: "当前草稿已保留，载入磁盘版本前，可以复制草稿保留修改") {
                        Button("复制草稿") { copyText(draft.text) }.glassButton()
                        Button("载入磁盘版本") { confirmRestore = true }.glassButton(prominent: true)
                    }.padding(.horizontal, DS.gutter).padding(.bottom, 12)
                }
                ConfigFlow(document: draft.document, selection: $draft.editorMode)
                    .padding(.horizontal, DS.gutter).padding(.bottom, 14)
                if geometry.size.width < 940 {
                    HStack {
                        Picker("当前配置", selection: Binding(get: { core.activeProfileName ?? core.profileNames.first ?? "" }, set: requestSwitch)) {
                            ForEach(core.profileNames, id: \.self) { Text($0).tag($0) }
                        }.fixedSize()
                        Button("管理配置…") { managingProfiles = true }.glassButton()
                        Spacer(minLength: 0)
                    }.padding(.horizontal, DS.gutter).padding(.bottom, 12)
                    .popover(isPresented: $managingProfiles) {
                        ConfigProfileList(busy: draft.busy, switchProfile: { managingProfiles = false; requestSwitch($0) },
                                          edit: { managingProfiles = false; profileEdit = $0 }, delete: { pendingDelete = $0 })
                            .frame(width: 280, height: 420).padding(12)
                    }
                }
                HStack(alignment: .top, spacing: DS.gap) {
                    if geometry.size.width >= 940 {
                        ResizablePane(key: "config.profiles", defaultWidth: 260, range: 220...400, edge: .trailing) {
                            ConfigProfileList(busy: draft.busy, switchProfile: requestSwitch,
                                              edit: { profileEdit = $0 }, delete: { pendingDelete = $0 })
                        }
                    }
                    Group {
                        if draft.editorMode == "文本" {
                            ConfigEditor(text: $draft.text, errorLine: draft.message.flatMap { $0.1 ? nil : Core.errorLine(in: $0.0) })
                                .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
                                .glass()
                        } else if draft.editorMode == "订阅" {
                            SubscriptionsEditor(text: $draft.text).disabled(draft.busy)
                        } else {
                            StructuredConfigEditors(text: $draft.text, section: draft.editorMode == "规则" ? "Rule" : "Proxy Group", parsedDocument: draft.document)
                                .disabled(draft.busy)
                        }
                    }
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, 16)
                HStack {
                    if let (msg, ok) = draft.message {
                        if ok {
                            Label(msg, systemImage: "checkmark.circle.fill").font(DS.smallStrong).foregroundStyle(DS.ok)
                        } else {
                            ErrorText(raw: msg)
                        }
                    }
                    if draft.message == nil && draft.text != draft.saved {
                        Label("有未保存的修改", systemImage: "circle.fill").font(DS.smallStrong).foregroundStyle(DS.warn)
                            .labelStyle(DotLabelStyle())
                    }
                    Spacer()
                    Button("还原") { confirmRestore = true }.disabled(draft.busy || (!draft.hasChanges && !draft.changedOnDisk)).help(draft.text == draft.saved ? "没有修改可还原" : "放弃修改，恢复到磁盘上的版本")
                    Button(draft.busy ? "检查中…" : "检查") { run(save: false) }.disabled(draft.busy)
                    Button(draft.busy ? "处理中…" : core.state == .running ? "保存并应用" : "保存") { run(save: true) }.keyboardShortcut("s").disabled(draft.busy || !core.canChangeProfile || draft.text == draft.saved || draft.changedOnDisk)
                        .help(draft.text == draft.saved ? "没有修改需要保存" : "检查通过后保存，并让运行中的内核重新加载 (⌘S)")
                        .glassButton(prominent: true)
                }
                .glassButton()
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { core.refreshProfiles(); load() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            core.refreshProfiles()
            if !draft.busy { load() }
        }
        // Validation feedback belongs to the submitted version of the text.
        .onChange(of: draft.text) { if !draft.busy { draft.message = nil } }
        .confirmationDialog("放弃当前未保存的修改？", isPresented: $confirmRestore) {
            Button("载入磁盘版本", role: .destructive) {
                do { draft.restore(try String(contentsOfFile: core.configPath, encoding: .utf8)) }
                catch { draft.message = ("无法读取配置：\(error.localizedDescription)", false) }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("切换配置会放弃当前未保存的修改", isPresented: Binding(
            get: { pendingSwitch != nil }, set: { if !$0 { pendingSwitch = nil } })) {
            if let name = pendingSwitch {
                Button("放弃修改并切换到「\(name)」", role: .destructive) { switchProfile(name) }
                Button("复制草稿并切换到「\(name)」") { switchProfile(name, copyingDraft: true) }
            }
            Button("取消", role: .cancel) { pendingSwitch = nil }
        } message: {
            Text("复制草稿会覆盖目标配置，原配置文件保持不变")
        }
        .confirmationDialog("删除「\(pendingDelete ?? "")」？", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })) {
            if let name = pendingDelete {
                Button("删除配置", role: .destructive) {
                    do { try core.deleteProfile(name) }
                    catch { core.lastActionError = error.localizedDescription }
                    pendingDelete = nil
                }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("配置文件将从本地永久删除")
        }
        .sheet(isPresented: $importingProfile) { IndependentProfileImportSheet() }
        .sheet(item: $profileEdit) { action in
            ProfileNameSheet(action: action) { name in
                switch action {
                case .create:
                    try core.createProfile(name: name, contents: draft.text)
                case .duplicate(let source):
                    try core.duplicateProfile(source, as: name)
                case .rename(let source):
                    let active = core.activeProfileName == source
                    try await core.renameProfile(source, to: name)
                    // Renaming the active file preserves its unsaved editor contents.
                    if active { draft.path = core.configPath }
                }
            }
        }
    }

    private func load() {
        do {
            draft.refresh(path: core.configPath, disk: try String(contentsOfFile: core.configPath, encoding: .utf8))
        } catch {
            draft.message = ("无法读取配置：\(error.localizedDescription)", false)
        }
    }

    private func run(save: Bool) {
        guard !draft.busy else { return }
        let submitted = draft.text
        let expected = draft.saved
        draft.busy = true
        draft.message = nil
        Task {
            defer { draft.busy = false }
            if save {
                let error = await core.saveConfig(submitted, expected: expected)
                let disk = core.readConfig()
                if disk == submitted { draft.saved = submitted }
                draft.changedOnDisk = disk != draft.saved
                draft.message = error.map { ($0, false) } ?? (draft.text == submitted
                    ? (core.state == .running ? "已保存并应用" : "已保存") : "已保存提交的版本，仍有新的修改", true)
            } else {
                let error = await core.validate(submitted)
                if draft.text == submitted { draft.message = error.map { ($0, false) } ?? ("配置有效", true) }
            }
        }
    }

    private func requestSwitch(_ name: String) {
        guard name != core.activeProfileName else { return }
        if draft.hasChanges { pendingSwitch = name } else { switchProfile(name) }
    }

    private func switchProfile(_ name: String, copyingDraft: Bool = false) {
        guard !draft.busy else { return }
        let submitted = draft.text
        pendingSwitch = nil
        draft.busy = true
        Task {
            defer { draft.busy = false }
            do {
                if copyingDraft { try await core.copyDraftAndSwitch(to: name, text: submitted) }
                else { try await core.switchProfile(to: name) }
                draft.message = nil
                load()
            } catch {
                draft.message = (error.localizedDescription, false)
                core.lastActionError = error.localizedDescription
            }
        }
    }
}

/// A small coloured dot before a label, for states such as "unsaved".
struct DotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.font(.system(size: 6)); configuration.title }
    }
}

/// Line numbers in the editor's gutter.
final class LineNumberRuler: NSRulerView {
    var errorLine: Int?
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    init(textView: NSTextView) {
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 40
        NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: textView, queue: .main) { [weak self] _ in
            self?.needsDisplay = true
        }
    }
    required init(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// TextKit lays out visual fragments, while numbers belong to logical lines.
    /// Start at each logical line's UTF-16 offset and use only its first fragment.
    static func markers(in tv: NSTextView) -> [(number: Int, rect: NSRect)] {
        guard let lm = tv.layoutManager, let tc = tv.textContainer else { return [] }
        lm.ensureLayout(for: tc)
        let text = tv.string as NSString
        var markers: [(number: Int, rect: NSRect)] = []
        var index = 0
        while index < text.length {
            let glyph = lm.glyphIndexForCharacter(at: index)
            let fragment = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            markers.append((markers.count + 1, fragment.offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)))
            index = NSMaxRange(text.lineRange(for: NSRange(location: index, length: 0)))
        }
        if text.length == 0 || text.hasSuffix("\n") || text.hasSuffix("\r") {
            markers.append((markers.count + 1, lm.extraLineFragmentRect.offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)))
        }
        return markers
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = clientView as? NSTextView else { return }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor(DS.ink3)]
        for marker in Self.markers(in: tv) where marker.rect.intersects(tv.visibleRect) {
            // Convert the whole fragment, including the text inset and scroll offset.
            let fragment = convert(marker.rect, from: tv)
            let label = "\(marker.number)" as NSString
            var a = attrs
            if marker.number == errorLine {
                a[.foregroundColor] = NSColor(DS.fail)
                a[.font] = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
            }
            let size = label.size(withAttributes: a)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8,
                                   y: fragment.minY + (fragment.height - size.height) / 2), withAttributes: a)
        }
    }
}

/// Config text editor with quiet syntax colouring: section headers in the accent,
/// keys and rule types in emphasis, values in secondary ink, comments faded.
struct ConfigEditor: NSViewRepresentable {
    @Binding var text: String
    /// A line `sluice check` rejected: tinted red, numbered red in the gutter, and scrolled into view.
    var errorLine: Int?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        let tv = scroll.documentView as! NSTextView
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 6, height: 12)
        tv.string = text
        Coordinator.highlight(tv)
        let ruler = LineNumberRuler(textView: tv)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let tv = scroll.documentView as! NSTextView
        if tv.string != text {
            tv.string = text
            Coordinator.highlight(tv)
            scroll.verticalRulerView?.needsDisplay = true
        }
        if context.coordinator.shownError != errorLine {
            context.coordinator.shownError = errorLine
            Coordinator.markError(errorLine, in: tv)
            (scroll.verticalRulerView as? LineNumberRuler)?.errorLine = errorLine
            scroll.verticalRulerView?.needsDisplay = true
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ConfigEditor
        var shownError: Int?
        init(_ parent: ConfigEditor) { self.parent = parent }

        static func markError(_ line: Int?, in tv: NSTextView) {
            guard let lm = tv.layoutManager else { return }
            let s = tv.string as NSString
            lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: s.length))
            guard let line, line >= 1 else { return }
            var n = 1, location = 0
            while n < line && location < s.length {
                location = NSMaxRange(s.lineRange(for: NSRange(location: location, length: 0)))
                n += 1
            }
            guard n == line, location <= s.length else { return }
            let range = s.lineRange(for: NSRange(location: location, length: 0))
            lm.addTemporaryAttribute(.backgroundColor, value: NSColor(DS.fail).withAlphaComponent(0.16), forCharacterRange: range)
            tv.setSelectedRange(NSRange(location: range.location, length: 0))
            tv.scrollRangeToVisible(range)
        }

        func textDidChange(_ note: Notification) {
            guard let tv = note.object as? NSTextView else { return }
            parent.text = tv.string
            Coordinator.highlight(tv)
        }

        static let body = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        static let strong = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)
        static let header = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold)

        static func highlight(_ tv: NSTextView) {
            guard let storage = tv.textStorage else { return }
            let s = storage.string as NSString
            let all = NSRange(location: 0, length: s.length)
            // Dynamic system colours, so the editor stays legible in both appearances.
            let ink = NSColor.labelColor, soft = NSColor(DS.ink2)
            storage.beginEditing()
            storage.setAttributes([.font: body, .foregroundColor: ink], range: all)
            s.enumerateSubstrings(in: all, options: .byLines) { line, range, _, _ in
                guard let line else { return }
                let t = line.trimmingCharacters(in: .whitespaces)
                let l = line as NSString
                if t.hasPrefix("#") || t.hasPrefix(";") || t.hasPrefix("//") {
                    storage.addAttribute(.foregroundColor, value: NSColor(DS.ink3), range: range)
                } else if t.hasPrefix("["), t.hasSuffix("]") {
                    storage.addAttributes([.font: header, .foregroundColor: NSColor(DS.accent)], range: range)
                } else if case let eq = l.range(of: "=").location, eq != NSNotFound {
                    storage.addAttributes([.font: strong], range: NSRange(location: range.location, length: eq))
                    storage.addAttribute(.foregroundColor, value: soft, range: NSRange(location: range.location + eq, length: range.length - eq))
                } else if case let comma = l.range(of: ",").location, comma != NSNotFound {
                    // Rule lines: TYPE,value,POLICY. The type leads, the rest is detail.
                    storage.addAttributes([.font: strong], range: NSRange(location: range.location, length: comma))
                    storage.addAttribute(.foregroundColor, value: soft, range: NSRange(location: range.location + comma, length: range.length - comma))
                }
            }
            storage.endEditing()
            tv.typingAttributes = [.font: body, .foregroundColor: ink]
        }
    }
}


/// A pane whose width the user drags from its leading or trailing edge; the width is
/// remembered per `key`. Double-click the handle to restore the default.
struct ResizablePane<Content: View>: View {
    let key: String
    let defaultWidth: CGFloat
    let range: ClosedRange<CGFloat>
    /// The edge the handle sits on, i.e. the side facing the neighbouring pane.
    var edge: HorizontalEdge = .leading
    @ViewBuilder var content: Content
    @AppStorage private var stored: Double
    @State private var dragStart: CGFloat?
    @State private var hovering = false

    init(key: String, defaultWidth: CGFloat, range: ClosedRange<CGFloat>, edge: HorizontalEdge = .leading, @ViewBuilder content: () -> Content) {
        self.key = key; self.defaultWidth = defaultWidth; self.range = range; self.edge = edge
        self.content = content()
        _stored = AppStorage(wrappedValue: Double(defaultWidth), "pane.width.\(key)")
    }

    var body: some View {
        let width = min(max(CGFloat(stored), range.lowerBound), range.upperBound)
        content
            .frame(width: width)
            .overlay(alignment: edge == .leading ? .leading : .trailing) {
                Color.clear.frame(width: 10)
                    .contentShape(Rectangle())
                    .overlay {
                        Capsule().fill(DS.accent.opacity(hovering || dragStart != nil ? 0.55 : 0))
                            .frame(width: 3).padding(.vertical, 24)
                    }
                    // Centred in the gap between this pane and its neighbour.
                    .offset(x: edge == .leading ? -DS.gap / 2 - 5 : DS.gap / 2 + 5)
                    .onHover { inside in
                        hovering = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            let start = dragStart ?? width
                            if dragStart == nil { dragStart = width }
                            let delta = edge == .leading ? -value.translation.width : value.translation.width
                            stored = Double(min(max(start + delta, range.lowerBound), range.upperBound))
                        }
                        .onEnded { _ in dragStart = nil })
                    .onTapGesture(count: 2) { withAnimation(DS.spring) { stored = Double(defaultWidth) } }
                    .help(L("拖动调整宽度，双击恢复默认"))
            }
    }
}
