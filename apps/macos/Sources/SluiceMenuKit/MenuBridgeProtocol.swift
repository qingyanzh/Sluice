import AppKit
import Foundation
import SluiceMenuIPC

// The status menu shown by `SluiceMenuBar.app`, a menu-bar-only helper inside Sluice.app.
// macOS 26 keeps a status menu of an app with a Dock icon off another app's full-screen
// Space (it opens, takes the keyboard, and shows nothing); a menu-bar-only process is not
// affected, so the helper owns the status item and the app sends it what to show.
//
// The app still builds its menu with AppKit (`MenuBarStatusItem`), never shows it, and
// sends it as data (`MenuRowData`): the helper rebuilds an identical menu and sends back the
// id of the chosen row. While the menu is open the app sends it again whenever a value in
// it changes (latencies, tests), and the helper updates the rows in place.

/// The colours a menu row uses, by role (`MenuPalette`), so each side resolves them in its
/// own appearance.
public enum MenuColorToken: String, Codable, Sendable {
    case label, secondary, mode, proxy, reject, attention, latencyGood, latencyMedium, latencyPoor
}

/// A colour the app resolved in both appearances (a verdict colour, `Verdict.color`), for a
/// colour the menu kit does not own: the helper rebuilds it as one dynamic colour.
public struct MenuTint: Codable, Equatable, Sendable {
    /// sRGB red, green, blue and alpha.
    public var light: [Double]
    public var dark: [Double]
    public init(light: [Double], dark: [Double]) { self.light = light; self.dark = dark }

    public init(_ color: NSColor) {
        func components(_ name: NSAppearance.Name) -> [Double] {
            var result: [Double] = [0, 0, 0, 1]
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                if let c = color.usingColorSpace(.sRGB) {
                    result = [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent)]
                }
            }
            return result
        }
        self.init(light: components(.aqua), dark: components(.darkAqua))
    }

    public var color: NSColor {
        NSColor(name: nil) { [light, dark] appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c[0], green: c[1], blue: c[2], alpha: c[3])
        }
    }
}

