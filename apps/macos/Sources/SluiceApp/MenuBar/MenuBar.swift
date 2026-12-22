import SluiceMenuKit
import AppKit
import Combine
import SwiftUI

/// Only allocates the app's status item while the menu helper is unavailable.
/// The menu itself belongs to the owner and survives every handoff.
@MainActor
final class MenuBarFallback {
    private(set) var item: NSStatusItem?
    private var appearanceObservation: NSKeyValueObservation?

    func update(enabled: Bool, helperConnected: Bool, menu: NSMenu, length: CGFloat,
                appearanceChanged: @escaping @MainActor () -> Void) {
        guard enabled && !helperConnected else {
            appearanceObservation = nil
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            let created = NSStatusBar.system.statusItem(withLength: length)
            created.menu = menu
            created.button?.imagePosition = .imageOnly
            item = created
            appearanceObservation = created.button?.observe(\.effectiveAppearance) { _, _ in
                Task { @MainActor in appearanceChanged() }
            }
        }
        item?.length = length
    }

    isolated deinit { if let item { NSStatusBar.system.removeStatusItem(item) } }
}

@MainActor
final class MenuBarStatusItem: NSObject, NSMenuDelegate, MenuBarBridgeOwner {
    nonisolated static let mainMinimumWidth: CGFloat = 320
    nonisolated static let policyMinimumWidth: CGFloat = 260
    private let core: Core
    private let menuModel: MenuBarModel
    private let showWindow: (Pane?) -> Void
    private let showPanel: (RequestsViewKind?) -> Void
    /// Internal for tests: opening must keep these rows (MenuOpeningTests).
    let menu = NSMenu()
    private let fallback = MenuBarFallback()
    private var layout: MenuBarLayout
    private var subscriptions = Set<AnyCancellable>()
    private var coreWatch: ObservationWatch?
    private var showsMode = true
    private var dimWhenNotProxying = true
    private var imageCache = MenuBarImageCache()
    private var refreshPending = false
    private var accessibilityLabel: String?
    private var menuIsTracking = false
    private var measurementRefreshers: [(PolicyLatencyLookup) -> Void] = []
    private var menuTimer: Timer?
    /// The status item lives in SluiceMenuBar.app (MenuBarBridge); nil shows it here.
    private var bridge: MenuBarBridge?
    private var serializer = MenuSerializer()
    private var sentDocument: MenuDocument?
    private var prefetchWork: DispatchWorkItem?
    private var prefetchTimer: Timer?
    /// The copy the helper holds and opens with (`prefetch`), nil before one was sent.
    private var prefetched: MenuDocument?
    /// The menu's latency test rows, told when the menu opens again without a rebuild.
    private var testViews: [MenuLatencyTestView] = []
    /// Building the menu ahead of a click: no latency tests start.
    private var prefetching = false

    init(core: Core, showPanel: @escaping (RequestsViewKind?) -> Void = { _ in }, showWindow: @escaping (Pane?) -> Void) {
        self.core = core
        menuModel = MenuBarModel(core: core, diagnostics: .shared)
        self.showWindow = showWindow
        self.showPanel = showPanel
        let defaults = core.preferences
        let mode = MenuBarDisplayMode(rawValue: defaults.string(forKey: "menuBarDisplayMode") ?? "") ?? .iconAndSpeed
        let font = Self.font(in: defaults)
        layout = MenuBarLayout(mode: mode, font: font)
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        refreshSettings()
        core.enableAutomaticLatencyTesting()
        // The icon shows the core's state, mode and rates: redraw when one of them changes.
        // objectWillChange fires before @Published values are assigned; the redraw waits
        // for the next main-queue turn so the image uses the new rates.
        coreWatch = ObservationWatch(read: { [weak self] in
            guard let core = self?.core else { return }
            _ = (core.displayedSystemProxyOn, core.displayedEnhancedModeOn, core.displayedCoreState, core.mode, core.preferences)
        }, changed: { [weak self] in self?.scheduleRefresh() })
        core.live.objectWillChange.sink { [weak self] _ in
            self?.scheduleRefresh()
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refreshSettings()
            }.store(in: &subscriptions)
        bridge = MenuBarBridge(owner: self)
        // The menu's choices changed: the helper's copy is rebuilt.
        menuModel.$value.dropFirst().removeDuplicates().sink { [weak self] _ in self?.prefetchSoon() }.store(in: &subscriptions)
    }

