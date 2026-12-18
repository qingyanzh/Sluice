import AppKit
import SluiceMenuKit

@MainActor
protocol MenuBarBridgeOwner: AnyObject {
    func helperConnectionChanged()
    func helperMenuWillOpen() -> MenuDocument?
    func helperPerform(_ id: Int, generation: UUID)
    func helperMenuDidClose()
    func prefetchSoon()
}

/// The app's end of the status menu helper (`SluiceMenuBar.app`, see MenuBridgeProtocol): it
/// starts the helper, answers it with the menu `MenuBarStatusItem` builds, runs the row the
/// person chose, and sends the status item's label. Without the helper (a development build,
/// or one that keeps failing) the app shows its own status item as before.
@MainActor
final class MenuBarBridge {
    /// Where build-app.sh places the helper.
    nonisolated static let helperPath = "Contents/Library/LoginItems/SluiceMenuBar.app"

    private weak var owner: (any MenuBarBridgeOwner)?
    private let helper: URL
    private let launchApplication: @MainActor (URL) -> Void
    private var port: MenuBridgePort?
    private let pid = ProcessInfo.processInfo.processIdentifier
    private(set) var connected = false
    private var lastLabel: StatusLabel?
    private var launches: [Date] = []
    private var watchdog: Timer?

    init?(owner: any MenuBarBridgeOwner,
          helper: URL = Bundle.main.bundleURL.appendingPathComponent(MenuBarBridge.helperPath),
          launchApplication: @escaping @MainActor (URL) -> Void = MenuBarBridge.openHelper) {
        // Screenshot launches keep the app's own status item, unless a test asks for the helper.
        let testing = ProcessInfo.processInfo.environment["SLUICE_E2E_MENUBAR_HELPER"] == "1"
        guard E2ELaunch.current == nil || testing, FileManager.default.fileExists(atPath: helper.path) else { return nil }
        self.owner = owner
        self.helper = helper
        self.launchApplication = launchApplication
        port = MenuBridgePort(name: MenuBridgeNames.app(pid: pid)) { [weak self] data in
            MainActor.assumeIsolated { self?.receive(data) }
        }
        guard port != nil else { return nil }
        launch(helper)
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHelper() }
        }
    }

    isolated deinit { watchdog?.invalidate() }

    private func launch(_ helper: URL) {
        launches = launches.filter { $0.timeIntervalSinceNow > -300 } + [Date()]
        launchApplication(helper)
    }

    private static func openHelper(_ helper: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = true
        configuration.arguments = ["--app-pid", String(pid)]
        NSWorkspace.shared.openApplication(at: helper, configuration: configuration) { _, error in
            if let error { NSLog("Sluice: menu bar helper did not start: %@", error.localizedDescription) }
        }
    }

    /// A helper that quit or crashed: the app shows its own status item, and starts the helper
    /// again (at most three times in five minutes).
    func checkHelper() {
        let name = MenuBridgeNames.helper(appPID: pid)
        guard let ping = try? JSONEncoder().encode(AppToHelper.ping) else { return }
        // A registered name alone is not proof of identity. The reply is checked
        // against its audit token before the app hides its fallback status item.
        outbox.async { [weak self] in
            let alive = MenuBridgePort.send(ping, to: name, waitsForReply: true, timeout: 0.3) != nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.setConnected(alive)
                if !alive && self.launches.filter({ $0.timeIntervalSinceNow > -300 }).count < 3 { self.launch(self.helper) }
            }
        }
    }

    private func setConnected(_ now: Bool) {
        guard connected != now else { return }
        connected = now
        lastLabel = nil
        owner?.helperConnectionChanged()
        if now { owner?.prefetchSoon() }
    }

    private func receive(_ data: Data) -> Data? {
        guard let message = try? JSONDecoder().decode(HelperToApp.self, from: data) else { return nil }
        switch message {
        case .hello:
            // A restarted helper needs the label again even if its old endpoint
            // disappeared and returned between watchdog checks.
            lastLabel = nil
            if connected { owner?.helperConnectionChanged(); owner?.prefetchSoon() }
            else { setConnected(true) }
            return nil
        case .menuWillOpen:
            guard let document = owner?.helperMenuWillOpen() else { return nil }
            return try? JSONEncoder().encode(document)
        case .perform(let id, let generation):
            // After the reply: an action may show a sheet or quit the app.
            DispatchQueue.main.async { [weak self] in self?.owner?.helperPerform(id, generation: generation) }
            return nil
        case .menuDidClose:
            owner?.helperMenuDidClose()
            return nil
        }
    }

    func send(_ label: StatusLabel) {
        guard connected, label != lastLabel else { return }
        lastLabel = label
        send(.label(label))
    }

    func sendUpdate(_ document: MenuDocument) {
        guard connected else { return }
        send(.update(document))
    }

    func sendPrefetch(_ document: MenuDocument) {
        guard connected else { return }
        send(.prefetch(document))
    }

    /// Sending waits on the helper; off the main thread, a helper that hangs never stalls the
    /// app. One queue keeps messages in order.
    private let outbox = DispatchQueue(label: "dev.sluice.menubar.outbox", qos: .userInitiated)

    private func send(_ message: AppToHelper) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        let name = MenuBridgeNames.helper(appPID: pid)
        outbox.async { MenuBridgePort.send(data, to: name, timeout: 0.3) }
    }
}