/// One row: a native item, optionally drawn by `MenuColumnView` (a value at the right) or the
/// latency test button, with a submenu of rows.
public struct MenuRowData: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case item, separator, sectionHeader, latencyTest }

    /// A row with a value at the right, drawn by `MenuColumnView` (design-system.md 9.5).
    public struct Column: Codable, Equatable, Sendable {
        public var name: String
        public var detail: String?
        public var color: MenuColorToken
        /// A value colour the app owns (a verdict), resolved in both appearances.
        public var tint: MenuTint?
        /// The value as a latency badge (网络质量): its text and the milliseconds it is coloured by.
        public var latencyText: String?
        public var latencyMilliseconds: Int?
        public init(name: String, detail: String?, color: MenuColorToken, tint: MenuTint? = nil,
                    latencyText: String? = nil, latencyMilliseconds: Int? = nil) {
            self.name = name; self.detail = detail; self.color = color; self.tint = tint
            self.latencyText = latencyText; self.latencyMilliseconds = latencyMilliseconds
        }
    }

    public struct LatencyTest: Codable, Equatable, Sendable {
        public var testing: Bool
        public var failed: Bool
        /// The test's count while it runs (absent from an older app: no count shown).
        public var progress: LatencyTestProgress?
        /// A test from this menu has run and ended (the app's view knows: it saw the test run).
        /// The helper's own click is not a test that ran (absent from an older app: false).
        public var finished: Bool?
        public init(testing: Bool, failed: Bool, progress: LatencyTestProgress? = nil, finished: Bool = false) {
            self.testing = testing; self.failed = failed; self.progress = progress; self.finished = finished
        }
    }

    public var id: Int
    public var kind: Kind
    public var title: String
    /// Plain titles in a colour of their own (a failure line).
    public var titleColor: MenuColorToken?
    /// A title colour the menu kit does not own, resolved by the app (`MenuTint`).
    public var titleTint: MenuTint?
    /// The shortcut AppKit draws in its key-equivalent column (from the app's command list).
    public var keyEquivalent: String = ""
    /// `NSEvent.ModifierFlags.rawValue` of the shortcut.
    public var keyModifiers: UInt = 0
    /// An SF Symbol by name instead of `image` (`MenuRowItem.symbolName`).
    public var symbol: String?
    /// The system badge (`MenuRowItem.rowBadge`).
    public var badge: MenuRowBadge?
    /// `MenuRowItem.latencyEdge`, when the row has a latency badge.
    public var latencyEdge: Double?
    /// `MenuRowItem.showsImageAlways`.
    public var showsImageAlways = false
    /// PNG of the item's image at its menu size, 2x (symbols are templates, process icons and dots are not).
    public var image: Data?
    public var imageIsTemplate: Bool
    public var enabled: Bool
    public var checked: Bool
    /// The row runs an action in the app when chosen.
    public var actionable: Bool
    public var column: Column?
    public var test: LatencyTest?
    public var accessibilityLabel: String?
    public var submenu: [MenuRowData]?
    public var submenuMinimumWidth: Double?

    public init(id: Int, kind: Kind, title: String, titleColor: MenuColorToken? = nil, image: Data? = nil,
                imageIsTemplate: Bool = false, enabled: Bool = true, checked: Bool = false, actionable: Bool = false,
                column: Column? = nil, test: LatencyTest? = nil, accessibilityLabel: String? = nil,
                submenu: [MenuRowData]? = nil, submenuMinimumWidth: Double? = nil) {
        self.id = id; self.kind = kind; self.title = title; self.titleColor = titleColor; self.image = image
        self.imageIsTemplate = imageIsTemplate; self.enabled = enabled; self.checked = checked; self.actionable = actionable
        self.column = column; self.test = test; self.accessibilityLabel = accessibilityLabel
        self.submenu = submenu; self.submenuMinimumWidth = submenuMinimumWidth
    }

    /// Same rows and renderers in the same places: only values differ, so the open menu can be updated in place.
    public func sameShape(as other: MenuRowData) -> Bool {
        id == other.id && kind == other.kind && actionable == other.actionable
            && (column != nil) == (other.column != nil) && (titleColor != nil || titleTint != nil) == (other.titleColor != nil || other.titleTint != nil)
            && (submenu?.count ?? -1) == (other.submenu?.count ?? -1)
            && zip(submenu ?? [], other.submenu ?? []).allSatisfy { $0.sameShape(as: $1) }
    }
}

public struct MenuDocument: Codable, Equatable, Sendable {
    public var generation: UUID
    public var translations: [String: String]
    public var rows: [MenuRowData]
    public var minimumWidth: Double
    public init(rows: [MenuRowData], minimumWidth: Double, generation: UUID = UUID(), translations: [String: String] = [:]) {
        self.rows = rows; self.minimumWidth = minimumWidth; self.generation = generation; self.translations = translations
    }

    public func sameShape(as other: MenuDocument) -> Bool {
        generation == other.generation && rows.count == other.rows.count && zip(rows, other.rows).allSatisfy { $0.sameShape(as: $1) }
    }
}

/// What the status item shows; the helper draws it in its own menu bar appearance.
public struct StatusLabel: Codable, Equatable, Sendable {
    public var visible: Bool
    public var displayMode: String
    public var fontSize: Double
    public var upload: String
    public var download: String
    public var modeMark: String
    public var showsMode: Bool
    public var dimmed: Bool
    public var failed: Bool
    public var accessibilityLabel: String
    public init(visible: Bool, displayMode: String, fontSize: Double, upload: String, download: String, modeMark: String,
                showsMode: Bool, dimmed: Bool, failed: Bool, accessibilityLabel: String) {
        self.visible = visible; self.displayMode = displayMode; self.fontSize = fontSize; self.upload = upload
        self.download = download; self.modeMark = modeMark; self.showsMode = showsMode; self.dimmed = dimmed
        self.failed = failed; self.accessibilityLabel = accessibilityLabel
    }
}

