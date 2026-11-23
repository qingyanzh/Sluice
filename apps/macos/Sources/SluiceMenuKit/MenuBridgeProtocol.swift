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

/// One row: a native item, optionally drawn by `MenuColumnView` (two columns) or the latency
/// test button, with a submenu of rows.
public struct MenuRowData: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case item, separator, sectionHeader, latencyTest }

    public struct Column: Codable, Equatable, Sendable {
        public var name: String
        public var detail: String?
        public var color: MenuColorToken
        public var dimmed: Bool
        public var reservesArrow: Bool
        public var width: Double
        public var badge: String?
        public var rowHeight: Double
        public init(name: String, detail: String?, color: MenuColorToken, dimmed: Bool, reservesArrow: Bool,
                    width: Double, badge: String?, rowHeight: Double) {
            self.name = name; self.detail = detail; self.color = color; self.dimmed = dimmed
            self.reservesArrow = reservesArrow; self.width = width; self.badge = badge; self.rowHeight = rowHeight
        }
    }

    public struct LatencyTest: Codable, Equatable, Sendable {
        public var testing: Bool
        public var failed: Bool
        public init(testing: Bool, failed: Bool) { self.testing = testing; self.failed = failed }
    }

    public var id: Int
    public var kind: Kind
    public var title: String
    /// Plain titles in a colour of their own (a failure line).
    public var titleColor: MenuColorToken?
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
            && (column != nil) == (other.column != nil) && (titleColor != nil) == (other.titleColor != nil)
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
