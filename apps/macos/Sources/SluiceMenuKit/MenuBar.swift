import AppKit
import SwiftUI

public enum MenuBarDisplayMode: String, CaseIterable, Identifiable {
    case iconAndSpeed, iconOnly, speedOnly

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .iconAndSpeed: "显示图标和实时速度"
        case .iconOnly: "仅显示图标"
        case .speedOnly: "仅显示实时速度"
        }
    }
    public var showsIcon: Bool { self != .speedOnly }
    public var showsSpeed: Bool { self != .iconOnly }
}

public func menuBarSpeed(_ bytesPerSecond: Double) -> String {
    var formatter = RateUnitFormatter.menuBar
    return formatter.format(bytesPerSecond).text
}

/// Value-independent geometry. Measure the actual drawing font once, reserving
/// every supported unit, including the widest five-column number.
/// The badge always has room, so toggling it cannot move neighbouring items.
public struct MenuBarLayout {
    public let font: NSFont
    public let mode: MenuBarDisplayMode
    public let speedWidth: CGFloat
    public let speedX: CGFloat
    public let imageSize: NSSize
    public let statusItemLength: CGFloat

    /// The two-line rate's font, for the app's own item and the helper alike. Semibold:
    /// two 9 pt lines in regular weight read hair-thin beside the menu bar's other items
    /// (user, 12-15); the numbers stay monospaced so the width never moves.
    public static func speedFont(size: Double) -> NSFont {
        .monospacedDigitSystemFont(ofSize: size.isFinite && size > 0 ? size : 9, weight: .semibold)
    }

    public init(mode: MenuBarDisplayMode, font: NSFont) {
        self.mode = mode
        self.font = font
        speedWidth = ceil(["KB", "MB", "GB", "TB"].map { unit in "999 \(unit)/s" }.map {
            ($0 as NSString).size(withAttributes: [.font: font]).width
        }.max() ?? 0)
        speedX = mode.showsIcon ? 23 : 0
        let width = mode.showsSpeed ? speedX + speedWidth : 23
        imageSize = NSSize(width: width, height: 22)
        // NSStatusBarButton's image has six points of horizontal inset per side.
        statusItemLength = width + 12
    }
}

/// Pure width computation: rates, connection state, and badge text are deliberately
/// absent from the inputs. The controller caches this layout between setting changes.
public func menuBarStatusItemWidth(mode: MenuBarDisplayMode, font: NSFont) -> CGFloat {
    MenuBarLayout(mode: mode, font: font).statusItemLength
}

/// Sluice's mark for the menu bar: a trunk, a small gap, then two branches from one point,
/// with the proportions of the app icon (Icon/make-icon.swift, small variant).
public struct SluiceMark: Shape {
    public init() {}

    public func path(in rect: CGRect) -> Path {
        // App-icon units: line width, gap, trunk length and branch reach.
        let line: CGFloat = 70, gap: CGFloat = 32, trunk: CGFloat = 170
        let reach = CGSize(width: 176, height: 152)
        let extent = CGSize(width: trunk + line + gap + reach.width + line, height: reach.height * 2 + line)
        let scale = min(rect.width / extent.width, rect.height / extent.height)
        let origin = CGPoint(x: rect.midX - extent.width * scale / 2 + line * scale / 2, y: rect.midY)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }
        let split = trunk + line + gap
        var strokes = Path()
        strokes.move(to: p(0, 0)); strokes.addLine(to: p(trunk, 0))
        strokes.move(to: p(split, 0)); strokes.addLine(to: p(split + reach.width, -reach.height))
        strokes.move(to: p(split, 0)); strokes.addLine(to: p(split + reach.width, reach.height))
        return strokes.strokedPath(StrokeStyle(lineWidth: line * scale, lineCap: .round, lineJoin: .round))
    }
}

/// The status item: Sluice's -< mark as a bare monochrome glyph in the menu bar's ink (white
/// on dark menu bars, black on light), like other status icons. The outbound mode is a small
/// badge at the lower right, clear of the glyph. Dimmed when not proxying.
public enum MenuBarIcon {
    public static func draw(mode: String, dimmed: Bool, failed: Bool, dark: Bool, ink: NSColor, in rect: NSRect, context: CGContext) {
        let badged = !mode.isEmpty || failed
        // The bare -< glyph in the menu bar's ink, no tile behind it.
        let markRect = badged ? NSRect(x: rect.minX, y: rect.minY + 7, width: 15.5, height: 13)
                              : NSRect(x: rect.minX + 0.5, y: rect.minY + 4, width: 17, height: 14)
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        ink.setFill()
        context.addPath(SluiceMark().path(in: markRect).cgPath)
        context.fillPath()
        if badged {
            // A small solid badge under the lower branch, cut free of the glyph by a thin gap.
            // A small rounded-square tile, like the app icon's, with the letter cut out.
            let size: CGFloat = 9
            let badge = NSRect(x: markRect.maxX - 2.8, y: rect.minY + 1.2, width: size, height: size)
            func tile(_ r: NSRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil) }
            context.setBlendMode(.clear)
            context.addPath(tile(badge.insetBy(dx: -1.2, dy: -1.2), 3.2)); context.fillPath()
            context.setBlendMode(.normal)
            ink.setFill()
            context.addPath(tile(badge, 2.4)); context.fillPath()
            context.setBlendMode(.clear)
            let text = NSAttributedString(string: failed ? "!" : mode, attributes: [
                .font: NSFont.systemFont(ofSize: 6.8, weight: .heavy), .foregroundColor: NSColor.black,
            ])
            let t = text.size()
            text.draw(at: NSPoint(x: badge.midX - t.width / 2, y: badge.midY - t.height / 2 + 0.25))
        }
        context.setBlendMode(.normal)
        context.endTransparencyLayer()
        context.restoreGState()
    }
}


