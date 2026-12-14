import SwiftUI

/// One thing the command palette can do.
struct PaletteCommand: Identifiable, Equatable {
    enum Action: Equatable {
        case pane(Pane)
        case mode(String)
        case select(group: String, option: String)
        case systemProxy(Bool)
        case reload
        case testAll
        case updateSubscriptions
        case profile(String)
        case events
        case runScript(String)
        case checkGuard
        case desktopCard(DesktopCardKind, Bool)
        case newProfile
        /// A page's sheet (`Core.requestPageAction`).
        case page(PageAction)
        case gettingStarted
        case panel(RequestsViewKind?)
    }
    enum Section: Int { case action, page, mode, profile, node }

    let id: String
    let section: Section
    let title: String
    var subtitle: String = ""
    let icon: String
    /// Extra words the search matches, e.g. the English name of a Chinese title.
    var keywords: String = ""
    let action: Action

    var sectionTitle: String {
        switch section {
        case .action: "操作"
        case .page: "前往"
        case .mode: "出站模式"
        case .profile: "切换配置"
        case .node: "切换节点"
        }
    }
}

/// What the palette offers for the app's current state, and how a query narrows it.
/// Pure, so the list and the matching are covered by tests without a window.
enum CommandPaletteModel {
    struct Snapshot {
        var running = false
        var canChangeRouting = false
        var canTakeOver = false
        var canTest = false
        var busy = false
        var systemProxyOn = false
        var mode = "rule"
        /// The groups' facts (`PolicyGroupFacts`), as the policy page and the status menu read them.
        var groups: [PolicyGroupFacts] = []
        /// Every group's title (`PolicyGroupContext.labels`), for a group listed as a choice.
        var groupLabels: [String: String] = [:]
        var profiles: [String] = []
        var activeProfile = ""
        var hasSubscriptions = false
        var scripts: [ScriptStatus] = []
        var scripting = true
        var hasGuards = false
        var guardCardShown = false
        var accountCardShown = false
        /// 设置 → 扩展 has account switching on (the accounts card belongs to it).
        var accountsFeature = false
    }

