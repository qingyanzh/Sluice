import AppKit
import SwiftUI

private struct CompactActionLabelsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var compactActionLabels: Bool {
        get { self[CompactActionLabelsKey.self] }
        set { self[CompactActionLabelsKey.self] = newValue }
    }
}

/// Measure the complete control row, including filters, before hiding action titles.
/// Both variants share bindings; resizing never changes the actions or selection.
struct AdaptiveToolbar<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder var content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: spacing) { content }.environment(\.compactActionLabels, false)
            HStack(spacing: spacing) { content }.environment(\.compactActionLabels, true)
        }
    }
}

private struct ActionLabelStyle: LabelStyle {
    @Environment(\.compactActionLabels) private var compact

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
            if !compact { configuration.title }
        }
        .fixedSize()
    }
}

extension View {
    /// Keep the title accessible in icon mode and share the app's delayed help.
    func adaptiveAction(_ title: String, help: String) -> some View {
        labelStyle(ActionLabelStyle()).actionHelp(title, detail: help)
    }

    func actionHelp(_ title: String, detail: String) -> some View {
        background(ActionHelpAnchor(title: L(title), detail: L(detail)))
            .accessibilityLabel(L(title)).accessibilityHint(L(detail))
    }

    /// Informational help preserves the control's own accessible name.
    /// A failure's raw text loses the line the core writes for the app (`@problem {…}`).
    func appHelp(_ text: String) -> some View {
        let text = NoticeCatalog.peopleLines(text)
        return background(ActionHelpAnchor(title: "", detail: L(text)))
            .accessibilityHint(L(text))
    }
}

private struct ActionHelpAnchor: NSViewRepresentable {
    @Environment(\.pageActive) private var pageActive
    let title: String
    let detail: String

    func makeNSView(context: Context) -> ActionHelpAnchorView { ActionHelpAnchorView() }
    func updateNSView(_ view: ActionHelpAnchorView, context: Context) {
        view.update(title: title, detail: detail, active: pageActive)
    }
    static func dismantleNSView(_ view: ActionHelpAnchorView, coordinator: ()) { view.endHover() }
}

