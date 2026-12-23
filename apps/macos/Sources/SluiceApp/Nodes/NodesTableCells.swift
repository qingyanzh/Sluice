import AppKit
import SluiceMenuKit
import SwiftUI

// The nodes table's rows and cells. Laid out by hand, without constraints: a screen holds a hundred
// cells and scrolling builds them as it goes.

/// The `DS` inks and tones as AppKit draws them.
@MainActor enum RowInk {
    static let ink = NSColor(DS.ink), quiet = NSColor(DS.ink2), faint = NSColor(DS.inkFaint)
    static let track = NSColor(DS.barTrack), mark = NSColor(DS.mark), line = NSColor(DS.hairline)
    static let slow = NSColor(Verdict.attention.fill), failed = NSColor(Verdict.problem.fill)
    static let passed = NSColor(DS.okFill)
    static let current = NSColor(AccentRole.current.color)
    static let stripe = NSColor(DS.rowStripe), hover = NSColor(DS.rowHover)
    static let selected = NSColor(DS.rowSelected), selectedIdle = NSColor(DS.rowSelectedIdle)
    static let card = NSColor(DS.formCard)

    static let body = DS.appKitFont(.body), name = DS.appKitFont(.body, weight: .medium)
    static let digits = DS.appKitFont(.body, monospacedDigits: true)
    static let reading = DS.appKitFont(.body, weight: .medium, monospacedDigits: true)
    static let title = DS.appKitFont(.callout, weight: .medium)
    static let note = DS.appKitFont(.callout), tag = DS.appKitFont(.subheadline, weight: .medium)

    /// How long hover, selection and a new reading take to fade; at once with Reduce Motion.
    static var fade: TimeInterval { DS.fadeTime }
}

/// One line of text in a cell.
final class RowText: NSTextField {
    convenience init(_ font: NSFont, _ color: NSColor, align: NSTextAlignment = .left) {
        self.init(labelWithString: "")
        self.font = font; textColor = color; alignment = align
        lineBreakMode = .byTruncatingTail; maximumNumberOfLines = 1; isSelectable = false
    }
    /// The width the text needs.
    var fit: CGFloat { stringValue.isEmpty ? 0 : ceil(cell?.cellSize.width ?? 0) }
    func set(_ text: String) { if stringValue != text { stringValue = text } }
}

/// A plain fill (a bar, a tag, a dot), drawn in the appearance it is seen in.
final class RowFill: NSView {
    var color: NSColor = .clear { didSet { if color != oldValue { needsDisplay = true } } }
    var radius: CGFloat = 0 { didSet { if radius != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: min(radius, bounds.width / 2), yRadius: min(radius, bounds.height / 2)).fill()
    }
}

/// A cell of the nodes table: a place to put things, a help, and what the row tells it.
class NodesCell: NSTableCellView {
    private let help = ActionHelpAnchorView()
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        help.autoresizingMask = [.width, .height]
        addSubview(help)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func setHelp(_ title: String, _ detail: String = "") { help.frame = bounds; help.update(title: title, detail: detail) }
    /// The pointer is on the row.
    func hover(_ on: Bool) {}
    /// Puts a line of text level with the row's middle; returns its right edge.
    @discardableResult final func put(_ view: NSView, x: CGFloat, width: CGFloat) -> CGFloat {
        let height = ceil(view.fittingSize.height)
        view.frame = NSRect(x: x.rounded(), y: (bounds.midY - height / 2).rounded(), width: max(0, width), height: height)
        return x + max(0, width)
    }
}

