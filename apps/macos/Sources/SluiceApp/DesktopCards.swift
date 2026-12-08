import AppKit
import Combine
import SluiceClaudeShared
import SluiceCodexShared
import SwiftUI

/// The page-header switch for a desktop card (the guard and account pages), the same pill as
/// the toolbar's system proxy and enhanced mode switches. Shares the setting with Settings.
struct DesktopCardToggle: View {
    let kind: DesktopCardKind
    @AppStorage private var on: Bool

    init(kind: DesktopCardKind) {
        self.kind = kind
        _on = AppStorage(wrappedValue: false, kind.enabledKey)
    }

    var body: some View {
        TogglePill(title: L("桌面卡片"), icon: "rectangle.on.rectangle", on: on) { on.toggle() }
            .appHelp(L(on ? "隐藏桌面上的\(L(kind.title))" : "在桌面显示\(L(kind.title))"))
    }
}

/// The desktop card switch as a window toolbar item: a state button, the accent while the card
/// shows (docs/design-system.md 9.1).
struct DesktopCardToolbarToggle: View {
    let kind: DesktopCardKind
    @AppStorage private var on: Bool
    init(kind: DesktopCardKind) {
        self.kind = kind
        _on = AppStorage(wrappedValue: false, kind.enabledKey)
    }
    var body: some View {
        PageStateButton(title: "桌面卡片", symbol: "rectangle.on.rectangle", on: on,
                        help: L(on ? "隐藏桌面上的\(L(kind.title))" : "在桌面显示\(L(kind.title))")) { on.toggle() }
    }
}

/// Opens Sluice's windows from places outside its SwiftUI scenes (the desktop cards).
@MainActor enum AppWindows {
    /// The panel window (⌥⌘R), brought to the front if it is open.
    static var showPanel: (() -> Void)?
    static var showPane: ((Pane?) -> Void)?
    /// The settings window on one subject (设置 → 扩展 manages the accounts).
    static var showSettings: ((SettingsWindowPane) -> Void)?
    /// The getting-started guide window (`GuideWindow`).
    static var showGuide: (() -> Void)?
}

/// The cards Sluice can pin to the desktop. Each has its own switch, size and place.
enum DesktopCardKind: String, CaseIterable, Identifiable {
    case guardStatus = "guard", accounts
    var id: String { rawValue }
    var enabledKey: String { "desktopCard.\(rawValue).enabled" }
    var sizeKey: String { "desktopCard.\(rawValue).size" }
    var originKey: String { "desktopCard.\(rawValue).origin" }
    /// Above every window (true) or on the desktop, under them (false, the default).
    var floatingKey: String { "desktopCard.\(rawValue).floating" }
    var title: String { self == .guardStatus ? "出口守护卡片" : "账号卡片" }
}

/// Sizes on the desktop widget grid: macOS lays widgets out in 180 pt cells (a medium widget
/// spans two cells, a large one two by two) and draws each inset in its cell, so cards built
/// the same way line up with the system's widgets. There is no small card: two services and
/// their quotas do not read well in one cell.
enum DesktopCardSize: String, CaseIterable, Hashable {
    case medium, large
    var title: String { self == .medium ? "中" : "大" }
    /// One grid cell, as the system's widget windows measure.
    static let cell: CGFloat = 180
    /// A widget's inset in its cell; twice this is the gap between neighbouring widgets.
    static let inset: CGFloat = 8
    /// Inside a card, as in a widget.
    static let padding: CGFloat = 16
    /// Between cards when a dragged card snaps.
    static var gap: CGFloat { inset * 2 }
    /// Transparent room around the card for its shadow.
    static let margin: CGFloat = 18
    var cells: (width: CGFloat, height: CGFloat) { self == .medium ? (2, 1) : (2, 2) }
    var size: CGSize {
        CGSize(width: Self.cell * cells.width - Self.inset * 2, height: Self.cell * cells.height - Self.inset * 2)
    }
    /// The content area inside the card's padding.
    var content: CGSize { CGSize(width: size.width - Self.padding * 2, height: size.height - Self.padding * 2) }
}

/// A card on the desktop: above the desktop icons, below every app window, on every Space.
/// It never takes focus from the app in front, and it is moved by dragging its background.
final class DesktopCardPanel: NSPanel {
    /// Called when a drag of the card ends, to snap it into line.
    var dragEnded: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 200),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        setFloating(false)
        isOpaque = false
        backgroundColor = .clear
        // The card draws its own shadow inside the panel's transparent margin.
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isFloatingPanel = false
        becomesKeyOnlyIfNeeded = true
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// On the desktop (under every window), or above every window, on every Space.
    func setFloating(_ floating: Bool) {
        level = floating ? .floating : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        collectionBehavior = floating ? [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
                                      : [.canJoinAllSpaces, .stationary, .ignoresCycle]
    }

    /// The card itself, without the shadow margin.
    var cardFrame: NSRect { frame.insetBy(dx: DesktopCardSize.margin, dy: DesktopCardSize.margin) }
}

/// The system's own desktop widgets, for lining cards up with them.
enum SystemWidgets {
    /// Each widget's visible card, in AppKit screen coordinates. Window bounds need no
    /// screen-recording permission.
    @MainActor static func cardFrames() -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
              let primary = NSScreen.screens.first?.frame else { return [] }
        return list.compactMap { window -> CGRect? in
            guard window[kCGWindowOwnerName as String] as? String == "Notification Center",
                  (window[kCGWindowLayer as String] as? Int ?? 0) < 0,
                  let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"], let width = bounds["Width"], let height = bounds["Height"],
                  width <= DesktopCardSize.cell * 4, height <= DesktopCardSize.cell * 4 else { return nil }
            let flipped = CGRect(x: x, y: primary.maxY - y - height, width: width, height: height)
            return flipped.insetBy(dx: DesktopCardSize.inset, dy: DesktopCardSize.inset)
        }
    }
}

/// Shows, hides and places the desktop cards as their switches change.
@MainActor final class DesktopCards {
    static let shared = DesktopCards()
    private var panels: [DesktopCardKind: DesktopCardPanel] = [:]
    private var tokens: [DesktopCardKind: [NSObjectProtocol]] = [:]
    private weak var core: Core?
    private var defaultsObserver: AnyCancellable?
    private var screensObserver: AnyCancellable?
    private let defaults = UserDefaults.standard
    /// The card's top-left corner, kept while SwiftUI resizes the panel to its content.
    private var topLeft: [DesktopCardKind: NSPoint] = [:]

