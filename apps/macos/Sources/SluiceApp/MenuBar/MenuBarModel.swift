import SluiceMenuKit
import AppKit
import Combine

/// Only values rendered by the menu. Core also publishes logs, requests and
/// traffic every second; none of those should invalidate a tracked native menu.
struct MenuBarState: Equatable {
    let state: Core.State
    let profileName: String
    let otherSystemProxy: String?
    let isActive: Bool
    let mode: OutboundMode
    let groups: [PolicyGroup]
    let globalRoute: GlobalRoute
    let testingGroups: Set<String>
    let systemProxyOn: Bool
    let canSetSystemProxy: Bool
    /// Why the takeover switches cannot be used now, said in their titles (9.5: a disabled item
    /// says why); nil when they can.
    let takeoverBlocked: String?
    let enhancedMode: Bool
    let reloading: Bool
    let displayMode: MenuBarDisplayMode
    let showOutboundMode: Bool
    let isExporting: Bool

    @MainActor
    init(core: Core, diagnostics: DiagnosticsExporter) {
        state = core.state
        profileName = URL(fileURLWithPath: core.configPath).deletingPathExtension().lastPathComponent
        otherSystemProxy = core.otherSystemProxy
        isActive = core.isActive
        mode = OutboundMode(rawValue: core.mode) ?? .rule
        groups = core.realStrategyGroups
        globalRoute = core.menuGlobalRoute
        testingGroups = core.testingGroups
        systemProxyOn = core.displayedSystemProxyOn
        canSetSystemProxy = core.canRequestTakeover && (core.summary.httpListen != nil || core.summary.socksListen != nil)
        takeoverBlocked = canSetSystemProxy ? nil
            : core.attachment != nil ? L("由外部启动的内核运行中")
            : core.summary.httpListen == nil && core.summary.socksListen == nil ? L("配置没有本机代理端口")
            : L("正在切换")
        enhancedMode = core.displayedEnhancedModeOn
        reloading = core.reloading || core.takeoverBusy
        displayMode = core.preferences.string(forKey: "menuBarDisplayMode")
            .flatMap(MenuBarDisplayMode.init(rawValue:)) ?? .iconAndSpeed
        showOutboundMode = core.preferences.object(forKey: "menuBarShowOutboundMode") as? Bool ?? true
        isExporting = diagnostics.state.isExporting
    }
}

/// Freeze the entire menu during native tracking, including submenu navigation.
/// The status-item label observes Core separately and continues showing live rates.
@MainActor
final class MenuBarModel: ObservableObject {
    @Published private(set) var value: MenuBarState
    private let core: Core
    private let diagnostics: DiagnosticsExporter
    private var trackingMenus: Set<ObjectIdentifier> = []
    private var subscriptions: Set<AnyCancellable> = []
    private var coreWatch: ObservationWatch?
    /// The menu as of the last time Core changed; applied unless a menu is open.
    private var latest: MenuBarState?

    init(core: Core, diagnostics: DiagnosticsExporter,
         notifications: NotificationCenter = .default) {
        self.core = core
        self.diagnostics = diagnostics
        value = MenuBarState(core: core, diagnostics: diagnostics)

        // Building the state reads exactly the Core properties the menu shows, so only
        // those changes rebuild it.
        coreWatch = ObservationWatch(read: { [weak self] in
            guard let self else { return }
            self.latest = MenuBarState(core: self.core, diagnostics: self.diagnostics)
        }, changed: { [weak self] in self?.applyLatest() })
        diagnostics.objectWillChange
            // Posted on whichever thread changed a preference: this runs before the hop below,
            // so it must not be a main-actor closure.
            .merge(with: notifications.publisher(for: UserDefaults.didChangeNotification).map { @Sendable _ in () })
            // Read @Published properties after their setters have completed.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refresh() }
            .store(in: &subscriptions)

        // Tracking notifications must be handled synchronously, before any queued
        // Core update can rebuild the menu. AppKit posts them on the main thread.
        notifications.publisher(for: NSMenu.didBeginTrackingNotification)
            .sink { [weak self] notification in
                guard let menu = notification.object as? NSMenu else { return }
                self?.trackingMenus.insert(ObjectIdentifier(menu))
            }
            .store(in: &subscriptions)
        notifications.publisher(for: NSMenu.didEndTrackingNotification)
            .sink { [weak self] notification in
                guard let menu = notification.object as? NSMenu else { return }
                self?.trackingMenus.remove(ObjectIdentifier(menu))
                // Menu actions may run after didEndTracking. Preserve their SwiftUI
                // receivers until AppKit has finished dispatching the selection.
                DispatchQueue.main.async { [weak self] in self?.refresh() }
            }
            .store(in: &subscriptions)
    }

    func refresh() {
        guard trackingMenus.isEmpty else { return }
        let next = MenuBarState(core: core, diagnostics: diagnostics)
        if next != value { value = next }
    }

    private func applyLatest() {
        guard trackingMenus.isEmpty, let next = latest else { return }
        latest = nil
        if next != value { value = next }
    }
}
