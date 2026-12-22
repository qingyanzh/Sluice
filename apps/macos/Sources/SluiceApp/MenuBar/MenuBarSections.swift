import SluiceMenuKit
import AppKit
import SwiftUI

/// The status menu's parts, in the order `menuNeedsUpdate` lists them, and the rows they are made of.
///
/// A row's current value stands at the right, next to the arrow, in the one row of our own that
/// reads its edges from the system rows (`MenuColumnView`); quantities are system badges.
extension MenuBarStatusItem {
    // MARK: Parts

    func addWindowRows(to menu: NSMenu) {
        add(to: menu, .showMainWindow) { [showWindow] in showWindow(nil) }
        add(to: menu, .openPanel) { [showPanel] in showPanel(nil) }
    }

    func addModeMenu(to menu: NSMenu, _ state: MenuBarState) {
        let modes = submenu(in: menu, title: "出站模式", enabled: core.canChangeRouting, value: L(state.mode.title))
        for option in OutboundMode.allCases {
            let rawValue = option.rawValue
            add(to: modes, .mode(option), checked: option == state.mode) { [core, rawValue] in core.setMode(rawValue) }
        }
    }

    /// What the outbound mode chooses from: a row per policy group, or the global exit. Direct
    /// mode chooses nothing.
    func addPolicyRows(to menu: NSMenu, _ state: MenuBarState) {
        if MenuPolicyPresentation.showsGroups(mode: state.mode) && !state.groups.isEmpty {
            menu.addItem(.sectionHeader(title: L("策略组")))
            let context = core.groupContext()
            for group in state.groups { addGroupMenu(group, context, to: menu) }
        } else if state.mode == .global {
            addGlobalExitMenu(state.globalRoute, to: menu)
        } else if state.mode == .rule {
            menu.addItem(info("暂无策略组 · 可在「策略」页新建"))
        }
    }

    func addSubscriptionMenu(to menu: NSMenu) {
        let subscriptions = submenu(in: menu, title: "订阅")
        if !core.subscriptionNotices.isEmpty { (menu.items.last as? MenuRowItem)?.rowBadge = .newItems(core.subscriptionNotices.count) }
        let real = core.realSubscriptions
        if real.isEmpty {
            subscriptions.addItem(info("暂无订阅"))
        }
        for status in real { addSubscriptionStatus(status, to: subscriptions) }
        for notice in core.subscriptionNotices.prefix(3) {
            subscriptions.addItem(info("「\(notice.source)」\(notice.summary)"))
        }
        subscriptions.addItem(.separator())
        add(to: subscriptions, .updateSubscriptions, title: core.updatingSubscriptions ? "正在更新…" : nil,
            enabled: !core.subscriptions.isEmpty && !core.updatingSubscriptions) { [core] in
            Task { if let error = await core.updateSubscriptions() { core.fail(L("更新订阅"), message: error) } }
        }
        add(to: subscriptions, "管理订阅…", symbol: "link") { [showWindow] in showWindow(.subscriptions) }
    }

    /// The current exit's reading, with the same latency badge as every node's. Choosing the row
    /// tests every node; the shortcut belongs to 测试延迟 in the main menu.
    func addNetworkQualityRow(to menu: NSMenu) {
        // Testing shows only for a test people started (background results wait for the next opening).
        let testing = { [core] in core.isMeasuringLatency && core.isTesting(node: core.currentOutboundReference) }
        var shown = Self.latencyBadge(core.networkLatency, testing: testing())
        let item = add(to: menu, "网络质量", enabled: core.canTestNodes) { [core] in core.testAll() }
        let row = MenuColumnView(item: item, name: L("网络质量"), latency: shown)
        item.view = row
        measurementRefreshers.append { [core, weak row] lookup in
            // The whole badge is compared: a test that ends on the same reading still leaves 正在测试….
            let next = Self.latencyBadge(lookup.latency(core.currentPolicyReference), testing: testing())
            guard next != shown else { return }
            shown = next
            row?.update(latency: next)
        }
    }

