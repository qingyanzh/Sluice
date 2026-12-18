import AppKit

/// Where AppKit lays out the standard rows of an open menu, read from those rows: AppKit has no
/// public interface for a menu's title inset, row height or arrow position (macOS 27 SDK), and
/// they change with the menu's contents (a check-mark column moves titles from 14 to 28 pt).
/// Our rows read them so they line up with the system's.
public struct MenuSystemRowMetrics: Equatable {
    /// The left edge of a system title field, in window coordinates. A row of ours draws its
    /// title in the same kind of field at the same edge, so the field's text padding matches.
    public var titleX: CGFloat
    public var rowHeight: CGFloat
    /// The submenu arrow's image box, in window coordinates; nil when no system row has one.
    public var arrow: NSRect?
    /// The left edge of the field the system draws the arrow in. A badge's text ends there on a
    /// row with a submenu (its pill reaches past it): the edge where a value's text ends.
    public var arrowFieldX: CGFloat?
    public var arrowImage: NSImage?
    /// Where the text of a system shortcut ends (the key's character, "⌘R"): the right edge of
    /// the rows without an arrow, which a lone system badge also reaches. Nil without shortcuts.
    public var shortcutMaxX: CGFloat?

    public static func == (a: Self, b: Self) -> Bool {
        a.titleX == b.titleX && a.rowHeight == b.rowHeight && a.arrow == b.arrow && a.arrowFieldX == b.arrowFieldX
            && a.shortcutMaxX == b.shortcutMaxX
    }

    /// The gap between a field's edge and the end of its text, as the field's cell lays it out:
    /// the cell's own size for its text less the text's width, split over the two sides. (A menu
    /// shortcut's field leaves more than a plain label's 2 pt: its text ends about 3.5 pt further
    /// left, VM.) At least 2 pt.
    @MainActor public static func trailingPadding(_ field: NSTextField) -> CGFloat {
        guard let cell = field.cell else { return 2 }
        let text = field.attributedStringValue.size().width
        return max(2, (cell.cellSize(forBounds: field.bounds).width - text) / 2)
    }

    /// Reads the menu window's system rows, skipping `ours` (rows drawn by the app).
    @MainActor public static func read(in window: NSWindow, skipping ours: (NSView) -> Bool) -> Self? {
        guard let root = window.contentView?.superview ?? window.contentView else { return nil }
        var titles: [NSTextField] = []
        var arrows: [(NSTextField, NSImage)] = []
        var shortcuts: [NSTextField] = []
        func walk(_ view: NSView) {
            if ours(view) || view is NSBox { return }   // our rows; a system badge's pill
            if let field = view as? NSTextField, !field.isHidden, !field.stringValue.isEmpty, let row = field.superview {
                let fields = row.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
                let attachment = field.attributedStringValue.length == 1
                    ? field.attributedStringValue.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment : nil
                if let image = attachment?.image, field.frame.maxX >= (fields.map(\.frame.maxX).max() ?? 0) {
                    // A single image as the rightmost field of its row: the submenu arrow. (A
                    // shortcut ends in its key's character, which is text.)
                    arrows.append((field, image))
                } else if field.frame.minX <= (fields.map(\.frame.minX).min() ?? .infinity), attachment == nil {
                    titles.append(field)   // the row's leftmost text: its title
                } else if attachment == nil, field.alignment == .right, field.frame.maxX >= (fields.map(\.frame.maxX).max() ?? 0) {
                    shortcuts.append(field)   // right-aligned text at the row's right: a shortcut's key
                }
            }
            for child in view.subviews { walk(child) }
        }
        walk(root)
        guard let title = titles.first, let row = title.superview else { return nil }
        var metrics = Self(titleX: title.convert(title.bounds, to: nil).minX, rowHeight: row.frame.height, arrow: nil, arrowFieldX: nil,
                           arrowImage: nil, shortcutMaxX: nil)
        if let (field, image) = arrows.first {
            // The field draws its image right-aligned, inside the text padding every field keeps
            // (the gap between a field's edge and its text: measured here as the difference
            // between the field and its cell's own drawing, at least the label's default 2 pt).
            let frame = field.convert(field.bounds, to: nil)
            let padding = trailingPadding(field)
            let size = field.attributedStringValue.size()
            metrics.arrow = NSRect(x: frame.maxX - padding - size.width, y: frame.midY - image.size.height / 2,
                                   width: size.width, height: image.size.height)
            metrics.arrowFieldX = frame.minX
            metrics.arrowImage = image
        }
        if let key = shortcuts.max(by: { $0.convert($0.bounds, to: nil).maxX < $1.convert($1.bounds, to: nil).maxX }) {
            metrics.shortcutMaxX = key.convert(key.bounds, to: nil).maxX - trailingPadding(key)
        }
        return metrics
    }
}