/// Two rows drawn inside a cached rectangle; changing either rate only changes ink.
public enum MenuBarLabel {
    /// Drawing order is top to bottom: upload, then download.
    public static func speedRows(mode: MenuBarDisplayMode, upload: String, download: String) -> [String] {
        mode.showsSpeed ? [upload, download] : []
    }

    public static func image(layout: MenuBarLayout, upload: String, download: String,
                      modeMark: String, showsMode: Bool, dark: Bool, ink: NSColor, failed: Bool = false) -> NSImage {
        return NSImage(size: layout.imageSize, flipped: false) { _ in
            if layout.mode.showsIcon, let context = NSGraphicsContext.current?.cgContext {
                MenuBarIcon.draw(mode: showsMode ? modeMark : "", dimmed: ink.alphaComponent < 1, failed: failed,
                                 dark: dark, ink: ink, in: NSRect(x: 0, y: 0, width: 20, height: 22), context: context)
            }
            if layout.mode.showsSpeed {
                let aligned = NSMutableParagraphStyle()
                aligned.alignment = .right
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: layout.font,
                    // The readings at full ink: “停用时变灰” marks the icon only. Dimmed to 55%
                    // with it, two 9 pt lines read faint and thin (user, 12-15).
                    .foregroundColor: ink.withAlphaComponent(1),
                    .paragraphStyle: aligned,
                ]
                for (index, row) in speedRows(mode: layout.mode, upload: upload, download: download).enumerated() {
                    (row as NSString).draw(in: NSRect(x: layout.speedX, y: CGFloat(11 - index * 11),
                                                     width: layout.speedWidth, height: 11), withAttributes: attributes)
                }
            }
            return true
        }
    }
}

/// Own the NSStatusItem so AppKit never derives its length from changing content.
public struct MenuBarImageKey: Equatable {
    public let mode: MenuBarDisplayMode
    public let font: NSFont
    public let upload: String
    public let download: String
    public let modeMark: String
    public let showsMode: Bool
    public let dark: Bool
    public let ink: NSColor
    public var failed = false

    public init(mode: MenuBarDisplayMode, font: NSFont, upload: String, download: String,
                modeMark: String, showsMode: Bool, dark: Bool, ink: NSColor, failed: Bool = false) {
        self.mode = mode; self.font = font; self.upload = upload; self.download = download
        self.modeMark = modeMark; self.showsMode = showsMode; self.dark = dark; self.ink = ink; self.failed = failed
    }
}

public struct MenuBarImageCache {
    private var lastKey: MenuBarImageKey?

    public init() {}

    public mutating func image(for key: MenuBarImageKey, render: () -> NSImage) -> NSImage? {
        guard key != lastKey else { return nil }
        // Commit before assigning button.image, which can trigger appearance KVO.
        lastKey = key
        return render()
    }
}

/// The value at a row's right edge. `text` and `newItems` are the system
/// badge, uncoloured; `latency` is a node's reading on a soft verdict tint (`MenuLatencyBadge`,
/// 2026-12-09), set in the row's title at a right tab stop so the row stays the system's own.
public enum MenuRowBadge: Codable, Equatable, Sendable {
    case text(String)
    case newItems(Int)
    /// The reading as written ("120 ms", "失败", "—", "正在测试…") and the milliseconds it is
    /// coloured by (nil: no reading, or a test running).
    case latency(String, Int?)

    @MainActor var badge: NSMenuItemBadge? {
        switch self {
        case .text(let text): NSMenuItemBadge(string: text)
        case .newItems(let count): .newItems(count: count)
        case .latency: nil
        }
    }
}

/// A row of the status menu as the system draws it, with the few things the app adds kept as
/// values (a symbol by name, a badge, whether its image always shows) so the menu bar helper
/// rebuilds the same row from them and AppKit draws both alike: a symbol travels by name, as
/// macOS 27 hides symbol images in menus but keeps a bitmap copy.
@MainActor
public class MenuRowItem: NSMenuItem {
    public private(set) var name: String

    public override init(title: String, action: Selector?, keyEquivalent: String) {
        name = title
        super.init(title: title, action: action, keyEquivalent: keyEquivalent)
    }
    public required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func rename(_ name: String) {
        self.name = name
        title = name
    }

