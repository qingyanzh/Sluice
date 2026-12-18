import SluiceMenuKit
import AppKit
import Combine
import Network
import SwiftUI

// AppKit callbacks and mutable UI state stay on the main thread. The Network
// callbacks dispatch there before touching the delegate.
final class AppDelegate: NSObject, NSApplicationDelegate, @unchecked Sendable {
    var core: Core?
    private var menuBar: MenuBarStatusItem?
    private var openMainWindow: (() -> Void)?
    private var visibilityObserver: AnyCancellable?
    private var problemObserver: ObservationWatch?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var displayObservers: [NSObjectProtocol] = []
    private var pathMonitors: [NWPathMonitor] = []
    private var physicalPaths: [String: String] = [:]
    private var physicalAvailability = PhysicalNetworkAvailability()
    /// The physical paths before the last sleep: Wi-Fi drops during sleep and comes back,
    /// which is not an upstream change when it returns to the same network.
    private var pathsBeforeSleep: [String: String]?
    private var forgetSleepPaths: DispatchWorkItem?
    /// `sluice://` links that arrived before the main window installed the core.
    private var pendingLinks: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            guard let core, E2ELaunch.current == nil else { pendingLinks += urls; return }
            for url in urls { URLCommand.handle(url, core: core) }
        }
    }

    @MainActor
    func installMenuBar(core: Core, openWindow: OpenWindowAction) {
        self.core = core
        if E2ELaunch.current == nil { core.startProxyKeeper() }
        OptionalFeatures.apply()
        openMainWindow = { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        if problemObserver == nil {
            problemObserver = .value(initial: core.problemNotice != nil, { [weak core] in core?.problemNotice?.id }) { [weak self] id in
                if id != nil { self?.openMainWindow?() }
            }
        }
        if visibilityObserver == nil {
            visibilityObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main).sink { [weak self, weak core] _ in
                    MainActor.assumeIsolated {
                        guard let core else { return }
                        self?.applyVisibility(preferences: core.preferences)
                    }
                }
        }
        applyVisibility(preferences: core.preferences)
        observeNetworkChanges()
        if E2ELaunch.current == nil { NetworkGate.shared.core = core }
        SingleInstance.onShowRequest { [weak self] in self?.openMainWindow?() }
        AppWindows.showPanel = {
            // The hover help of the control that asked is a child of its window and brought that
            // window back above the panel (test VM, 2026-12-06): close it, then raise the panel.
            ActionHelpPresenter.shared.hide()
            NSApp.activate(ignoringOtherApps: true)
            // An open panel is brought forward directly: `openWindow` on an existing window
            // reorders it later, after this call, and the first ⌥⌘R lost to the window that
            // had the key (todo 21). Only a panel not open yet is created.
            let panel = { NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(PanelWindow.id) == true && $0.isVisible } }
            if let window = panel() {
                window.makeKeyAndOrderFront(nil)
            } else {
                openWindow(id: PanelWindow.id)
                DispatchQueue.main.async { panel()?.makeKeyAndOrderFront(nil) }
            }
        }
        AppWindows.showGuide = { openWindow(id: "guide"); NSApp.activate(ignoringOtherApps: true) }
        AppWindows.showSettings = { section in
            section.select()
            core.preferences.set(section.rawValue, forKey: SettingsWindowPane.storageKey)
            openWindow(id: "settings"); NSApp.activate(ignoringOtherApps: true)
        }
        AppWindows.showPane = { pane in
            if let pane { core.requestedPane = pane }
            openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true)
        }
        WidgetFeed.shared.install(core: core)
        // The availability history is the core's (`NodeTestHistory`); the app's old one is set
        // aside, never in an attached test run, which must not touch the user's files.
        if E2ELaunch.current == nil { NodeTestHistory.setAsideLegacyHistory() }
        if E2ELaunch.current == nil, !pendingLinks.isEmpty {
            let links = pendingLinks
            pendingLinks = []
            DispatchQueue.main.async { MainActor.assumeIsolated { for url in links { URLCommand.handle(url, core: core) } } }
        }
        if E2ELaunch.current == nil { GuardPresetFeed.shared.start(core: core); GuardAppScan.shared.start(core: core); GuardFlowFeed.shared.start(core: core) }
        guard menuBar == nil else { return }
        menuBar = MenuBarStatusItem(core: core, showPanel: { view in core.showPanel(view) }) { pane in
            if let pane { core.requestedPane = pane }
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @MainActor private func observeNetworkChanges() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                AccountUsageRefresh.shared.setPaused(false)
                self.core?.systemDidWake()
                // A network that comes back within a minute of waking is compared with the
                // one before sleep; after that, path changes count as usual.
                self.forgetSleepPaths?.cancel()
                let forget = DispatchWorkItem { [weak self] in self?.pathsBeforeSleep = nil }
                self.forgetSleepPaths = forget
                DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: forget)
            }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.forgetSleepPaths?.cancel()
                AccountUsageRefresh.shared.setPaused(true)
                if self.pathsBeforeSleep == nil { self.pathsBeforeSleep = self.physicalPaths }
                self.core?.systemWillSleep()
            }
        }
        // A dark display: nobody sees the account card, so its quotas stop refreshing too.
        let center = NSWorkspace.shared.notificationCenter
        displayObservers = [
            center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AccountUsageRefresh.shared.setPaused(true) }
            },
            center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AccountUsageRefresh.shared.setPaused(false) }
            },
        ]
        // Monitor physical paths separately. The global path itself changes when
        // Sluice installs or removes its TUN routes, which is not an upstream change.
        for (name, type) in [("wifi", NWInterface.InterfaceType.wifi), ("ethernet", .wiredEthernet)] {
            let monitor = NWPathMonitor(requiredInterfaceType: type)
            monitor.pathUpdateHandler = { [weak self] path in
                let interfaces = path.availableInterfaces.filter { $0.type == type }
                    .map { $0.name }.sorted().joined(separator: ",")
                let signature = "\(path.status):\(interfaces):\(Self.gatewaySignature(path))"
                let satisfied = path.status == .satisfied
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    // The system's link is kept even while the core reports the network, so a
                    // core that stops leaves the link as it is now (`Core.systemLink`).
                    let connected = self.physicalAvailability.update(name, connected: satisfied)
                    if let connected { self.core?.systemLink = connected }
                    // NWPath is only the startup/old-core fallback. The running core
                    // owns network changes, including DNS and physical-interface state.
                    if self.core?.coreOwnsTheNetwork == true { return }
                    let previous = self.physicalPaths[name]
                    self.physicalPaths[name] = signature
                    if let connected { self.core?.physicalNetworkAvailabilityChanged(connected) }
                    if let before = self.pathsBeforeSleep {
                        guard SleepPaths.isNewNetwork(signature, satisfied: satisfied, beforeSleep: before[name]) else { return }
                        self.pathsBeforeSleep?[name] = signature
                        self.core?.networkEnvironmentChanged()
                        self.core?.networkChangedForGuard()
                        return
                    }
                    if let previous, previous != signature {
                        self.core?.networkEnvironmentChanged()
                        self.core?.networkChangedForGuard()
                    }
                }
            }
            monitor.start(queue: DispatchQueue(label: "sluice.network-path.\(name)"))
            pathMonitors.append(monitor)
        }
    }

    /// Order-independent, stable signature of a path's default gateways. IPv6
    /// gateways are ignored because router-advertisement churn changes them without
    /// an upstream change; a real IPv6 path change also moves the IPv4 default route.
    private static func gatewaySignature(_ path: NWPath) -> String {
        var hosts: Set<String> = []
        for endpoint in path.gateways {
            guard case .hostPort(let host, _) = endpoint else { continue }
            switch host {
            case .ipv4(let address): hosts.insert(String(describing: address))
            case .name(let name, _): hosts.insert(name)
            case .ipv6: break
            @unknown default: break
            }
        }
        return hosts.sorted().joined(separator: ",")
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Thin overlay scroll bars that show while scrolling, whatever the system setting
        // (a mouse attached makes them a thick column by default). Sluice's own preference
        // domain overrides the global one for this app only.
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let preferences = core?.preferences ?? E2ELaunch.current.flatMap { UserDefaults(suiteName: $0.preferenceDomain) } ?? .standard
        MainActor.assumeIsolated { applyVisibility(preferences: preferences) }
        MainActor.assumeIsolated { PerformanceProbe.startStallWatch() }
        MainActor.assumeIsolated { SplitColumnsKeepWindow.forgetSavedSidebar() }
        // SwiftUI tables select the clicked row inside a multi-selection, as AppKit's do.
        MainActor.assumeIsolated { TableClickSelection.install() }
        if let iconURL = Bundle.main.url(forResource: "Sluice", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        NSApp.activate(ignoringOtherApps: true)
        _ = Updater.shared
        if E2ELaunch.current == nil {
            // The menu bar item, desktop cards and guard feeds are installed by the main
            // window. A launch that opened no window (at login, or restored with none) would
            // leave Sluice without them, and with the Dock icon hidden, without any way in.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.openMainWindow == nil else { return }
                    self.showMainWindow()
                }
            }
            MainActor.assumeIsolated {
                LicenseManager.shared.start()
                // Crash reports from the last run, sent only with the user's consent.
                Task { await ReportCenter.shared.checkForCrashes() }
            }
        }
    }

    @MainActor private func applyVisibility(preferences: UserDefaults) {
        let visibility = ApplicationVisibility(defaults: preferences)
        // Repair externally edited preferences that hid both entry points.
        if preferences.object(forKey: ApplicationVisibility.menuBarKey) as? Bool == false,
           preferences.object(forKey: ApplicationVisibility.dockKey) as? Bool == false {
            visibility.save(to: preferences)
        }
        let policy: NSApplication.ActivationPolicy = visibility.dock ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            let active = NSApp.isActive
            NSApp.setActivationPolicy(policy)
            if active { NSApp.activate(ignoringOtherApps: true) }
        }
    }

    /// The isolated E2E window can exercise the real native menu using UI input.
    @MainActor func inspectStatusMenu() {
        guard E2ELaunch.current != nil else { return }
        menuBar?.inspectMenu()
    }

    /// With the kill switch on, quitting asks whether guarded apps may go online without Sluice.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let core, EgressGuardState.shared.killSwitchOn, E2ELaunch.current == nil else { return .terminateNow }
            if Updater.shared.installingUpdate {
                core.keepKillSwitchAfterQuit = KillSwitchPolicy.keepOnQuit(installingUpdate: true, userChoice: nil)
                return .terminateNow
            }
            let alert = NSAlert()
            alert.messageText = L("退出后保留断网保护")
            alert.informativeText = L("保留时，再次打开 Sluice 之前本机所有应用无法联网，受守护的应用不会以真实 IP 连接；解除后所有应用恢复直连")
            alert.addButton(withTitle: L("保留并退出"))
            alert.addButton(withTitle: L("解除并退出"))
            alert.addButton(withTitle: L("取消"))
            switch alert.runModal() {
            case .alertFirstButtonReturn: core.keepKillSwitchAfterQuit = KillSwitchPolicy.keepOnQuit(installingUpdate: false, userChoice: true); return .terminateNow
            case .alertSecondButtonReturn: core.keepKillSwitchAfterQuit = KillSwitchPolicy.keepOnQuit(installingUpdate: false, userChoice: false); return .terminateNow
            default: return .terminateCancel
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { core?.stopForQuit() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening Sluice again (Dock, Finder, Spotlight) always brings the main window forward,
    /// even when only another window such as the sign-in window is showing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { showMainWindow() }
        return false
    }

    /// Brings the main window forward, also when it has not appeared yet in this run. Launched
    /// at login, or restored with no window open, SwiftUI creates no window, so `openWindow`
    /// (taken from the window's own view) is not there yet: SwiftUI is then asked to open its
    /// first scene, the main window, as it does for a new untitled window. Returning true from
    /// `applicationShouldHandleReopen` does not do that.
    @MainActor func showMainWindow() {
        if let openMainWindow { openMainWindow(); return }
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            _ = NSApp.delegate?.applicationOpenUntitledFile?(NSApp)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct SluiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var core = Core(attachment: E2ELaunch.current, discoverExisting: true)

    init() {
        MenuKitText.translate = Localization.translate
        // Dates and times in the interface language (6.7 item 2), not always the Chinese column.
        DisplayFormat.locale = Locale(identifier: Localization.isEnglish ? "en_US" : "zh-Hans")
        // `Sluice --helper status|register|unregister|hello` manages the helper without the UI.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--helper") { exit(HelperClient.command(args.count > i + 1 ? args[i + 1] : "")) }
        SingleInstance.handOffIfRunning()
    }

    var body: some Scene {
        Window("Sluice", id: "main") {
            MainView()
                // Text that sets no colour of its own uses the deep ink.
                .foregroundStyle(DS.ink)
                .environment(core)
                .defaultAppStorage(core.preferences)
                .background(MenuBarInstaller { openWindow in
                    delegate.installMenuBar(core: core, openWindow: openWindow)
                })
                .task { if let launch = E2ELaunch.current { await launch.prepareWindow(core: core) } }
        }
        .defaultSize(width: 1120, height: 860)
        // The window keeps the content's minimum and maximum width itself (`MainView`).
        .windowResizability(.contentSize)
        // Finder's toolbar: icon items the system draws, their names under them when the
        // toolbar shows text (right-click the toolbar to choose) (docs/design-system.md 6.1).
        .windowToolbarStyle(.unified)
        .commands {
            // The one complete list of commands (design-system.md 3.4).
            MainMenuCommands(core: core)
            if E2ELaunch.current != nil {
                CommandMenu("界面检查") {
                    Button("打开菜单栏菜单") { delegate.inspectStatusMenu() }
                        .keyboardShortcut("p", modifiers: [.command, .option, .shift])
                }
            }
        }
        // A window of its own rather than SwiftUI's `Settings` scene: that scene opens without
        // `.resizable` (and resets it), so the window could not be resized; this one has the
        // main window's split view, so its sidebar is the same material and colour.
        Window("设置", id: "settings") {
            SettingsWindow()
                .environment(core)
                .defaultAppStorage(core.preferences)
                .themeRoot()
                .tint(DS.accent)
        }
        .defaultSize(width: 1000, height: 720)
        .windowResizability(.contentMinSize)
        // Opened when asked (⌘,), as an app's settings are: not brought back at launch (6.9 窗口).
        .restorationBehavior(.disabled)
        Window("新手引导", id: "guide") {
            GuideWindow().environment(core).defaultAppStorage(core.preferences).themeRoot().tint(DS.accent)
        }
        .defaultSize(width: 420, height: 600)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        Window("引用关系", id: "policy-flow") {
            PolicyFlowWindow().environment(core).defaultAppStorage(core.preferences).themeRoot().tint(DS.accent)
        }
        .defaultSize(width: 1180, height: 720)
        .defaultWindowPlacement { _, context in
            // Centred on the screen, at most two thirds of its width (todo 26).
            let screen = context.defaultDisplay.visibleRect
            return WindowPlacement(.center, size: CGSize(width: min(1180, screen.width * 2 / 3), height: min(720, screen.height * 0.8)))
        }
        // A view opened from the policy page for a look, not a place to come back to: it came
        // back by itself at every launch (12-11).
        .restorationBehavior(.disabled)
        // Requests, DNS, clients, traffic and the log: their one home, one window (design-system.md 3.3).
        Window("面板", id: PanelWindow.id) {
            PanelWindow().foregroundStyle(DS.ink).environment(core).defaultAppStorage(core.preferences)
        }
        .defaultSize(width: 1120, height: 760)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
    }
}

/// “设置…” (⌘,) in the app menu: opens the settings window.
struct SettingsWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("设置…") { openWindow(id: "settings"); NSApp.activate(ignoringOtherApps: true) }
            .keyboardShortcut(",", modifiers: .command)
    }
}