/// Tracking areas still work on disabled controls and do not intercept clicks.
final class ActionHelpAnchorView: NSView {
    private var tracking: NSTrackingArea?
    private var title = ""
    private var detail = ""
    private var hovering = false
    private var active = true

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(title: String, detail: String, active: Bool = true) {
        self.active = active
        if !active { endHover() }
        guard self.title != title || self.detail != detail else { return }
        self.title = title; self.detail = detail
        if hovering { ActionHelpPresenter.shared.refresh(from: self, title: title, detail: detail) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }

    override func mouseEntered(with event: NSEvent) { track(event) }
    override func mouseMoved(with event: NSEvent) { track(event) }
    override func mouseExited(with event: NSEvent) { endHover() }

    private func track(_ event: NSEvent) {
        guard active, event.window === window, !isHiddenOrHasHiddenAncestor,
              bounds.intersection(visibleRect).contains(convert(event.locationInWindow, from: nil)) else { endHover(); return }
        if !hovering || !ActionHelpPresenter.shared.isTracking(from: self) { beginHover() }
    }

    func beginHover() {
        guard active, !isHiddenOrHasHiddenAncestor,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { endHover(); return }
        hovering = true
        ActionHelpPresenter.shared.show(from: self, title: title, detail: detail)
    }

    func endHover() {
        hovering = false
        ActionHelpPresenter.shared.hide(from: self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { endHover() }
    }
}

/// A mouse-transparent child window escapes card clipping, stays on screen, and
/// never expands the control's hit target over a neighbouring action.
@MainActor final class ActionHelpPresenter {
    /// Runs `action` after a delay and returns how to cancel it. The app waits on the clock;
    /// tests pass one they fire by hand, so no result depends on how busy the machine is.
    typealias Schedule = @MainActor (Duration, @escaping @MainActor () -> Void) -> @MainActor () -> Void
    nonisolated static let afterDelay: Schedule = { delay, action in
        let task = Task { @MainActor in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            action()
        }
        return { task.cancel() }
    }
    /// One for the app; tests install their own with a hand-driven schedule.
    static var shared = ActionHelpPresenter()
    nonisolated static let hoverDelay: Duration = .milliseconds(1500)
    private let delay: Duration
    private let schedule: Schedule
    private weak var anchor: NSView?
    private var panel: NSPanel?
    /// Cancels the wait before the hint appears.
    private var pending: (@MainActor () -> Void)?
    private var title = ""
    private var detail = ""
    private var eventMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private(set) var visibleTitle: String?
    private(set) var visibleDetail: String?

    init(delay: Duration = ActionHelpPresenter.hoverDelay, schedule: @escaping Schedule = ActionHelpPresenter.afterDelay) {
        self.delay = delay; self.schedule = schedule
    }

    /// Includes the waiting period, so mouse movement does not restart its timer.
    func isTracking(from source: NSView) -> Bool { anchor === source }

    /// Every hint as shown: what the person hid stays hidden on hover too, a raw error included
    /// (`PrivacyDisplay.redact`, the choice read when the hint opens).
    static func shown(_ title: String, _ detail: String) -> (String, String) {
        let privacy = PrivacyDisplay.current()
        return (privacy.redact(title), privacy.redact(detail))
    }

    func refresh(from anchor: NSView, title: String, detail: String) {
        // A click may already have dismissed the hint while the pointer remains
        // inside the button. Its new state must not immediately reopen the hint.
        guard self.anchor === anchor else { return }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { hide(); return }
        (self.title, self.detail) = Self.shown(title, detail)
        if panel != nil { present() }
    }

    func show(from anchor: NSView, title: String, detail: String) {
        guard let window = anchor.window, !anchor.isHiddenOrHasHiddenAncestor,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { hide(from: anchor); return }
        if self.anchor === anchor { refresh(from: anchor, title: title, detail: detail); return }
        if let current = self.anchor, current !== anchor, current.window === window {
            let currentRect = current.convert(current.bounds.intersection(current.visibleRect), to: nil)
            let nextRect = anchor.convert(anchor.bounds.intersection(anchor.visibleRect), to: nil)
            // A row's general help must not replace a more specific control inside it.
            if nextRect.contains(currentRect), nextRect.width * nextRect.height > currentRect.width * currentRect.height { return }
        }
        hide()
        self.anchor = anchor
        (self.title, self.detail) = Self.shown(title, detail)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .mouseExited, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            if [.mouseMoved, .mouseEntered, .mouseExited, .leftMouseDragged].contains(event.type) {
                self?.dismissIfOutside(screenPoint: NSEvent.mouseLocation)
            } else { self?.hide() }
            return event
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification, NSWindow.willMoveNotification, NSWindow.willStartLiveResizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hide() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        })
        if delay == .zero { present() }
        else {
            pending = schedule(delay) { [weak self] in self?.present() }
        }
    }

    private func present() {
        guard let anchor, let window = anchor.window, !anchor.isHiddenOrHasHiddenAncestor else { hide(); return }
        // Not while another window is key: ordering a help panel front orders its parent window
        // with it, so help for a window left behind (the pointer still on the 面板 button that
        // opened the panel) brought that window back over the panel (test VM).
        if let key = NSApp.keyWindow, key !== window, key !== panel { hide(); return }
        pending = nil
        visibleTitle = title.isEmpty ? nil : title
        visibleDetail = detail.isEmpty || detail == title ? nil : detail
        if panel == nil {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
            panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = true
            self.panel = panel
        }
        panel?.appearance = window.effectiveAppearance
        render(title: title, detail: visibleDetail)
        if let panel {
            if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
            panel.orderFront(nil)
        }
    }