    /// The apps on the network (`MenuClients`), keyed like every request list (`AppNames.client`),
    /// so names and icons match the panel.
    func addClientRows(to menu: NSMenu, running: Bool) {
        let clients = MenuClients(active: core.activeConnections, totals: core.stats?.apps ?? [])
        menu.addItem(.sectionHeader(title: L("进程与客户端")))
        guard !clients.rows.isEmpty else {
            menu.addItem(info(running ? "暂无流量" : "—"))
            return
        }
        for client in clients.rows {
            let item = add(to: menu, AppNames.display(client.app)) { [showPanel] in showPanel(client.moving ? .active : .traffic) }
            item.image = Self.menuIcon(client.app)
            // The icon says which app it is.
            item.showsImageAlways = true
            // Its busier direction's rate while it moves ("↓ 3.1 MB/s"), else what it has moved
            // since the core started ("128 MB").
            item.rowBadge = .text(client.moving
                ? (client.down >= client.up ? "↓ " : "↑ ") + DisplayFormat.rate(max(client.down, client.up))
                : DisplayFormat.bytes(unsigned: client.total))
        }
        if clients.count > clients.rows.count {
            add(to: menu, String(format: L("全部 %lld 个应用…"), clients.count)) { [showPanel] in showPanel(.traffic) }
        }
    }

    /// The two proxy switches, which also say whether Sluice has taken over, and the terminal's
    /// proxy command.
    func addTakeoverRows(to menu: NSMenu, _ state: MenuBarState) {
        // A switch that cannot be used says why in its title.
        let blocked = { (command: AppCommand) in state.takeoverBlocked.map { String(format: L("%@（%@）"), L(command.title), $0) } }
        add(to: menu, .systemProxy, title: blocked(.systemProxy), enabled: state.canSetSystemProxy,
            checked: state.systemProxyOn) { [core, on = !state.systemProxyOn] in core.setSystemProxy(on) }
        add(to: menu, .enhancedMode, title: blocked(.enhancedMode),
            enabled: state.canSetSystemProxy, checked: state.enhancedMode) { [core, on = !state.enhancedMode] in core.requestEnhancedMode(on) }
        add(to: menu, .copyTerminalProxy, enabled: terminalProxyCommand != nil) { [weak self] in
            if let command = self?.terminalProxyCommand { copyText(command) }
        }
    }

    /// The pages in the sidebar's order (⌘1–⌘5), the panel's views, then display and maintenance.
    /// Divided by separators only: section titles sit indented and break the menu's left edge.
    func addFeaturesMenu(to menu: NSMenu, _ state: MenuBarState) {
        let features = submenu(in: menu, title: "功能")
        for pane in Pane.numbered {
            add(to: features, .page(pane)) { [showWindow] in showWindow(pane) }
        }
        features.addItem(.separator())
        add(to: features, .panelView(.recent)) { [showPanel] in showPanel(.recent) }
        add(to: features, .panelView(.logs)) { [showPanel] in showPanel(.logs) }
        add(to: features, .events) { [core, showWindow] in
            core.requestedEvents = true
            showWindow(nil)
        }
        features.addItem(.separator())
        addDisplayMenu(to: features, state)
        features.addItem(.separator())
        addDiagnosticsRow(to: features, isExporting: state.isExporting)
        addUpdateRow(to: features)
    }

    func addProfileRows(to menu: NSMenu, _ state: MenuBarState) {
        let profiles = submenu(in: menu, title: AppCommand.switchProfile.title, enabled: !core.profileNames.isEmpty)
        for name in core.profileNames {
            add(to: profiles, name, checked: name == state.profileName) { [core, name] in
                Task {
                    do { try await core.switchProfile(to: name) }
                    catch {
                        if HelperPrompt.handle(error, retry: { Task { try? await core.switchProfile(to: name) } }) { return }
                        core.fail(L("切换配置"), error)
                    }
                }
            }
        }
        add(to: menu, .reload, enabled: state.state == .running && !state.reloading) { [core] in core.reload() }
    }

    /// The system's own Quit, as in every app's menu (not one of the app's commands).
    func addQuitRow(to menu: NSMenu) {
        add(to: menu, "退出", key: "q") { NSApp.terminate(nil) }
    }

    // MARK: Nodes