    public var symbolName: String? {
        didSet { image = symbolName.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) } }
    }

    /// Where a latency badge ends, measured from the title's start (`MenuLatencyBadge.title`):
    /// the narrowest column.
    public nonisolated static let latencyRightEdge: CGFloat = 212
    /// The widest: past it a name is cut in the middle (the menu stays a menu, not a table).
    public nonisolated static let latencyRightEdgeLimit: CGFloat = 440

    /// The badge column for one submenu: its longest name whole, then the widest badge, between
    /// 212 and 440 pt. At a fixed 212 pt “日本 东京 IPLC 专线 03 x1.5” was cut to “日本 东京…3 x1.5”
    /// with room to spare beside the menu (user, 12-15: “节点名称会被压缩”).
    public static func latencyRightEdge(fitting names: some Sequence<String>) -> CGFloat {
        let font = NSFont.menuFont(ofSize: 0)
        let widest = names.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let edge = (widest + MenuLatencyBadge.widestBadge + 12 + 2).rounded(.up)
        return min(latencyRightEdgeLimit, max(latencyRightEdge, edge))
    }

    /// This row's badge column (`latencyRightEdge(fitting:)` of its submenu); set before `rowBadge`.
    public var latencyEdge: CGFloat = MenuRowItem.latencyRightEdge

    public var rowBadge: MenuRowBadge? {
        didSet {
            guard rowBadge != oldValue else { return }
            badge = rowBadge?.badge
            if case .latency(let text, let milliseconds)? = rowBadge {
                attributedTitle = MenuLatencyBadge.title(name, text: text, milliseconds: milliseconds, rightEdge: latencyEdge)
                setAccessibilityLabel(name + MenuKitText.listSeparator + MenuLatencyBadge.spoken(text, milliseconds: milliseconds))
                // A name cut to fit keeps its full form in the hover help.
                toolTip = MenuLatencyBadge.fittedName(name, rightEdge: latencyEdge).cut ? name : nil
            } else if oldValue.map({ if case .latency = $0 { true } else { false } }) == true {
                attributedTitle = nil
                setAccessibilityLabel(nil)
            }
            // An open submenu keeps each badge at the width it opened with and clips a longer one
            // ("—" to "正在测试…"); neither `itemChanged` nor a title change lays it out again.
            // Hiding and showing the row does, and keeps its highlight (VM, macOS 27).
            if menu != nil, !isHidden { isHidden = true; isHidden = false }
        }
    }

    /// An image that carries the row's meaning (an app's icon), shown even where macOS 27 hides
    /// menu images by default.
    public var showsImageAlways = false {
        // The property is in the macOS 27 SDK only (Swift 6.4 and later); an older Xcode, as on
        // the CI image, builds without it, and macOS 26 never hides menu images anyway.
        didSet {
            #if compiler(>=6.4)
            if #available(macOS 27, *) { preferredImageVisibility = showsImageAlways ? .visible : .automatic }
            #endif
        }
    }
}

@MainActor
public final class MenuBarAction: MenuRowItem {
    private let handler: () -> Void
    public var menuTitle: String { name }

    /// A system menu item: AppKit draws the title, the check mark and the shortcut in its own
    /// key-equivalent column (the shortcut comes from the app's one command list).
    public init(title: String, keyEquivalent: String = "", modifiers: NSEvent.ModifierFlags = [.command], action: @escaping () -> Void) {
        handler = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: keyEquivalent)
        keyEquivalentModifierMask = keyEquivalent.isEmpty ? [] : modifiers
        target = self
    }

    public required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() { handler() }
    /// Runs the item's action, as choosing it in the menu does.
    public func run() { handler() }
}

/// Neutral policy values and latency badges; the outbound-mode badge keeps its
/// accent. Semantic warning/failure colours adapt to the menu's appearance.
public enum MenuPalette {
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { a in
            let v = a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        }
    }
    public static let mode = dynamic(0x5A86DE, 0x8CB2F8)
    /// Policy values: secondary text, dark enough to read on the menu's vibrancy (a light
    /// grey such as #969AA2 washes out against the blurred desktop behind it).
    public static let proxy = dynamic(0x5C6068, 0xC9CDD4)
    public static let direct = proxy
    public static let latencyBackground = dynamic(0xD7D9DD, 0x666B73)
    public static let latencyForeground = dynamic(0x50545C, 0xF3F4F6)
    // Badge size and spacing, measured for two-digit and three-digit values (287 ms / 303 ms).
    // Keep these opaque badge fills stable across menu appearances.
    public static let latencyGood = dynamic(0x5DD600, 0x5DD600)
    public static let latencyMedium = dynamic(0xFFA100, 0xFFA100)
    public static let latencyPoor = dynamic(0xED5954, 0xD74F4B)
    public static let reject = dynamic(0xC62828, 0xF0453D)
    /// Warnings in the menu read as red too: a small orange on menu vibrancy looks brown.
    public static let attention = reject
    /// Untested latency and shortcuts: the system's secondary label colour; tertiary is too
    /// faint to read on the menu.
    public static let faint = NSColor.secondaryLabelColor

}