    static func commands(_ s: Snapshot) -> [PaletteCommand] {
        // Every action is a main-menu command, named by `AppCommand` (design-system.md 3.4).
        func command(_ c: AppCommand, _ action: PaletteCommand.Action, subtitle: String = "", keywords: String = "", section: PaletteCommand.Section = .action, title: String? = nil) -> PaletteCommand {
            PaletteCommand(id: c.id, section: section, title: title ?? c.shortTitle, subtitle: subtitle, icon: c.icon, keywords: keywords, action: action)
        }
        var out: [PaletteCommand] = []
        if s.canTakeOver {
            out.append(command(.systemProxy, .systemProxy(!s.systemProxyOn), subtitle: s.systemProxyOn ? "关闭，恢复直连" : "开启，自动启动代理服务",
                               keywords: "system proxy 代理 开关 开启 关闭"))
        }
        if s.running, !s.busy {
            out.append(command(.reload, .reload, subtitle: "重新读取配置并应用", keywords: "reload 重新载入"))
        }
        if s.canTest {
            out.append(command(.testLatency, .testAll, subtitle: "测试每个节点的延迟", keywords: "test latency 测速 延迟 全部节点"))
        }
        if s.running, s.hasSubscriptions, !s.busy {
            out.append(command(.updateSubscriptions, .updateSubscriptions, subtitle: "立即下载订阅并应用", keywords: "update subscription 订阅 更新"))
        }
        if s.running, s.scripting, !s.busy {
            for script in s.scripts where script.canRun {
                out.append(PaletteCommand(id: AppCommand.runScript.id + "." + script.name, section: .action,
                                          title: L(AppCommand.runScript.title) + "「" + script.name + "」", icon: AppCommand.runScript.icon,
                                          keywords: "cron script run 定时 脚本 运行", action: .runScript(script.name)))
            }
        }
        if s.running, s.hasGuards {
            out.append(command(.checkGuard, .checkGuard, subtitle: "重新核实受守护服务的节点出口", keywords: "egress guard exit ip 出口守护 检测"))
        }
        out.append(command(.guardCard, .desktopCard(.guardStatus, !s.guardCardShown), subtitle: s.guardCardShown ? "从桌面隐藏" : "显示在桌面",
                           keywords: "desktop card widget 桌面 卡片 出口守护"))
        if s.accountsFeature {
            out.append(command(.accountsCard, .desktopCard(.accounts, !s.accountCardShown), subtitle: s.accountCardShown ? "从桌面隐藏" : "显示在桌面",
                               keywords: "desktop card widget account 桌面 卡片 账号 ChatGPT Claude"))
        }
        out.append(command(.gettingStarted, .gettingStarted, subtitle: "逐步指引：添加节点、选择分流方式、开启系统代理、设置出口守护",
                           keywords: "getting started onboarding guide 新手 引导 开始使用"))
        // The panel's views are destinations too: requests and the log live only there.
        out.append(command(.openPanel, .panel(nil), subtitle: "在单独的窗口中查看请求、DNS、客户端、流量与日志",
                           keywords: "panel dashboard window requests 面板 窗口 请求", section: .page))
        for view in RequestsViewKind.allCases {
            out.append(command(.panelView(view), .panel(view), subtitle: "在面板中打开",
                               keywords: "panel " + view.rawValue + (view == .logs ? " logs" : " requests"), section: .page))
        }
        out.append(command(.events, .events, subtitle: "状态、警告与错误", keywords: "events notifications 事件 通知"))
        if !s.busy {
            out.append(command(.newProfile, .newProfile, subtitle: "智能配置或空白的自定义配置", keywords: "new profile smart custom 新建 智能 自定义 配置"))
            out.append(command(.addSubscription, .page(.addSubscription), subtitle: "节点列表或 Clash、Surge、sing-box 配置，只导入节点",
                               keywords: "add subscription import clash surge 添加 订阅 导入"))
            out.append(command(.addNode, .page(.addNode), subtitle: "粘贴分享链接、代理行或节点片段", keywords: "add node share link paste 添加 节点 链接"))
            out.append(command(.newChain, .page(.newChain), subtitle: "经多个节点依次转发", keywords: "new chain relay 链路 新建"))
            out.append(command(.addRule, .page(.addRule), subtitle: "放在最终规则之前", keywords: "add rule 添加 规则"))
            out.append(command(.newGroup, .page(.newGroup), subtitle: "选择节点与出站方式", keywords: "new policy group 新建 策略组"))
        }
        out.append(command(.testRule, .page(.testRule), subtitle: "查看主机匹配的规则", keywords: "test rule route match 测试 规则"))
        // The subscriptions view lives on the nodes page but is still worth finding by name.
        for pane in Pane.ordered + [.subscriptions] where pane.isAvailable() {
            out.append(PaletteCommand(id: "pane." + pane.rawValue, section: .page, title: pane.title, subtitle: pane.subtitle,
                                      icon: pane.icon, keywords: pane.rawValue, action: .pane(pane)))
        }
        if s.running, s.canChangeRouting {
            for mode in OutboundMode.allCases where mode.rawValue != s.mode {
                out.append(command(.mode(mode), .mode(mode.rawValue), subtitle: "切换出站模式", keywords: mode.rawValue + " mode 模式", section: .mode))
            }
        }
        if !s.busy {
            for name in s.profiles where name != s.activeProfile {
                out.append(PaletteCommand(id: "profile." + name, section: .profile, title: name, subtitle: "切换到此配置",
                                          icon: AppCommand.switchProfile.icon, keywords: "profile 配置", action: .profile(name)))
            }
        }
        if s.running, !s.busy {
            for group in s.groups where group.isSelectable {
                for option in group.options where option != group.selected {
                    out.append(PaletteCommand(id: "select.\(group.name).\(option)", section: .node,
                                              title: s.groupLabels[option] ?? subscriptionNodeLabel(option), subtitle: "\(group.title) · 当前 \(group.current)",
                                              icon: "arrow.triangle.swap", keywords: option + " " + group.name,
                                              action: .select(group: group.name, option: option)))
                }
            }
        }
        return out
    }

