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
                appearanceChanged: @escaping () -> Void) {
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

    deinit { if let item { NSStatusBar.system.removeStatusItem(item) } }
}

@MainActor
final class MenuBarStatusItem: NSObject, NSMenuDelegate, MenuBarBridgeOwner {
    nonisolated static let mainMinimumWidth: CGFloat = 320
    nonisolated static let policyMinimumWidth: CGFloat = 260
    private let core: Core
    private let menuModel: MenuBarModel
    private let showWindow: (Pane?) -> Void
    private let showPanel: (RequestsViewKind?) -> Void
    private let menu = NSMenu()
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
            helperMenuDidClose()
        }
        refreshSettings()
    }

    /// The helper's menu is opening: build the menu as for our own status item and send it.
    func helperMenuWillOpen() -> MenuDocument? {
        prefetchWork?.cancel()
        menuIsTracking = false
        menuNeedsUpdate(menu)
        menuWillOpen(menu)
        let document = serializer.document(menu)
        sentDocument = document
        return document
    }

    /// The menu the helper shows the moment it is clicked, rebuilt shortly after its choices
    /// change (not its live rates and latencies, which the open menu receives as updates).
    func prefetchSoon() {
        guard bridge?.connected == true, sentDocument == nil else { return }
        prefetchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let bridge = self.bridge, bridge.connected, self.sentDocument == nil else { return }
                let menu = self.menu
                self.prefetching = true
                self.menuNeedsUpdate(menu)
                self.prefetching = false
                var serializer = self.serializer
                let document = serializer.document(menu)
                self.serializer = serializer
                bridge.sendPrefetch(document)
            }
        }
        prefetchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    func helperPerform(_ id: Int, generation: UUID) {
        serializer.perform(id, generation: generation)
    }

    func helperMenuDidClose() {
        menuDidClose(menu)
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
            menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.width - 20, y: view.bounds.height - 30), in: view)
        }
    }

    private static func font(in defaults: UserDefaults) -> NSFont {
        let size = defaults.double(forKey: "menuBarSpeedFontSize")
        return .monospacedDigitSystemFont(ofSize: size.isFinite && size > 0 ? size : 9, weight: .regular)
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
        let dark = (button?.effectiveAppearance ?? NSApp.effectiveAppearance).bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let dimmed = MenuPolicyPresentation.dimsIcon(enabled: dimWhenNotProxying, systemProxy: core.displayedSystemProxyOn, enhanced: core.displayedEnhancedModeOn)
        let ink = (core.displayedCoreState.isFailed ? MenuPalette.reject : dark ? NSColor.white : NSColor.black)
            .withAlphaComponent(dimmed ? 0.55 : 1)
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
        }) { button.image = image }
        let label = "Sluice，\(core.displayedCoreState.label)\(showsMode && layout.mode.showsIcon ? "，\(mode.title)" : "")\(layout.mode.showsSpeed ? "，上传每秒 \(core.displayedRates.up.menuText)，下载每秒 \(core.displayedRates.down.menuText)" : "")"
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
        menuIsTracking = true
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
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
        if !prefetching { core.scheduleAutomaticLatencyTests() }
        // Freeze menu choices during tracking; the fixed-width status label
        // continues receiving live rates independently.
        menuModel.refresh()
        let state = menuModel.value
        let latencyLookup = core.latencyLookup
        let running = state.state == .running
        menu.removeAllItems()
        menu.minimumWidth = Self.mainMinimumWidth

        add(to: menu, "显示主窗口", key: "m") { [showWindow] in showWindow(nil) }
        add(to: menu, "打开面板", key: "r", modifiers: "⌥⌘") { [showPanel] in showPanel(nil) }
        let modeBadge = MenuModeBadge(mode: state.mode.rawValue)
        let processes = busiestProcesses()
        var rows: [RightColumn] = []

        menu.addItem(.separator())
        let modes = submenu(in: menu, title: "出站模式", enabled: core.canChangeRouting)
        rows.append(RightColumn(item: menu.items.last!, name: "出站模式", detail: modeBadge.rawValue, badge: modeBadge))
        var modeRows: [RightColumn] = []
        for option in OutboundMode.allCases {
            let rawValue = option.rawValue
            let item = add(to: modes, option.title, symbol: option.icon, checked: option == state.mode) { [core, rawValue] in core.setMode(rawValue) }
            let badge = MenuModeBadge(mode: rawValue)
            modeRows.append(RightColumn(item: item, name: option.title, detail: badge.rawValue, badge: badge))
        }
        Self.alignRightColumn(of: modes, modeRows)

        menu.addItem(.separator())
        if MenuPolicyPresentation.showsGroups(mode: state.mode), !state.groups.isEmpty {
            menu.addItem(Self.sectionTitle("策略组"))
            for group in state.groups {
                let groupName = group.group
                let options = submenu(in: menu, title: subscriptionShortLabel(groupName))
                options.minimumWidth = Self.policyMinimumWidth
                let directOnly = latencyLookup.onlyDirect(groupName)
                rows.append(RightColumn(item: menu.items.last!, name: subscriptionShortLabel(groupName), detail: MenuPolicyPresentation.selectionLabel(group, lookup: latencyLookup),
                                        color: directOnly ? MenuPalette.proxy : outboundColor(group.selected), rowHeight: MenuColumnView.policyRowHeight))
                var optionRows: [RightColumn] = []
                let testView = MenuLatencyTestView(
                    isTesting: { [core, groupName] in core.testingGroups.contains(groupName) },
                    failure: { [core, groupName] in core.lastActionError?.hasPrefix("测试 \(groupName) 失败：") == true },
                    action: { [core, groupName] in core.test(group: groupName) })
                let testItem = NSMenuItem(title: L("测试延迟"), action: nil, keyEquivalent: "")
                testItem.view = testView
                options.addItem(testItem)
                options.addItem(.separator())
                for option in group.options {
                    let optionName = option.name
                    let label = MenuPolicyPresentation.optionLabel(optionName)
                    let item = add(to: options, label, checked: group.selected == optionName) { [core, groupName, optionName] in
                        if core.state == .running, group.isSelectable { core.select(group: groupName, option: optionName) }
                        else { core.test(node: optionName) }
                    }
                    let latency = latencyLookup.latency(optionName) ?? option.latencyMs
                    let pending = core.isTesting(group: groupName, option: optionName)
                    optionRows.append(RightColumn(item: item, name: label, detail: pending ? "正在测试…" : latencyText(latency),
                                                  color: pending ? .secondaryLabelColor : MenuPalette.latency(latency), rowHeight: MenuColumnView.policyRowHeight))
                    item.image = latencyIcon(pending ? nil : latency)
                }
                let measurementNames = group.options.map(\.name)
                let pendingValues = { [core] in measurementNames.map { core.isTesting(group: groupName, option: $0) } }
                let stableRows = optionRows
                var lastLatencies = measurementNames.map { latencyLookup.latency($0) }
                var lastTesting = pendingValues()
                let refresh: (PolicyLatencyLookup) -> Void = { [weak self, weak options] lookup in
                    guard let self, let options else { return }
                    let latencies = measurementNames.map { lookup.latency($0) }
                    let testing = pendingValues()
                    guard latencies != lastLatencies || testing != lastTesting else { return }
                    lastLatencies = latencies
                    lastTesting = testing
                    let refreshed = stableRows.enumerated().map { index, row in
                        let latency = latencies[index], pending = testing[index]
                        row.item.image = self.latencyIcon(pending ? nil : latency)
                        return RightColumn(item: row.item, name: row.name, detail: pending ? "正在测试…" : latencyText(latency),
                                           color: pending ? .secondaryLabelColor : MenuPalette.latency(latency), rowHeight: row.rowHeight)
                    }
                    Self.alignRightColumn(of: options, refreshed)
                }
                testView.refreshResults = { [core] in refresh(core.latencyLookup) }
                measurementRefreshers.append(refresh)
                Self.alignRightColumn(of: options, optionRows)
            }
        } else if state.mode == .global {
            let global = submenu(in: menu, title: "全局出口", enabled: core.canChangeRouting)
            global.minimumWidth = Self.policyMinimumWidth
            rows.append(RightColumn(item: menu.items.last!, name: "全局出口", detail: subscriptionShortLabel(state.globalRoute.selected), color: MenuPalette.proxy, rowHeight: MenuColumnView.policyRowHeight))
            let tester = MenuLatencyTestView(isTesting: { [core] in core.testingGlobalNodes }, failure: { [core] in core.lastActionError?.hasPrefix("测试 ") == true },
                action: { [core] in core.testNodes([state.globalRoute.selected] + state.globalRoute.options) })
            let testItem = NSMenuItem(title: L("测试延迟"), action: nil, keyEquivalent: "")
            testItem.view = tester; global.addItem(testItem); global.addItem(.separator())
            var options: [RightColumn] = []
            for name in state.globalRoute.options {
                let item = add(to: global, subscriptionShortLabel(name), checked: name == state.globalRoute.selected) { [core, name] in core.selectGlobal(name) }
                let latency = latencyLookup.latency(name)
                options.append(RightColumn(item: item, name: subscriptionShortLabel(name), detail: latencyText(latency), color: MenuPalette.latency(latency), rowHeight: MenuColumnView.policyRowHeight))
            }
            Self.alignRightColumn(of: global, options)
            var last = state.globalRoute.options.map { latencyLookup.latency($0) }
            var lastPending = state.globalRoute.options.map { core.isGlobalNodeTesting($0) }
            let refreshGlobal: (PolicyLatencyLookup) -> Void = { [weak global, core] lookup in
                guard let global else { return }
                let next = state.globalRoute.options.map { lookup.latency($0) }
                let pending = state.globalRoute.options.map { core.isGlobalNodeTesting($0) }
                guard last != next || lastPending != pending else { return }; last = next; lastPending = pending
                let updated = options.enumerated().map { index, row in
                    RightColumn(item: row.item, name: row.name, detail: pending[index] ? "正在测试…" : latencyText(next[index]),
                                color: pending[index] ? .secondaryLabelColor : MenuPalette.latency(next[index]), rowHeight: row.rowHeight)
                }
                Self.alignRightColumn(of: global, updated)
            }
            tester.refreshResults = { [core] in refreshGlobal(core.latencyLookup) }
            measurementRefreshers.append(refreshGlobal)
        } else if state.mode == .rule {
            menu.addItem(info("配置中没有策略组 · 可在「策略」页新建"))
        }

        menu.addItem(.separator())
        let subscriptions = submenu(in: menu, title: core.subscriptionNotices.isEmpty ? "订阅" : "订阅 · 有更新")
        if core.subscriptions.isEmpty {
            subscriptions.addItem(info("尚未添加订阅"))
        }
        for status in core.subscriptions {
            let used = status.used.map(SubscriptionFormat.bytes)
            let total = status.total.flatMap { $0 > 0 ? SubscriptionFormat.bytes($0) : nil }
            let traffic = used.map { u in total.map { "\(u) / \($0)" } ?? "已用 \(u)" } ?? "流量未提供"
            let expiry = status.expiryDate.map { "到期 " + $0.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits)) }
            subscriptions.addItem(.sectionHeader(title: status.group))
            subscriptions.addItem(readableInfo([traffic, expiry, "\(status.nodeCount) 个节点"].compactMap { $0 }.joined(separator: " · ")))
            if let raw = status.lastError {
                let notice = core.problem(forSubscription: status.group) ?? NoticeCatalog.explain(raw)
                subscriptions.addItem(readableInfo([notice.title, notice.reason].compactMap { $0 }.joined(separator: L("，")), color: MenuPalette.attention))
            }
        }
        for notice in core.subscriptionNotices.prefix(3) {
            subscriptions.addItem(info("「\(notice.source)」\(notice.summary)"))
        }
        subscriptions.addItem(.separator())
        add(to: subscriptions, core.updatingSubscriptions ? "正在更新…" : "全部更新", symbol: "arrow.triangle.2.circlepath",
            enabled: !core.subscriptions.isEmpty && !core.updatingSubscriptions) { [core] in
            Task { if let error = await core.updateSubscriptions() { core.fail(L("更新订阅"), message: error) } }
        }
        add(to: subscriptions, "管理订阅…", symbol: "link") { [showWindow] in showWindow(.subscriptions) }

        menu.addItem(.separator())
        let quality = add(to: menu, "网络质量", enabled: core.canTestNodes) { [core] in core.testAll() }
        rows.append(RightColumn(item: quality, name: "网络质量", detail: latencyText(core.networkLatency), color: MenuPalette.latency(core.networkLatency)))

        menu.addItem(.separator())
        menu.addItem(Self.sectionTitle("进程与客户端"))
        if processes.isEmpty {
            menu.addItem(info(running ? "暂无活动连接" : "—"))
        } else {
            for (process, rate) in processes {
                let title = AppNames.display(process)
                let item = add(to: menu, title) { [showPanel] in showPanel(.active) }
                rows.append(RightColumn(item: item, name: title, detail: menuBarSpeed(rate)))
                item.image = Self.menuIcon(process)
            }
        }

        menu.addItem(.separator())
        add(to: menu, "设置为系统代理", key: "s", enabled: state.canSetSystemProxy,
            checked: state.systemProxyOn) { [core, on = !state.systemProxyOn] in core.setSystemProxy(on) }
        add(to: menu, "增强模式", key: "e",
            enabled: state.canSetSystemProxy, checked: state.enhancedMode) { [core, on = !state.enhancedMode] in core.requestEnhancedMode(on) }
        add(to: menu, "拷贝终端代理命令", key: "c", enabled: terminalProxyCommand != nil) { [weak self] in
            if let command = self?.terminalProxyCommand { copyText(command) }
        }

        menu.addItem(.separator())
        let features = submenu(in: menu, title: "功能")
        // The pages people open most, then display and maintenance, divided by separators
        // only: section titles sit indented and break the left edge of the menu.
        add(to: features, "查看请求", symbol: "arrow.up.arrow.down.circle") { [showPanel] in showPanel(.recent) }
        add(to: features, "出口守护", symbol: "lock.shield") { [showWindow] in showWindow(.egressGuard) }
        add(to: features, "策略", symbol: "signpost.right") { [showWindow] in showWindow(.policy) }
        add(to: features, "节点", symbol: "globe.asia.australia") { [showWindow] in showWindow(.nodes) }
        add(to: features, "规则", symbol: "list.bullet.rectangle") { [showWindow] in showWindow(.rule) }
        add(to: features, "日志", symbol: "doc.text") { [showPanel] in showPanel(.logs) }
        add(to: features, "查看事件", symbol: "bell") { [core, showWindow] in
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
        add(to: features, "导出诊断信息…", symbol: "doc.zipper", enabled: !state.isExporting) { [core, showWindow] in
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
        let profiles = submenu(in: menu, title: "切换配置", enabled: !core.profileNames.isEmpty)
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
        add(to: menu, "重载配置", key: "r", enabled: running && !state.reloading) { [core] in core.reload() }

        menu.addItem(.separator())
        add(to: menu, "退出", key: "q") { NSApp.terminate(nil) }
        var lastQuality = core.networkLatency
        let rootRows = rows
        measurementRefreshers.append { [weak menu, core, weak quality] lookup in
            let next = lookup.latency(core.currentPolicyReference)
            guard let menu, let quality, next != lastQuality else { return }
            lastQuality = next
            let updated = rootRows.map { row in ObjectIdentifier(row.item) == ObjectIdentifier(quality) ? RightColumn(item: quality, name: "网络质量", detail: latencyText(lastQuality), color: MenuPalette.latency(lastQuality)) : row }
            Self.alignRightColumn(of: menu, updated)
        }
        Self.alignRightColumn(of: menu, rows)
    }

    /// Direct green, reject red, any proxy or group sapphire: the same grammar as the window.
    private func outboundColor(_ name: String) -> NSColor {
        name == "DIRECT" ? MenuPalette.direct : name == "REJECT" ? MenuPalette.reject : MenuPalette.proxy
    }

    /// Up to five processes with the highest current rate, keyed like every request list
    /// (`AppNames.client`), so names and icons match the 请求 page; nil is an unidentified app.
    private func busiestProcesses() -> [(String?, Double)] {
        var rates: [String: Double] = [:]
        for connection in core.activeConnections {
            rates[connection.process ?? "", default: 0] += Double(connection.rateUp + connection.rateDown)
        }
        return rates.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .prefix(5).map { ($0.key.isEmpty ? nil : $0.key, $0.value) }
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
    static func menuIcon(_ process: String?) -> NSImage {
        let icon = (AppNames.icon(process).copy() as? NSImage) ?? AppNames.icon(process)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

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

    /// Text that shares the native menu's title field and trailing column.
    struct RightColumn {
        let item: NSMenuItem
        let name: String
        var detail: String? = nil
        var color: NSColor = .secondaryLabelColor
        var dimmed = false
        var badge: MenuModeBadge? = nil
        var rowHeight: CGFloat = MenuColumnView.rowHeight
    }

    /// Section labels use the exact font, baseline and leading inset of normal
    /// menu rows, while remaining non-interactive.
    static func sectionTitle(_ title: String) -> NSMenuItem {
        let title = L(title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        let width = MenuColumnView.requiredWidth(item: item, name: title, detail: nil, reservesArrow: false)
        item.view = MenuColumnView(item: item, name: title, detail: nil, color: .secondaryLabelColor,
                                   dimmed: true, reservesArrow: false, width: width)
        item.setAccessibilityLabel(title)
        return item
    }

    /// One full-width view owns both columns, icons and the arrow. Native title
    /// fields add a separate arrow gutter and extra image indentation per item.
    static func alignRightColumn(of menu: NSMenu, _ rows: [RightColumn]) {
        var rows = rows
        let listed = Set(rows.map { ObjectIdentifier($0.item) })
        for item in menu.items {
            guard !listed.contains(ObjectIdentifier(item)) else { continue }
            if let action = item as? MenuBarAction, let shortcut = action.shortcut {
                rows.append(RightColumn(item: item, name: action.menuTitle, detail: shortcut, color: MenuPalette.faint))
            } else if item.submenu != nil {
                rows.append(RightColumn(item: item, name: item.title))
            } else if !item.isSeparatorItem, !item.isEnabled, item.action == nil, item.view == nil || item.view is MenuColumnView {
                rows.append(RightColumn(item: item, name: item.title, dimmed: true))
            }
        }
        guard !rows.isEmpty else { return }
        let reservesArrow = menu.items.contains { $0.submenu != nil }
        let special = Set(rows.map { ObjectIdentifier($0.item) })
        let plain = menu.items.filter { !$0.isSeparatorItem && !special.contains(ObjectIdentifier($0)) }
        let widths = rows.map { MenuColumnView.requiredWidth(item: $0.item, name: $0.name, detail: $0.detail, reservesArrow: reservesArrow, badge: $0.badge) }
            + plain.map { MenuColumnView.requiredWidth(item: $0, name: $0.title, detail: nil, reservesArrow: reservesArrow) }
            + plain.compactMap { $0.view?.frame.width }
        let width = max(menu.minimumWidth, widths.max() ?? 0)
        menu.minimumWidth = width
        for row in rows {
            row.item.attributedTitle = nil
            row.item.title = row.name
            if let view = row.item.view as? MenuColumnView {
                view.update(name: row.name, detail: row.detail, color: row.color, dimmed: row.dimmed, reservesArrow: reservesArrow, width: width, badge: row.badge, rowHeight: row.rowHeight)
            } else {
                row.item.view = MenuColumnView(item: row.item, name: row.name, detail: row.detail, color: row.color,
                                              dimmed: row.dimmed, reservesArrow: reservesArrow, width: width, badge: row.badge, rowHeight: row.rowHeight)
            }
            row.item.setAccessibilityLabel([row.name, row.detail].compactMap { $0 }.joined(separator: "，"))
        }
    }

    @discardableResult
    private func add(to menu: NSMenu, _ title: String, key: String = "", modifiers: String = "⌘", symbol: String? = nil, enabled: Bool = true,
                     checked: Bool = false, action: @escaping () -> Void) -> NSMenuItem {
        let item = MenuBarAction(title: L(title), key: key, modifiers: modifiers, action: action)
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        menu.addItem(item)
        return item
    }

    private func submenu(in menu: NSMenu, title: String, symbol: String? = nil, enabled: Bool = true) -> NSMenu {
        let item = NSMenuItem(title: L(title), action: nil, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        item.isEnabled = enabled
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        item.submenu = submenu
        menu.addItem(item)
        return submenu
    }

    private func latencyIcon(_ milliseconds: Int?) -> NSImage {
        let color = MenuPalette.latency(milliseconds)
        return NSImage(size: NSSize(width: 12, height: 12), flipped: false) { _ in
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: 3, y: 3, width: 6, height: 6)).fill()
            return true
        }
    }
}