    func install(core: Core) {
        guard E2ELaunch.current == nil else { return }
        self.core = core
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.apply() } }
        }
        if screensObserver == nil {
            // A display unplugged or rearranged: bring back cards left off every screen.
            screensObserver = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in MainActor.assumeIsolated { self?.bringBackStrandedCards() } }
        }
        apply()
    }

    static func isEnabled(_ kind: DesktopCardKind, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: kind.enabledKey)
    }

    static func setEnabled(_ kind: DesktopCardKind, _ on: Bool, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: kind.enabledKey)
    }

    static func size(_ kind: DesktopCardKind, defaults: UserDefaults = .standard) -> DesktopCardSize {
        DesktopCardSize(rawValue: defaults.string(forKey: kind.sizeKey) ?? "") ?? .medium
    }

    func apply() {
        guard let core else { return }
        for kind in DesktopCardKind.allCases {
            panels[kind]?.setFloating(defaults.bool(forKey: kind.floatingKey))
            // The accounts card belongs to the accounts feature (设置 → 扩展).
            let on = Self.isEnabled(kind, defaults: defaults) && (kind != .accounts || OptionalFeature.accounts.isOn(defaults))
            if on, panels[kind] == nil { show(kind, core: core) }
            else if !on, let panel = panels.removeValue(forKey: kind) {
                tokens.removeValue(forKey: kind)?.forEach(NotificationCenter.default.removeObserver)
                panel.orderOut(nil)
            }
        }
    }

    private func bringBackStrandedCards() {
        for (kind, panel) in panels where !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.cardFrame) }) {
            let corner = defaultTopLeft(kind)
            topLeft[kind] = corner
            panel.setFrameTopLeftPoint(corner)
        }
    }

    private func show(_ kind: DesktopCardKind, core: Core) {
        let panel = DesktopCardPanel()
        panel.setFloating(defaults.bool(forKey: kind.floatingKey))
        let controller = NSHostingController(rootView: DesktopCardRoot(kind: kind).environment(core))
        controller.sizingOptions = [.preferredContentSize]
        panel.contentViewController = controller
        panel.setContentSize(controller.view.fittingSize)
        let corner = savedTopLeft(kind) ?? defaultTopLeft(kind)
        topLeft[kind] = corner
        panel.setFrameTopLeftPoint(corner)
        panel.dragEnded = { [weak self, weak panel] in
            MainActor.assumeIsolated { if let panel { self?.snap(kind, panel) } }
        }
        let center = NotificationCenter.default
        tokens[kind] = [
            center.addObserver(forName: NSWindow.didResizeNotification, object: panel, queue: .main) { [weak self] _ in
                // The resize arrives inside a Core Animation commit: moving the window there
                // opens a second transaction (AppKit logs it), so move it on the next turn.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let corner = self?.topLeft[kind], panel.frame.origin.y + panel.frame.height != corner.y || panel.frame.minX != corner.x else { return }
                        panel.setFrameTopLeftPoint(corner)
                    }
                }
            },
            center.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    let corner = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
                    self?.topLeft[kind] = corner
                    self?.defaults.set("\(Int(corner.x)),\(Int(corner.y))", forKey: kind.originKey)
                }
            },
        ]
        panels[kind] = panel
        panel.orderFrontRegardless()
    }

    /// Lines a dropped card up with the system's widgets, the other card and the screen edges.
    private func snap(_ kind: DesktopCardKind, _ panel: DesktopCardPanel) {
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let others = panels.filter { $0.key != kind }.map { $0.value.cardFrame } + SystemWidgets.cardFrames()
        let card = panel.cardFrame
        let origin = Self.snapped(card, to: others, in: screen.visibleFrame)
        guard origin != card.origin else { return }
        let target = NSRect(origin: NSPoint(x: origin.x - DesktopCardSize.margin, y: origin.y - DesktopCardSize.margin), size: panel.frame.size)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(target, display: true)
        }
    }

    /// Where `card` (bottom-left origin) goes: each axis moves to the nearest aligned or
    /// stacked position next to another card or widget, or to the screen's inset edge.
    nonisolated static func snapped(_ card: CGRect, to others: [CGRect], in screen: CGRect,
                                    gap: CGFloat = DesktopCardSize.gap, threshold: CGFloat = 14) -> CGPoint {
        func nearest(_ value: CGFloat, _ targets: [CGFloat]) -> CGFloat {
            guard let best = targets.min(by: { abs($0 - value) < abs($1 - value) }), abs(best - value) <= threshold else { return value }
            return best
        }
        var xs = [screen.minX + gap, screen.maxX - gap - card.width]
        var ys = [screen.minY + gap, screen.maxY - gap - card.height]
        for other in others {
            xs += [other.minX, other.maxX - card.width, other.maxX + gap, other.minX - gap - card.width]
            ys += [other.minY, other.maxY - card.height, other.minY - gap - card.height, other.maxY + gap]
        }
        return CGPoint(x: nearest(card.minX, xs), y: nearest(card.minY, ys))
    }

    nonisolated static func initialFrame(size: CGSize, occupied: [CGRect], in screen: CGRect) -> CGRect {
        let gap = DesktopCardSize.gap
        var frame = CGRect(x: screen.maxX - gap - size.width, y: screen.maxY - gap - size.height, width: size.width, height: size.height)
        while let obstacle = occupied.first(where: { $0.intersects(frame) }) {
            frame.origin.y = obstacle.minY - gap - size.height
            if frame.minY < screen.minY + gap {
                frame.origin.x = occupied.map(\.minX).min()! - gap - size.width
                frame.origin.y = screen.maxY - gap - size.height
            }
        }
        return frame
    }

    private func savedTopLeft(_ kind: DesktopCardKind) -> NSPoint? {
        guard let text = defaults.string(forKey: kind.originKey) else { return nil }
        let parts = text.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        let point = NSPoint(x: parts[0], y: parts[1])
        // A display that is gone takes its cards' places with it.
        return NSScreen.screens.contains { $0.frame.insetBy(dx: -1, dy: -1).contains(NSPoint(x: point.x + 40, y: point.y - 40)) } ? point : nil
    }

    /// Top right of the main display, a gap from the edges; the account card sits under the guard card.
    private func defaultTopLeft(_ kind: DesktopCardKind) -> NSPoint {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin = DesktopCardSize.margin
        let size = Self.size(kind, defaults: defaults).size
        let frame = Self.initialFrame(size: size, occupied: panels.values.map(\.cardFrame), in: visible)
        return NSPoint(x: frame.minX - margin, y: frame.maxY + margin)
    }
}

