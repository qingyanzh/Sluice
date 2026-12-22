import SluiceMenuKit
import AppKit
import Combine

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
    // Not private, as `measurementRefreshers`, `testViews` and `refreshSettings`: the menu's parts
    // are built in MenuBarSections.swift.
    let core: Core
    let showWindow: (Pane?) -> Void
    let showPanel: (RequestsViewKind?) -> Void
    private let menuModel: MenuBarModel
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
    var measurementRefreshers: [(PolicyLatencyLookup) -> Void] = []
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
    var testViews: [MenuLatencyTestView] = []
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
    /// and its text moved after it appeared. The same rows are sent back, with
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

    func refreshSettings() {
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
        // a Light app drew a black icon on a dark menu bar. Only a failed core keeps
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
        // Spoken in the interface's language (Chinese in the English build).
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

    /// The status menu, part by part (MenuBarSections.swift).
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !menuIsTracking else { return }
        measurementRefreshers = []
        testViews = []
        if !prefetching { core.scheduleAutomaticLatencyTests() }
        // Freeze menu choices during tracking; the fixed-width status label
        // continues receiving live rates independently.
        menuModel.refresh()
        let state = menuModel.value
        menu.removeAllItems()
        menu.minimumWidth = Self.mainMinimumWidth

        addWindowRows(to: menu)
        menu.addItem(.separator())
        addModeMenu(to: menu, state)
        menu.addItem(.separator())
        addPolicyRows(to: menu, state)
        menu.addItem(.separator())
        addSubscriptionMenu(to: menu)
        menu.addItem(.separator())
        addNetworkQualityRow(to: menu)
        menu.addItem(.separator())
        addClientRows(to: menu, running: state.state == .running)
        menu.addItem(.separator())
        addTakeoverRows(to: menu, state)
        menu.addItem(.separator())
        addFeaturesMenu(to: menu, state)
        menu.addItem(.separator())
        addProfileRows(to: menu, state)
        menu.addItem(.separator())
        addQuitRow(to: menu)
    }
}
