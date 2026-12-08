import AppKit
import SwiftUI
import Foundation

/// CI-only screenshot controls, including release builds produced by build-app.sh.
/// Both GITHUB_ACTIONS=true and SLUICE_E2E=1 are required; ordinary launches ignore
/// every argument below. No Accessibility permission or generated UI data is used.
/// -SluiceE2EAPI host:port attaches without owning/stopping the existing core.
/// -SluiceE2EConfig /absolute/profile.conf uses that directory's real profiles.
/// -SluiceE2EPane selects a pane/subpane (see `destinations`).
/// -SluiceE2EReady /absolute/file.json reports a populated, positioned window.
/// -SluiceE2ECards 1 shows the real desktop cards (`DesktopCards`), which attached runs leave
/// out otherwise; their switches are read from UserDefaults.standard as usual.
/// SLUICE_E2E_NODE_TESTS points to saved /v1/nodes/<name>/test responses, since
/// GET snapshots expose health latency but not the detailed test response.
struct E2ELaunch {
    static let destinations: [String: Pane] = [
        "activity": .activity, "requests": .activity, "requests-recent": .activity,
        "requests-active": .activity, "policy": .policy, "policies": .policy,
        "nodes": .nodes, "rule": .rule, "rules": .rule, "dns": .dns,
        "stats": .activity, "profile": .profile, "profiles": .profile, "subscriptions": .subscriptions,
        "settings": .overview, "settings-maintenance": .overview, "logs": .activity,
        "guard": .egressGuard, "rulesets": .ruleSets, "modules": .modules, "scripts": .scripts, "rewrite": .rewrite, "service": .service,
    ]
    /// Destinations in the panel window: the main window shows activity, the panel this view.
    static let panelViews: [String: RequestsViewKind] = [
        "requests": .recent, "requests-recent": .recent, "requests-active": .active, "logs": .logs,
    ]
    nonisolated(unsafe) private static var termination: DispatchSourceSignal?

    /// Removes a run's preference domain and its file.
    private static func forget(_ domain: String) {
        UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
        CFPreferencesAppSynchronize(domain as CFString)
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(domain).plist")
        try? FileManager.default.removeItem(at: file)
    }
    static let current = parse(arguments: CommandLine.arguments, environment: ProcessInfo.processInfo.environment)

    let host: String
    let port: Int
    let config: URL
    let destination: String
    let ready: URL
    let nodeTests: URL?
    var showsCards = false
    let preferenceDomain = "dev.sluice.e2e.\(UUID().uuidString)"
    var pane: Pane { Self.destinations[destination]! }