/// A region's flag, or its letters where macOS may draw no flag (`NodeRegion.flag`), or the policy
/// page's globe where the name says no region, in one width so the names after it start together.
final class RegionMark: NSView {
    static let width: CGFloat = 22
    private let text = RowText(RowInk.body, RowInk.quiet, align: .center), plate = RowFill(), globe = NSImageView()
    override init(frame: NSRect) {
        super.init(frame: frame)
        plate.color = RowInk.track; plate.radius = 3; text.lineBreakMode = .byClipping
        globe.image = NSImage(systemSymbolName: Symbols.unknownRegion, accessibilityDescription: nil)
        globe.symbolConfiguration = NSImage.SymbolConfiguration(textStyle: .body)
        globe.contentTintColor = RowInk.quiet
        [plate, text, globe].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func set(name: String) {
        let flag = NodeRegion.flag(for: name), letters = flag == nil ? NodeRegion.code(for: name) ?? "" : ""
        let size = NSFont.preferredFont(forTextStyle: .title3).pointSize
        text.font = flag == nil ? .systemFont(ofSize: size * 0.6, weight: .semibold) : .systemFont(ofSize: size)
        text.set(flag ?? letters)
        plate.isHidden = letters.isEmpty
        globe.isHidden = flag != nil || !letters.isEmpty
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let height = ceil(text.fittingSize.height)
        text.frame = NSRect(x: -4, y: ((bounds.height - height) / 2).rounded(), width: bounds.width + 8, height: height)
        plate.frame = NSRect(x: 1, y: (bounds.midY - 7).rounded(), width: bounds.width - 2, height: 14)
        globe.frame = bounds
    }
}

/// The policy groups that use the node now, after its name.
final class UseTag: NSView {
    private let fill = RowFill(), text = RowText(RowInk.tag, RowInk.current)
    override init(frame: NSRect) {
        super.init(frame: frame)
        fill.color = NSColor(DS.rowSelected); fill.radius = DS.tagRadius
        addSubview(fill); addSubview(text)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// Two groups by name, the rest counted; all of them are in the cell's help.
    static func words(_ users: [String]) -> String {
        users.prefix(2).joined(separator: L("、")) + (users.count > 2 ? " +\(DisplayFormat.count(users.count - 2))" : "")
    }
    func set(_ users: [String]) { text.set(Self.words(users)); isHidden = users.isEmpty; needsLayout = true }
    var fit: CGFloat { isHidden ? 0 : text.fit + 12 }
    override func layout() {
        super.layout()
        fill.frame = bounds
        let height = ceil(text.fittingSize.height)
        text.frame = NSRect(x: 6, y: ((bounds.height - height) / 2).rounded(), width: max(0, bounds.width - 12), height: height)
    }
}

/// The node: its region's flag, its name, the traffic multiplier, the groups that use it.
final class NodesNameCell: NodesCell {
    static let lead = CardCell.edge
    private let region = RegionMark(), name = RowText(RowInk.name, RowInk.ink), multiplier = RowText(RowInk.note, RowInk.quiet), users = UseTag()
    override init(frame: NSRect) { super.init(frame: frame); [region, name, multiplier, users].forEach(addSubview); textField = name }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show(_ node: NodeRow) {
        let parts = NodeRow.parts(of: node.name)
        region.set(name: node.name); name.set(parts.name); multiplier.set(parts.multiplier); users.set(node.users)
        setHelp(node.name, node.users.isEmpty ? "" : String(format: L("正在使用：%@"), node.users.joined(separator: L("、"))))
        needsLayout = true
    }
    override func layout() {
        super.layout()
        region.frame = NSRect(x: Self.lead, y: 0, width: RegionMark.width, height: bounds.height)
        var x = Self.lead + RegionMark.width + 8
        // The name gives way to what follows it, down to a few letters; the tag then goes first.
        let tail = multiplier.fit > 0 ? multiplier.fit + 6 : 0
        let room = bounds.width - x - tail - 4
        let tag = users.fit > 0 && room - users.fit - 8 >= min(name.fit, 96) ? users.fit : 0
        users.alphaValue = tag > 0 ? 1 : 0
        x = put(name, x: x, width: min(name.fit, max(40, room - (tag > 0 ? tag + 8 : 0))))
        if tail > 0 { x = put(multiplier, x: x + 6, width: multiplier.fit) }
        if tag > 0 { users.frame = NSRect(x: (x + 8).rounded(), y: (bounds.midY - 9).rounded(), width: tag, height: 18) }
    }
}

/// A plain word: the protocol, the region, the server.
final class NodesTextCell: NodesCell {
    private let text = RowText(RowInk.body, RowInk.quiet)
    override init(frame: NSRect) { super.init(frame: frame); addSubview(text); textField = text }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    /// `head`: cut at its start, a host keeps its domain.
    func show(_ value: String, head: Bool = false) {
        text.lineBreakMode = head ? .byTruncatingHead : .byTruncatingTail
        text.set(value.isEmpty ? DisplayFormat.none : value)
        text.textColor = value.isEmpty ? RowInk.faint : RowInk.quiet
        setHelp("", value)
        needsLayout = true
    }
    override func layout() { super.layout(); put(text, x: CardCell.inset, width: bounds.width - CardCell.inset - 4) }
}

final class NodeHoursView: NSView {
    static let step: CGFloat = 5, cell: CGFloat = 3.5, height: CGFloat = 12
    static var width: CGFloat { step * CGFloat(NodeDay.hours) - (step - cell) }
    var hours: [NodeQualityLedger.Summary] = [] { didSet { if hours != oldValue { needsDisplay = true } } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        for (index, hour) in hours.enumerated() {
            let rect = NSRect(x: CGFloat(index) * Self.step, y: 0, width: Self.cell, height: bounds.height)
            let shape = NSBezierPath(roundedRect: rect, xRadius: 1.25, yRadius: 1.25)
            (hour.samples == 0 ? RowInk.track : hour.failures == hour.samples ? RowInk.failed : RowInk.passed).setFill()
            shape.fill()
            guard hour.failures > 0, hour.failures < hour.samples else { continue }
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            RowInk.failed.setFill()
            let share = CGFloat(hour.failures) / CGFloat(hour.samples)
            NSRect(x: rect.minX, y: 0, width: rect.width, height: max(4, (bounds.height * share).rounded())).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

/// 24 小时可用率: the share first, then the hours.
final class NodesUptimeCell: NodesCell {
    static let figure: CGFloat = 36
    static var width: CGFloat { CardCell.inset + figure + 10 + NodeHoursView.width + 24 }
    private let value = RowText(RowInk.digits, RowInk.quiet, align: .right), hours = NodeHoursView()
    override init(frame: NSRect) { super.init(frame: frame); addSubview(value); addSubview(hours); textField = value }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show(_ day: NodeDay?, coreRunning: Bool) {
        let day = day ?? NodeDay()
        hours.hours = day.hours
        if let availability = day.total.availability {
            // Down, so a day with a failure never reads 100%.
            let figure = DisplayFormat.percent(availability, rounding: .down), none = DisplayFormat.percent(0, rounding: .down)
            value.set(figure)
            // At 0% the hours are all red and the latency says it failed: the figure adds no third.
            value.textColor = day.total.verdict == .ok || figure == none ? RowInk.quiet : NSColor(day.total.verdict.color)
        } else { value.set(DisplayFormat.none); value.textColor = RowInk.faint }
        let words = NodeHourlyBars.words(day, coreRunning: coreRunning)
        setHelp("", words)
        value.setAccessibilityLabel(L("24 小时可用率") + " " + value.stringValue + L("，") + words)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        put(value, x: CardCell.inset, width: Self.figure)
        hours.frame = NSRect(x: CardCell.inset + Self.figure + 10, y: (bounds.midY - NodeHoursView.height / 2).rounded(), width: NodeHoursView.width, height: NodeHoursView.height)
    }
}

/// 延迟: where the round trip falls on the page's scale, and the figure, its unit in the column's
/// title. A slow bar is amber, a failed test says so in red; measured again, the last figure stays,
/// dimmed. Under the pointer the row offers to test this node alone.
final class NodesLatencyCell: NodesCell {
    static let wide: CGFloat = 182, narrow: CGFloat = 98, trail = CardCell.edge
    private let value = RowText(RowInk.reading, RowInk.ink, align: .right), track = RowFill(), bar = RowFill(), dot = RowFill()
    private let test: NSButton
    private var share: CGFloat?, shown = "", canTest = false
    /// A slow reading, and one that passed without a figure: the dot says so where no bar does.
    private var slow = false, noTrip = false
    var onTest: (() -> Void)?

    override init(frame: NSRect) {
        let symbol = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil) ?? NSImage()
        test = NSButton(image: symbol, target: nil, action: nil)
        super.init(frame: frame)
        track.radius = 2; bar.radius = 2; dot.radius = 3.5; track.color = RowInk.track; dot.color = RowInk.quiet
        test.isBordered = false; test.contentTintColor = RowInk.quiet; test.alphaValue = 0
        test.symbolConfiguration = NSImage.SymbolConfiguration(textStyle: .subheadline)
        test.target = self; test.action = #selector(run)
        test.setAccessibilityLabel(L("测试延迟"))
        [track, bar, dot, value, test].forEach(addSubview)
        textField = value
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func run() { onTest?() }

    func show(_ node: NodeRow, absence: String?, canTest: Bool) {
        let reading = LatencyReading(milliseconds: node.latency, testing: node.testing)
        let measured = node.latency.flatMap { LatencyClassification(milliseconds: $0).passed && $0 != LatencyValue.noRoundTrip ? $0 : nil }
        // The unit is the column title's.
        let text = measured.map { DisplayFormat.count($0) } ?? reading.text
        if shown == node.id, value.stringValue != text, window != nil, RowInk.fade > 0 {
            let fade = CATransition()
            fade.type = .fade; fade.duration = RowInk.fade
            value.wantsLayer = true
            value.layer?.add(fade, forKey: "reading")
        }
        shown = node.id
        value.set(text)
        value.textColor = measured != nil ? RowInk.ink : reading.verdict == .problem ? RowInk.failed : reading.state == .testing ? RowInk.quiet : RowInk.faint
        share = measured.map(LatencyScale.position)
        bar.color = reading.verdict == .attention ? RowInk.slow : RowInk.mark
        slow = reading.verdict == .attention
        noTrip = reading.state == .noRoundTrip
        dot.color = slow ? RowInk.slow : RowInk.quiet
        for view in [value, bar, dot] as [NSView] { view.alphaValue = reading.refreshing ? 0.4 : 1 }
        self.canTest = canTest && !node.testing
        if !self.canTest { test.alphaValue = 0 }
        setHelp("", LatencyCell.help(reading, absence: absence))
        value.setAccessibilityLabel(reading.spoken)
        needsLayout = true
    }
    override func hover(_ on: Bool) {
        let alpha: CGFloat = on && canTest ? 1 : 0
        guard test.alphaValue != alpha else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = RowInk.fade; test.animator().alphaValue = alpha }
    }
    override func layout() {
        super.layout()
        let right = bounds.width - Self.trail, bars = bounds.width >= 146
        put(value, x: right - 66, width: 66)
        dot.isHidden = !(noTrip || slow && !bars)
        dot.frame = NSRect(x: right - value.fit - 12, y: (bounds.midY - 3.5).rounded(), width: 7, height: 7)
        let line = NSRect(x: 26, y: (bounds.midY - 2).rounded(), width: max(0, right - 26 - 52), height: 4)
        track.isHidden = !bars; bar.isHidden = !bars || share == nil
        track.frame = line
        bar.frame = NSRect(x: line.minX, y: line.minY, width: max(4, (line.width * (share ?? 0)).rounded()), height: 4)
        test.frame = NSRect(x: bars ? 0 : max(0, right - 62), y: (bounds.midY - 10).rounded(), width: 20, height: 20)
    }
}

/// A source's own row: its arrow, and the SwiftUI line the page writes about it (`NodeSourceCell`),
/// which passes the pointer through to the table.
final class NodesSourceCell: NodesCell {
    private final class Line: NSHostingView<AnyView> { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
    private let line = Line(rootView: AnyView(EmptyView())), arrow = NSImageView(), press = NSButton(title: "", target: nil, action: nil)
    private var open: Bool?
    var onToggle: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        arrow.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        arrow.symbolConfiguration = NSImage.SymbolConfiguration(textStyle: .subheadline).applying(.init(pointSize: 0, weight: .semibold))
        arrow.contentTintColor = RowInk.quiet; arrow.wantsLayer = true
        press.isBordered = false; press.isTransparent = true; press.target = self; press.action = #selector(run)
        line.sizingOptions = []
        [arrow, line, press].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func run() { onToggle?() }

    func show(_ section: NodeTableSection, open: Bool, width: CGFloat) {
        let empty = section.rows.isEmpty
        // A source with no nodes has nothing to open.
        arrow.isHidden = empty; press.isHidden = empty
        press.setAccessibilityLabel(L(open ? "收起" : "展开"))
        line.rootView = AnyView(NodeSourceCell(section: section, compact: width < 560).frame(maxHeight: .infinity))
        let turned = self.open.map { $0 != open } ?? false
        self.open = open
        arrow.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
        if turned, RowInk.fade > 0 {
            let fade = CATransition()
            fade.type = .fade; fade.duration = RowInk.fade
            arrow.layer?.add(fade, forKey: "turn")
        }
        needsLayout = true
    }
    override func layout() {
        super.layout()
        arrow.frame = NSRect(x: 18, y: (bounds.midY - 8).rounded(), width: 16, height: 16)
        press.frame = NSRect(x: 12, y: 0, width: 28, height: bounds.height)
        line.frame = NSRect(x: 40, y: 0, width: max(0, bounds.width - 40 - NodesLatencyCell.trail), height: bounds.height)
    }
}

/// A row: its stripe, the pointer on it and its selection are one rounded shape in three depths,
/// each in place of the other; the change fades and the cells are not drawn again.
final class CardRowView: NSTableRowView {
    var striped = false { didSet { if striped != oldValue { paint(animated: false) } } }
    private(set) var hovering = false
    private let band = CALayer(), line = CALayer()
    /// What passes behind a source's row while it stays at the top.
    private var backing: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        band.cornerCurve = .continuous; band.cornerRadius = DS.controlRadius
        for (index, item) in [band, line].enumerated() { item.zPosition = CGFloat(index) - 10; layer?.addSublayer(item) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawSeparator(in dirtyRect: NSRect) {}
    /// The selection is a wash: the row's text keeps its own inks on it.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override var isSelected: Bool { didSet { if isSelected != oldValue { paint(animated: true) } } }
    override var isEmphasized: Bool { didSet { if isEmphasized != oldValue { paint(animated: true) } } }
    override var isFloating: Bool { didSet { if isFloating != oldValue { back(); paint(animated: false) } } }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); paint(animated: false) }

    func hover(_ on: Bool) {
        guard on != hovering else { return }
        hovering = on
        paint(animated: true)
        for case let cell as NodesCell in subviews { cell.hover(on) }
    }
    private func back() {
        if isFloating, backing == nil {
            let view = NSHostingView(rootView: DS.tableGround)
            view.autoresizingMask = [.width, .height]
            view.wantsLayer = true; view.layer?.zPosition = -20
            addSubview(view, positioned: .below, relativeTo: nil)
            backing = view
        }
        backing?.frame = bounds
        backing?.isHidden = !isFloating
    }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        band.frame = bounds.insetBy(dx: DS.cardRowInset, dy: 0)
        line.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        CATransaction.commit()
        backing?.frame = bounds
        // A head's cell spans its row whatever the columns were when the system placed it.
        for cell in subviews where (cell is NodesSourceCell || (cell as? CardCell)?.spans == true) && cell.frame != bounds { cell.frame = bounds }
        paint(animated: false)
    }
    private func paint(animated: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(!animated)
            CATransaction.setAnimationDuration(RowInk.fade)
            let color: NSColor = isSelected ? (isEmphasized ? RowInk.selected : RowInk.selectedIdle) : hovering ? RowInk.hover : striped ? RowInk.stripe : .clear
            band.backgroundColor = color.cgColor
            line.backgroundColor = isGroupRowStyle ? RowInk.line.cgColor : nil
            CATransaction.commit()
        }
    }
}
