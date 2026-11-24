import SluiceMenuKit
import AppKit
import Charts
import ServiceManagement
import SwiftUI

struct OverviewView: View {
    @EnvironmentObject var core: Core


    /// The group at the top of the viewport; setting it scrolls there.
    @State private var section: SettingsSection?
    @State private var atBottom = false

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.sectionGap) {
                    ForEach(SettingsSection.allCases, id: \.self) { section in
                        SettingsSectionContent(section: section).id(section)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
            }
            .scrollPosition(id: $section, anchor: .top)
            // The last groups are too short to reach the top; at the bottom the jump bar marks
            // the last one instead of staying on whatever group is still above.
            .onScrollAtBottomChange { atBottom = $0 }
            .paneHeader {
                VStack(alignment: .leading, spacing: 0) {
                    PaneHeader(title: Pane.overview.title, subtitle: Pane.overview.subtitle)
                    SettingsJumpBar(current: atBottom ? SettingsSection.allCases.last : section) { target in
                        withAnimation(.smooth(duration: 0.45)) { section = target }
                    }
                    .padding(.horizontal, DS.gutter).padding(.top, 4).padding(.bottom, 12)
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
    struct CopyAddresses: View {
        @EnvironmentObject var core: Core
        var body: some View {
        HStack(spacing: 6) {
            if let listen = core.summary.httpListen, let (host, port) = SystemProxy.split(listen) {
                Button { copyText("http://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(port)") } label: {
                    Label("HTTP :\(port)", systemImage: "doc.on.doc").monospacedDigit()
                }.glassButton().appHelp("复制 HTTP 代理地址")
            }
            if let listen = core.summary.socksListen, let (host, port) = SystemProxy.split(listen) {
                Button { copyText("socks5://\(host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host):\(port)") } label: {
                    Label("SOCKS5 :\(port)", systemImage: "doc.on.doc").monospacedDigit()
                }.glassButton().appHelp("复制 SOCKS5 代理地址")
            }
        }
    }
    }
}






/// The groups of the settings page, in order, for the jump bar.
enum SettingsSection: String, CaseIterable, Hashable {
    case account, network, service, general, appearance, entry, desktop, menuBar, diagnostics
    var title: String {
        switch self {
        case .account: "账户"
        case .network: "网络接管"
        case .service: "代理服务"
        case .general: "通用"
        case .appearance: "外观"
        case .entry: "应用入口"
        case .desktop: "桌面卡片"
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
        case .desktop: "rectangle.on.rectangle"
        case .menuBar: "menubar.rectangle"
        case .diagnostics: "wrench.and.screwdriver"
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
                    .padding(.horizontal, labels ? 8 : 9).frame(height: 28)
                    .background {
                        if on {
                            // The same white thumb as the segmented controls: no tinted fill.
                            // On the page: the secondary fill, like every selection there.
                            Capsule().fill(DS.selectionOnPage)
                                .shadow(color: .black.opacity(0.10), radius: 2, y: 0.5)
                                .matchedGeometryEffect(id: "selection", in: highlight)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(PressableStyle())
                .appHelp(L(section.title))
                .accessibilityLabel(L(section.title))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        // The page's glass control surface, behind the labels so they stay sharp.
        .controlSurface(Capsule(), interactive: false)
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
                if !status.isEmpty {
                    StatusBadge(text: status, tone: statusTone ?? (statusOn ? DS.accent : .secondary))
                        // Shrinks (and truncates) before the buttons beside it do, so narrow windows
                        // never push the row's controls off the card.
                        .frame(minWidth: 60, maxWidth: 210, alignment: .trailing).layoutPriority(-1).appHelp(status)
                }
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
            if hovering { Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.radius - 4, style: .continuous)).padding(4) }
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
        VStack(spacing: 0) {
            SettingsRow(icon: appearance.icon, title: "外观", detail: "浅色为清澈的蓝白界面，深色为深色卡片界面") {
                GlassSegmented(options: Appearance.allCases.map { ($0, $0.title, $0.icon) }, selection: $appearance)
                    .frame(width: 260)
            }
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
        } message: { Text("代理会短暂断开，重新打开后，按「打开应用时开启代理」的设置恢复") }
    }
}

/// The desktop cards, each with its own switch and size.
struct DesktopCardsSettingsCard: View {
    var body: some View {
        VStack(spacing: 0) {
            row(.guardStatus, icon: "lock.shield", detail: "在桌面显示守护状态、各服务的出口和最近一次拦截")
            Divider().padding(.leading, 64)
            row(.accounts, icon: "person.crop.rectangle.stack", detail: "在桌面显示 ChatGPT 与 Claude 的当前账号和额度，可以直接切换")
            Text("卡片在桌面图标之上、所有窗口之下，回到桌面即可看到，拖动卡片空白处移动位置，右键可改大小或隐藏")
                .font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.bottom, 16)
        }.tint(DS.accent)
    }

    private func row(_ kind: DesktopCardKind, icon: String, detail: String) -> some View {
        DesktopCardSettingsRow(kind: kind, icon: icon, detail: detail)
    }
}

private struct DesktopCardSettingsRow: View {
    let kind: DesktopCardKind
    let icon: String
    let detail: String
    @AppStorage private var on: Bool
    @AppStorage private var size: DesktopCardSize

    init(kind: DesktopCardKind, icon: String, detail: String) {
        self.kind = kind; self.icon = icon; self.detail = detail
        _on = AppStorage(wrappedValue: false, kind.enabledKey)
        _size = AppStorage(wrappedValue: .medium, kind.sizeKey)
    }

    var body: some View {
        SettingsRow(icon: icon, title: L(kind.title), detail: L(detail)) {
            GlassSegmented(options: DesktopCardSize.allCases.map { ($0, L($0.title), nil) }, selection: $size)
                .frame(width: 96).disabled(!on).opacity(on ? 1 : 0.5)
            Toggle(L(kind.title), isOn: $on).labelsHidden().toggleStyle(.switch)
        }
    }
}

struct MenuBarSettingsCard: View {
    @AppStorage("menuBarDisplayMode") private var displayMode = MenuBarDisplayMode.iconAndSpeed
    @AppStorage("menuBarShowOutboundMode") private var showOutboundMode = true
    @AppStorage("menuBarDimWhenNotProxying") private var dimWhenNotProxying = true

    var body: some View {
        VStack(spacing: 0) {
            SettingsRow(icon: "menubar.rectangle", title: "显示内容", detail: "选择顶部状态栏显示的内容") {
                Menu {
                    Picker("菜单栏显示", selection: $displayMode) {
                        ForEach(MenuBarDisplayMode.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.inline).labelsHidden()
                } label: { Text(displayMode.title) }
                .glassMenu()
                .accessibilityLabel("菜单栏显示")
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
    // Read once when shown, not each time the card is re-created (the status checks the
    // app's signature).
    @State private var enabled = false
    @State private var error: String?
    var body: some View {
        FeatureCard(icon: "person.crop.circle", title: "登录时打开",
                    detail: needsApproval
                        ? "请在 系统设置 › 通用 › 登录项 中允许 Sluice" : "登录 macOS 时自动打开 Sluice",
                    isOn: Binding(get: { enabled }, set: set),
                    status: error ?? (enabled ? "已启用" : "已禁用"), statusOn: enabled,
                    statusTone: error == nil ? nil : DS.fail)
            .onAppear(perform: readStatus)
    }
    @State private var needsApproval = false
    private func readStatus() {
        let status = SMAppService.mainApp.status
        enabled = status == .enabled
        needsApproval = status == .requiresApproval
    }
    private func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        readStatus()
    }
}

// MARK: policy

/// One settings section's groups, shared by the settings window's panes and the settings page.
struct SettingsSectionContent: View {
    @EnvironmentObject var core: Core
    let section: SettingsSection
    var body: some View {
        switch section {
        case .account:
            SettingsGroup(title: "账户与授权") {
                        AccountSettingsCard()
                    }
        case .network:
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
                    }
        case .service:
            SettingsGroup(title: "代理服务") {
                        FeatureCard(icon: "server.rack", title: "HTTP & SOCKS5 代理",
                                    detail: "为其他应用提供本机 HTTP 和 SOCKS5 代理",
                                    // The ports are on the copy buttons; the badge appears only when both are off.
                                    status: core.summary.httpListen == nil && core.summary.socksListen == nil ? "已禁用" : "",
                                    statusOn: core.state == .running && (core.summary.httpListen != nil || core.summary.socksListen != nil),
                                    accessory: AnyView(copyAddressButtons))
                        LanAccessCard()
                        FeatureCard(icon: "terminal", title: "控制 API",
                                    detail: "用于切换策略、读取流量和测试规则",
                                    status: core.summary.apiPort.map { "127.0.0.1:\($0)" } ?? "未配置（应用需要它）",
                                    statusOn: core.state == .running && core.summary.apiPort != nil)
                        SettingsRow(icon: "doc.text", title: "当前配置", detail: core.activeProfileName ?? URL(fileURLWithPath: core.configPath).deletingPathExtension().lastPathComponent) {
                            Button("显示文件") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: core.configPath)]) }
                                .glassButton().appHelp(core.configPath)
                        }
                    }
        case .general:
            SettingsGroup(title: "通用") {
                        FeatureCard(icon: "power", title: "打开应用时开启代理",
                                    detail: "自动开启上次使用的系统代理或增强模式",
                                    isOn: $core.autoStart,
                                    status: core.autoStart ? "已启用" : "已禁用", statusOn: core.autoStart)
                        LoginItemCard()
                        UpdateSettingsCard()
                    }
        case .appearance:
            SettingsGroup(title: "外观与语言") {
                        AppearanceCard()
                        LanguageCard()
                    }
        case .entry:
            SettingsGroup(title: "应用入口") {
                        ApplicationVisibilitySettingsCard()
                    }
        case .desktop:
            SettingsGroup(title: "桌面卡片") {
                        DesktopCardsSettingsCard()
                    }
        case .menuBar:
            SettingsGroup(title: "菜单栏") {
                        MenuBarSettingsCard()
                    }
        case .diagnostics:
            SettingsGroup(title: "诊断") {
                        DiagnosticsSettingsCard()
                        ReportsSettingsCard()
                    }
        }
    }
}

