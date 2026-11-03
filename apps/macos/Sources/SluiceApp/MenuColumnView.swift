import AppKit

enum MenuModeBadge: String {
    case direct = "D", global = "G", rule = "R"
    static let size = NSSize(width: 24, height: 18)

    init(mode: String) {
        switch mode { case "direct": self = .direct; case "global": self = .global; default: self = .rule }
    }

    func draw(in rect: NSRect) {
        // The brand sapphire, softened so the white initial stays crisp in light and dark menus.
        let fill = MenuPalette.mode
        let border = MenuPalette.mode.blended(withFraction: 0.18, of: .black) ?? MenuPalette.mode
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4.5, yRadius: 4.5)
        fill.setFill(); shape.fill()
        border.setStroke(); shape.lineWidth = 0.7; shape.stroke()
        let glyph = NSAttributedString(string: rawValue, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor.white,
        ])
        glyph.draw(at: NSPoint(x: floor(rect.midX - glyph.size().width / 2), y: floor(rect.midY - glyph.size().height / 2)))
    }
}

/// Compact Surge-style latency badges. The entire value
/// remains in the trailing column, including its background and padding.
struct MenuLatencyBadge {
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    let text: String
    let milliseconds: Int?

    init?(_ text: String?) {
        guard let text else { return nil }
        self.text = text
        if text.hasSuffix(" ms"), let value = Int(text.dropLast(3)), value >= 0 { milliseconds = value }
        else if [L("超时"), L("失败"), "超时", "失败"].contains(text) { milliseconds = -1 }
        else if [L("未测试"), "未测试"].contains(text) { milliseconds = nil }
        else { return nil }
    }
    var size: NSSize { NSSize(width: ceil((text as NSString).size(withAttributes: [.font: Self.font]).width) + 12, height: 17) }
    var fill: NSColor {
        switch LatencyClassification(milliseconds: milliseconds) {
        case .untested: MenuPalette.latencyBackground
        case .good: MenuPalette.latencyGood
        case .ok: MenuPalette.latencyMedium
        case .slow, .timeout: MenuPalette.latencyPoor
        }
    }
    var ink: NSColor {
        switch LatencyClassification(milliseconds: milliseconds) {
        case .untested: MenuPalette.latencyForeground
        case .good, .ok, .slow, .timeout: .white
        }
    }
    func draw(in rect: NSRect) {
        fill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
        let value = NSAttributedString(string: text, attributes: [.font: Self.font, .foregroundColor: ink])
        value.draw(at: NSPoint(x: floor(rect.midX - value.size().width / 2), y: floor(rect.midY - value.size().height / 2)))
    }
}

