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
    private var problemObserver: AnyCancellable?
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitors: [NWPathMonitor] = []
    private var physicalPaths: [String: String] = [:]

    @MainActor
    func installMenuBar(core: Core, openWindow: OpenWindowAction) {
        self.core = core
        openMainWindow = { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        if problemObserver == nil {
            problemObserver = core.$problemNotice.compactMap { $0?.id }.removeDuplicates()
                .receive(on: DispatchQueue.main).sink { [weak self] _ in
                    self?.openMainWindow?()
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
        guard menuBar == nil else { return }
        menuBar = MenuBarStatusItem(core: core, showDashboard: {
            openWindow(id: "dashboard"); NSApp.activate(ignoringOtherApps: true)
        }) { pane in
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
            MainActor.assumeIsolated { self?.core?.networkEnvironmentChanged() }
        }
        // Monitor physical paths separately. The global path itself changes when
        // Sluice installs or removes its TUN routes, which is not an upstream change.
        for (name, type) in [("wifi", NWInterface.InterfaceType.wifi), ("ethernet", .wiredEthernet)] {
            let monitor = NWPathMonitor(requiredInterfaceType: type)
            monitor.pathUpdateHandler = { [weak self] path in
                let interfaces = path.availableInterfaces.filter { $0.type == type }
                    .map { $0.name }.sorted().joined(separator: ",")
                let gateways = path.gateways.map { String(describing: $0) }.sorted().joined(separator: ",")
                let signature = "\(path.status):\(interfaces):\(gateways)"
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if let previous = self.physicalPaths[name], previous != signature {
                        self.core?.networkEnvironmentChanged()
                    }
                    self.physicalPaths[name] = signature
                }
            }
            monitor.start(queue: DispatchQueue(label: "sluice.network-path.\(name)"))
            pathMonitors.append(monitor)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let preferences = core?.preferences ?? E2ELaunch.current.flatMap { UserDefaults(suiteName: $0.preferenceDomain) } ?? .standard
        MainActor.assumeIsolated { applyVisibility(preferences: preferences) }
        if let iconURL = Bundle.main.url(forResource: "Sluice", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }
        NSApp.activate(ignoringOtherApps: true)
        _ = Updater.shared
        if E2ELaunch.current == nil { MainActor.assumeIsolated { LicenseManager.shared.start() } }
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

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { core?.stopForQuit() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon after the window was closed brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainActor.assumeIsolated { openMainWindow?() } }
        return true
    }
}

@main
struct SluiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var core = Core(attachment: E2ELaunch.current)

    init() {
        // `Sluice --helper status|register|unregister|hello` manages the helper without the UI.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--helper") { exit(HelperClient.command(args.count > i + 1 ? args[i + 1] : "")) }
    }

    var body: some Scene {
        Window("Sluice", id: "main") {
            MainView()
                // Text that sets no colour of its own uses the deep ink.
                .foregroundStyle(DS.ink)
                .environmentObject(core)
                .defaultAppStorage(core.preferences)
                .background(MenuBarInstaller { openWindow in
                    delegate.installMenuBar(core: core, openWindow: openWindow)
                })
                .task { if let launch = E2ELaunch.current { await launch.prepareWindow(core: core) } }
        }
        .defaultSize(width: 1120, height: 860)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton() }
            CommandGroup(after: .windowArrangement) { DashboardWindowButton() }
            if E2ELaunch.current != nil {
                CommandMenu("界面检查") {
                    Button("打开菜单栏菜单") { delegate.inspectStatusMenu() }
                        .keyboardShortcut("p", modifiers: [.command, .option, .shift])
                }
            }
        }
        Window("Sluice 面板", id: "dashboard") {
            DashboardView().environmentObject(core).defaultAppStorage(core.preferences)
        }
        .defaultSize(width: 1320, height: 820)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
    }
}

struct DashboardWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("打开面板", systemImage: "rectangle.split.3x1") {
            openWindow(id: "dashboard"); NSApp.activate(ignoringOtherApps: true)
        }.keyboardShortcut("d", modifiers: .command)
    }
}

/// Capture the scene's window action once; the delegate retains the status item
/// even after the last app window closes.
private struct MenuBarInstaller: View {
    @Environment(\.openWindow) private var openWindow
    let install: (OpenWindowAction) -> Void

    var body: some View { Color.clear.onAppear { install(openWindow) } }
}