    /// Every word of the query must appear somewhere in the command. Commands whose title
    /// starts with the query come first; otherwise the original order is kept. An empty
    /// query lists everything except node choices, which would bury the rest.
    static func filter(_ commands: [PaletteCommand], query: String, limit: Int = 60) -> [PaletteCommand] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return Array(commands.filter { $0.section != .node }.prefix(limit)) }
        let first = words[0]
        let matched = commands.enumerated().compactMap { index, command -> (rank: Int, index: Int, command: PaletteCommand)? in
            let title = command.title.lowercased()
            let haystack = title + " " + command.subtitle.lowercased() + " " + command.keywords.lowercased()
            guard words.allSatisfy(haystack.contains) else { return nil }
            let rank = title.hasPrefix(first) ? 0 : title.contains(first) ? 1 : 2
            return (rank, index, command)
        }
        return matched.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.prefix(limit).map(\.command)
    }
}

/// ⌘K: one field to jump to a page, switch the outbound mode, a node or a profile, or run
/// a common action, without leaving the keyboard.
struct CommandPalette: View {
    @Environment(Core.self) var core
    @Binding var shown: Bool
    @Binding var pane: Pane?
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool
    /// Where the palette card sits in the window, so a click anywhere else closes it.
    @State private var cardFrame: CGRect = .zero
    @State private var monitor: Any?

    private var snapshot: CommandPaletteModel.Snapshot {
        CommandPaletteModel.Snapshot(
            running: core.state == .running, canChangeRouting: core.canChangeRouting,
            canTakeOver: core.canRequestTakeover && (core.summary.httpListen != nil || core.summary.socksListen != nil),
            canTest: core.canTestNodes && !core.isMeasuringLatency,
            busy: core.reloading || core.restarting || core.takeoverBusy || core.updatingSubscriptions,
            systemProxyOn: core.displayedSystemProxyOn, mode: core.mode, groups: core.realStrategyGroups.map(core.groupContext().facts), groupLabels: core.groupLabels,
            profiles: core.profileNames,
            activeProfile: URL(fileURLWithPath: core.configPath).deletingPathExtension().lastPathComponent,
            hasSubscriptions: !core.realSubscriptions.isEmpty, scripts: core.scriptStatus, scripting: core.scriptingEnabled, hasGuards: !core.guardSettings.entries.isEmpty,
            guardCardShown: DesktopCards.isEnabled(.guardStatus), accountCardShown: DesktopCards.isEnabled(.accounts),
            accountsFeature: OptionalFeature.accounts.isOn())
    }