/// One card: its content at the chosen size, on the card surface, with its own menu.
struct DesktopCardRoot: View {
    let kind: DesktopCardKind
    @AppStorage private var size: DesktopCardSize
    @AppStorage private var floating: Bool
    @AppStorage("appearance") private var appearance = Appearance.system
    @State private var hovering = false

    init(kind: DesktopCardKind) {
        self.kind = kind
        _size = AppStorage(wrappedValue: .medium, kind.sizeKey)
        _floating = AppStorage(wrappedValue: false, kind.floatingKey)
    }

    var body: some View {
        Group {
            switch kind {
            case .guardStatus: GuardDesktopCard(size: size)
            case .accounts: AccountsDesktopCard(size: size)
            }
        }
        // A click anywhere that is not a control opens the page with the details.
        .contentShape(Rectangle())
        .onTapGesture { kind == .guardStatus ? AppWindows.showPane?(.egressGuard) : AppWindows.showSettings?(.features) }
        .modifier(DesktopCardSurface(kind: kind, size: size))
        // The pin: shown under the pointer, or always while the card floats above windows.
        .overlay(alignment: .topTrailing) {
            if hovering || floating {
                Button { floating.toggle() } label: {
                    Image(systemName: floating ? "pin.fill" : "pin")
                        .foregroundStyle(floating ? DS.accent : DS.ink2)
                        .rotationEffect(.degrees(45))
                }
                // The system's round glass button, as every icon-only control.
                .buttonStyle(RoundIconStyle())
                .actionHelp(floating ? "固定在窗口上方，点按放回桌面" : "放在桌面，点按固定到窗口上方", detail: "")
                // On the card's corner, in the shadow margin, so it never covers the content.
                .offset(x: 7, y: -7)
                .transition(.opacity)
            }
        }
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hovering = inside } }
        // Room for the card's shadow inside the transparent panel.
        .padding(DesktopCardSize.margin)
        .contextMenu {
            Picker("大小", selection: $size) {
                ForEach(DesktopCardSize.allCases, id: \.self) { Text(L($0.title)).tag($0) }
            }
            Toggle("固定在窗口上方", isOn: $floating)
            Divider()
            ContextCommands([.command(.openGuardPage), .command(.openAccounts), .command(.hideCard)], cardCommands)
        }
        .themeRoot()
        .tint(DS.accent)
    }
}

extension DesktopCardRoot {
    /// The card's right-click commands; its size and floating are its own view options.
    var cardCommands: CommandSet {
        var set = CommandSet()
        if kind == .guardStatus { set.set(.openGuardPage) { AppWindows.showPane?(.egressGuard) } }
        else { set.set(.openAccounts) { AppWindows.showSettings?(.features) } }
        set.set(.hideCard) { DesktopCards.setEnabled(kind, false) }
        return set
    }
}

/// The card's own surface. Clear: a solid card like those in the window (frosted glass over a busy
/// wallpaper reads poorly; the state lives in its badge). Aurora: the guard card is a gradient in
/// the colour of its state, like a widget; the account card stays a card holding coloured tiles.
struct DesktopCardSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let kind: DesktopCardKind
    let size: DesktopCardSize
    @Environment(Core.self) private var core
    @ObservedObject private var state = EgressGuardState.shared
    func body(content: Content) -> some View {
        // The same card in both looks: dark mode changes colours, not layout.
        content
            .frame(width: size.content.width, height: size.content.height, alignment: .topLeading)
            .padding(DesktopCardSize.padding)
            .background(WindowDragArea())
            .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
            .glass()
    }
}

/// Lets the card's background move the panel (it has no title bar); dropping it snaps it.
private struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            window.performDrag(with: event)
            (window as? DesktopCardPanel)?.dragEnded?()
        }
        override var mouseDownCanMoveWindow: Bool { true }
    }
    func makeNSView(context: Context) -> DragView { DragView() }
    func updateNSView(_ view: DragView, context: Context) {}
}

/// A row that opens something: content, then a faint chevron.
private struct OpensRow<Content: View>: View {
    let help: String
    let action: () -> Void
    @ViewBuilder var content: Content
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                content
                Image(systemName: "chevron.right").font(DS.footnote).fontWeight(.semibold).heroSecondary(DS.ink3)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .appHelp(L(help))
    }
}

// MARK: Egress guard

/// The guard at a glance. Medium: the state and the block count, each service's state as a
/// chip, and the newest refusal. Large: the full state line, a row per service and the last
/// three refusals. Refusals open in the panel.
struct GuardDesktopCard: View {
    @Environment(Core.self) private var core
    @ObservedObject private var state = EgressGuardState.shared
    let size: DesktopCardSize

