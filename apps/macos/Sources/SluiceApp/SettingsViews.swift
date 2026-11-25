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

/// The groups of the settings page, in order, for the jump bar.
enum SettingsSection: String, CaseIterable, Hashable {
    case account, network, general, appearance, entry, desktop, menuBar, diagnostics
    var title: String {
        switch self {
        case .account: "账户"
        case .network: "网络接管"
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
    /// A state shown as coloured words with a dot before the description, instead of a badge.
    var status: (text: String, tone: Color)?
    var controls: Controls
    @State private var hovering = false

    init(icon: String, title: String, detail: String, status: (text: String, tone: Color)? = nil, @ViewBuilder controls: () -> Controls) {
        self.icon = icon; self.title = title; self.detail = detail; self.status = status; self.controls = controls()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            IconTile(symbol: icon, size: 26)
                .scaleEffect(hovering ? 1.06 : 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(DS.labelStrong)
                if let status {
                    HStack(spacing: 5) {
                        Circle().fill(status.tone).frame(width: 6, height: 6)
                        Text(L(status.text)).foregroundStyle(status.tone)
                        if !detail.isEmpty { Text("· " + L(detail)).foregroundStyle(DS.ink2) }
                    }
                    .font(DS.small).lineLimit(1)
                } else if !detail.isEmpty {
                    Text(detail).font(DS.small).foregroundStyle(DS.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.frame(minWidth: 130, idealWidth: 130, maxWidth: .infinity, alignment: .leading)
            controls
        }
        .padding(.horizontal, DS.cardPadding).padding(.vertical, 12)
        .frame(minHeight: 60)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        // No hover box: inside a card it read as a second card. The hairlines between rows
        // already tie each control to its explanation.
        .onHover { inside in withAnimation(.easeOut(duration: 0.16)) { hovering = inside } }
    }
}

/// A titled card of settings rows with hairlines between them.
struct SettingsGroup<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !title.isEmpty { Text(L(title)).font(DS.heading).foregroundStyle(DS.ink2).padding(.leading, 4) }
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
                    status: error ?? "", statusOn: enabled,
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
    /// Group titles only where a pane holds several groups; a lone group sits under the pane's own header.
    var titled = true
    var body: some View {
        switch section {
        case .account:
            SettingsGroup(title: titled ? "账户与授权" : "") {
                        AccountSettingsCard()
                    }
        case .network:
            SettingsGroup(title: titled ? "网络接管" : "") {
                        FeatureCard(icon: "network", title: "系统代理",
                                    detail: "接管遵循系统代理设置的应用，适合日常使用",
                                    isOn: Binding(get: { core.displayedSystemProxyOn }, set: { core.setSystemProxy($0) }),
                                    // Said only when it adds to the switch: the core is down, or another app holds the proxy.
                                    status: core.pendingTakeover == nil && core.systemProxyOn && core.state != .running ? "已开启，内核未运行"
                                        : (!core.systemProxyOn ? core.otherSystemProxy ?? "" : ""),
                                    statusOn: core.displayedSystemProxyOn && core.displayedCoreState == .running,
                                    statusTone: core.pendingTakeover == nil && core.systemProxyOn && core.state != .running ? DS.warn : nil)
                            .disabled(!core.canRequestTakeover || (core.summary.httpListen == nil && core.summary.socksListen == nil))
                        FeatureCard(icon: "shield.lefthalf.filled", title: "增强模式",
                                    detail: "同时接管不遵循系统代理的应用，需要管理员授权",
                                    isOn: Binding(get: { core.displayedEnhancedModeOn }, set: { core.requestEnhancedMode($0) }),
                                    status: "",
                                    statusOn: core.displayedEnhancedModeOn)
                            .disabled(!core.canRequestTakeover)
                        HelperSettingsCard()
                        SettingsRow(icon: Pane.service.icon, title: L("本机代理与局域网共享"),
                                    detail: L("属于每份配置，在“代理服务”中设置")) {
                            Button(L("打开")) { AppWindows.showPane?(.service) }.glassButton()
                        }
                    }
        case .general:
            SettingsGroup(title: titled ? "通用" : "") {
                        FeatureCard(icon: "power", title: "打开应用时开启代理",
                                    detail: "自动开启上次使用的系统代理或增强模式",
                                    isOn: $core.autoStart, status: "", statusOn: core.autoStart)
                        LoginItemCard()
                        LinkControlCard()
                        UpdateSettingsCard()
                    }
        case .appearance:
            SettingsGroup(title: titled ? "外观与语言" : "") {
                        if titled { AppearanceCard() }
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
            SettingsGroup(title: titled ? "诊断" : "") {
                        DiagnosticsSettingsCard()
                        CoreCapabilitiesCard()
                        ReportsSettingsCard()
                    }
        }
    }
}

/// Whether `sluice://` links (Shortcuts, scripts, other apps) may change settings without
/// asking each time. Off by default: any web page can open a link.
private struct LinkControlCard: View {
    @EnvironmentObject var core: Core
    @State private var allowed: Bool?

    var body: some View {
        FeatureCard(icon: "link", title: "允许链接控制 Sluice",
                    detail: "快捷指令、脚本和其他应用可用 sluice:// 链接开关代理、切换配置和节点；关闭时每次先询问",
                    isOn: Binding(get: { allowed ?? core.preferences.bool(forKey: URLCommand.allowKey) },
                                  set: { allowed = $0; core.preferences.set($0, forKey: URLCommand.allowKey) }),
                    status: "", statusOn: allowed ?? core.preferences.bool(forKey: URLCommand.allowKey))
    }
}

/// The settings window (⌘,), as macOS draws its own: the system sidebar with its search field,
/// the subject's name in the toolbar, and the subject's settings as light grouped rows. Only the
/// rows are Sluice's own; everything around them is the platform's, so it looks like a Mac window.
struct SettingsWindow: View {
    @EnvironmentObject var core: Core
    @AppStorage("settings.pane") private var stored = SettingsWindowPane.general.rawValue
    @State private var query = ""

    private var pane: SettingsWindowPane { SettingsWindowPane(rawValue: stored) ?? .general }

    @State private var hovered: SettingsWindowPane?
    @FocusState private var searching: Bool
    @Namespace private var selection

    /// The main window's sidebar row: a bare symbol, the name, the shared selection.
    private func row(_ item: SettingsWindowPane) -> some View {
        let on = item == pane
        return Button { withAnimation(DS.spring) { stored = item.rawValue } } label: {
            HStack(spacing: 10) {
                Image(systemName: item.icon)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(on ? DS.accent : DS.ink.opacity(0.72))
                    .frame(width: 22, height: 22)
                Text(L(item.title)).font(on ? DS.navigationSelected : DS.navigation).foregroundStyle(DS.ink).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, 10).padding(.trailing, 8).frame(height: 36)
            .background {
                if on { SidebarSelection().matchedGeometryEffect(id: "settings-selection", in: selection) }
                else if hovered == item {
                    Color.clear.rowHighlight(selected: false, hovering: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovered = inside ? item : (hovered == item ? nil : hovered) } }
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var listed: [SettingsWindowPane] {
        let words = query.trimmingCharacters(in: .whitespaces)
        return SettingsWindowPane.allCases.filter { words.isEmpty || $0.matches(words) }
    }

    var body: some View {
        HStack(spacing: 0) {
            // A fixed sidebar on the system's sidebar material (the settings window's split view
            // would not keep a column width), holding the main window's search field and rows.
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(DS.ink3)
                    TextField("", text: $query, prompt: Text(L("搜索设置")).foregroundStyle(DS.ink3))
                        .textFieldStyle(.plain).font(DS.small)
                        .focused($searching)
                        .onSubmit { if let first = listed.first { stored = first.rawValue } }
                        .task {
                            // The window opens on its settings, not in a field with a blinking caret.
                            try? await Task.sleep(for: .milliseconds(80))
                            if query.isEmpty { searching = false; NSApp.keyWindow?.makeFirstResponder(nil) }
                        }
                        .background {
                            Button("") { searching = true }.keyboardShortcut("f", modifiers: .command)
                                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                        }
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(DS.ink3) }
                            .buttonStyle(.plain).accessibilityLabel(L("清除搜索"))
                    }
                }
                .padding(.horizontal, 10).frame(height: 32)
                .controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
                .padding(.horizontal, 12).padding(.bottom, 12)
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(listed, id: \.self) { row($0) }
                        if listed.isEmpty {
                            Text("没有匹配的设置").font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 10)
                        }
                    }
                    .padding(.horizontal, 10).padding(.bottom, 12)
                }
                .scrollIndicators(.never)
            }
            .padding(.top, 52)
            .frame(width: 216)
            .frame(maxHeight: .infinity, alignment: .top)
            .background {
                ZStack { SidebarMaterial(); DS.sidebarWash }.ignoresSafeArea()
            }
            Divider().opacity(0.4).ignoresSafeArea()
            SettingsPaneContent(pane: pane)
                .id(pane)
                .padding(.top, 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Backdrop().ignoresSafeArea())
        }
        .ignoresSafeArea()
        .background(WindowGlass(vivid: false))
        .hidingSystemToolbarTitle()
        .frame(minWidth: 860, idealWidth: 1000, maxWidth: .infinity, minHeight: 600, idealHeight: 720, maxHeight: .infinity)
        // SwiftUI's `Settings` scene opens a window without `.resizable` in its style mask, so
        // `windowResizability` alone leaves it fixed; add the bit (and drop the max size) here.
        .background(SheetResizeObserver(minimum: NSSize(width: 860, height: 600)))
        .foregroundStyle(DS.ink)
    }
}

