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
    /// Keep the title accessible in icon mode, and use one two-stage hint instead
    /// of competing with the delayed system tooltip installed by `.help`.
    func adaptiveAction(_ title: String, help: String) -> some View {
        labelStyle(ActionLabelStyle()).actionHelp(title, detail: help)
    }

    func actionHelp(_ title: String, detail: String) -> some View {
        background(ActionHelpAnchor(title: L(title), detail: L(detail)))
            .accessibilityLabel(L(title)).accessibilityHint(L(detail))
    }
}

private struct ActionHelpAnchor: NSViewRepresentable {
    let title: String
    let detail: String

    func makeNSView(context: Context) -> ActionHelpAnchorView { ActionHelpAnchorView() }
    func updateNSView(_ view: ActionHelpAnchorView, context: Context) {
        view.update(title: title, detail: detail)
    }
    static func dismantleNSView(_ view: ActionHelpAnchorView, coordinator: ()) { view.endHover() }
}

/// Tracking areas still work on disabled controls and do not intercept clicks.
final class ActionHelpAnchorView: NSView {
    private var tracking: NSTrackingArea?
    private var title = ""
    private var detail = ""
    private var hovering = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(title: String, detail: String) {
        guard self.title != title || self.detail != detail else { return }
        self.title = title; self.detail = detail
        if hovering { ActionHelpPresenter.shared.refresh(from: self, title: title, detail: detail) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
    }

    override func mouseEntered(with event: NSEvent) { beginHover() }
    override func mouseExited(with event: NSEvent) { endHover() }

    func beginHover() {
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
    private var pending: Task<Void, Never>?
    private var eventMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private(set) var visibleTitle: String?
    private(set) var visibleDetail: String?

    func refresh(from anchor: NSView, title: String, detail: String) {
        // A click may already have dismissed the hint while the pointer remains
        // inside the button. Its new state must not immediately reopen the hint.
        guard self.anchor === anchor else { return }
        show(from: anchor, title: title, detail: detail)
    }

    func show(from anchor: NSView, title: String, detail: String, delay: Duration = .milliseconds(650)) {
        hide()
        guard let window = anchor.window, !title.isEmpty else { return }
        self.anchor = anchor
        visibleTitle = title
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = true
        panel.appearance = window.effectiveAppearance
        self.panel = panel
        render(title: title, detail: nil)
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            self?.hide(); return event
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification, NSWindow.willMoveNotification, NSWindow.willStartLiveResizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.hide() }
            })
        }
        guard !detail.isEmpty, detail != title else { return }
        pending = Task { [weak self, weak anchor] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self, let anchor, self.anchor === anchor, anchor.window != nil else { return }
            self.visibleDetail = detail
            self.render(title: title, detail: detail)
        }
    }

    func hide(from source: NSView? = nil) {
        if let source, anchor !== source { return }
        pending?.cancel(); pending = nil
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }; eventMonitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers = []
        if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil) }
        panel = nil; anchor = nil; visibleTitle = nil; visibleDetail = nil
    }

    private func render(title: String, detail: String?) {
        guard let panel, let anchor, let window = anchor.window else { return }
        let content = NSHostingView(rootView: ActionHelpBubble(title: title, detail: detail))
        panel.contentView = content
        let size = content.fittingSize
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let screen = window.screen?.visibleFrame ?? rect.insetBy(dx: -400, dy: -400)
        let x = min(max(rect.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
        let below = rect.minY - size.height - 6
        let y = below >= screen.minY + 8 ? below : min(rect.maxY + 6, screen.maxY - size.height - 8)
        panel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
    }
}

private struct ActionHelpBubble: View {
    let title: String
    let detail: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(DS.smallStrong)
            if let detail { Text(detail).font(DS.caption).foregroundStyle(DS.ink2).frame(maxWidth: 280, alignment: .leading) }
        }
        .foregroundStyle(DS.ink).padding(10)
        .background(DS.surface, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(DS.stroke, lineWidth: 0.5))
        .fixedSize()
    }
}
