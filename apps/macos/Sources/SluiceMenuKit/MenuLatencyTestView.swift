import AppKit

/// How far a test started from the menu has come: `done` of the group's `total` options, as the
/// core counts them (`/v1/policies/<group>/test?stream=1` frames). The menu shows the value only.
public struct LatencyTestProgress: Codable, Equatable, Sendable {
    public var done: Int
    public var total: Int
    public init(done: Int, total: Int) { self.done = done; self.total = total }
    /// A count worth showing: more than one option, within range. One option alone has nothing
    /// to count ("正在测试…" says it), as on the nodes page (`Core.nodeTestProgress`).
    public static func shown(done: Int, total: Int) -> LatencyTestProgress? {
        guard total > 1, (0...total).contains(done) else { return nil }
        return LatencyTestProgress(done: done, total: total)
    }
}

/// A real control handles clicks without dismissing native menu tracking. Its
/// icon/text share the same columns as the node rows, including hover selection.
@MainActor public final class MenuLatencyTestView: NSView {
    public let button = MenuLatencyButton(title: "测试延迟", target: nil, action: nil)
    /// The title, in the same kind of label AppKit uses for its menu rows' titles.
    let titleLabel = MenuRowLabel(labelWithString: "")
    private let isTesting: () -> Bool
    private let failure: () -> Bool
    private let progress: () -> LatencyTestProgress?
    /// The owner's word that a test from this menu has finished (the menu bar helper reads the
    /// app's); nil: this view saw the owner report a test running and then stop.
    private let finished: (() -> Bool)?
    private let action: () -> Void
    public var refreshResults: (() -> Void)?
    /// The values the view shows, read for the menu bar helper.
    public var isTestingNow: Bool { isTesting() }
    public var failedNow: Bool { failure() }
    public var progressNow: LatencyTestProgress? { isTesting() ? progress() : nil }
    public var finishedNow: Bool { finished?() ?? (sawTesting && !isTesting()) }
    private let selectionBackground = MenuSelectionMaterial()
    private var tracking: NSTrackingArea?
    private var timer: Timer?
    /// The owner reported a test running while this menu was open: a click alone does not count,
    /// since the owner may not have started one yet (the helper's click reaches the app a moment
    /// later) or may have declined; the row said 测试完成 before the test began.
    private var sawTesting = false
    private var resultRefreshed = false
    public private(set) var hovered = false
    /// Where AppKit draws the titles of this menu's system rows (14 pt without a check-mark column,
    /// 28 pt with one on macOS 27), read before each frame (`viewWillDraw`) once AppKit has laid
    /// the window out, so it is read, never assumed; the title is not drawn until then.
    public private(set) var measuredTitleInset: CGFloat?
    nonisolated(unsafe) private static var reportedUnmeasured = false
    private var unmeasuredTries = 0
    private var fellBack = false
    public var titleLeadingInset: CGFloat { measuredTitleInset ?? MenuColumnView.leadingInset + 18 }
    /// Whether the title knows where it goes: read from the system rows, or fallen back.
    public var placed: Bool { measuredTitleInset != nil || fellBack }
    /// The speedometer sits in the gutter before the title, only where the gutter holds it.
    public var iconRect: NSRect? {
        let size: CGFloat = 12
        guard titleLeadingInset >= size + 8 else { return nil }
        return NSRect(x: floor((titleLeadingInset - size) / 2), y: bounds.midY - size / 2, width: size, height: size)
    }

