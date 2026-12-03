import AppKit

/// A real control handles clicks without dismissing native menu tracking. Its
/// icon/text share the same columns as the node rows, including hover selection.
@MainActor public final class MenuLatencyTestView: NSView {
    public let button = MenuLatencyButton(title: "测试延迟", target: nil, action: nil)
    private let isTesting: () -> Bool
    private let failure: () -> Bool
    private let action: () -> Void
    public var refreshResults: (() -> Void)?
    /// The values the view shows, read for the menu bar helper.
    public var isTestingNow: Bool { isTesting() }
    public var failedNow: Bool { failure() }
    private let selectionBackground = MenuSelectionMaterial()
    private var tracking: NSTrackingArea?
    private var timer: Timer?
    private var sawTesting = false
    private var resultRefreshed = false
    public private(set) var hovered = false
    public var titleLeadingInset: CGFloat { MenuColumnView.leadingInset + 18 }

    public init(isTesting: @escaping () -> Bool, failure: @escaping () -> Bool, action: @escaping () -> Void) {
        self.isTesting = isTesting; self.failure = failure; self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: MenuColumnView.policyRowHeight))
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
        button.owner = self
        button.target = self; button.action = #selector(runTest)
        button.isBordered = false
        button.font = .menuFont(ofSize: 0)
        button.autoresizingMask = [.width, .height]
        button.frame = bounds
        addSubview(button)
        refresh()
    }
    public required init?(coder: NSCoder) { nil }
    public override func layout() {
        super.layout()
        selectionBackground.frame = bounds.insetBy(dx: 5, dy: 0)
        button.frame = bounds
    }
    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        tracking = area; addTrackingArea(area)
    }
    public override func mouseEntered(with event: NSEvent) { setHovered(true) }
    public override func mouseExited(with event: NSEvent) { setHovered(false) }
    public func setHovered(_ value: Bool) {
        hovered = value
        selectionBackground.isHidden = !value
        button.needsDisplay = true
    }
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        timer?.invalidate(); timer = nil
        guard window != nil else { setHovered(false); return }
        refresh()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }
    @objc public func runTest() {
        guard !isTesting() else { return }
        sawTesting = true; resultRefreshed = false
        action()
        refreshResults?()
        refresh()
    }
    public func refresh() {
        let testing = isTesting()
        if testing { sawTesting = true }
        button.isEnabled = !testing
        button.title = testing ? "正在测试… 请稍候" : failure() ? "测试失败 · 点击重试" : sawTesting ? "测试完成 · 重新测试" : "测试延迟"
        button.setAccessibilityLabel(MenuKitText.translate(button.title))
        button.needsDisplay = true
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
        let iconRect = NSRect(x: MenuColumnView.leadingInset, y: bounds.midY - 6, width: 12, height: 12)
        if let symbol {
            let tinted = NSImage(size: iconRect.size, flipped: false) { rect in
                symbol.draw(in: rect)
                ink.setFill(); rect.fill(using: .sourceIn)
                return true
            }
            tinted.draw(in: iconRect)
        }
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        let leading = owner?.titleLeadingInset ?? MenuColumnView.leadingInset + 18
        (MenuKitText.translate(title) as NSString).draw(in: NSRect(x: leading, y: bounds.midY - 8, width: max(0, bounds.width - leading - 12), height: 16),
                                   withAttributes: [.font: font ?? .menuFont(ofSize: 0), .foregroundColor: ink, .paragraphStyle: paragraph])
    }
}