/// The app's AppKit menu as rows for the helper. Rows are numbered in order, so the same
/// menu gives the same ids each time and an update finds its rows.
@MainActor
struct MenuSerializer {
    private(set) var actions: [Int: () -> Void] = [:]
    private var next = 0
    private(set) var generation = UUID()
    private var documentItems: [NSMenuItem] = []
    private var documentSignature: [String] = []

    /// The generation names what a row id means. It stays while the rows are the same objects
    /// (an open menu whose values change) and also when a rebuilt menu has the same rows in the
    /// same places (`signature`): the helper then updates its open menu in place instead of
    /// replacing it, and a click on the copy it showed still reaches the row it named.
    mutating func document(_ menu: NSMenu) -> MenuDocument {
        func identity(_ menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { [$0] + ($0.submenu.map(identity) ?? []) }
        }
        let current = identity(menu)
        actions = [:]; next = 0
        let rows = rows(menu)
        if current.count != documentItems.count || !zip(current, documentItems).allSatisfy({ $0 === $1 }) {
            let signature = Self.signature(rows)
            if signature != documentSignature { generation = UUID(); documentSignature = signature }
            documentItems = current
        }
        return MenuDocument(rows: rows, minimumWidth: menu.minimumWidth, generation: generation,
                            translations: Dictionary(uniqueKeysWithValues: MenuKitText.controlKeys.map { ($0, L($0)) }))
    }

    /// What a row id means, row by row: its kind and renderer, and the name of a row that runs
    /// something (a process, a profile, a node), so an id is never sent to a different action.
    static func signature(_ rows: [MenuRowData]) -> [String] {
        rows.flatMap { row -> [String] in
            let line = [row.kind.rawValue, row.actionable ? "a" : "", row.column == nil ? "" : "c",
                        (row.titleColor != nil || row.titleTint != nil) ? "t" : "",
                        row.actionable && row.kind == .item ? row.title : ""].joined(separator: "|")
            return [line] + (row.submenu.map { ["["] + signature($0) + ["]"] } ?? [])
        }
    }

    func perform(_ id: Int, generation: UUID) {
        guard generation == self.generation else { return }
        actions[id]?()
    }

    private mutating func rows(_ menu: NSMenu) -> [MenuRowData] {
        menu.items.map { row($0) }
    }