    var body: some View {
        let settings = core.guardSettings
        let overall = EgressGuardPresentation.overall(settings, core: core, state: state)
        VStack(alignment: .leading, spacing: size == .medium ? 8 : 16) {
            header(overall, settings: settings)
            if settings.entries.isEmpty {
                Text("选择服务并指定允许的出口 IP").font(DS.body).heroSecondary(DS.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("添加守护") { AppWindows.showPane?(.egressGuard) }.glassButton(prominent: true)
            } else if size == .medium {
                chips(settings.entries)
                Spacer(minLength: 0)
                latestLine
            } else {
                Text(overall.subline).font(DS.footnote).heroSecondary(DS.ink2).lineLimit(1).padding(.top, -8)
                rows(settings.entries)
                Spacer(minLength: 0)
                refusals
            }
        }
        .task(id: core.state) {
            guard core.state == .running else { return }
            while !Task.isCancelled {
                await core.refreshGuardStatus()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .appTypesetting()
    }

    // Saturating sum, clamped into Int: counters come from the core and must not trap here.
    private var blocked: Int { Int(clamping: state.status?.totalBlocked ?? 0) }
    private var held: Int { Int(clamping: state.status?.totalHeld ?? 0) }

    /// The line where the newest refusal would be, when there is none. While layers 1–3 fail
    /// it names the network's state in the verdict's own short words (the sidebar's line,
    /// `NetworkVerdictPresentation.waitingTitle`) and what the guard does meanwhile. A failed
    /// exit is not a network outage: the requests it held are counted instead.
    static func quietLine(_ verdict: NetworkVerdictPresentation, held: Int) -> String {
        if verdict.networkDown, let waiting = verdict.waitingTitle {
            return String(format: L("%@，未验证的连接继续暂停"), waiting)
        }
        return held > 0 ? String(format: L("%lld 次因无法验证出口暂停，未放行"), held) : L("最近没有拦截")
    }

    private func header(_ overall: EgressGuardPresentation.Overall, settings: EgressGuardSettings) -> some View {
        HStack(alignment: .center, spacing: 12) {
            StateOrb(symbol: overall.icon, tone: overall.tone, pulsing: overall.protecting, size: size == .medium ? 30 : 36)
            VStack(alignment: .leading, spacing: 0) {
                Text("出口守护").font(DS.footnote).heroSecondary(DS.ink3)
                Text(L(overall.title)).font(DS.heading).lineLimit(1)
                    .contentTransition(.opacity).animation(DS.spring, value: overall.title)
            }
            Spacer(minLength: 8)
            if !settings.entries.isEmpty {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(blocked)").font(size == .medium ? DS.figureSmall : DS.figure)
                        .heroSecondary(blocked > 0 ? DS.ink : DS.ink3)
                        .liveFigure(Double(blocked))
                    Text("次拦截").font(DS.footnote).heroSecondary(DS.ink3)
                }
            }
        }
    }

    /// Two columns of service chips: icon, name, a state dot. Four at most; more are counted.
    private func chips(_ entries: [EgressGuardSettings.Entry]) -> some View {
        let extra = max(0, entries.count - 4)
        let shown = Array(entries.prefix(extra > 0 ? 3 : 4))
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible())], alignment: .leading, spacing: 8) {
            ForEach(shown) { entry in
                let (text, tone) = EgressGuardPresentation.badge(state.status?.status(of: entry.name), running: core.state == .running, checking: state.checking, error: state.statusError, networkUnavailable: core.networkVerdict.networkDown)
                chip {
                    GuardIcon(entry: entry, size: 14)
                    Text(verbatim: L(entry.title)).font(DS.body).heroPrimary().lineLimit(1)
                    Spacer(minLength: 2)
                    Circle().fill(tone).frame(width: 6, height: 6)
                }
                .appHelp(L(entry.title) + " · " + L(text))
            }
            if extra > 0 {
                chip { Text(L("另有 \(extra + 1) 个服务")).font(DS.body).heroSecondary(DS.ink3).lineLimit(1); Spacer(minLength: 0) }
            }
        }
    }

    private func chip<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .padding(.horizontal, 8).frame(height: 24)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius - 2, style: .continuous))
    }

    @ViewBuilder private var latestLine: some View {
        if let block = visibleBlocks.first {
            OpensRow(help: "在面板中显示", action: { open(block) }) {
                Text("最近拦截").font(DS.footnote).heroSecondary(DS.ink3)
                Text(verbatim: block.host).font(DS.footnote).heroPrimary().lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(block.time).font(DS.footnote.monospacedDigit()).heroSecondary(DS.ink3)
            }
        } else if !core.networkVerdict.networkDown, held > 0 {
            Text(Self.quietLine(core.networkVerdict, held: held)).font(DS.footnote).heroSecondary(DS.ink3)
                .appHelp("节点或网络暂时无法完成出口检测时，受守护的请求会等待而不放行；这不是出口不符的拦截")
        } else {
            Text(Self.quietLine(core.networkVerdict, held: held)).font(DS.footnote).heroSecondary(DS.ink3)
        }
    }

    private func rows(_ entries: [EgressGuardSettings.Entry]) -> some View {
        let shown = Array(entries.prefix(entries.count > 5 ? 4 : 5))
        return VStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, entry in
                let (text, tone) = EgressGuardPresentation.badge(state.status?.status(of: entry.name), running: core.state == .running, checking: state.checking, error: state.statusError, networkUnavailable: core.networkVerdict.networkDown)
                HStack(spacing: 8) {
                    GuardIcon(entry: entry, size: 16)
                    Text(verbatim: L(entry.title)).font(DS.body).lineLimit(1)
                    Spacer(minLength: 4)
                    Circle().fill(tone).frame(width: 6, height: 6)
                    Text(L(text)).font(DS.footnote).heroSecondary(tone == DS.ink3 || tone == DS.ink2 ? DS.ink3 : tone).lineLimit(1)
                }
                .padding(.vertical, 8)
                if index < shown.count - 1 { Divider().opacity(0.4) }
            }
            if entries.count > shown.count {
                Divider().opacity(0.4)
                Text(L("另有 \(entries.count - shown.count) 个服务")).font(DS.footnote).heroSecondary(DS.ink3)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
            }
        }
    }

    private var visibleBlocks: [GuardStatus.Block] {
        (state.status?.guards ?? []).flatMap(\.recent)
            // Requests that only waited for an exit check are counted on their own line, not as refusals.
            .filter { !$0.heldForConnectivity }
            .sorted { $0.timeMs > $1.timeMs }
    }

    private var refusals: some View {
        let blocks = Array(visibleBlocks.prefix(3))
        return VStack(alignment: .leading, spacing: 8) {
            Text("最近拦截").font(DS.bodyStrong).heroSecondary(DS.ink3)
            if blocks.isEmpty {
                Text(Self.quietLine(core.networkVerdict, held: 0)).font(DS.footnote).heroSecondary(DS.ink3)
            }
            ForEach(blocks) { block in
                OpensRow(help: "在面板中显示", action: { open(block) }) {
                    Group {
                        if let url = block.appURL { Image(nsImage: AppLookup.icon(url.path)).resizable() }
                        else { Image(systemName: "app.dashed").heroSecondary(DS.ink3) }
                    }
                    .frame(width: 16, height: 16)
                    Text(verbatim: block.host).font(DS.body).heroPrimary().lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(block.time).font(DS.footnote.monospacedDigit()).heroSecondary(DS.ink3)
                }
            }
        }
    }

    private func open(_ block: GuardStatus.Block) {
        core.requestFocus = RequestFocus(requestID: block.requestID, host: block.host)
        core.showPanel(.recent)
    }
}

// MARK: Accounts

/// What is left of a quota as a ring: the percentage inside in the quota's colour, its short
/// name and reset under it.
struct QuotaRing: View {
    let quota: SavedAccountQuota
    var diameter: CGFloat = 50
    @Environment(\.onHero) private var onHero