extension SettingsSectionContent {
    /// Icon buttons that copy the proxy addresses for use in other apps.
    @ViewBuilder var copyAddressButtons: some View { OverviewView.CopyAddresses() }
}

/// The settings window (⌘,): the macOS standard, a pane per subject chosen in the toolbar,
/// each laid out on its own instead of one long page.
struct SettingsWindow: View {
    @EnvironmentObject var core: Core
    @AppStorage("settings.pane") private var pane = SettingsWindowPane.general.rawValue

    var body: some View {
        TabView(selection: $pane) {
            ForEach(SettingsWindowPane.allCases, id: \.rawValue) { item in
                SettingsPaneContent(pane: item)
                .tabItem { Label(L(item.title), systemImage: item.icon) }
                .tag(item.rawValue)
            }
        }
        .frame(width: 720, height: 620)
        .background(DS.page)
        .foregroundStyle(DS.ink)
    }
}

/// The settings window's panes, each one subject: what Sluice takes over, how it starts and
/// looks, where it shows up, the account, and help when something goes wrong.
enum SettingsWindowPane: String, CaseIterable {
    case general, network, appearance, places, account, diagnostics
    var title: String {
        switch self {
        case .general: "通用"
        case .network: "网络"
        case .appearance: "外观"
        case .places: "入口与卡片"
        case .account: "账户"
        case .diagnostics: "诊断"
        }
    }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .network: "network"
        case .appearance: "paintbrush"
        case .places: "rectangle.on.rectangle"
        case .account: "person.crop.circle"
        case .diagnostics: "wrench.and.screwdriver"
        }
    }
    var sections: [SettingsSection] {
        switch self {
        case .general: [.general]
        case .network: [.network, .service]
        case .appearance: [.appearance]
        case .places: [.entry, .menuBar, .desktop]
        case .account: [.account]
        case .diagnostics: [.diagnostics]
        }
    }
}

/// One pane of the settings window: its sections on a scrolling page.
struct SettingsPaneContent: View {
    let pane: SettingsWindowPane
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.sectionGap) {
                ForEach(pane.sections, id: \.self) { SettingsSectionContent(section: $0) }
            }
            .padding(28)
        }
        .scrollIndicators(.automatic)
        .background(DS.page)
    }
}