/// A row with a value at the right: the one kind of row the system cannot draw, since its badge is
/// for quantities and a tab stop cannot reach the right edge. Everything it lines up with is
/// read from the menu's system rows (`MenuSystemRowMetrics`): the title's left edge and the row
/// height; the value ends where a system badge would (at the arrow's image box) and the arrow is
/// the system's own image in the system's place.
///
/// When to read: AppKit lays out the whole menu window before it draws
/// any of it, so `viewWillDraw` sees the system rows where this frame shows them and the row is
/// placed before its first frame. Until it has read them the row draws no text: text drawn at a
/// guessed edge and moved once the system rows were read was the menu's left-right jump (a
/// remembered edge from the last opening was wrong whenever a check-mark column came or went).
/// Without system rows to read it falls back to the old fixed values after a moment and says so
/// once in the log.
@MainActor public final class MenuColumnView: NSView {
    public nonisolated static let rowHeight: CGFloat = 24
    public static let leadingInset: CGFloat = 24
    public static let columnGap: CGFloat = 24
    public private(set) weak var item: NSMenuItem?
    public private(set) var name: String
    public private(set) var detail: String?
    public private(set) var detailColor: NSColor
    /// A latency badge as the value (网络质量), drawn as the node rows draw theirs, at the value
    /// column's right edge (VM 12-12: through the title's tab stop it sat mid-row).
    public private(set) var latency: (text: String, milliseconds: Int?)?
    public private(set) var metrics: MenuSystemRowMetrics?
    private let selectionBackground = MenuSelectionMaterial()
    private let titleLabel = MenuRowLabel(labelWithString: "")
    private let foreground = MenuRowForeground()
    private let font = NSFont.menuFont(ofSize: 0)
    private var retryTimer: Timer?
    private var tries = 0
    /// No system rows to read for a while: draw at the fixed fallback values.
    private var fellBack = false
    /// Whether the row knows where to draw: read from the system rows, or fallen back.
    public var placed: Bool { metrics != nil || fellBack }
    nonisolated(unsafe) private static var reportedUnmeasured = false

    public init(item: NSMenuItem, name: String, detail: String?, color: NSColor) {
        self.item = item; self.name = MenuKitText.translate(name); self.detail = detail.map(MenuKitText.translate); detailColor = color
        super.init(frame: NSRect(x: 0, y: 0, width: Self.requiredWidth(name: self.name, detail: self.detail, arrow: item.submenu != nil), height: Self.rowHeight))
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
        titleLabel.font = font
        titleLabel.lineBreakMode = .byTruncatingMiddle
        addSubview(titleLabel)
        foreground.owner = self
        foreground.autoresizingMask = [.width, .height]
        foreground.frame = bounds
        addSubview(foreground)
        setAccessibilityElement(false) // The owning NSMenuItem exposes the label and action.
        item.setAccessibilityLabel([self.name, self.detail].compactMap { $0 }.joined(separator: "，"))
        updateTitle()
    }
    public required init?(coder: NSCoder) { nil }

    /// A row whose value is a latency badge.
    public convenience init(item: NSMenuItem, name: String, latencyText: String, milliseconds: Int?) {
        self.init(item: item, name: name, detail: nil, color: .secondaryLabelColor)
        update(latencyText: latencyText, milliseconds: milliseconds)
    }
    /// A row whose value is the badge a node row would show (`MenuRowBadge.latency`).
    public convenience init(item: NSMenuItem, name: String, latency badge: MenuRowBadge) {
        self.init(item: item, name: name, detail: nil, color: .secondaryLabelColor)
        update(latency: badge)
    }

    /// A new badge for an open menu.
    public func update(latencyText: String, milliseconds: Int?) {
        let text = MenuKitText.translate(latencyText)
        latency = (text, milliseconds)
        item?.setAccessibilityLabel(name + MenuKitText.listSeparator + MenuLatencyBadge.spoken(text, milliseconds: milliseconds))
        needsLayout = true
        foreground.needsDisplay = true
    }
    public func update(latency badge: MenuRowBadge) {
        if case .latency(let text, let ms) = badge { update(latencyText: text, milliseconds: ms) }
    }

    /// New values for an open menu: the row keeps its place and size.
    public func update(name: String, detail: String?, color: NSColor) {
        self.name = MenuKitText.translate(name); self.detail = detail.map(MenuKitText.translate); detailColor = color
        item?.setAccessibilityLabel([self.name, self.detail].compactMap { $0 }.joined(separator: "，"))
        updateTitle()
        needsLayout = true
        foreground.needsDisplay = true
    }