    private func addGroupMenu(_ group: PolicyGroup, _ context: PolicyGroupContext, to menu: NSMenu) {
        let groupName = group.group
        let facts = context.facts(group)
        let test = MenuLatencyTestView(
            isTesting: { [core] in core.testingGroups.contains(groupName) },
            failure: { [core] in core.lastActionError?.hasPrefix("测试 \(groupName) 失败：") == true },
            progress: { [core] in core.groupTestProgress(groupName) },
            action: { [core] in core.test(group: groupName) })
        let nodes = group.options.map { option in
            NodeChoice(name: option.name, label: PolicyGroupFacts.optionLabel(option.name, labels: context.labels),
                       chosen: group.selected == option.name) { [core] in
                if core.state == .running, group.isSelectable { core.select(group: groupName, option: option.name) }
                else { core.test(node: option.name) }
            }
        }
        fill(submenu(in: menu, title: facts.title, value: facts.current), with: nodes, test: test, lookup: context.lookup) { [core] in
            core.isTesting(group: groupName, option: $0)
        }
    }

    private func addGlobalExitMenu(_ route: GlobalRoute, to menu: NSMenu) {
        let test = MenuLatencyTestView(
            isTesting: { [core] in core.testingGlobalNodes },
            failure: { [core] in core.lastActionError?.hasPrefix("测试 ") == true },
            progress: { [core] in core.batchTestProgress },
            action: { [core] in core.testNodes([route.selected] + route.options) })
        let nodes = route.options.map { name in
            NodeChoice(name: name, label: subscriptionShortLabel(name), chosen: name == route.selected) { [core] in core.selectGlobal(name) }
        }
        let global = submenu(in: menu, title: "全局出口", enabled: core.canChangeRouting, value: subscriptionShortLabel(route.selected))
        fill(global, with: nodes, test: test, lookup: core.latencyLookup) { [core] in core.isGlobalNodeTesting($0) }
    }

    /// A row of a node submenu. `name` is the node's reference, `label` its name for people.
    private struct NodeChoice {
        let name: String
        let label: String
        let chosen: Bool
        let choose: () -> Void
    }

    /// A node submenu: the latency test, then every node with its reading. The test is the one row
    /// of our own here, so it runs with the menu open and its progress shows in place; it lines up
    /// with the system rows (`MenuLatencyTestView`).
    private func fill(_ menu: NSMenu, with nodes: [NodeChoice], test: MenuLatencyTestView, lookup: PolicyLatencyLookup,
                      isTesting: @escaping (String) -> Bool) {
        // Return on the row (keyboard) runs the test as a click does.
        let testItem = MenuBarAction(title: L(AppCommand.testLatency.title)) { [weak test] in test?.runTest() }
        testItem.view = test
        menu.addItem(testItem)
        menu.addItem(.separator())
        let edge = MenuRowItem.latencyRightEdge(fitting: nodes.map(\.label))
        menu.minimumWidth = Self.nodeMenuWidth(edge)
        let rows = nodes.map { node in
            let item = add(to: menu, node.label, checked: node.chosen, action: node.choose)
            item.latencyEdge = edge
            return (item: item, name: node.name)
        }
        let refresh: (PolicyLatencyLookup) -> Void = { lookup in
            for row in rows { row.item.rowBadge = Self.latencyBadge(lookup.latency(row.name), testing: isTesting(row.name)) }
        }
        refresh(lookup)
        test.refreshResults = { [core] in refresh(core.latencyLookup) }
        testViews.append(test)
        measurementRefreshers.append(refresh)
    }

    /// A node's latency on a soft verdict tint (`MenuLatencyBadge`): "120 ms",
    /// "失败", "—" (`LatencyReading`, the one wording); a running test reads "正在测试…" on the
    /// neutral tint.
    static func latencyBadge(_ milliseconds: Int?, testing: Bool) -> MenuRowBadge {
        if testing { return .latency(L("正在测试…"), nil) }
        // The reading's own badge form (`LatencyReading.badgeText`).
        return .latency(LatencyReading(milliseconds: milliseconds).badgeText, milliseconds)
    }

    /// A node submenu wide enough for its badge column (`MenuRowItem.latencyRightEdge(fitting:)`):
    /// the column is measured from the title's start (28 pt in, past the tick column) and the
    /// menu keeps its trailing margin. A column wider than the menu drew no badges at all, the
    /// tab stop fell outside the row.
    nonisolated static func nodeMenuWidth(_ edge: CGFloat) -> CGFloat {
        max(policyMinimumWidth, (edge + 28 + 24).rounded(.up))
    }