    // MARK: SluiceMenuBar.app

    /// The helper came up or went away: one status item shows, the helper's or this one.
    func helperConnectionChanged() {
        if bridge?.connected != true {
            prefetchWork?.cancel()
            prefetchTimer?.invalidate(); prefetchTimer = nil
            prefetched = nil
            helperMenuDidClose()
        } else if prefetchTimer == nil {
            // The closed menu follows its readings (busiest processes, latencies, subscriptions)
            // so the copy the helper opens with is never more than this old; a copy that did not
            // change is not sent.
            let timer = Timer(timeInterval: Self.prefetchInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.prefetchTick() }
            }
            prefetchTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        refreshSettings()
    }

    /// The helper's menu is opening. It already shows the copy sent ahead (`prefetch`), so the
    /// menu is not rebuilt here: a rebuild made new rows, the helper replaced the whole open menu
    /// and its text moved after it appeared (user, 12-17). The same rows are sent back, with
    /// their identity unchanged; only a menu never sent ahead is built now.
    func helperMenuWillOpen() -> MenuDocument? {
        prefetchWork?.cancel()
        menuIsTracking = false
        if prefetched == nil {
            menuNeedsUpdate(menu)
        } else {
            core.scheduleAutomaticLatencyTests()
            testViews.forEach { $0.resetForOpening() }
        }
        menuWillOpen(menu)
        let document = serializer.document(menu)
        sentDocument = document
        return document
    }