    /// Tracking exits can be lost when SwiftUI swaps or moves a page under the pointer.
    func dismissIfOutside(screenPoint: NSPoint) {
        guard let anchor, let window = anchor.window, !anchor.isHiddenOrHasHiddenAncestor,
              anchor.bounds.intersection(anchor.visibleRect).contains(anchor.convert(window.convertPoint(fromScreen: screenPoint), from: nil)) else {
            hide(); return
        }
    }

    func hide(from source: NSView? = nil) {
        if let source, anchor !== source { return }
        pending?(); pending = nil
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }; eventMonitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers = []
        if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil) }
        panel = nil; anchor = nil; visibleTitle = nil; visibleDetail = nil
        title = ""; detail = ""
    }

    private func render(title: String, detail: String?) {
        guard let panel, let anchor, let window = anchor.window else { return }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screen = window.screen?.visibleFrame ?? rect.insetBy(dx: -400, dy: -400)
        let limit = NSSize(width: min(380, screen.width - 16), height: screen.height - 16)
        // A help window owns its frame. A hosting controller's intrinsic-size and
        // window constraint passes can feed back into one another on macOS.
        let bubble = ActionHelpBubble(title: title, detail: detail, limit: limit)
        let size = bubble.frame.size
        panel.contentView = bubble
        let x = min(max(rect.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
        let below = rect.minY - size.height - 6
        let y = below >= screen.minY + 8 ? below : min(rect.maxY + 6, screen.maxY - size.height - 8)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
    }
}

/// Manually sized text avoids SwiftUI intrinsic-size feedback in the floating panel.
/// Measurement and drawing share the same fonts, paragraph style and exact width.
private final class ActionHelpBubble: NSView {
    private let heading: NSAttributedString
    private let explanation: NSAttributedString
    private let headingRect: NSRect
    private let explanationRect: NSRect
    override var isFlipped: Bool { true }

    init(title: String, detail: String?, limit: NSSize) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        func text(_ value: String, weight: NSFont.Weight, color: NSColor) -> NSAttributedString {
            NSAttributedString(string: value, attributes: [.font: DS.appKitFont(.body, weight: weight),
                                                         .foregroundColor: color, .paragraphStyle: style])
        }
        heading = text(title, weight: .medium, color: NSColor(DS.ink))
        explanation = text(detail ?? "", weight: .regular, color: NSColor(DS.ink2))
        // Measure explicit lines first. A short hint gets its natural width, with
        // two extra points for glyph overhang and fractional-pixel rounding.
        let naturalWidth = [heading, explanation].filter { $0.length > 0 }.flatMap { value in
            value.string.components(separatedBy: "\n").map { line in
                NSAttributedString(string: line, attributes: value.attributes(at: 0, effectiveRange: nil)).size().width
            }
        }.max() ?? 0
        let width = min(limit.width, ceil(naturalWidth) + 26)
        let textWidth = max(1, width - 24)
        func height(_ value: NSAttributedString) -> CGFloat {
            guard value.length > 0 else { return 0 }
            return ceil(value.boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        }
        let headingHeight = min(height(heading), max(0, limit.height - 24))
        let gap: CGFloat = heading.length > 0 && explanation.length > 0 ? 5 : 0
        let detailHeight = min(height(explanation), max(0, limit.height - 24 - headingHeight - gap))
        headingRect = NSRect(x: 12, y: 12, width: textWidth, height: headingHeight)
        explanationRect = NSRect(x: 12, y: 12 + headingHeight + gap, width: textWidth, height: detailHeight)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24 + headingHeight + gap + detailHeight))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.375, dy: 0.375), xRadius: DS.smallRadius, yRadius: DS.smallRadius)
        NSColor(DS.floating).setFill(); path.fill()
        NSColor(DS.hairline).setStroke(); path.lineWidth = 0.75; path.stroke()
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        heading.draw(with: headingRect, options: options)
        explanation.draw(with: explanationRect, options: options)
    }
}
