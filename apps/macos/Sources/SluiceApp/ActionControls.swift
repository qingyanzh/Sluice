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
        HStack(spacing: 6) {
            configuration.icon
            if !compact { configuration.title }
        }
        .fixedSize()
    }
}

extension View {
    /// Keep the title accessible in icon mode and share the app's immediate help.
    func adaptiveAction(_ title: String, help: String) -> some View {
        labelStyle(ActionLabelStyle()).actionHelp(title, detail: help)
    }

    func actionHelp(_ title: String, detail: String) -> some View {
        background(ActionHelpAnchor(title: L(title), detail: L(detail)))
            .accessibilityLabel(L(title)).accessibilityHint(L(detail))
    }

    /// Informational help preserves the control's own accessible name.
    func appHelp(_ text: String) -> some View {
        background(ActionHelpAnchor(title: "", detail: L(text)))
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
        if !hovering || !ActionHelpPresenter.shared.isShowing(from: self) { beginHover() }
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
    static let shared = ActionHelpPresenter()
    private weak var anchor: NSView?
    private var panel: NSPanel?
    private var eventMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private(set) var visibleTitle: String?
    private(set) var visibleDetail: String?

    func isShowing(from source: NSView) -> Bool { anchor === source }

    func refresh(from anchor: NSView, title: String, detail: String) {
        // A click may already have dismissed the hint while the pointer remains
        // inside the button. Its new state must not immediately reopen the hint.
        guard self.anchor === anchor else { return }
        show(from: anchor, title: title, detail: detail)
    }

    func show(from anchor: NSView, title: String, detail: String) {
        guard let window = anchor.window, !anchor.isHiddenOrHasHiddenAncestor,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { hide(from: anchor); return }
        if let current = self.anchor, current !== anchor, current.window === window {
            let currentRect = current.convert(current.bounds.intersection(current.visibleRect), to: nil)
            let nextRect = anchor.convert(anchor.bounds.intersection(anchor.visibleRect), to: nil)
            // A row's general help must not replace a more specific control inside it.
            if nextRect.contains(currentRect), nextRect.width * nextRect.height > currentRect.width * currentRect.height { return }
        }
        hide()
        self.anchor = anchor
        visibleTitle = title.isEmpty ? nil : title
        visibleDetail = detail.isEmpty || detail == title ? nil : detail
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = true
        panel.appearance = window.effectiveAppearance
        self.panel = panel
        render(title: title, detail: visibleDetail)
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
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
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }; eventMonitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers = []
        if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil) }
        panel = nil; anchor = nil; visibleTitle = nil; visibleDetail = nil
    }

    private func render(title: String, detail: String?) {
        guard let panel, let anchor, let window = anchor.window else { return }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screen = window.screen?.visibleFrame ?? rect.insetBy(dx: -400, dy: -400)
        let limit = NSSize(width: min(380, screen.width - 16), height: screen.height - 16)
        let controller = NSHostingController(rootView: ActionHelpBubble(title: title, detail: detail, maxLines: max(1, Int((limit.height - 100) / 16))))
        controller.sizingOptions = []
        let fitted = controller.sizeThatFits(in: limit)
        let size = NSSize(width: ceil(min(fitted.width, limit.width)), height: ceil(min(fitted.height, limit.height)))
        panel.contentViewController = controller
        let x = min(max(rect.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
        let below = rect.minY - size.height - 6
        let y = below >= screen.minY + 8 ? below : min(rect.maxY + 6, screen.maxY - size.height - 8)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
    }
}

private struct ActionHelpBubble: View {
    let title: String
    let detail: String?
    let maxLines: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !title.isEmpty { Text(title).font(DS.smallStrong).lineLimit(3).fixedSize(horizontal: false, vertical: true) }
            if let detail { Text(detail).font(DS.small).foregroundStyle(DS.ink2).lineLimit(maxLines).fixedSize(horizontal: false, vertical: true) }
        }
        .foregroundStyle(DS.ink).padding(12)
        .background(DS.floating, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.75))
        .fixedSize(horizontal: false, vertical: true)
    }
}
