import AppKit

enum MenuModeBadge: String {
    case direct = "D", global = "G", rule = "R"
    static let size = NSSize(width: 28, height: 20)

    init(mode: String) {
        switch mode { case "direct": self = .direct; case "global": self = .global; default: self = .rule }
    }

    func draw(in rect: NSRect) {
        // The brand sapphire, softened so the white initial stays crisp in light and dark menus.
        let fill = MenuPalette.proxy
        let border = MenuPalette.proxy.blended(withFraction: 0.18, of: .black) ?? MenuPalette.proxy
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        fill.setFill(); shape.fill()
        border.setStroke(); shape.lineWidth = 0.7; shape.stroke()
        let glyph = NSAttributedString(string: rawValue, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .bold), .foregroundColor: NSColor.white,
        ])
        glyph.draw(at: NSPoint(x: floor(rect.midX - glyph.size().width / 2), y: floor(rect.midY - glyph.size().height / 2)))
    }
}

/// NSMenu supplies tracking, keyboard navigation and the submenu relationship.
/// This view owns the complete row so a separate native title/arrow gutter
/// cannot be added after the trailing value.
@MainActor final class MenuColumnView: NSView {
    static let rowHeight: CGFloat = 24
    static let leadingInset: CGFloat = 24
    static let columnGap: CGFloat = 24
    static let arrowGap: CGFloat = 9
    private(set) weak var item: NSMenuItem?
    private(set) var name: String
    private(set) var detail: String?
    private(set) var detailColor: NSColor
    private(set) var reservesArrow: Bool
    private(set) var badge: MenuModeBadge?
    private var dimmed: Bool
    private let font = NSFont.menuFont(ofSize: 0)
    private var detailFont: NSFont { .monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular) }

    init(item: NSMenuItem, name: String, detail: String?, color: NSColor, dimmed: Bool, reservesArrow: Bool, width: CGFloat, badge: MenuModeBadge? = nil) {
        self.item = item; self.name = L(name); self.detail = detail.map(L); detailColor = color
        self.dimmed = dimmed; self.reservesArrow = reservesArrow
        self.badge = badge
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.rowHeight))
        autoresizingMask = [.width]
        setAccessibilityElement(false) // The owning NSMenuItem exposes the label and action.
    }
    required init?(coder: NSCoder) { nil }

    func update(name: String, detail: String?, color: NSColor, dimmed: Bool, reservesArrow: Bool, width: CGFloat, badge: MenuModeBadge? = nil) {
        self.name = L(name); self.detail = detail.map(L); detailColor = color
        self.dimmed = dimmed; self.reservesArrow = reservesArrow
        self.badge = badge
        setFrameSize(NSSize(width: width, height: Self.rowHeight)); needsDisplay = true
    }

    static func trailingInset(reservesArrow: Bool) -> CGFloat { reservesArrow ? 28 : 12 }
    static func imageInset(_ item: NSMenuItem) -> CGFloat { item.image.map { $0.size.width + 6 } ?? 0 }
    static func requiredWidth(item: NSMenuItem, name: String, detail: String?, reservesArrow: Bool, badge: MenuModeBadge? = nil) -> CGFloat {
        let font = NSFont.menuFont(ofSize: 0)
        let detailFont = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular)
        let name = L(name), detail = detail.map(L)
        let nameWidth = (name as NSString).size(withAttributes: [.font: font]).width
        var detailWidth = detail.map { ($0 as NSString).size(withAttributes: [.font: detailFont]).width } ?? 0
        if let detail, detail == "未测试" || detail == "超时" || detail == "失败" || detail.hasSuffix(" ms") {
            detailWidth = max(detailWidth, ("99999 ms" as NSString).size(withAttributes: [.font: detailFont]).width)
        }
        if badge != nil { detailWidth = MenuModeBadge.size.width }
        return ceil(leadingInset + imageInset(item) + nameWidth + (detail == nil && badge == nil ? 0 : columnGap + detailWidth) + trailingInset(reservesArrow: reservesArrow))
    }

    var arrowRect: NSRect {
        NSRect(x: bounds.maxX - 19, y: bounds.midY - 4, width: 4, height: 8)
    }
    var detailRect: NSRect {
        let width = badge == nil ? detail.map { ($0 as NSString).size(withAttributes: [.font: detailFont]).width } ?? 0 : MenuModeBadge.size.width
        let right = bounds.maxX - Self.trailingInset(reservesArrow: reservesArrow)
        let left = bounds.minX + Self.leadingInset + (item.map(Self.imageInset) ?? 0)
        let height = badge == nil ? 16 : MenuModeBadge.size.height
        return NSRect(x: max(left, right - width), y: bounds.midY - height / 2, width: max(0, min(width, right - left)), height: height)
    }
    var nameRect: NSRect {
        let left = bounds.minX + Self.leadingInset + (item.map(Self.imageInset) ?? 0)
        let right = detail == nil && badge == nil ? bounds.maxX - Self.trailingInset(reservesArrow: reservesArrow) : detailRect.minX - Self.columnGap
        return NSRect(x: left, y: bounds.midY - 8, width: max(0, right - left), height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        let selected = item.isHighlighted && item.isEnabled
        if selected {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        let ink: NSColor = selected ? .selectedMenuItemTextColor : item.isEnabled && !dimmed ? .labelColor : .secondaryLabelColor
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingMiddle
        (name as NSString).draw(in: nameRect, withAttributes: [.font: font, .foregroundColor: ink, .paragraphStyle: paragraph])
        if let badge {
            badge.draw(in: detailRect)
        } else if let detail {
            let color: NSColor = selected ? .selectedMenuItemTextColor : item.isEnabled ? detailColor : .tertiaryLabelColor
            let aligned = paragraph.mutableCopy() as! NSMutableParagraphStyle; aligned.alignment = .right
            (detail as NSString).draw(in: detailRect, withAttributes: [.font: detailFont, .foregroundColor: color, .paragraphStyle: aligned])
        }
        if let image = item.image {
            image.draw(in: NSRect(x: bounds.minX + Self.leadingInset, y: bounds.midY - image.size.height / 2,
                                 width: image.size.width, height: image.size.height), from: .zero, operation: .sourceOver,
                       fraction: item.isEnabled ? 1 : 0.5, respectFlipped: true, hints: nil)
        }
        if item.state != .off {
            let check = NSBezierPath()
            check.move(to: NSPoint(x: bounds.minX + 8, y: bounds.midY))
            check.line(to: NSPoint(x: bounds.minX + 11, y: bounds.midY - 3))
            check.line(to: NSPoint(x: bounds.minX + 17, y: bounds.midY + 4))
            check.lineWidth = 1.6; ink.setStroke(); check.stroke()
        }
        if item.submenu != nil {
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: arrowRect.minX, y: arrowRect.minY))
            arrow.line(to: NSPoint(x: arrowRect.maxX, y: arrowRect.midY))
            arrow.line(to: NSPoint(x: arrowRect.minX, y: arrowRect.maxY))
            arrow.lineWidth = 1.6; ink.setStroke(); arrow.stroke()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        activate()
    }
    func activate() {
        guard let item, item.isEnabled, item.submenu == nil, let menu = item.menu else { return }
        let index = menu.index(of: item)
        guard index >= 0 else { return }
        menu.cancelTrackingWithoutAnimation()
        menu.performActionForItem(at: index)
    }
}