/// The settings window's subjects: what Sluice takes over, how it starts and looks, where it
/// shows up, the account, and help when something goes wrong.
enum SettingsWindowPane: String, CaseIterable {
    case general, network, appearance, places, account, diagnostics

    /// Sidebar blocks, as System Settings separates its subjects.
    static let groups: [[SettingsWindowPane]] = [[.general, .network], [.appearance, .places], [.account, .diagnostics]]

    var title: String {
        switch self {
        case .general: "通用"
        case .network: "网络接管"
        case .appearance: "外观"
        case .places: "菜单栏与桌面"
        case .account: "账户"
        case .diagnostics: "诊断与反馈"
        }
    }
    var detail: String {
        switch self {
        case .general: "启动方式、语言与软件更新"
        case .network: "系统代理、增强模式与辅助程序"
        case .appearance: "界面配色与语言，浅色为清澈的蓝白界面，深色为深色卡片界面"
        case .places: "菜单栏图标、Dock 图标与桌面卡片"
        case .account: "Sluice 账户与授权"
        case .diagnostics: "导出诊断信息、崩溃报告与问题反馈"
        }
    }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .network: "network"
        case .appearance: "circle.lefthalf.filled"
        case .places: "menubar.rectangle"
        case .account: "person.crop.circle"
        case .diagnostics: "stethoscope"
        }
    }
    /// Words a search finds this subject by, beyond its title.
    private var keywords: [String] {
        switch self {
        case .general: ["启动", "登录", "自动", "更新", "语言", "language", "update", "login"]
        case .network: ["系统代理", "增强模式", "辅助程序", "Helper", "TUN", "端口", "局域网", "proxy"]
        case .appearance: ["深色", "浅色", "主题", "dark", "light", "theme"]
        case .places: ["菜单栏", "Dock", "桌面卡片", "图标", "menu"]
        case .account: ["授权", "许可证", "登录", "license"]
        case .diagnostics: ["日志", "崩溃", "反馈", "报告", "诊断", "crash"]
        }
    }
    func matches(_ text: String) -> Bool {
        ([title, detail] + keywords).contains { L($0).localizedCaseInsensitiveContains(text) || $0.localizedCaseInsensitiveContains(text) }
    }
    var sections: [SettingsSection] {
        switch self {
        case .general: [.general]
        case .network: [.network]
        case .appearance: [.appearance]
        case .places: [.entry, .menuBar, .desktop]
        case .account: [.account]
        case .diagnostics: [.diagnostics]
        }
    }
}