    var body: some View {
        let results = CommandPaletteModel.filter(CommandPaletteModel.commands(snapshot), query: query)
        let shape = RoundedRectangle(cornerRadius: DS.radius, style: .continuous)
        ZStack(alignment: .top) {
            // A light dim: the page stays legible behind, the card stays crisp in front.
            Color.black.opacity(0.16).ignoresSafeArea()
                .contentShape(Rectangle()).onTapGesture { close() }
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "command").font(DS.body).fontWeight(.medium).foregroundStyle(DS.ink3)
                    TextField("搜索页面、节点、配置或操作", text: $query)
                        .textFieldStyle(.plain).font(DS.searchField).focused($focused)
                        .onSubmit { run(results) }
                        .onKeyPress(.downArrow) { move(1, in: results); return .handled }
                        .onKeyPress(.upArrow) { move(-1, in: results); return .handled }
                        .onExitCommand { close() }
                    Text("esc").font(DS.footnote).foregroundStyle(DS.ink3)
                        .padding(.horizontal, 8).frame(height: 20)
                        .quietPanel(in: RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous))
                }
                .padding(.horizontal, 16).frame(height: 44)
                Divider().opacity(0.6)
                if results.isEmpty {
                    Text("无匹配的结果").font(DS.body).foregroundStyle(DS.ink3)
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { index, command in
                                    if index == 0 || results[index - 1].section != command.section {
                                        Text(verbatim: L(command.sectionTitle)).font(DS.footnote.weight(.medium)).foregroundStyle(DS.ink3)
                                            .padding(.horizontal, 12).padding(.top, index == 0 ? 2 : 12).padding(.bottom, 2)
                                    }
                                    row(command, on: index == highlighted)
                                        .id(command.id)
                                        .onTapGesture { highlighted = index; run(results) }
                                        .onHover { if $0 { highlighted = index } }
                                }
                            }
                            .padding(8)
                        }.scrollBarRoom()
                        .frame(maxHeight: 360)
                        .nestedScroll()
                        .onChange(of: highlighted) { _, index in
                            if results.indices.contains(index) { proxy.scrollTo(results[index].id) }
                        }
                    }
                }
                Divider().opacity(0.6)
                HStack(spacing: 12) {
                    hint("↑↓", "选择"); hint("↩", "执行"); hint("esc", "关闭")
                    Spacer()
                    Text("⌘K").font(DS.footnote).foregroundStyle(DS.ink3)
                }
                .padding(.horizontal, 12).frame(height: 30)
            }
            .frame(width: 580)
            // Shadows come from the card's shape only, so the text inside stays sharp.
            .background {
                shape.fill(DS.floating)
                    .shadow(color: .black.opacity(0.10), radius: 1.5, y: 1)
                    .shadow(color: .black.opacity(0.14), radius: 22, y: 10)
            }
            .overlay(shape.strokeBorder(DS.hairline, lineWidth: 1))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { cardFrame = $0 }
            // Esc closes from anywhere, not only while the search field has focus.
            .background { Button("") { close() }.keyboardShortcut(.cancelAction).hidden().accessibilityHidden(true) }
            .padding(.top, 32)
        }
        .onAppear {
            // A turn later: in `onAppear` the overlay is not in the window yet, and opened from
            // the toolbar the clicked button kept the focus (typing went nowhere).
            DispatchQueue.main.async { focused = true }
            // A click outside the card closes it, wherever it lands in the window (toolbar,
            // sidebar or page); the click itself still reaches what was clicked.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
                if let window = event.window, let content = window.contentView {
                    let point = event.locationInWindow
                    let flipped = CGPoint(x: point.x, y: content.bounds.height - point.y)
                    if !cardFrame.contains(flipped) { DispatchQueue.main.async { close() } }
                }
                return event
            }
        }
        .onDisappear { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
        .onChange(of: query) { _, _ in highlighted = 0 }
        .transition(.opacity)
        .accessibilityAddTraits(.isModal)
    }

    private func row(_ command: PaletteCommand, on: Bool) -> some View {
        HStack(spacing: 12) {
            // The row's highlight says which is chosen; the icon keeps its colour (one sign, 6.4).
            Image(systemName: command.icon).font(DS.iconGlyph)
                .foregroundStyle(DS.iconRest).frame(width: 24, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: L(command.title)).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1)
                if !command.subtitle.isEmpty {
                    Text(verbatim: L(command.subtitle)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if on { Image(systemName: "return").font(DS.footnote).foregroundStyle(DS.ink3) }
        }
        .padding(.horizontal, 12).frame(height: 36)
        .rowHighlight(selected: on, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key).font(DS.footnote).foregroundStyle(DS.ink2)
                .padding(.horizontal, 4).frame(height: 18)
                .quietPanel(in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            Text(verbatim: L(label)).font(DS.footnote).foregroundStyle(DS.ink2)
        }
    }

    private func move(_ step: Int, in results: [PaletteCommand]) {
        guard !results.isEmpty else { return }
        highlighted = (highlighted + step + results.count) % results.count
    }

    private func close() { withAnimation(.easeOut(duration: 0.12)) { shown = false } }

    private func run(_ results: [PaletteCommand]) {
        guard results.indices.contains(highlighted) else { return }
        let command = results[highlighted]
        close()
        switch command.action {
        case .pane(let target): withAnimation(DS.spring) { pane = NodesPage.open(target) }
        case .newProfile: core.requestedProfileSheet = .create
        case .gettingStarted:
            UserDefaults.standard.set(false, forKey: GettingStartedStep.hiddenKey)
            AppWindows.showGuide?()
        case .page(let action): core.requestPageAction(action)
        case .mode(let mode): core.setMode(mode)
        case .select(let group, let option): core.select(group: group, option: option)
        case .systemProxy(let on): core.setSystemProxy(on)
        case .reload: core.reload()
        case .runScript(let name): Task { if let error = await core.runScript(name) { core.fail(L("运行脚本"), message: error) } }
        case .events: core.requestedEvents = true
        case .panel(let view): core.showPanel(view)
        case .checkGuard: Task { await core.checkGuardNow() }
        case .desktopCard(let kind, let on): DesktopCards.setEnabled(kind, on)
        case .testAll: core.testAll()
        case .updateSubscriptions:
            Task { if let error = await core.updateSubscriptions() { core.fail(L("更新订阅"), message: error) } }
        case .profile(let name):
            Task {
                do { try await core.switchProfile(to: name) }
                catch { core.fail(L("切换配置"), error) }
            }
        }
    }
}