    var body: some View {
        let left = quota.remaining.map { min(100, max(0, $0)) }
        let tint = onHero ? Color.white : quota.tint
        VStack(spacing: 4) {
            ZStack {
                Circle().stroke(onHero ? Color.white.opacity(0.22) : DS.quotaTrack, lineWidth: 5)
                if let left {
                    Circle().trim(from: 0, to: left / 100)
                        .stroke(tint, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(DS.spring, value: left)
                }
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text(left.map { String(format: "%.0f", $0) } ?? "—").font(DS.figureSmall).liveFigure(left ?? -1)
                    if left != nil { Text(verbatim: "%").font(DS.footnote).fontWeight(.semibold) }
                }
                .foregroundStyle(onHero ? Color.white : (left == nil ? DS.ink3 : DS.ink))
            }
            .frame(width: diameter, height: diameter)
            Text(verbatim: QuotaLine.shortTitle(quota)).font(DS.footnote).heroSecondary(DS.ink3).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .appHelp(quota.resetText(at: Date()) ?? quota.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(quota.title)
        .accessibilityValue(quota.remaining.map { String(format: L("剩余 %.0f%%"), $0) } ?? L("未获取"))
    }
}

/// A quota as one line: a dot in its colour, its name, a thin bar, what is left and when it resets.
struct QuotaLine: View {
    let quota: SavedAccountQuota
    @Environment(\.onHero) private var onHero

    static func shortTitle(_ quota: SavedAccountQuota) -> String {
        switch quota.windowMinutes {
        case 300: L("5 小时")
        case 10_080: L("本周")
        default: quota.title.replacingOccurrences(of: L("额度"), with: "").trimmingCharacters(in: .whitespaces)
        }
    }

    var body: some View {
        let left = quota.remaining.map { min(100, max(0, $0)) }
        let tint = onHero ? Color.white : quota.tint
        HStack(spacing: 8) {
            Circle().fill(left == nil ? DS.ink3 : tint).frame(width: 7, height: 7)
            Text(verbatim: Self.shortTitle(quota)).font(DS.bodyStrong).heroPrimary().frame(width: 52, alignment: .leading)
            GeometryReader { proxy in
                Capsule().fill(onHero ? Color.white.opacity(0.22) : DS.quotaTrack).overlay(alignment: .leading) {
                    if let left { Capsule().fill(tint).frame(width: max(3, proxy.size.width * left / 100)) }
                }
            }
            .frame(height: 4)
            Text(left.map { String(format: "%.0f%%", $0) } ?? "—").font(DS.bodyStrong.monospacedDigit())
                .foregroundStyle(left == nil ? DS.ink3 : tint).frame(width: 40, alignment: .trailing)
            TimelineView(.everyMinute) { _ in
                Text(verbatim: QuotaLine.reset(quota, now: Date())).font(DS.footnote.monospacedDigit()).heroSecondary(DS.ink3)
                    .frame(width: 64, alignment: .trailing).lineLimit(1)
            }
        }
        .appHelp(quota.resetText(at: Date()) ?? quota.title)
    }

    /// "2 小时 5 分" for the five-hour window, "周三 00:54" for the week.
    static func reset(_ quota: SavedAccountQuota, now: Date) -> String {
        guard let at = quota.resetsAt, at > now else { return " " }
        let minutes = Int(min(at.timeIntervalSince(now), 1e7) / 60)
        if minutes < 24 * 60 { return minutes >= 60 ? String(format: L("%lld 时 %lld 分"), minutes / 60, minutes % 60) : String(format: L("%lld 分钟"), minutes) }
        let formatter = DateFormatter()
        formatter.locale = Localization.isEnglish ? Locale(identifier: "en_US") : Locale(identifier: "zh_CN")
        formatter.setLocalizedDateFormatFromTemplate("EEE HH:mm")
        return formatter.string(from: at)
    }
}

/// A service's tokens on the account card as one quiet line: today and the last 7 days. The
/// detail (by day, model and account) is in the app, a click away.
struct TokenStrip: View {
    let tool: TokenTool
    @ObservedObject private var store = TokenUsageStore.shared

    var body: some View {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: store.now())
        let week = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let events = store.events[tool] ?? []
        let sum = { (from: Date) in
            store.derived("strip|\(tool)|\(from.timeIntervalSince1970)") {
                events.filter { $0.date >= from }.reduce(0) { let (v, o) = $0.addingReportingOverflow($1.counts.total); return o ? Int.max : v }
            }
        }
        HStack(spacing: 8) {
            Image(systemName: "sparkle").font(DS.footnote).fontWeight(.semibold).heroSecondary(DS.ink3)
            Text("今日").heroSecondary(DS.ink3)
            TokenAmount(text: TokenReport.tokens(sum(today)))
            Text("·").heroSecondary(DS.ink3)
            Text("近 7 天").heroSecondary(DS.ink3)
            TokenAmount(text: TokenReport.tokens(sum(week)))
            Spacer(minLength: 0)
        }
        .font(DS.footnote)
        .lineLimit(1)
        .appHelp(L("本机会话记录中的 Token 用量，点按卡片查看明细"))
        .task { if store.updatedAt == nil { await store.refresh() } }
    }
}

/// One account tool as the card shows it.
struct AccountSummary {
    /// One saved account of the service, as the account list shows it.
    struct Choice: Identifiable {
        let id: String
        let label: String
        let enabled: Bool
        var plan: String? = nil
        var quotas: [SavedAccountQuota] = []
        /// The account in use now: listed, ticked, not chosen again.
        var current = false
    }
    let tool: AccountTool
    let name: String
    let account: String
    let detail: String?
    let quotas: [SavedAccountQuota]
    let status: (text: String, tone: Color)?
    let busy: Bool
    let choices: [Choice]
    let choose: (String) -> Void
}

/// One quota as a figure: its short name, what is left in the quota's own colour, a bar, and
/// (large cards) when it resets.
private struct QuotaGauge: View {
    let quota: SavedAccountQuota
    var large = false
    @Environment(\.onHero) private var onHero
    var body: some View {
        // On a gradient card the figure and bar are white, as the rings are: a hue on the
        // service's own colour would clash and lose contrast.
        let tint = onHero ? Color.white : quota.tint
        VStack(alignment: .leading, spacing: large ? 4 : 4) {
            Text(verbatim: QuotaLine.shortTitle(quota)).font(DS.footnote).heroSecondary(DS.ink3).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(quota.remaining.map { String(format: "%.0f", $0) } ?? "—")
                    .font(large ? DS.figure : DS.figureSmall)
                    .liveFigure(quota.remaining ?? -1)
                if quota.remaining != nil { Text(verbatim: "%").font(DS.footnote).fontWeight(.semibold) }
            }
            .foregroundStyle(quota.remaining == nil ? (onHero ? Color.white.opacity(0.6) : DS.ink3) : tint)
            .animation(DS.spring, value: quota.remaining)
            GeometryReader { geometry in
                Capsule().fill(onHero ? Color.white.opacity(0.22) : DS.quotaTrack)
                    .overlay(alignment: .leading) {
                        if let remaining = quota.remaining {
                            Capsule().fill(onHero ? AnyShapeStyle(Color.white) : AnyShapeStyle(LinearGradient(colors: [quota.tint.opacity(0.75), quota.tint], startPoint: .leading, endPoint: .trailing)))
                                .frame(width: max(4, geometry.size.width * min(100, max(0, remaining)) / 100))
                        }
                    }
            }
            .frame(height: large ? 6 : 4)
            if large {
                TimelineView(.everyMinute) { _ in
                    Text(quota.resetText(at: Date()) ?? " ").font(DS.footnote).monospacedDigit().heroSecondary(DS.ink3).lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .appHelp(quota.resetText(at: Date()) ?? quota.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(quota.title)
        .accessibilityValue(quota.remaining.map { String(format: L("剩余 %.0f%%"), $0) } ?? L("未获取"))
    }
}

/// A small label in a capsule: the plan (accent) or a quiet note such as "未运行".
private struct CardTag: View {
    let text: String
    var tone: Color = DS.accent
    @Environment(\.onHero) private var onHero
    var body: some View {
        // On a hero card every tag is white on a white wash: a tint would vanish into the gradient.
        let tone = onHero ? Color.white : self.tone
        Text(verbatim: text).font(DS.micro).foregroundStyle(tone)
            .padding(.horizontal, 8).frame(height: 16)
            .background(tone.opacity(onHero ? 0.18 : 0.10), in: Capsule())
            .overlay(Capsule().strokeBorder(tone.opacity(onHero ? 0.30 : 0.22), lineWidth: 0.5))
            .lineLimit(1).fixedSize()
    }
}

/// The service's account as one row: icon, account and plan. Clicking it lists every saved
/// account of the service with its quotas; picking one switches to it. No separate switch button.
private struct AccountRowButton: View {
    let summary: AccountSummary
    let compact: Bool

    /// "me@example.com" → ("me", "@example.com"); anything else is the name alone.
    static func split(_ account: String) -> (String, String?) {
        guard let at = account.firstIndex(of: "@"), at != account.startIndex, account.index(after: at) != account.endIndex else { return (account, nil) }
        return (String(account[..<at]), String(account[at...]))
    }
    @State private var open = false
    @State private var hovering = false

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: compact ? 8 : 12) {
                summary.tool.icon(size: compact ? 20 : 30)
                VStack(alignment: .leading, spacing: compact ? 2 : 4) {
                    let name = compact ? Self.split(summary.account).0 : summary.account
                    Text(verbatim: name).font(compact ? DS.bodyStrong : DS.bodyStrong).heroPrimary()
                        .lineLimit(1).truncationMode(compact ? .tail : .middle)
                    HStack(spacing: 8) {
                        // Narrow column: the name before the @ above, the service and plan here;
                        // the whole address is in the help text and the account list.
                        Text(verbatim: compact ? ([summary.name] + [summary.detail.map { L($0).capitalized }].compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: " · ") : summary.name)
                            .font(DS.footnote).heroSecondary(DS.ink3).lineLimit(1).truncationMode(.tail)
                        if !compact, let plan = summary.detail, !plan.isEmpty { CardTag(text: L(plan).capitalized) }
                        // An informational note stays a quiet tag; a failure replaces the quotas.
                        if !compact, let status = summary.status, status.tone != DS.fail, !summary.quotas.isEmpty {
                            CardTag(text: status.tone == DS.ink3 ? L("未运行") : status.text, tone: status.tone == DS.ink3 ? DS.ink3 : status.tone)
                                .appHelp(status.text)
                        }
                    }
                }
                Spacer(minLength: 4)
                if summary.busy { ProgressView().controlSize(.mini) }
                // A narrow column keeps its width for the name; the row still opens the list.
                if !compact { Image(systemName: "chevron.up.chevron.down").font(DS.footnote).fontWeight(.semibold).heroSecondary(DS.ink3) }
            }
            .padding(.horizontal, compact ? 8 : 8).padding(.vertical, 4)
            .rowHighlight(selected: false, hovering: hovering || open, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The hover wash reaches past the row without making the card any taller.
        .padding(.horizontal, compact ? -8 : -8).padding(.vertical, -4)
        .onHover { hovering = $0 }
        .appHelp(summary.account + "\n" + L("查看全部账号并切换"))
        .solidPopover(isPresented: $open, arrowEdge: .bottom) {
            AccountList(summary: summary) { open = false }
        }
    }
}

/// Every saved account of one service with what is left of its quotas; the one in use is
/// ticked. Picking another switches to it (after the same confirmation as elsewhere).
struct AccountList: View {
    let summary: AccountSummary
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                summary.tool.icon(size: 18)
                Text(verbatim: summary.name).font(DS.bodyStrong)
                Text(L("\(summary.choices.count) 个账号")).font(DS.footnote).heroSecondary(DS.ink3)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 8)
            if summary.choices.isEmpty {
                Text("暂无已保存账号").font(DS.body).heroSecondary(DS.ink3).padding(.horizontal, 12).padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 2) { ForEach(summary.choices) { row($0) } }.padding(.horizontal, 8)
                }
                .frame(maxHeight: 360).fixedSize(horizontal: false, vertical: true)
                .nestedScroll()
            }
            Divider().padding(.top, 8)
            Button { close(); AppWindows.showSettings?(.features) } label: {
                Label("管理账号…", systemImage: "gearshape").font(DS.body).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 12).contentShape(Rectangle())
            }.buttonStyle(.plain).heroSecondary(DS.ink2)
        }
        .frame(width: 340)
        .background(DS.sheet)
    }

    private func row(_ choice: AccountSummary.Choice) -> some View {
        Button {
            guard choice.enabled else { return }
            close(); summary.choose(choice.id)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(verbatim: choice.label).font(DS.bodyStrong).heroPrimary().lineLimit(2).truncationMode(.middle)
                    if let plan = choice.plan, !plan.isEmpty { CardTag(text: L(plan).capitalized) }
                    Spacer(minLength: 6)
                    if choice.current {
                        Label("使用中", systemImage: "checkmark").font(DS.footnote.weight(.medium)).foregroundStyle(DS.accent)
                    } else if choice.enabled {
                        Text("切换").font(DS.footnote.weight(.medium)).heroSecondary(DS.ink3)
                    }
                }
                if choice.quotas.isEmpty {
                    Text("没有额度信息").font(DS.footnote).heroSecondary(DS.ink3)
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(Array(choice.quotas.prefix(2).enumerated()), id: \.offset) { _, quota in QuotaGauge(quota: quota) }
                    }
                }
            }
            .padding(12)
            .rowHighlight(selected: choice.current, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!choice.enabled && !choice.current)
        .opacity(choice.enabled || choice.current ? 1 : 0.55)
    }
}