    /// The menu the helper shows the moment it is clicked: rebuilt shortly after its choices
    /// change and every `prefetchInterval` while closed; the open menu receives values as updates.
    func prefetchSoon() {
        guard bridge?.connected == true, sentDocument == nil else { return }
        prefetchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.refreshPrefetch() }
        }
        prefetchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// As often as the closed menu's readings are taken (`Core.menuReadingAge`): every 2 s it was
    /// built three times from the same readings, on the main thread each time.
    nonisolated static let prefetchInterval: TimeInterval = Core.menuReadingAge

    /// Takes the readings and builds the menu from them; at once when they are kept fresh by a
    /// window on screen.
    private func prefetchTick() {
        guard sentDocument == nil else { return }
        if !core.refreshForMenu(then: { [weak self] in self?.refreshPrefetch() }) { refreshPrefetch() }
    }

    /// Rebuilds the closed menu and sends it ahead when it changed.
    private func refreshPrefetch() {
        guard let bridge, bridge.connected, sentDocument == nil else { return }
        if let document = buildPrefetch() { bridge.sendPrefetch(document) }
    }

    /// The closed menu as the helper will open it; nil when it is the copy already sent.
    func buildPrefetch() -> MenuDocument? {
        guard sentDocument == nil else { return nil }
        core.refreshForMenu()
        prefetching = true
        menuNeedsUpdate(menu)
        prefetching = false
        let document = serializer.document(menu)
        guard document != prefetched else { return nil }
        prefetched = document
        return document
    }

    func helperPerform(_ id: Int, generation: UUID) {
        serializer.perform(id, generation: generation)
    }

    func helperMenuDidClose() {
        menuDidClose(menu)
        // What the helper last showed is its copy now (it keeps the open menu's updates).
        if let sentDocument, prefetched != nil { prefetched = sentDocument }
        sentDocument = nil
        prefetchSoon()
    }

    /// While the helper's menu is open, the values its rows show (latencies, tests).
    private func sendMenuUpdate() {
        guard let bridge, bridge.connected, sentDocument != nil else { return }
        var serializer = self.serializer
        let document = serializer.document(menu)
        guard document != sentDocument else { return }
        sentDocument = document
        self.serializer = serializer
        bridge.sendUpdate(document)
    }

    func inspectMenu() {
        guard E2ELaunch.current != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let view = NSApp.keyWindow?.contentView else { return }
            let menu = NSMenu()
            menu.delegate = self
            menu.autoenablesItems = false
            // At the window's top right, whichever way the view counts y: the menu drops down
            // from there with room for its full height.
            let top = view.isFlipped ? 30 : view.bounds.height - 30
            menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.width - 20, y: top), in: view)
        }
    }

    private static func font(in defaults: UserDefaults) -> NSFont {
        MenuBarLayout.speedFont(size: defaults.double(forKey: "menuBarSpeedFontSize"))
    }

    private func refreshSettings() {
        let defaults = core.preferences
        let mode = MenuBarDisplayMode(rawValue: defaults.string(forKey: "menuBarDisplayMode") ?? "") ?? .iconAndSpeed
        let font = Self.font(in: defaults)
        if mode != layout.mode || font != layout.font {
            layout = MenuBarLayout(mode: mode, font: font)
        }
        let previousItem = fallback.item
        fallback.update(enabled: ApplicationVisibility(defaults: defaults).menuBar,
                        helperConnected: bridge?.connected == true, menu: menu, length: layout.statusItemLength) { [weak self] in
            self?.scheduleRefresh()
        }
        if previousItem !== fallback.item {
            imageCache = MenuBarImageCache()
            accessibilityLabel = nil
        }
        showsMode = defaults.object(forKey: "menuBarShowOutboundMode") as? Bool ?? true
        dimWhenNotProxying = defaults.object(forKey: "menuBarDimWhenNotProxying") as? Bool ?? true
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            refreshPending = false
            refreshImage()
        }
    }

    private func refreshImage() {
        let button = fallback.item?.button
        // A template image the menu bar tints itself (light or dark menu bar, selected or not):
        // the button's own appearance follows the app's chosen appearance, not the menu bar's, so
        // a Light app drew a black icon on a dark menu bar (VM 12-12). Only a failed core keeps
        // its red, drawn as is.
        let failed = core.displayedCoreState.isFailed
        let dark = failed && (button?.effectiveAppearance ?? NSApp.effectiveAppearance).bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let dimmed = MenuPolicyPresentation.dimsIcon(enabled: dimWhenNotProxying, systemProxy: core.displayedSystemProxyOn, enhanced: core.displayedEnhancedModeOn)
        let ink = (failed ? MenuPalette.reject : NSColor.black).withAlphaComponent(dimmed ? 0.55 : 1)
        let mode = OutboundMode(rawValue: core.mode) ?? .rule
        let mark: String = switch mode {
        case .direct: "D"
        case .global: "G"
        case .rule: "R"
        }
        let key = MenuBarImageKey(mode: layout.mode, font: layout.font,
                                  upload: layout.mode.showsSpeed ? core.displayedRates.up.menuText : "",
                                  download: layout.mode.showsSpeed ? core.displayedRates.down.menuText : "",
                                  modeMark: showsMode && layout.mode.showsIcon ? mark : "",
                                  showsMode: showsMode, dark: dark, ink: ink, failed: core.displayedCoreState.isFailed)
        if let button, let image = imageCache.image(for: key, render: {
            MenuBarLabel.image(layout: layout, upload: key.upload, download: key.download,
                               modeMark: key.modeMark, showsMode: key.showsMode, dark: dark, ink: ink, failed: key.failed)
        }) { image.isTemplate = !failed; button.image = image }
        // Spoken in the interface's language (VM 12-12: Chinese in the English build).
        var parts = ["Sluice", L(core.displayedCoreState.label)]
        if showsMode && layout.mode.showsIcon { parts.append(L(mode.title)) }
        if layout.mode.showsSpeed {
            parts.append(String(format: L("上传每秒 %@"), core.displayedRates.up.menuText))
            parts.append(String(format: L("下载每秒 %@"), core.displayedRates.down.menuText))
        }
        let label = parts.joined(separator: MenuKitText.listSeparator)
        bridge?.send(StatusLabel(visible: ApplicationVisibility(defaults: core.preferences).menuBar, displayMode: layout.mode.rawValue,
                                 fontSize: layout.font.pointSize, upload: key.upload, download: key.download, modeMark: key.modeMark,
                                 showsMode: key.showsMode, dimmed: dimmed, failed: key.failed, accessibilityLabel: label))
        if accessibilityLabel != label {
            accessibilityLabel = label
            button?.setAccessibilityLabel(label)
        }
    }

    /// Menu order: main window; outbound mode; one row per policy group
    /// (current choice on the right); network quality; busiest processes; takeover
    /// switches and the terminal proxy command; a features submenu; profiles and
    /// reload; quit. Takeover state is represented by the two proxy switches.
    func menuWillOpen(_ menu: NSMenu) {
        core.refreshForMenu()
        menuIsTracking = true
        // An open menu holds still: readings from background
        // tests (started on opening, or on their own schedule) wait for the next opening, so text
        // does not change under the pointer. Only a test started here, from the menu, updates it,
        // through to its last result.
        var userTesting = false
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.core.testingNodes.isEmpty || !self.core.testingGroups.isEmpty { userTesting = true }
                guard userTesting else { return }
                let lookup = self.core.latencyLookup
                self.measurementRefreshers.forEach { $0(lookup) }
                self.sendMenuUpdate()
            }
        }
        menuTimer = timer
        RunLoop.main.add(timer, forMode: .common); RunLoop.main.add(timer, forMode: .eventTracking)
    }
    func menuDidClose(_ menu: NSMenu) {
        menuIsTracking = false; menuTimer?.invalidate(); menuTimer = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !menuIsTracking else { return }
        measurementRefreshers = []
        testViews = []
        if !prefetching { core.scheduleAutomaticLatencyTests() }
        // Freeze menu choices during tracking; the fixed-width status label
        // continues receiving live rates independently.
        menuModel.refresh()
        let state = menuModel.value
        let latencyLookup = core.latencyLookup
        let running = state.state == .running
        menu.removeAllItems()
        menu.minimumWidth = Self.mainMinimumWidth

        add(to: menu, .showMainWindow) { [showWindow] in showWindow(nil) }
        add(to: menu, .openPanel) { [showPanel] in showPanel(nil) }
        let clients = menuClients()

        // A current value stays in a column at the right, next to the arrow: the outbound mode,
        // each group's choice and the network reading use the one row of our own that reads its
        // edges from the system rows (`MenuColumnView`); quantities are system badges (C1, E1,
        // G2).
        let showsGroups = MenuPolicyPresentation.showsGroups(mode: state.mode) && !state.groups.isEmpty

        menu.addItem(.separator())
        let modes = submenu(in: menu, title: "出站模式", enabled: core.canChangeRouting, value: L(state.mode.title))
        for option in OutboundMode.allCases {
            let rawValue = option.rawValue
            add(to: modes, .mode(option), checked: option == state.mode) { [core, rawValue] in core.setMode(rawValue) }
        }

        menu.addItem(.separator())
        if showsGroups {
            menu.addItem(.sectionHeader(title: L("策略组")))
            let context = core.groupContext()
            for group in state.groups {
                let groupName = group.group
                let facts = context.facts(group)
                let options = submenu(in: menu, title: facts.title, value: facts.current)
                options.minimumWidth = Self.policyMinimumWidth
                // F2: the one row of our own, so a test runs with the menu open and its progress
                // shows in place; it lines up with the system rows (MenuLatencyTestView).
                let testView = MenuLatencyTestView(
                    isTesting: { [core, groupName] in core.testingGroups.contains(groupName) },
                    failure: { [core, groupName] in core.lastActionError?.hasPrefix("测试 \(groupName) 失败：") == true },
                    progress: { [core, groupName] in core.groupTestProgress(groupName) },
                    action: { [core, groupName] in core.test(group: groupName) })
                // Return on the row (keyboard) runs the test as a click does.
                let testItem = MenuBarAction(title: L(AppCommand.testLatency.title)) { [weak testView] in testView?.runTest() }
                testItem.view = testView
                options.addItem(testItem)
                options.addItem(.separator())
                var nodes: [(item: MenuRowItem, name: String)] = []
                let edge = MenuRowItem.latencyRightEdge(fitting: group.options.map { PolicyGroupFacts.optionLabel($0.name, labels: context.labels) })
                options.minimumWidth = Self.nodeMenuWidth(edge)
                for option in group.options {
                    let optionName = option.name
                    let item = add(to: options, PolicyGroupFacts.optionLabel(optionName, labels: context.labels), checked: group.selected == optionName) { [core, groupName, optionName] in
                        if core.state == .running, group.isSelectable { core.select(group: groupName, option: optionName) }
                        else { core.test(node: optionName) }
                    }
                    item.latencyEdge = edge
                    item.rowBadge = Self.latencyBadge(latencyLookup.latency(optionName),
                                                      testing: core.isTesting(group: groupName, option: optionName))
                    nodes.append((item, optionName))
                }
                let refresh: (PolicyLatencyLookup) -> Void = { [core] lookup in
                    for node in nodes {
                        node.item.rowBadge = Self.latencyBadge(lookup.latency(node.name), testing: core.isTesting(group: groupName, option: node.name))
                    }
                }
                testView.refreshResults = { [core] in refresh(core.latencyLookup) }
                testViews.append(testView)
                measurementRefreshers.append(refresh)
            }
        } else if state.mode == .global {
            let global = submenu(in: menu, title: "全局出口", enabled: core.canChangeRouting, value: subscriptionShortLabel(state.globalRoute.selected))
            global.minimumWidth = Self.policyMinimumWidth
            let tester = MenuLatencyTestView(isTesting: { [core] in core.testingGlobalNodes }, failure: { [core] in core.lastActionError?.hasPrefix("测试 ") == true },
                progress: { [core] in core.batchTestProgress },
                action: { [core] in core.testNodes([state.globalRoute.selected] + state.globalRoute.options) })
            let testItem = MenuBarAction(title: L(AppCommand.testLatency.title)) { [weak tester] in tester?.runTest() }
            testItem.view = tester; global.addItem(testItem); global.addItem(.separator())
            var nodes: [(item: MenuRowItem, name: String)] = []
            let edge = MenuRowItem.latencyRightEdge(fitting: state.globalRoute.options.map(subscriptionShortLabel))
            global.minimumWidth = Self.nodeMenuWidth(edge)
            for name in state.globalRoute.options {
                let item = add(to: global, subscriptionShortLabel(name), checked: name == state.globalRoute.selected) { [core, name] in core.selectGlobal(name) }
                item.latencyEdge = edge
                item.rowBadge = Self.latencyBadge(latencyLookup.latency(name), testing: core.isGlobalNodeTesting(name))
                nodes.append((item, name))
            }
            let refreshGlobal: (PolicyLatencyLookup) -> Void = { [core] lookup in
                for node in nodes { node.item.rowBadge = Self.latencyBadge(lookup.latency(node.name), testing: core.isGlobalNodeTesting(node.name)) }
            }
            tester.refreshResults = { [core] in refreshGlobal(core.latencyLookup) }
            testViews.append(tester)
            measurementRefreshers.append(refreshGlobal)
        } else if state.mode == .rule {
            menu.addItem(info("暂无策略组 · 可在「策略」页新建"))
        }

        menu.addItem(.separator())
        // G2: new subscription notices as the system's "new items" badge.
        let subscriptions = submenu(in: menu, title: "订阅")
        if !core.subscriptionNotices.isEmpty { (menu.items.last as? MenuRowItem)?.rowBadge = .newItems(core.subscriptionNotices.count) }
        let real = core.realSubscriptions
        if real.isEmpty {
            subscriptions.addItem(info("暂无订阅"))
        }
        // The card's and the nodes page's owners (VM round 13: the menu wrote its own words): the
        // summary line, then the health word in its colour with the failure's cause, which does
        // not repeat the name the heading already gives.
        for status in real {
            let health = SubscriptionHealth(status)
            subscriptions.addItem(.sectionHeader(title: subscriptionShortLabel(status.group)))
            subscriptions.addItem(readableInfo(SubscriptionHealth.summary(status)))
            if health.verdict == .attention || health.verdict == .problem {
                let line = core.subscriptionFailureReason(status.group).map { String(format: L("%@：%@"), health.word, $0) } ?? health.word
                subscriptions.addItem(readableInfo(line, color: NSColor(health.verdict.color)))
            }
        }
        for notice in core.subscriptionNotices.prefix(3) {
            subscriptions.addItem(info("「\(notice.source)」\(notice.summary)"))
        }
        subscriptions.addItem(.separator())
        add(to: subscriptions, .updateSubscriptions, title: core.updatingSubscriptions ? "正在更新…" : nil,
            enabled: !core.subscriptions.isEmpty && !core.updatingSubscriptions) { [core] in
            Task { if let error = await core.updateSubscriptions() { core.fail(L("更新订阅"), message: error) } }
        }
        add(to: subscriptions, "管理订阅…", symbol: "link") { [showWindow] in showWindow(.subscriptions) }

        menu.addItem(.separator())
        // The current route's reading at the right, in the shared value row: "162 ms", or the
        // reading and its word in the verdict's colour ("412 ms", "失败"). Choosing it
        // tests every node, as before; the shortcut belongs to 测试延迟 in the main menu.
        // The current exit's reading as every node's: the same latency badge (user, 12-12: “网络质量
        // 设计成和延迟一样”), not a coloured word of its own.
        let quality = add(to: menu, "网络质量", enabled: core.canTestNodes) { [core] in core.testAll() }
        // The badge in the value column, where the other rows' values end. Testing shows only for a
        // test people started (9.5: background results wait for the next opening).
        let qualityTesting = { [core] in core.isMeasuringLatency && core.isTesting(node: core.currentOutboundReference) }
        let qualityRow = MenuColumnView(item: quality, name: L("网络质量"),
                                        latency: Self.latencyBadge(core.networkLatency, testing: qualityTesting()))
        quality.view = qualityRow

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: L("进程与客户端")))
        if clients.rows.isEmpty {
            menu.addItem(info(running ? "暂无流量" : "—"))
        } else {
            // E1: the app's icon (always shown: it says which app); its busier direction's rate while
            // it moves ("↓ 3.1 MB/s"), else what it has moved since the core started ("128 MB").
            for client in clients.rows {
                let item = add(to: menu, AppNames.display(client.app)) { [showPanel] in showPanel(client.moving ? .active : .traffic) }
                item.image = Self.menuIcon(client.app)
                item.showsImageAlways = true
                item.rowBadge = .text(client.moving
                    ? (client.down >= client.up ? "↓ " : "↑ ") + DisplayFormat.rate(max(client.down, client.up))
                    : DisplayFormat.bytes(unsigned: client.total))
            }
            if clients.count > clients.rows.count {
                add(to: menu, String(format: L("全部 %lld 个应用…"), clients.count)) { [showPanel] in showPanel(.traffic) }
            }
        }

        menu.addItem(.separator())
        // A switch that cannot be used says why in its title (9.5).
        let blocked = { (command: AppCommand) in state.takeoverBlocked.map { String(format: L("%@（%@）"), L(command.title), $0) } }
        add(to: menu, .systemProxy, title: blocked(.systemProxy), enabled: state.canSetSystemProxy,
            checked: state.systemProxyOn) { [core, on = !state.systemProxyOn] in core.setSystemProxy(on) }
        add(to: menu, .enhancedMode, title: blocked(.enhancedMode),
            enabled: state.canSetSystemProxy, checked: state.enhancedMode) { [core, on = !state.enhancedMode] in core.requestEnhancedMode(on) }
        add(to: menu, .copyTerminalProxy, enabled: terminalProxyCommand != nil) { [weak self] in
            if let command = self?.terminalProxyCommand { copyText(command) }
        }

        menu.addItem(.separator())
        let features = submenu(in: menu, title: "功能")
        // The pages people open most, then display and maintenance, divided by separators
        // only: section titles sit indented and break the left edge of the menu.
        // The pages in the sidebar's order (⌘1–⌘5), then the panel's views: 出口守护 came first and
        // 活动 was missing (VM 12-15).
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
        let display = submenu(in: features, title: "菜单栏显示", symbol: "menubar.rectangle")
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
        features.addItem(.separator())
        let diagnostics = DiagnosticsExporter.shared
        add(to: features, .exportDiagnostics, enabled: !state.isExporting) { [core, showWindow] in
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
        if let version = Updater.shared.availableVersion {
            add(to: features, String(format: L("更新到 Sluice %@…"), version), symbol: "arrow.down.circle.fill", enabled: true) { Updater.shared.showAvailable() }
        } else {
            add(to: features, "检查更新…", symbol: "arrow.down.circle", enabled: Updater.shared.canCheck) { Updater.shared.checkForUpdates() }
        }

        menu.addItem(.separator())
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
        add(to: menu, .reload, enabled: running && !state.reloading) { [core] in core.reload() }

        menu.addItem(.separator())
        // The system's own Quit, as in every app's menu (not one of the app's commands).
        add(to: menu, "退出", key: "q") { NSApp.terminate(nil) }
        // The whole badge is compared: a test that ends on the same reading still leaves 正在测试….
        var lastQuality = Self.latencyBadge(core.networkLatency, testing: qualityTesting())
        measurementRefreshers.append { [core, weak qualityRow] lookup in
            let next = Self.latencyBadge(lookup.latency(core.currentPolicyReference), testing: qualityTesting())
            guard next != lastQuality else { return }
            lastQuality = next
            qualityRow?.update(latency: next)
        }
    }

    /// C1: a node's latency on a soft verdict tint (`MenuLatencyBadge`, 2026-12-09): "120 ms",
    /// "失败", "—" (`LatencyReading`, the one wording); a running test reads "正在测试…" on the
    /// neutral tint.
    static func latencyBadge(_ milliseconds: Int?, testing: Bool) -> MenuRowBadge {
        if testing { return .latency(L("正在测试…"), nil) }
        // The reading's own badge form (`LatencyReading.badgeText`).
        return .latency(LatencyReading(milliseconds: milliseconds).badgeText, milliseconds)
    }

    /// The apps on the network (`MenuClients`), keyed like every request list (`AppNames.client`),
    /// so names and icons match the panel.
    private func menuClients() -> MenuClients {
        MenuClients(active: core.activeConnections, totals: core.stats?.apps ?? [])
    }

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
    /// action, never coloured (6.4).
    /// At most 30 characters, the middle left out: the whole name is in the submenu, and 40 made
    /// the status menu about 500 pt wide (VM 12-15).
    nonisolated static func shortValue(_ value: String) -> String {
        guard value.count > 30 else { return value }
        return String(value.prefix(15)) + "…" + String(value.suffix(14))
    }

    /// A node submenu wide enough for its badge column (`MenuRowItem.latencyRightEdge(fitting:)`):
    /// the column is measured from the title's start (28 pt in, past the tick column) and the
    /// menu keeps its trailing margin. A column wider than the menu drew no badges at all, the
    /// tab stop fell outside the row (VM 12-15).
    nonisolated static func nodeMenuWidth(_ edge: CGFloat) -> CGFloat {
        max(policyMinimumWidth, (edge + 28 + 24).rounded(.up))
    }

    private func submenu(in menu: NSMenu, title: String, symbol: String? = nil, enabled: Bool = true,
                         value: String? = nil) -> NSMenu {
        let item = MenuRowItem(title: L(title), action: nil, keyEquivalent: "")
        item.symbolName = symbol
        item.isEnabled = enabled
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        item.submenu = submenu
        // A long choice (a node named at length) is cut in the middle, so it does not widen the
        // whole menu (VM 12-12); the full name is in the submenu.
        if let value { item.view = MenuColumnView(item: item, name: L(title), detail: Self.shortValue(value), color: .secondaryLabelColor) }
        menu.addItem(item)
        return submenu
    }
}