/// Capture the scene's window action once; the delegate retains the status item
/// even after the last app window closes.
private struct MenuBarInstaller: View {
    @Environment(\.openWindow) private var openWindow
    let install: (OpenWindowAction) -> Void

    var body: some View { Color.clear.onAppear { install(openWindow) } }
}

/// One Sluice at a time. Opening another copy (from a DMG, Downloads or a second folder)
/// would start a second core fighting over the same ports and system proxy settings; the
/// newcomer asks the running copy to show its main window and quits before doing anything.
enum SingleInstance {
    private static let showMain = Notification.Name("dev.sluice.Sluice.showMainWindow")
    nonisolated(unsafe) private static var observer: NSObjectProtocol?

    static func handOffIfRunning() {
        guard E2ELaunch.current == nil, let id = Bundle.main.bundleIdentifier else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        guard let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .first(where: { $0.processIdentifier != me && !$0.isTerminated }) else { return }
        DistributedNotificationCenter.default().postNotificationName(showMain, object: nil, userInfo: nil, deliverImmediately: true)
        other.activate()
        exit(0)
    }

    @MainActor static func onShowRequest(_ show: @escaping @MainActor () -> Void) {
        guard observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(forName: showMain, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { show(); NSApp.activate(ignoringOtherApps: true) }
        }
    }
}


/// Network changes around sleep, when Wi-Fi drops and comes back.
enum SleepPaths {
    /// Only a usable path that differs from the one before sleep is a new network: the drop
    /// during sleep and the return to the same network are not, and must not restart
    /// enhanced mode (a restart briefly takes the tunnel down).
    static func isNewNetwork(_ signature: String, satisfied: Bool, beforeSleep: String?) -> Bool {
        satisfied && signature != beforeSleep
    }
}
