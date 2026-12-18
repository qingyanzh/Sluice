import AppKit
import SluiceMenuKit

// SluiceMenuBar.app: Sluice's status item, in a menu-bar-only process (see MenuBridgeProtocol).
// Started by the app with `--app-pid <pid>`; quits when that app is gone.

@MainActor
final class MenuBarHelper: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let appPID: Int32
    private var statusItem: NSStatusItem?
    private var port: MenuBridgePort?
    private var label: StatusLabel?
    private var layout: MenuBarLayout?
    private var imageCache = MenuBarImageCache()
    private var shown: MenuDocument?
    /// The menu the app built ahead of time (`prefetch`), shown at once on a click.
    private var prefetched: MenuDocument?
    private var openMenu: NSMenu?
    /// Rows of the open menu by id, to update their values in place.
    private var items: [Int: NSMenuItem] = [:]
    private var tests: [Int: MenuRowData.LatencyTest] = [:]
    private var watchdog: Timer?
    private var appearanceObservation: NSKeyValueObservation?

    init(appPID: Int32) { self.appPID = appPID }

    func applicationDidFinishLaunching(_ notification: Notification) {
        port = MenuBridgePort(name: MenuBridgeNames.helper(appPID: appPID)) { [weak self] data in
            MainActor.assumeIsolated { self?.receive(data) }
            return nil
        }
        guard port != nil else { exit(0) }   // another helper already serves this app
        let item = NSStatusBar.system.statusItem(withLength: 0)
        item.button?.imagePosition = .imageOnly
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.isVisible = false   // until the app sends what to show
        statusItem = item
        // Assigning the image can itself trigger appearance KVO. The drawing key
        // already includes the resolved appearance; retain its cache to break that cycle.
        appearanceObservation = item.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.drawLabel() }
        }
        _ = send(.hello)
        // The app is gone (quit, crashed, replaced): so is its status item.
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [appPID] _ in
            if kill(appPID, 0) != 0 && errno == ESRCH { exit(0) }
            if !MenuBridgePort.exists(MenuBridgeNames.app(pid: appPID)) { exit(0) }
        }
    }

    // MARK: messages

    private func send(_ message: HelperToApp, waitsForReply: Bool = false) -> Data? {
        guard let data = try? JSONEncoder().encode(message) else { return nil }
        guard let reply = MenuBridgePort.send(data, to: MenuBridgeNames.app(pid: appPID), waitsForReply: waitsForReply) else {
            if !waitsForReply { return nil }
            return nil
        }
        return reply
    }

    private func receive(_ data: Data) {
        guard let message = try? JSONDecoder().decode(AppToHelper.self, from: data) else { return }
        switch message {
        case .ping:
            break
        case .label(let label):
            self.label = label
            drawLabel()
        case .update(let document):
            show(document)
        case .prefetch(let document):
            prefetched = document
        }
    }

    // MARK: status item

    private func drawLabel() {
        guard let label, let statusItem, let button = statusItem.button else { return }
        if statusItem.isVisible != label.visible { statusItem.isVisible = label.visible }
        let mode = MenuBarDisplayMode(rawValue: label.displayMode) ?? .iconAndSpeed
        let font = MenuBarLayout.speedFont(size: label.fontSize)
        if layout?.mode != mode || layout?.font != font {
            let next = MenuBarLayout(mode: mode, font: font)
            layout = next
            statusItem.length = next.statusItemLength
        }
        guard let layout else { return }
        // A template image the menu bar tints itself; only a failed core keeps its red (the app's
        // in-process item does the same, MenuBar.swift).
        let dark = label.failed && button.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let ink = (label.failed ? MenuPalette.reject : NSColor.black).withAlphaComponent(label.dimmed ? 0.55 : 1)
        let key = MenuBarImageKey(mode: mode, font: font, upload: label.upload, download: label.download, modeMark: label.modeMark,
                                  showsMode: label.showsMode, dark: dark, ink: ink, failed: label.failed)
        if let image = imageCache.image(for: key, render: {
            MenuBarLabel.image(layout: layout, upload: label.upload, download: label.download, modeMark: label.modeMark,
                               showsMode: label.showsMode, dark: dark, ink: ink, failed: label.failed)
        }) { image.isTemplate = !label.failed; button.image = image }
        if button.accessibilityLabel() != label.accessibilityLabel { button.setAccessibilityLabel(label.accessibilityLabel) }
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        openMenu = menu
        if let prefetched {
            // Open at once with the menu built ahead of time; the current one follows.
            build(prefetched, in: menu)
            let request = (try? JSONEncoder().encode(HelperToApp.menuWillOpen)) ?? Data()
            let name = MenuBridgeNames.app(pid: appPID)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let reply = MenuBridgePort.send(request, to: name, waitsForReply: true) ?? nil,
                      let document = try? JSONDecoder().decode(MenuDocument.self, from: reply) else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.show(document) } }
            }
            return
        }
        guard let reply = send(.menuWillOpen, waitsForReply: true),
              let document = try? JSONDecoder().decode(MenuDocument.self, from: reply) else {
            menu.removeAllItems()
            menu.addItem(withTitle: MenuKitText.translate("Sluice 未响应"), action: nil, keyEquivalent: "").isEnabled = false
            return
        }
        build(document, in: menu)
    }

    func menuDidClose(_ menu: NSMenu) {
        openMenu = nil
        _ = send(.menuDidClose)
    }

    private func build(_ document: MenuDocument, in menu: NSMenu) {
        MenuKitText.configure(translations: document.translations)
        shown = document
        items = [:]; tests = [:]
        menu.removeAllItems()
        menu.minimumWidth = document.minimumWidth
        for row in document.rows { menu.addItem(makeItem(row)) }
    }

    /// New values for the open menu: in place when its rows are the same, else rebuilt.
    private func show(_ document: MenuDocument) {
        guard let menu = openMenu else { return }
        // The next opening starts from what this one showed last, not from the copy sent before it.
        if prefetched != nil { prefetched = document }
        if let shown, document.sameShape(as: shown) {
            MenuKitText.configure(translations: document.translations)
            self.shown = document
            menu.minimumWidth = document.minimumWidth
            for row in Self.flatten(document.rows) { update(row) }
        } else {
            build(document, in: menu)
        }
    }

    private func makeItem(_ row: MenuRowData) -> NSMenuItem {
        switch row.kind {
        case .separator:
            return .separator()
        case .sectionHeader:
            let item = NSMenuItem.sectionHeader(title: row.title)
            items[row.id] = item
            return item
        case .latencyTest, .item:
            // The same row type as the app's, so AppKit draws both menus alike.
            let item = MenuRowItem(title: row.title, action: row.actionable ? #selector(choose(_:)) : nil, keyEquivalent: row.keyEquivalent)
            item.keyEquivalentModifierMask = NSEvent.ModifierFlags(rawValue: row.keyModifiers)
            item.target = self
            item.tag = row.id
            item.representedObject = shown?.generation
            items[row.id] = item
            if let submenu = row.submenu {
                let menu = NSMenu(title: row.title)
                menu.autoenablesItems = false
                if let width = row.submenuMinimumWidth { menu.minimumWidth = width }
                for child in submenu { menu.addItem(makeItem(child)) }
                item.submenu = menu
            }
            if row.kind == .latencyTest, let test = row.test {
                tests[row.id] = test
                let id = row.id
                let generation = shown!.generation
                let view = MenuLatencyTestView(
                    isTesting: { [weak self] in self?.tests[id]?.testing ?? false },
                    failure: { [weak self] in self?.tests[id]?.failed ?? false },
                    progress: { [weak self] in self?.tests[id]?.progress },
                    finished: { [weak self] in self?.tests[id]?.finished ?? false },
                    action: { [weak self] in self?.perform(id, generation: generation) })
                item.view = view
            }
            apply(row, to: item)
            return item
        }
    }

    private func update(_ row: MenuRowData) {
        guard let item = items[row.id] else { return }
        if row.kind == .latencyTest, let test = row.test {
            tests[row.id] = test
            (item.view as? MenuLatencyTestView)?.refresh()
        }
        apply(row, to: item)
    }

    private func apply(_ row: MenuRowData, to item: NSMenuItem) {
        if row.kind == .sectionHeader { item.title = row.title; return }
        guard row.kind == .item else { return }
        if let submenu = item.submenu { submenu.minimumWidth = row.submenuMinimumWidth ?? 0 }
        item.isEnabled = row.enabled
        item.state = row.checked ? .on : .off
        let rowItem = item as? MenuRowItem
        if let edge = row.latencyEdge { rowItem?.latencyEdge = edge }
        rowItem?.rowBadge = row.badge
        rowItem?.showsImageAlways = row.showsImageAlways
        if let symbol = row.symbol {
            if rowItem?.symbolName != symbol { rowItem?.symbolName = symbol }
        } else if let data = row.image, let image = NSImage(data: data) {
            image.isTemplate = row.imageIsTemplate
            item.image = image
        } else {
            item.image = nil
        }
        if let column = row.column {
            let color = column.tint?.color ?? Self.color(column.color)
            if let text = column.latencyText {
                // The value is a latency badge (网络质量), drawn as the app draws it.
                if let view = item.view as? MenuColumnView, view.latency != nil {
                    view.update(latencyText: text, milliseconds: column.latencyMilliseconds)
                } else {
                    item.view = MenuColumnView(item: item, name: column.name, latencyText: text, milliseconds: column.latencyMilliseconds)
                }
            } else if let view = item.view as? MenuColumnView, view.latency == nil {
                view.update(name: column.name, detail: column.detail, color: color)
            } else {
                // A new view also when a badge row turns into a text row (no stale badge).
                item.view = MenuColumnView(item: item, name: column.name, detail: column.detail, color: color)
            }
            item.title = column.name
        } else if let tint = row.titleTint {
            item.attributedTitle = NSAttributedString(string: row.title, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: tint.color])
        } else if let token = row.titleColor {
            item.attributedTitle = NSAttributedString(string: row.title, attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: Self.color(token)])
        } else if let rowItem {
            rowItem.rename(row.title)
        } else {
            item.title = row.title
        }
        if let label = row.accessibilityLabel { item.setAccessibilityLabel(label) }
    }

    @objc private func choose(_ sender: NSMenuItem) { if let generation = sender.representedObject as? UUID { perform(sender.tag, generation: generation) } }

    private func perform(_ id: Int, generation: UUID) {
        // The app may open a window: let it come forward.
        NSApp.yieldActivation(toApplicationWithBundleIdentifier: "dev.sluice.Sluice")
        _ = send(.perform(id, generation: generation))
    }

    static func flatten(_ rows: [MenuRowData]) -> [MenuRowData] {
        rows.flatMap { [$0] + flatten($0.submenu ?? []) }
    }

    static func color(_ token: MenuColorToken) -> NSColor {
        switch token {
        case .label: .labelColor
        case .secondary: .secondaryLabelColor
        case .mode: MenuPalette.mode
        case .proxy: MenuPalette.proxy
        case .reject: MenuPalette.reject
        case .attention: MenuPalette.attention
        case .latencyGood: MenuPalette.latencyGood
        case .latencyMedium: MenuPalette.latencyMedium
        case .latencyPoor: MenuPalette.latencyPoor
        }
    }
}

let arguments = CommandLine.arguments
guard let flag = arguments.firstIndex(of: "--app-pid"), arguments.indices.contains(flag + 1), let appPID = Int32(arguments[flag + 1]) else {
    exit(64)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let helper = MainActor.assumeIsolated { MenuBarHelper(appPID: appPID) }
app.delegate = helper
app.run()