    static func parse(arguments: [String], environment: [String: String]) -> Self? {
        guard environment["GITHUB_ACTIONS"] == "true", environment["SLUICE_E2E"] == "1" else { return nil }
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        guard let address = value("-SluiceE2EAPI"),
              let components = URLComponents(string: "http://\(address)"),
              let host = components.host, ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host),
              let port = components.port, (1...65535).contains(port),
              components.user == nil, components.password == nil, components.path.isEmpty,
              components.query == nil, components.fragment == nil,
              let config = value("-SluiceE2EConfig"), config.hasPrefix("/"),
              let destination = value("-SluiceE2EPane"), destinations[destination] != nil,
              let ready = value("-SluiceE2EReady"), ready.hasPrefix("/") else { return nil }
        return Self(host: host, port: port, config: URL(fileURLWithPath: config), destination: destination,
                    ready: URL(fileURLWithPath: ready),
                    nodeTests: environment["SLUICE_E2E_NODE_TESTS"].map { URL(fileURLWithPath: $0) },
                    showsCards: value("-SluiceE2ECards") == "1")
    }

    /// Domains of earlier runs. A run cannot reliably remove its own: cfprefsd writes the
    /// emptied domain back after the file is deleted (an empty 42-byte plist), and a run that
    /// is killed never gets to try, so ~/Library/Preferences filled with thousands of them.
    /// Each launch removes those older than ten minutes, leaving runs still going alone.
    static func sweepEarlierRuns(in folder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences"),
                                 now: Date = Date()) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.lastPathComponent.hasPrefix("dev.sluice.e2e.") && file.pathExtension == "plist" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(modified) > 600 { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// No normal app preferences are read or written by a screenshot launch.
    func preferences() -> UserDefaults {
        Self.sweepEarlierRuns()
        let defaults = UserDefaults(suiteName: preferenceDomain)!
        // Argument/registration volatile domains are shared across UserDefaults
        // instances. A unique suite keeps this fixture isolated even in unit tests.
        defaults.set(config.path, forKey: "configPath")
        defaults.set(config.deletingPathExtension().lastPathComponent, forKey: ProfileStore.activeNameKey)
        defaults.set(false, forKey: "autoStart")
        defaults.set("light", forKey: "appearance")
        // The throwaway domain goes with the run, so screenshot launches leave no plists behind.
        let domain = preferenceDomain
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            Self.forget(domain)
        }
        // A screenshot run is usually ended with SIGTERM: quit properly so the domain goes too.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { Self.forget(domain); exit(0) }
        source.resume()
        Self.termination = source
        return defaults
    }

    @MainActor
    func prepareWindow(core: Core) async {
        if let view = Self.panelViews[destination] {
            try? await Task.sleep(for: .milliseconds(500))
            core.showPanel(view)
        }
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline, !Task.isCancelled {
            if let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && $0.level == .normal }) {
                window.setContentSize(NSSize(width: 1120, height: 860))
                window.center()
                window.title = "Sluice E2E — \(destination)"
                window.makeKeyAndOrderFront(nil)
                if core.state == .running, core.traffic != nil, core.stats != nil,
                   !core.connections.isEmpty, core.rateHistory.count >= 4,
                   destination != "logs" || (core.eventsConnected && core.logs.contains { $0.level != "APP" }),
                   destination != "requests-active" || !core.activeConnections.isEmpty {
                    // Let pane-local DNS/rules loads, scrolling and entrance animations settle.
                    try? await Task.sleep(for: .seconds(3))
                    let report: [String: Any] = [
                        "pane": destination, "window": window.windowNumber,
                        "requests": core.connections.count, "active": core.activeConnections.count,
                        "groups": core.groups.count, "latencies": core.nodeLatencies.count,
                        "eventsConnected": core.eventsConnected,
                        "coreLogs": core.logs.filter { $0.level != "APP" }.count,
                        "nodeLatencies": core.nodeLatencies,
                        "policyLatencies": Dictionary(uniqueKeysWithValues: core.groups.map { group in
                            (group.group, Dictionary(uniqueKeysWithValues: group.options.compactMap { option in
                                option.latencyMs.map { (option.name, $0) }
                            }))
                        }),
                        "helperBundled": HelperClient.bundled,
                        "config": core.configPath,
                    ]
                    do { try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: ready, options: .atomic) }
                    catch { fputs("E2E readiness: \(error)\n", stderr) }
                    listenForSnapshots(core: core)
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        fputs("E2E window/data readiness timed out for \(destination)\n", stderr)
    }

    /// Screenshots for review without screen-recording permission: post the distributed
    /// notification `dev.sluice.e2e.snapshot` with a pane name (or "" for the current page,
    /// "pane@WIDTHxHEIGHT" to resize first); the window, toolbar included, is written next
    /// to the readiness file as `snap-<name>.png`.
    @MainActor
    private func listenForSnapshots(core: Core) {
        let folder = ready.deletingLastPathComponent()
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("dev.sluice.e2e.snapshot"), object: nil, queue: .main) { note in
            let request = (note.object as? String) ?? ""
            MainActor.assumeIsolated {
                // "pane+key=value": sets a page preference (a tab) first.
                var spec = request
                if let plus = spec.firstIndex(of: "+") {
                    let tail = spec[spec.index(after: plus)...].split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
                    let setting = tail.split(separator: "=", maxSplits: 1).map(String.init)
                    if setting.count == 2 { core.preferences.set(setting[1], forKey: setting[0]); UserDefaults.standard.set(setting[1], forKey: setting[0]) }
                    spec = String(spec[..<plus]) + (request.contains("@") ? "@" + request.split(separator: "@").last! : "")
                }
                let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
                let name = parts.first ?? ""
                let label = request.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "-").replacingOccurrences(of: ".", with: "-")
                guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain && $0.level == .normal }) else { return }
                if parts.count == 2 {
                    let size = parts[1].split(separator: "x").compactMap { Double($0) }
                    if size.count == 2 { window.setContentSize(NSSize(width: size[0], height: size[1])) }
                }
                if let view = Self.panelViews[name] { core.showPanel(view) }
                else if let pane = Self.destinations[name] { core.requestedPane = pane }
                // "sheet-<name>" opens a dialog and captures it; "close" ends any open dialog.
                if name == "close", let sheet = window.attachedSheet { window.endSheet(sheet); return }
                if name == "sheet-new-profile" { core.requestedProfileSheet = .create }
                // "window-settings+settings.pane=network" opens the settings window on a pane.
                // "card-guard" / "card-accounts": the desktop card as it is drawn on the desktop,
                // with the installed app's card and account settings read (never written back).
                if name.hasPrefix("card-"), let kind = DesktopCardKind(rawValue: String(name.dropFirst(5))) {
                    if let installed = UserDefaults(suiteName: "dev.sluice.Sluice")?.dictionaryRepresentation() {
                        for (key, value) in installed where ["desktopCard.", "claudeDesktop.", "codex", "account", "appearance"].contains(where: { key.hasPrefix($0) }) {
                            UserDefaults.standard.set(value, forKey: key)
                        }
                    }
                    let host = NSHostingView(rootView: DesktopCardRoot(kind: kind).environment(core))
                    let card = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
                    card.isOpaque = false
                    card.backgroundColor = NSColor(calibratedRed: 0.32, green: 0.45, blue: 0.62, alpha: 1)
                    card.contentView = host
                    card.setContentSize(host.fittingSize)
                    card.orderFrontRegardless()
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(4))
                        card.setContentSize(host.fittingSize)
                        try? await Task.sleep(for: .milliseconds(500))
                        guard let view = card.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                        view.cacheDisplay(in: view.bounds, to: bitmap)
                        try? bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("snap-\(name).png"), options: .atomic)
                        card.orderOut(nil)
                    }
                    return
                }
                if name == "window-flow" { NotificationCenter.default.post(name: .sluiceOpenFlow, object: nil) }
                if name == "window-settings" {
                    NSApp.activate(ignoringOtherApps: true)
                    NotificationCenter.default.post(name: .sluiceOpenSettings, object: nil)
                }
                if name == "sheet-new-custom" { core.requestedProfileSheet = .createCustom }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(name.hasPrefix("window-") ? 3 : 2))
                    let settings = NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true }
                    let other = name == "window-settings" ? settings
                        : NSApp.windows.first { $0 !== window && $0.isVisible && $0.canBecomeKey && !$0.title.hasPrefix("Sluice") && $0.frame.width > 300 }
                    let target = name.hasPrefix("sheet-") ? (window.attachedSheet ?? window) : name.hasPrefix("window-") ? (other ?? window) : window
                    guard let view = target.contentView?.superview ?? target.contentView,
                          let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    let file = folder.appendingPathComponent("snap-\(name.isEmpty ? "current" : label.split(separator: "@").first.map(String.init) ?? name).png")
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: file, options: .atomic)
                }
            }
        }
    }
}

extension Notification.Name {
    /// Asks the main window to open the Settings window (E2E snapshots).
    static let sluiceOpenSettings = Notification.Name("dev.sluice.openSettings")
    /// Asks the main window to open the reference flow window (E2E snapshots).
    static let sluiceOpenFlow = Notification.Name("dev.sluice.openFlow")
}