    private mutating func row(_ item: NSMenuItem) -> MenuRowData {
        next += 1
        let id = next
        if item.isSeparatorItem { return MenuRowData(id: id, kind: .separator, title: "") }
        if item.isSectionHeader { return MenuRowData(id: id, kind: .sectionHeader, title: item.title) }
        if let test = item.view as? MenuLatencyTestView {
            actions[id] = { [weak test] in test?.runTest() }
            return MenuRowData(id: id, kind: .latencyTest, title: item.title, enabled: item.isEnabled,
                               actionable: true, test: .init(testing: test.isTestingNow, failed: test.failedNow, progress: test.progressNow, finished: test.finishedNow))
        }
        var data = MenuRowData(id: id, kind: .item, title: (item as? MenuBarAction)?.menuTitle ?? item.title,
                               enabled: item.isEnabled, checked: item.state == .on)
        data.keyEquivalent = item.keyEquivalent
        data.keyModifiers = item.keyEquivalent.isEmpty ? 0 : item.keyEquivalentModifierMask.rawValue
        if let action = item as? MenuBarAction {
            data.actionable = true
            actions[id] = { [weak action] in action?.run() }
        }
        let row = item as? MenuRowItem
        if let row {
            data.title = row.name
            data.badge = row.rowBadge
            if case .latency? = row.rowBadge { data.latencyEdge = row.latencyEdge }
            data.showsImageAlways = row.showsImageAlways
        }
        if let symbol = row?.symbolName {
            data.symbol = symbol
        } else if let image = item.image {
            data.image = Self.png(image)
            data.imageIsTemplate = image.isTemplate
        }
        if let view = item.view as? MenuColumnView {
            let known = Self.knownToken(view.detailColor)
            data.column = .init(name: view.name, detail: view.detail, color: known ?? .secondary,
                                tint: known == nil ? MenuTint(view.detailColor) : nil,
                                latencyText: view.latency?.text, latencyMilliseconds: view.latency?.milliseconds)
        } else if let title = item.attributedTitle, title.length > 0,
                  let color = title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor {
            if let token = Self.knownToken(color) { data.titleColor = token } else { data.titleTint = MenuTint(color) }
        }
        // Only rows drawn by a view of ours carry a label set by the app (`alignRightColumn`). A
        // system item's label is the system's, from its title; asking for it goes through
        // AppKit's legacy accessibility path, which "opens" the whole menu through its delegate
        // (`menuWillOpen`, `menuNeedsUpdate`, `menuDidClose`) and rebuilt the rows under the
        // helper's open menu on every update (macOS 27).
        if item.view != nil { data.accessibilityLabel = item.accessibilityLabel() }
        if let submenu = item.submenu {
            data.submenu = rows(submenu)
            data.submenuMinimumWidth = submenu.minimumWidth
        }
        return data
    }

    /// The image as the menu draws it: its point size (at most 32 pt) at 2x, as PNG. An app
    /// icon's TIFF carries every size up to 1024 px, megabytes per row.
    static func png(_ image: NSImage) -> Data? {
        // The menu is rebuilt while closed (MenuBarStatusItem.prefetchInterval) with the same
        // image objects (`menuIcon`): their PNG is made once.
        let key = ObjectIdentifier(image)
        if let cached = pngCache[key], cached.image === image { return cached.data }
        let data = renderPNG(image)
        if pngCache.count > 64 { pngCache.removeAll() }
        pngCache[key] = (image, data)
        return data
    }
    private static var pngCache: [ObjectIdentifier: (image: NSImage, data: Data?)] = [:]

    private static func renderPNG(_ image: NSImage) -> Data? {
        let size = NSSize(width: min(max(image.size.width, 1), 32), height: min(max(image.size.height, 1), 32))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// The menu kit's own colours by role; nil for a colour the app owns (a verdict).
    static func knownToken(_ color: NSColor) -> MenuColorToken? {
        switch color {
        case MenuPalette.mode, MenuPalette.reject, MenuPalette.latencyGood, MenuPalette.latencyMedium, MenuPalette.latencyPoor,
             MenuPalette.proxy, .labelColor, .secondaryLabelColor: token(color)
        default: nil
        }
    }

    static func token(_ color: NSColor) -> MenuColorToken {
        switch color {
        case MenuPalette.mode: .mode
        case MenuPalette.reject: .reject
        case MenuPalette.latencyGood: .latencyGood
        case MenuPalette.latencyMedium: .latencyMedium
        case MenuPalette.latencyPoor: .latencyPoor
        case MenuPalette.proxy: .proxy
        case .labelColor: .label
        default: .secondary
        }
    }
}