/// One subject of the settings window: its header, then its groups on a scrolling page.
struct SettingsPaneContent: View {
    let pane: SettingsWindowPane
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.sectionGap) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(L(pane.title)).font(DS.sheetTitle).foregroundStyle(DS.ink)
                    Text(L(pane.detail)).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1)
                }
                if pane == .appearance {
                    AppearancePicker()
                }
                ForEach(pane.sections, id: \.self) { SettingsSectionContent(section: $0, titled: pane.sections.count > 1) }
            }
            .padding(.horizontal, DS.gutter).padding(.top, 4).padding(.bottom, DS.gutter)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
    }
}

/// Appearance as three small windows to pick from, as in System Settings.
struct AppearancePicker: View {
    @AppStorage("appearance") private var appearance = Appearance.system

    var body: some View {
        HStack(spacing: 18) {
            ForEach(Appearance.allCases, id: \.self) { item in
                let on = item == appearance
                Button { withAnimation(DS.spring) { appearance = item } } label: {
                    VStack(spacing: 8) {
                        thumbnail(item)
                            .frame(width: 128, height: 84)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(on ? DS.accent : DS.hairline, lineWidth: on ? 2.5 : 0.75))
                            .shadow(color: .black.opacity(on ? 0.12 : 0.05), radius: on ? 6 : 3, y: 2)
                        Text(L(item.title)).font(on ? DS.smallStrong : DS.small).foregroundStyle(on ? DS.ink : DS.ink2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .accessibilityLabel(L(item.title))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .glass()
    }

    @ViewBuilder private func thumbnail(_ item: Appearance) -> some View {
        switch item {
        case .light: window(dark: false)
        case .dark: window(dark: true)
        case .system:
            ZStack {
                window(dark: false)
                window(dark: true).mask(HStack(spacing: 0) { Color.clear; Color.black })
            }
        }
    }

    private func window(dark: Bool) -> some View {
        let page = dark ? Color(red: 0.11, green: 0.11, blue: 0.12) : Color(red: 0.96, green: 0.96, blue: 0.95)
        let card = dark ? Color(red: 0.16, green: 0.16, blue: 0.18) : .white
        let line = dark ? Color.white.opacity(0.18) : Color.black.opacity(0.10)
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 3) { ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0.opacity(0.85)).frame(width: 5, height: 5) } }
                    .padding(.bottom, 4)
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(i == 0 ? DS.accent.opacity(0.85) : line).frame(width: i == 0 ? 22 : 26, height: 4)
                }
                Spacer()
            }
            .padding(7).frame(width: 40, alignment: .leading).frame(maxHeight: .infinity)
            .background(dark ? Color.white.opacity(0.04) : Color.black.opacity(0.03))
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4).fill(dark ? AnyShapeStyle(HeroTone.violet.gradient) : AnyShapeStyle(card))
                    .frame(height: 22)
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 4).fill(card)
                    RoundedRectangle(cornerRadius: 4).fill(card)
                }
            }
            .padding(8)
        }
        .background(page)
    }
}

/// The system's sidebar material (translucent, behind the window), for a sidebar drawn without a
/// split view.
struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}