    /// Wide enough for the name, a column gap and the value before the menu has opened; the
    /// menu takes the widest row, and the value is placed from the system rows once it shows.
    public static func requiredWidth(name: String, detail: String?, arrow: Bool) -> CGFloat {
        let font = NSFont.menuFont(ofSize: 0)
        let nameWidth = (name as NSString).size(withAttributes: [.font: font]).width
        let detailWidth = detail.map { ($0 as NSString).size(withAttributes: [.font: font]).width } ?? 0
        return ceil(leadingInset + 4 + nameWidth + (detail == nil ? 0 : columnGap + detailWidth) + (arrow ? 28 : 16))
    }

    // MARK: Reading the system rows

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        retryTimer?.invalidate(); retryTimer = nil
        // A new opening: read this window's rows afresh, never an edge from another layout.
        metrics = nil; fellBack = false; tries = 0
        titleLabel.isHidden = true
    }

    /// Before each frame, after AppKit has laid out the menu window: read the system rows and
    /// place this row's parts for the frame about to be drawn.
    public override func viewWillDraw() {
        measure()
        super.viewWillDraw()
    }

    /// Reads the system rows; when they are not there yet, tries again shortly and draws nothing
    /// meanwhile, falling back to fixed values after about a second.
    public func measure() {
        guard let window else { return }
        if let read = MenuSystemRowMetrics.read(in: window, skipping: { $0 is MenuColumnView || $0 is MenuLatencyTestView }) {
            retryTimer?.invalidate(); retryTimer = nil
            if read != metrics { apply(read) }
            return
        }
        guard !placed, retryTimer == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            // The main-actor part only says whether to stop; the timer stays on this side.
            let done = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.window != nil, !self.placed else { return true }
                self.tries += 1
                self.measure()
                if !self.placed, self.tries >= 20 { self.fallBack(); return true }
                return false
            }
            if done { timer.invalidate() }
        }
        retryTimer = timer
        // The common modes include event tracking, so the timer also fires while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func fallBack() {
        retryTimer = nil
        fellBack = true
        if !Self.reportedUnmeasured {
            Self.reportedUnmeasured = true
            NSLog("Sluice: menu value rows fell back to fixed insets: no system row found in the menu window")
        }
        place()
    }

    private func apply(_ read: MenuSystemRowMetrics) {
        metrics = read
        if abs(frame.height - read.rowHeight) > 0.5 { setFrameSize(NSSize(width: frame.width, height: read.rowHeight)) }
        place()
    }

    /// Puts the parts where the frame about to be drawn needs them (no later layout pass).
    private func place() {
        selectionBackground.frame = bounds.insetBy(dx: 5, dy: 0)
        foreground.frame = bounds
        titleLabel.frame = nameRect
        titleLabel.isHidden = !placed
        foreground.needsDisplay = true
    }

    // MARK: Geometry (in this view)

    private var windowX: CGFloat { convert(bounds, to: nil).minX }
    public var titleX: CGFloat { metrics.map { $0.titleX - windowX } ?? Self.leadingInset }
    /// The system arrow's image box in this row.
    public var arrowRect: NSRect {
        if let arrow = metrics?.arrow {
            return NSRect(x: arrow.minX - windowX, y: bounds.midY - arrow.height / 2, width: arrow.width, height: arrow.height)
        }
        return NSRect(x: bounds.maxX - 21, y: bounds.midY - 6, width: 9, height: 12)
    }
    /// The arrow's ink: its image box keeps transparent margins, so a badge ending at the box's
    /// right edge stood past the chevron's tip (VM round 13, 2×: badge edge at 3527 px, tip at
    /// 3523 px, so 2 pt). Read from the arrow image's opaque pixels; without the system image
    /// (the drawn fallback) the measured 2 pt inset stands in.
    public var arrowInkRect: NSRect {
        let box = arrowRect
        guard let image = metrics?.arrowImage, let ink = Self.inkSpan(of: image) else {
            return NSRect(x: box.minX, y: box.minY, width: max(0, box.width - Self.measuredArrowInset), height: box.height)
        }
        return NSRect(x: box.minX + ink.lowerBound * box.width, y: box.minY,
                      width: (ink.upperBound - ink.lowerBound) * box.width, height: box.height)
    }
    /// The 2 pt between the arrow's box and its ink measured in the VM (round 13).
    public static let measuredArrowInset: CGFloat = 2

    /// The horizontal span of an image's opaque pixels as fractions of its width (0…1); nil for an
    /// image with none. Cached per image: the arrow is the same for every row.
    public static func inkSpan(of image: NSImage) -> ClosedRange<CGFloat>? {
        let key = ObjectIdentifier(image)
        if let cached = inkSpans[key] { return cached }
        let scale: CGFloat = 4
        let width = max(1, Int((image.size.width * scale).rounded())), height = max(1, Int((image.size.height * scale).rounded()))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        var columns: [Int] = []
        for x in 0..<width where (0..<height).contains(where: { (rep.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.1 }) { columns.append(x) }
        guard let first = columns.first, let last = columns.last else { inkSpans[key] = nil; return nil }
        let span = CGFloat(first) / CGFloat(width)...CGFloat(last + 1) / CGFloat(width)
        inkSpans[key] = span
        return span
    }
    @MainActor private static var inkSpans: [ObjectIdentifier: ClosedRange<CGFloat>] = [:]

    /// Where the value's text ends, read from the system rows (macOS 27 VM, a 216 pt menu): on a
    /// row with a submenu, at the left edge of the arrow's field (184 pt), where a system badge's
    /// text ends; on a row without one, where a system shortcut's text ends (about 201 pt; a lone
    /// badge's pill reaches 200). Fallbacks keep the same relations to the fallback arrow.
    public var valueMaxX: CGFloat {
        if item?.submenu != nil { return metrics?.arrowFieldX.map { $0 - windowX } ?? arrowRect.minX - 6 }
        return metrics?.shortcutMaxX.map { $0 - windowX } ?? arrowRect.maxX + 2
    }
    public var detailRect: NSRect {
        let width = detail.map { ($0 as NSString).size(withAttributes: [.font: font]).width.rounded(.up) } ?? 0
        let left = max(titleX, valueMaxX - width)
        return NSRect(x: left, y: bounds.midY - 8, width: valueMaxX - left, height: 16)
    }
    /// The latency badge's box, its right edge on the value column's.
    public var badgeRect: NSRect? {
        guard let latency else { return nil }
        let size = MenuLatencyBadge.size(latency.text)
        // A filled pill ends where the ink of the arrows above ends (`arrowInkRect`), not where a
        // shortcut's text box or the arrow's image box does (VM rounds 12 and 13).
        let right = item?.submenu == nil ? min(valueMaxX, arrowInkRect.maxX) : valueMaxX
        return NSRect(x: right - size.width, y: floor(bounds.midY - size.height / 2), width: size.width, height: size.height)
    }
    public var nameRect: NSRect {
        let right = badgeRect.map { $0.minX - Self.columnGap } ?? (detail == nil ? valueMaxX : detailRect.minX - Self.columnGap)
        let height = titleLabel.intrinsicContentSize.height
        return NSRect(x: titleX, y: floor(bounds.midY - height / 2), width: max(0, right - titleX), height: height)
    }

    public override func layout() {
        super.layout()
        place()
    }

    public override func draw(_ dirtyRect: NSRect) {
        // Let AppKit compose the menu's vibrant selection over its native menu
        // material, matching system menus in both light and dark appearances.
        selectionBackground.isHidden = !selected
        updateTitle()
        foreground.needsDisplay = true
    }

    private var selected: Bool { item?.isHighlighted == true && item?.isEnabled == true }

    private func updateTitle() {
        titleLabel.stringValue = name
        titleLabel.textColor = selected ? .selectedMenuItemTextColor : item?.isEnabled == false ? .disabledControlTextColor : .labelColor
    }

    fileprivate func drawContents() {
        guard let item, placed else { return }
        let ink: NSColor = selected ? .selectedMenuItemTextColor : item.isEnabled ? .labelColor : .disabledControlTextColor
        if let latency, let rect = badgeRect {
            MenuLatencyBadge.image(latency.text, milliseconds: latency.milliseconds).draw(in: rect)
        }
        if let detail {
            let color: NSColor = selected ? .selectedMenuItemTextColor : item.isEnabled ? detailColor : .disabledControlTextColor
            let aligned = NSMutableParagraphStyle(); aligned.alignment = .right; aligned.lineBreakMode = .byTruncatingMiddle
            (detail as NSString).draw(in: detailRect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: aligned])
        }
        if item.submenu != nil {
            let rect = arrowRect
            if let image = metrics?.arrowImage {
                // The system's own arrow, in the row's ink (white when highlighted).
                let tinted = NSImage(size: rect.size, flipped: false) { box in
                    image.draw(in: box)
                    ink.setFill(); box.fill(using: .sourceIn)
                    return true
                }
                tinted.draw(in: rect)
            } else {
                let arrow = NSBezierPath()
                arrow.move(to: NSPoint(x: rect.midX - 2, y: rect.midY - 4))
                arrow.line(to: NSPoint(x: rect.midX + 2, y: rect.midY))
                arrow.line(to: NSPoint(x: rect.midX - 2, y: rect.midY + 4))
                arrow.lineWidth = 1.6; ink.setStroke(); arrow.stroke()
            }
        }
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    public override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        activate()
    }
    public func activate() {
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