    // MARK: Parts of a submenu

    /// The nodes page's owners, so the menu has no words of its own: the summary line, then the
    /// health word in its colour with the failure's cause, which does not repeat the name the
    /// heading already gives.
    private func addSubscriptionStatus(_ status: SubscriptionStatus, to menu: NSMenu) {
        let health = SubscriptionHealth(status)
        menu.addItem(.sectionHeader(title: subscriptionShortLabel(status.group)))
        menu.addItem(readableInfo(SubscriptionHealth.summary(status)))
        if health.verdict == .attention || health.verdict == .problem {
            let line = core.subscriptionFailureReason(status.group).map { String(format: L("%@：%@"), health.word, $0) } ?? health.word
            menu.addItem(readableInfo(line, color: NSColor(health.verdict.color)))
        }
    }

    private func addDisplayMenu(to menu: NSMenu, _ state: MenuBarState) {
        let display = submenu(in: menu, title: "菜单栏显示", symbol: "menubar.rectangle")
        for option in MenuBarDisplayMode.allCases {
            let rawValue = option.rawValue
            add(to: display, option.title, checked: state.displayMode == option) { [weak self, core, rawValue] in
                core.preferences.set(rawValue, forKey: "menuBarDisplayMode")
                self?.refreshSettings()
            }
        }
        display.addItem(.separator())
        add(to: display, "显示当前的出站模式", checked: state.showOutboundMode) { [weak self, show = !state.showOutboundMode] in
            guard let self else { return }
            core.preferences.set(show, forKey: "menuBarShowOutboundMode")
            refreshSettings()
        }
    }

    private func addDiagnosticsRow(to menu: NSMenu, isExporting: Bool) {
        let diagnostics = DiagnosticsExporter.shared
        add(to: menu, .exportDiagnostics, enabled: !isExporting) { [core, showWindow] in
            if core.lastActionError?.hasPrefix("导出诊断信息失败：") == true { core.lastActionError = nil }
            Task {
                await diagnostics.export(api: core.state == .running ? core.api : nil,
                                         binary: core.coreBinary, configPath: core.configPath,
                                         report: AppDiagnosticsReport.text(core: core))
                if case .failed(let message) = diagnostics.state {
                    core.fail(L("导出诊断信息"), message: message)
                    SettingsWindowPane.diagnostics.select()
                    showWindow(.overview)
                }
            }
        }
    }

    private func addUpdateRow(to menu: NSMenu) {
        if let version = Updater.shared.availableVersion {
            add(to: menu, String(format: L("更新到 Sluice %@…"), version), symbol: "arrow.down.circle.fill") { Updater.shared.showAvailable() }
        } else {
            add(to: menu, "检查更新…", symbol: "arrow.down.circle", enabled: Updater.shared.canCheck) { Updater.shared.checkForUpdates() }
        }
    }

    // MARK: What a row shows or copies

    /// `export https_proxy=… http_proxy=… all_proxy=…` for the configured listeners.
    private var terminalProxyCommand: String? {
        var parts: [String] = []
        // An IPv6 listener (`[::1]:6252`) needs its brackets back inside a URL.
        let authority = { (host: String, port: Int) in host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
        if let (host, port) = SystemProxy.split(core.summary.httpListen) {
            parts += ["https_proxy=http://\(authority(host, port))", "http_proxy=http://\(authority(host, port))"]
        }
        if let (host, port) = SystemProxy.split(core.summary.socksListen) { parts.append("all_proxy=socks5://\(authority(host, port))") }
        return parts.isEmpty ? nil : "export " + parts.joined(separator: " ")
    }

    /// The process's icon as the request lists show it (`AppNames.icon`: the app bundle on the
    /// reported executable path, a stand-in for tools and helpers), at menu size. The cached
    /// image is shared with every list, so the menu resizes a copy, never the original.
    /// The same image object for a process every time, so the helper's copy reuses its PNG
    /// (`MenuSerializer.png`) when the closed menu is rebuilt.
    static func menuIcon(_ process: String?) -> NSImage {
        let key = process ?? ""
        if let cached = menuIcons[key] { return cached }
        let icon = (AppNames.icon(process).copy() as? NSImage) ?? AppNames.icon(process)
        icon.size = NSSize(width: 16, height: 16)
        if menuIcons.count > 64 { menuIcons.removeAll() }
        menuIcons[key] = icon
        return icon
    }
    private static var menuIcons: [String: NSImage] = [:]

    // MARK: Rows

    /// A non-interactive line (status, rates, hints).
    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: L(title), action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func readableInfo(_ title: String, color: NSColor = .labelColor) -> NSMenuItem {
        let title = L(title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: color])
        item.isEnabled = true
        return item
    }