/// App → helper.
public enum AppToHelper: Codable, Sendable {
    case ping
    case label(StatusLabel)
    /// The open menu's rows again, with new values.
    case update(MenuDocument)
    /// The menu as it would open now, sent ahead of time: the helper shows it at once on a
    /// click and asks for the current one in the background (`menuWillOpen`).
    case prefetch(MenuDocument)
}

/// Helper → app. `menuWillOpen` is answered with the `MenuDocument` to show.
public enum HelperToApp: Codable, Sendable {
    case hello
    case menuWillOpen
    case perform(Int, generation: UUID)
    case menuDidClose
}

/// Local Mach message ports between the app and its helper, named after the app's process
/// id so a second copy of Sluice (a preview build) never talks to another's helper.
public enum MenuBridgeNames {
    public static let helperBundleIdentifier = "dev.sluice.Sluice.MenuBar"
    public static func app(pid: Int32) -> String { "dev.sluice.Sluice.menubar.\(pid).app" }
    public static func helper(appPID: Int32) -> String { "dev.sluice.Sluice.menubar.\(appPID).helper" }
}

/// A CFMachPort in common run-loop modes, so open-menu updates keep working.
/// Every request and reply is checked against its kernel-supplied audit token.
public final class MenuBridgePort: @unchecked Sendable {
    public typealias Handler = (Data) -> Data?
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private let handler: Handler

    public init?(name: String, handler: @escaping Handler) {
        self.handler = handler
        var context = CFMachPortContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        context.info = Unmanaged.passUnretained(self).toOpaque()
        var shouldFree: DarwinBoolean = false
        guard let port = CFMachPortCreate(nil, { _, message, size, info in
            guard let info, let message else { return }
            defer { sluice_menu_dispose(message) }
            let owner = Unmanaged<MenuBridgePort>.fromOpaque(info).takeUnretainedValue()
            guard let data = MenuBridgePort.checkedData(message, size: size) else { return }
            let reply = owner.handler(data) ?? Data()
            reply.withUnsafeBytes { bytes in sluice_menu_reply(message, bytes.baseAddress, bytes.count) }
        }, &context, &shouldFree) else { return nil }
        guard sluice_menu_register(CFMachPortGetPort(port), name) else { CFMachPortInvalidate(port); return nil }
        self.port = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.source = source
    }

    private static func checkedData(_ message: UnsafeMutableRawPointer, size: Int) -> Data? {
        var bytes: UnsafeRawPointer?
        var length = 0
        var token = audit_token_t()
        guard sluice_menu_decode(message, size, &bytes, &length, &token), MenuPeerIdentity.accepts(token: token) else {
            NSLog("Sluice: dropped untrusted menu Mach message")
            return nil
        }
        guard let bytes else { return nil }
        return Data(bytes: bytes, count: length)
    }

    public func invalidate() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CFMachPortInvalidate(port) }
        port = nil; source = nil
    }

    deinit { invalidate() }

    @discardableResult
    public static func send(_ data: Data, to name: String, waitsForReply: Bool = false, timeout: CFTimeInterval = 1) -> Data?? {
        let remote = sluice_menu_lookup(name)
        guard remote != MACH_PORT_NULL else { return nil }
        defer { mach_port_deallocate(mach_task_self_, remote) }
        let milliseconds = UInt32(max(0, min(timeout.isFinite ? timeout * 1000 : 1000, 60_000)))
        var reply: UnsafeMutableRawPointer?
        let sent = data.withUnsafeBytes { bytes in
            sluice_menu_send(bytes.baseAddress, bytes.count, remote, waitsForReply, milliseconds, &reply)
        }
        defer { sluice_menu_free(reply) }
        guard sent else { return nil }
        guard waitsForReply else { return .some(nil) }
        guard let reply, let data = checkedData(reply, size: Int(reply.load(as: mach_msg_header_t.self).msgh_size)) else { return nil }
        return .some(data.isEmpty ? nil : data)
    }

    public static func exists(_ name: String) -> Bool {
        let remote = sluice_menu_lookup(name)
        guard remote != MACH_PORT_NULL else { return false }
        mach_port_deallocate(mach_task_self_, remote)
        return true
    }
}