    public init(isTesting: @escaping () -> Bool, failure: @escaping () -> Bool,
                progress: @escaping () -> LatencyTestProgress? = { nil }, finished: (() -> Bool)? = nil,
                action: @escaping () -> Void) {
        self.isTesting = isTesting; self.failure = failure; self.progress = progress; self.finished = finished; self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: MenuColumnView.rowHeight))
        autoresizingMask = [.width]
        // The row's own highlight says where the keyboard is; the button's focus ring drew a
        // second blue outline as the submenu opened (VM 12-12).
        button.focusRingType = .none
        selectionBackground.material = .selection
        selectionBackground.blendingMode = .withinWindow
        selectionBackground.state = .active
        selectionBackground.isEmphasized = true
        selectionBackground.isHidden = true
        selectionBackground.wantsLayer = true
        selectionBackground.layer?.cornerRadius = 6
        selectionBackground.layer?.masksToBounds = true
        addSubview(selectionBackground)
        button.owner = self
        button.target = self; button.action = #selector(runTest)
        button.isBordered = false
        button.font = .menuFont(ofSize: 0)
        button.autoresizingMask = [.width, .height]
        button.frame = bounds
        addSubview(button)
        titleLabel.font = .menuFont(ofSize: 0)
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)
        refresh()
    }
    public required init?(coder: NSCoder) { nil }
    public override func layout() {
        super.layout()
        selectionBackground.frame = bounds.insetBy(dx: 5, dy: 0)
        button.frame = bounds
        let height = titleLabel.intrinsicContentSize.height
        titleLabel.frame = NSRect(x: titleLeadingInset, y: floor(bounds.midY - height / 2),
                                  width: max(0, bounds.width - titleLeadingInset - 12), height: height)
        titleLabel.isHidden = window != nil && !placed
    }
    /// Before each frame, after AppKit has laid out the menu window (see `MenuColumnView`).
    public override func viewWillDraw() {
        alignWithSystemRows()
        if needsLayout { layoutSubtreeIfNeeded() }
        super.viewWillDraw()
    }
    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        tracking = area; addTrackingArea(area)
    }
    /// The pointer is over the row; `hovered` also follows the keyboard (the item's highlight).
    private var pointerInside = false
    public override func mouseEntered(with event: NSEvent) { pointerInside = true; setHovered(true) }
    public override func mouseExited(with event: NSEvent) { pointerInside = false; setHovered(false) }
    public func setHovered(_ value: Bool) {
        hovered = value
        selectionBackground.isHidden = !value
        button.needsDisplay = true
        updateTitle()
    }

    private func updateTitle() {
        titleLabel.stringValue = button.title
        titleLabel.textColor = hovered ? .selectedMenuItemTextColor : button.isEnabled ? .labelColor : .secondaryLabelColor
    }
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate(); timer = nil
        guard window != nil else { setHovered(false); return }
        // A new opening: read this window's rows afresh.
        measuredTitleInset = nil; fellBack = false; unmeasuredTries = 0
        titleLabel.isHidden = true
        refresh()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }
    /// The menu opens again with this row (the app keeps a closed menu's rows between openings):
    /// a test that ended during an earlier opening is not this opening's result.
    public func resetForOpening() {
        sawTesting = isTesting()
        resultRefreshed = false
    }
    @objc public func runTest() {
        guard !isTesting() else { return }
        resultRefreshed = false
        action()
        refreshResults?()
        refresh()
    }
    /// The row's words, translated: "正在测试… 12/60" while a test with a count runs.
    nonisolated public static func title(testing: Bool, progress: LatencyTestProgress?, failed: Bool, finished: Bool,
                             translate: (String) -> String = MenuKitText.translate) -> String {
        if testing { return translate("正在测试…") + (progress.map { " \($0.done)/\($0.total)" } ?? "") }
        return translate(failed ? "测试失败 · 点按重试" : finished ? "测试完成 · 重新测试" : "测试延迟")
    }

    /// Lines the title (and the row's height) up with the menu's system rows: the first title
    /// AppKit drew in this menu window that is not ours gives both. Until then the title is not
    /// drawn; after about a second without system rows it falls back to a fixed inset.
    public func alignWithSystemRows() {
        guard let window else { return }
        guard let metrics = MenuSystemRowMetrics.read(in: window, skipping: { $0 is MenuLatencyTestView || $0 is MenuColumnView }) else {
            unmeasuredTries += 1
            if !placed, unmeasuredTries >= 6 {
                fellBack = true
                needsLayout = true
                if !Self.reportedUnmeasured {
                    Self.reportedUnmeasured = true
                    NSLog("Sluice: menu row alignment fell back to a fixed inset: no system title found in the menu window")
                }
            }
            return
        }
        let inset = (metrics.titleX - convert(bounds, to: nil).minX).rounded()
        if measuredTitleInset != inset {
            measuredTitleInset = inset
            needsLayout = true
            button.needsDisplay = true
        }
        if abs(metrics.rowHeight - frame.height) > 0.5 { setFrameSize(NSSize(width: frame.width, height: metrics.rowHeight)) }
    }

    public func refresh() {
        alignWithSystemRows()
        // ↑↓ highlight the row as the pointer does. The item's highlight counts only after a key:
        // AppKit marks the first item as a submenu opens under the pointer, which drew this row
        // selected while the pointer was still on the parent row (VM 12-12).
        let byKeyboard = NSApp.currentEvent.map { $0.type == .keyDown } ?? false
        let selected = pointerInside || (byKeyboard && enclosingMenuItem?.isHighlighted == true)
        if selected != hovered { setHovered(selected) }
        let testing = isTesting()
        if testing { sawTesting = true }
        button.isEnabled = !testing
        // Only the words change in place: the row keeps its size, the menu does not move (9.5).
        button.title = Self.title(testing: testing, progress: testing ? progress() : nil, failed: failure(), finished: finishedNow)
        button.setAccessibilityLabel(button.title)
        button.needsDisplay = true
        updateTitle()
        if sawTesting && !testing && !resultRefreshed { resultRefreshed = true; refreshResults?() }
    }
}

@MainActor public final class MenuLatencyButton: NSButton {
    weak var owner: MenuLatencyTestView?
    public override func draw(_ dirtyRect: NSRect) {
        let selected = owner?.hovered == true || isHighlighted
        let ink: NSColor = selected ? .selectedMenuItemTextColor : isEnabled ? .labelColor : .secondaryLabelColor
        let symbol = NSImage(systemSymbolName: "speedometer", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
        if let symbol, owner?.window == nil || owner?.placed == true, let iconRect = owner?.iconRect {
            let tinted = NSImage(size: iconRect.size, flipped: false) { rect in
                symbol.draw(in: rect)
                ink.setFill(); rect.fill(using: .sourceIn)
                return true
            }
            tinted.draw(in: iconRect)
        }
    }
}

/// A label that leaves clicks to the row's button.
final class MenuRowLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