    /// A command from the one command list (`AppCommand`): its name, symbol and shortcut.
    /// `title` replaces the name only while the command shows a state of its own ("正在更新…").
    @discardableResult
    private func add(to menu: NSMenu, _ command: AppCommand, title: String? = nil, enabled: Bool = true,
                     checked: Bool = false, action: @escaping () -> Void) -> MenuBarAction {
        let key = command.shortcut.map(Self.keyEquivalent)
        let item = MenuBarAction(title: L(title ?? command.title), keyEquivalent: key?.key ?? "", modifiers: key?.modifiers ?? [], action: action)
        item.symbolName = command.icon
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        menu.addItem(item)
        return item
    }

    /// A SwiftUI shortcut as an AppKit key equivalent.
    nonisolated static func keyEquivalent(_ shortcut: KeyboardShortcut) -> (key: String, modifiers: NSEvent.ModifierFlags) {
        let special: [KeyEquivalent: Character] = [
            .upArrow: Character(UnicodeScalar(NSUpArrowFunctionKey)!), .downArrow: Character(UnicodeScalar(NSDownArrowFunctionKey)!),
            .leftArrow: Character(UnicodeScalar(NSLeftArrowFunctionKey)!), .rightArrow: Character(UnicodeScalar(NSRightArrowFunctionKey)!),
            .delete: Character(UnicodeScalar(NSBackspaceCharacter)!), .return: "\r", .escape: "\u{1b}", .tab: "\t", .space: " ",
        ]
        let key = special[shortcut.key] ?? shortcut.key.character
        var flags: NSEvent.ModifierFlags = []
        if shortcut.modifiers.contains(.command) { flags.insert(.command) }
        if shortcut.modifiers.contains(.option) { flags.insert(.option) }
        if shortcut.modifiers.contains(.control) { flags.insert(.control) }
        if shortcut.modifiers.contains(.shift) { flags.insert(.shift) }
        return (String(key), flags)
    }

    @discardableResult
    private func add(to menu: NSMenu, _ title: String, key: String = "", symbol: String? = nil, enabled: Bool = true,
                     checked: Bool = false, action: @escaping () -> Void) -> MenuBarAction {
        let item = MenuBarAction(title: L(title), keyEquivalent: key, action: action)
        item.symbolName = symbol
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        menu.addItem(item)
        return item
    }

    /// A submenu's row; `value` (its current choice) stands at the right, next to the arrow,
    /// in the shared value row (`MenuColumnView`), in the secondary colour: a choice is an
    /// action, never coloured.
    private func submenu(in menu: NSMenu, title: String, symbol: String? = nil, enabled: Bool = true,
                         value: String? = nil) -> NSMenu {
        let item = MenuRowItem(title: L(title), action: nil, keyEquivalent: "")
        item.symbolName = symbol
        item.isEnabled = enabled
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        item.submenu = submenu
        // A long choice (a node named at length) is cut in the middle, so it does not widen the
        // whole menu; the full name is in the submenu.
        if let value { item.view = MenuColumnView(item: item, name: L(title), detail: Self.shortValue(value), color: .secondaryLabelColor) }
        menu.addItem(item)
        return submenu
    }

    /// At most 30 characters, the middle left out: the whole name is in the submenu, and 40 made
    /// the status menu about 500 pt wide.
    nonisolated static func shortValue(_ value: String) -> String {
        guard value.count > 30 else { return value }
        return String(value.prefix(15)) + "…" + String(value.suffix(14))
    }
}