/// NSMenu supplies tracking, keyboard navigation and the submenu relationship.
/// This view owns the complete row so a separate native title/arrow gutter
/// cannot be added after the trailing value.
@MainActor final class MenuColumnView: NSView {
    nonisolated static let rowHeight: CGFloat = 24
    nonisolated static let policyRowHeight: CGFloat = 26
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
    private let selectionBackground = MenuSelectionMaterial()
    private let foreground = MenuRowForeground()
    private let font = NSFont.menuFont(ofSize: 0)
    private var detailFont: NSFont { .monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular) }

    init(item: NSMenuItem, name: String, detail: String?, color: NSColor, dimmed: Bool, reservesArrow: Bool, width: CGFloat, badge: MenuModeBadge? = nil, rowHeight: CGFloat = MenuColumnView.rowHeight) {
        self.item = item; self.name = L(name); self.detail = detail.map(L); detailColor = color
        self.dimmed = dimmed; self.reservesArrow = reservesArrow
        self.badge = badge
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: rowHeight))
        autoresizingMask = [.width]
        selectionBackground.material = .selection
        selectionBackground.blendingMode = .withinWindow
        selectionBackground.state = .active
        selectionBackground.isEmphasized = true
        selectionBackground.isHidden = true
        selectionBackground.wantsLayer = true
        selectionBackground.layer?.cornerRadius = 6
        selectionBackground.layer?.masksToBounds = true
        addSubview(selectionBackground)
        foreground.owner = self
        foreground.autoresizingMask = [.width, .height]
        foreground.frame = bounds
        addSubview(foreground)
        setAccessibilityElement(false) // The owning NSMenuItem exposes the label and action.
    }
    required init?(coder: NSCoder) { nil }

    func update(name: String, detail: String?, color: NSColor, dimmed: Bool, reservesArrow: Bool, width: CGFloat, badge: MenuModeBadge? = nil, rowHeight: CGFloat = MenuColumnView.rowHeight) {
        self.name = L(name); self.detail = detail.map(L); detailColor = color
        self.dimmed = dimmed; self.reservesArrow = reservesArrow
        self.badge = badge
        setFrameSize(NSSize(width: width, height: rowHeight)); needsDisplay = true
    }

    static func trailingInset(reservesArrow: Bool) -> CGFloat { reservesArrow ? 28 : 12 }
    static func imageInset(_ item: NSMenuItem) -> CGFloat { item.image.map { $0.size.width + 6 } ?? 0 }
    static func requiredWidth(item: NSMenuItem, name: String, detail: String?, reservesArrow: Bool, badge: MenuModeBadge? = nil) -> CGFloat {
        let font = NSFont.menuFont(ofSize: 0)
        let detailFont = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular)
        let name = L(name), detail = detail.map(L)
        let nameWidth = (name as NSString).size(withAttributes: [.font: font]).width
        var detailWidth = detail.map { ($0 as NSString).size(withAttributes: [.font: detailFont]).width } ?? 0
        if MenuLatencyBadge(detail) != nil || detail == L("测试中…") || detail == "测试中…" {
            let testingWidth = (L("测试中…") as NSString).size(withAttributes: [.font: detailFont]).width
            detailWidth = max(detailWidth, MenuLatencyBadge("99999 ms")!.size.width, testingWidth)
        } else if let detail, detail.hasSuffix("B/s") {
            detailWidth = max(detailWidth, ("999 KB/s" as NSString).size(withAttributes: [.font: detailFont]).width)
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
        let height = badge == nil ? MenuLatencyBadge(detail)?.size.height ?? 16 : MenuModeBadge.size.height
        let measuredWidth = badge == nil ? MenuLatencyBadge(detail)?.size.width ?? width : width
        return NSRect(x: max(left, right - measuredWidth), y: bounds.midY - height / 2, width: max(0, min(measuredWidth, right - left)), height: height)
    }
    var nameRect: NSRect {
        let left = bounds.minX + Self.leadingInset + (item.map(Self.imageInset) ?? 0)
        let right = detail == nil && badge == nil ? bounds.maxX - Self.trailingInset(reservesArrow: reservesArrow) : detailRect.minX - Self.columnGap
        return NSRect(x: left, y: bounds.midY - 8, width: max(0, right - left), height: 16)
    }

    override func layout() {
        super.layout()
        selectionBackground.frame = bounds.insetBy(dx: 5, dy: 0)
        foreground.frame = bounds
    }

    override func draw(_ dirtyRect: NSRect) {
        // Let AppKit compose the menu's vibrant selection over its native menu
        // material, matching system menus in both light and dark appearances.
        selectionBackground.isHidden = !(item?.isHighlighted == true && item?.isEnabled == true)
        foreground.needsDisplay = true
    }

    fileprivate func drawContents() {
        guard let item else { return }
        let selected = item.isHighlighted && item.isEnabled
        let ink: NSColor = selected ? .selectedMenuItemTextColor : item.isEnabled && !dimmed ? .labelColor : .secondaryLabelColor
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingMiddle
        (name as NSString).draw(in: nameRect, withAttributes: [.font: font, .foregroundColor: ink, .paragraphStyle: paragraph])
        if let badge {
            badge.draw(in: detailRect)
        } else if let latency = MenuLatencyBadge(detail) {
            latency.draw(in: detailRect)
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

/// Decorative subviews must leave NSMenu in charge of pointer tracking/actions.
final class MenuSelectionMaterial: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
private final class MenuRowForeground: NSView {
    weak var owner: MenuColumnView?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { owner?.drawContents() }
}