/// The account in use for ChatGPT and Claude and what is left of its quota; its row lists the
/// other accounts to switch to.
/// Medium: one column each, quotas as single lines. Large: stacked, with bars and resets.
struct AccountsDesktopCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let size: DesktopCardSize
    /// Fixed accounts in place of the extensions' (layout tests and previews).
    var preview: [AccountSummary]? = nil
    @ObservedObject private var codex = CodexExtensionManager.shared
    @ObservedObject private var claude = CodexExtensionManager.claude
    @ObservedObject private var refresher = AccountUsageRefresh.shared
    @AppStorage("claudeDesktop.profiles") private var storedProfiles = Data()
    @AppStorage("claudeDesktop.lastOpened") private var lastOpened = ""
    @AppStorage("claudeDesktop.defaultLabel") private var defaultLabel = "默认账号"
    @AppStorage("claudeDesktop.directUsage") private var storedUsage = Data()
    /// The Claude account open now ("default" or a profile id), nil when Claude isn't running.
    @State private var claudeCurrent: String?
    @State private var claudeOpening = false
    /// Bumped by every switch, so a detection begun before it cannot overwrite its result.
    @State private var claudeGeneration = 0
    @State private var claudeError: String?

    private var showCodex: Bool { codex.installed && codex.enabled }
    /// The account card is laid out the same in both looks (no per-service gradient tiles).
    private var aurora: Bool { false }
    /// Aurora gives each service its own colour, as wallet cards do.
    /// Each service in its own colour, as wallet cards are.
    private func tone(_ summary: AccountSummary) -> HeroTone { summary.tool == .chatGPT ? .green : .orange }
    private var showClaude: Bool { claude.installed && claude.enabled }

    var body: some View {
        let summaries = preview ?? ((showCodex ? [codexSummary] : []) + (showClaude ? [claudeSummary] : []))
        Group {
            if summaries.isEmpty { empty }
            else if summaries.count == 1, let summary = summaries.first { singleService(summary) }
            else if size == .medium {
                HStack(alignment: .top, spacing: aurora ? 12 : 16) {
                    ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                        if index > 0 && !aurora { Divider().opacity(0.4) }
                        if aurora { column(summary).heroCard(tone(summary), padding: 10) } else { column(summary) }
                    }
                }
            } else {
                // Each service in its own half, a hairline between them.
                VStack(alignment: .leading, spacing: aurora ? 12 : 12) {
                    ForEach(Array(summaries.enumerated()), id: \.offset) { index, summary in
                        if index > 0 && !aurora { Divider().opacity(0.5) }
                        if aurora { section(summary).heroCard(tone(summary), padding: 10) } else { section(summary) }
                    }
                }
            }
        }
        .task(id: showCodex) {
            if preview == nil, showCodex && codex.snapshot == nil && !codex.busy { await codex.perform(CodexExtensionRequest(.status)) }
        }
        .task(id: showClaude) {
            while preview == nil, showClaude, !Task.isCancelled {
                await detectClaude()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        .appTypesetting()
    }

    /// One service gets the whole card: medium keeps the two quotas side by side;
    /// large stacks them at full width, with usage anchored below.
    private func singleService(_ summary: AccountSummary) -> some View {
        VStack(alignment: .leading, spacing: size == .medium ? 12 : 16) {
            AccountRowButton(summary: summary, compact: false)
            if size == .large { Divider().opacity(0.5) }
            if let status = summary.status, summary.quotas.isEmpty || status.tone == DS.fail {
                statusLine(summary)
            } else if size == .medium {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(summary.quotas.prefix(2).enumerated()), id: \.offset) { _, quota in
                        QuotaGauge(quota: quota, large: true)
                    }
                }
            } else {
                ForEach(Array(summary.quotas.prefix(2).enumerated()), id: \.offset) { _, quota in
                    QuotaGauge(quota: quota, large: true)
                }
            }
            Spacer(minLength: 0)
            if size == .large { TokenStrip(tool: summary.tool == .chatGPT ? .codex : .claude) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                IconTile(symbol: "person.crop.rectangle.stack", size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text("账号").font(DS.footnote).heroSecondary(DS.ink3)
                    Text("尚未启用账号管理").font(DS.heading)
                }
            }
            Text("在扩展中启用账号管理后显示")
                .font(DS.body).heroSecondary(DS.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("打开账号切换") { AppWindows.showSettings?(.features) }.glassButton()
        }
    }

    /// Medium: the service and account, then each quota as a ring with what is left inside.
    private func column(_ summary: AccountSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            AccountRowButton(summary: summary, compact: true)
            Spacer(minLength: 8)
            if let status = summary.status, summary.quotas.isEmpty || status.tone == DS.fail {
                statusLine(summary)
                Spacer(minLength: 0)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(summary.quotas.prefix(2).enumerated()), id: \.offset) { _, quota in QuotaRing(quota: quota) }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Large: the account on top, then each quota as a large figure with its bar and reset,
    /// side by side; today's and this week's tokens on the last line.
    private func section(_ summary: AccountSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            AccountRowButton(summary: summary, compact: false)
            Spacer(minLength: 0)
            if let status = summary.status, summary.quotas.isEmpty || status.tone == DS.fail {
                statusLine(summary)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(summary.quotas.prefix(2).enumerated()), id: \.offset) { _, quota in QuotaGauge(quota: quota, large: true) }
                }
            }
            Spacer(minLength: 0)
            TokenStrip(tool: summary.tool == .chatGPT ? .codex : .claude)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func statusLine(_ summary: AccountSummary) -> some View {
        if let status = summary.status {
            HStack(spacing: 8) {
                if summary.busy { ProgressView().controlSize(.mini) }
                Text(verbatim: status.text).font(DS.footnote).foregroundStyle(status.tone).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: ChatGPT

    private var codexSummary: AccountSummary {
        let snapshot = codex.snapshot
        let current = snapshot?.accounts.first { $0.id == snapshot?.currentID }
        let others = (snapshot?.accounts ?? []).filter { $0.id != snapshot?.currentID }
        // A routine usage refresh shows only the spinner, as the Claude card does; words are for
        // what the person started (switching, installing).
        let status: (text: String, tone: Color)? = codex.busy && !codex.isRefreshing ? (L(codex.progressMessage), DS.ink2)
            : codex.error.map { (L($0), DS.fail) }
            ?? snapshot?.credentialWarning.map { (L($0), DS.warn) }
        return AccountSummary(
            tool: .chatGPT, name: "ChatGPT",
            account: current?.label ?? L(snapshot == nil ? "正在读取…" : "当前账号未保存"),
            detail: current?.plan, quotas: current.map(codexQuotas) ?? [], status: status, busy: codex.blocksInput,
            choices: (snapshot?.accounts ?? []).map { account in
                .init(id: account.id, label: account.label,
                      enabled: account.id != snapshot?.currentID && !codex.blocksInput
                        && (snapshot.map { CodexAccountSwitching.canSwitch(to: account.id, in: $0) } ?? false),
                      plan: account.plan, quotas: codexQuotas(account), current: account.id == snapshot?.currentID)
            },
            choose: { id in if let account = others.first(where: { $0.id == id }) { switchCodex(to: account) } })
    }

    private func codexQuotas(_ account: CodexAccount) -> [SavedAccountQuota] {
        if account.usesAPIKey { return [] }
        if account.usage.isEmpty { return [SavedAccountQuota(title: L("五小时额度"), remaining: nil), SavedAccountQuota(title: L("周额度"), remaining: nil)] }
        return account.usage.map {
            SavedAccountQuota(title: CodexQuotaPresentation($0).title, remaining: $0.remainingPercent,
                              resetsAt: $0.resetsAt, windowMinutes: $0.windowMinutes)
        }
    }

    private func switchCodex(to account: CodexAccount) {
        guard confirmDesktopSwitch(to: account.label, message: "请先保存工作并结束独立的 Codex CLI 任务\nSluice 会重开 ChatGPT 并保留本地对话文件") else { return }
        Task { await codex.perform(CodexExtensionRequest(.activate, accountID: account.id)) }
    }

    // MARK: Claude

    private var profiles: [ClaudeAccountProfile] {
        DecodedJSON.value([ClaudeAccountProfile].self, from: storedProfiles, slot: "claudeDesktop.profiles") ?? []
    }
    private var usage: [String: ClaudeAccountUsageEntry] {
        DecodedJSON.value([String: ClaudeAccountUsageEntry].self, from: storedUsage, slot: "claudeDesktop.directUsage") ?? [:]
    }

    private var claudeSummary: AccountSummary {
        let profiles = profiles, usage = usage
        let keys = (defaultLabel.isEmpty ? [] : ["default"]) + profiles.map(\.id.uuidString)
        func label(_ key: String) -> String {
            let entry = usage[key]
            if entry?.usesCodeLogin != true, let email = entry?.email, !email.isEmpty { return email }
            if entry?.authentication == "apiKey" { return "API Key" }
            if entry?.authentication == "console" { return "Claude API" }
            if key == "default" { return defaultLabel.isEmpty ? L("默认账号") : L(defaultLabel) }
            return profiles.first { $0.id.uuidString == key }?.label ?? L("待获取邮箱")
        }
        func quotas(_ key: String) -> [SavedAccountQuota] {
            guard let entry = usage[key], entry.usesCodeLogin != true, !entry.usesAPIBilling else { return [] }
            let snapshot = entry.snapshot
            return [
                SavedAccountQuota(title: L("五小时额度"), remaining: snapshot?.session?.remaining, resetsAt: snapshot?.session?.reset, windowMinutes: 300),
                SavedAccountQuota(title: L("周额度"), remaining: snapshot?.week?.remaining, resetsAt: snapshot?.week?.reset, windowMinutes: 10_080),
            ]
        }
        let shown = claudeCurrent ?? (lastOpened.isEmpty ? nil : lastOpened)
        let busy = claudeOpening || claude.blocksInput
        let status: (text: String, tone: Color)? = claudeOpening ? (L("正在切换…"), DS.ink2)
            : claudeError.map { (L($0), DS.fail) }
            ?? (claudeCurrent == nil && shown != nil ? (L("Claude 未运行，显示上次打开的账号"), DS.ink3) : nil)
        return AccountSummary(
            tool: .claude, name: "Claude",
            account: shown.map(label) ?? L(keys.isEmpty ? "暂无已保存账号" : "Claude 未运行"),
            detail: shown.flatMap { usage[$0]?.plan }, quotas: shown.map(quotas) ?? [], status: status, busy: busy,
            choices: keys.map { key in
                .init(id: key, label: label(key), enabled: key != claudeCurrent && !busy,
                      plan: usage[key]?.plan, quotas: quotas(key), current: key == claudeCurrent)
            },
            choose: { key in switchClaude(to: key, label: label(key)) })
    }

    private func detectClaude() async {
        guard !claudeOpening else { return }
        // A switch that started or finished while this looked is newer: its result stands.
        let generation = claudeGeneration
        let active = await ClaudeDesktopSession.activeProfile(profiles.map(\.id))
        guard generation == claudeGeneration, !claudeOpening else { return }
        claudeCurrent = active.map { $0.id?.uuidString ?? "default" }
    }

    private func switchClaude(to key: String, label: String) {
        let running = claudeCurrent != nil
        if running { guard confirmDesktopSwitch(to: label, message: "请先保存工作，Sluice 会退出并重开 Claude") else { return } }
        claudeError = nil
        claudeOpening = true
        claudeGeneration &+= 1
        Task {
            defer { claudeOpening = false }
            do {
                try await ClaudeDesktopSwitch.shared.open(key, replacingCurrent: running)
                claudeCurrent = key
            } catch {
                claudeError = (error as? ClaudeDesktopSession.Failure)?.message ?? "无法打开 Claude 账号目录，请检查权限"
                await detectClaude()
            }
        }
    }
}
