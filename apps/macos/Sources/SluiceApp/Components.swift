import SluiceMenuKit
import AppKit
import Charts
import ServiceManagement
import SwiftUI

struct StatusDot: View {
    let state: Core.State
    var color: Color { state.tone }
    var body: some View {
        // Running wears a still, soft halo. No looping animation: a view that animates forever
        // makes the window lay itself out every frame (it cost a CPU core while idle).
        Circle().fill(color).frame(width: 8, height: 8)
            .background {
                if state == .running { Circle().fill(color.opacity(0.18)).frame(width: 14, height: 14) }
            }
            .animation(.smooth, value: color)
    }
}

extension Core.State {
    /// The state colour grammar applied to the core: green running, orange starting, grey stopped, red failed.
    var tone: Color {
        switch self {
        case .running: DS.ok
        case .starting: DS.warn
        case .stopped: DS.off
        case .failed: DS.fail
        }
    }
}

/// The activity hero's state mark: the core as a glass power button. Running lights it green,
/// stopped leaves it clear; starting, failing and a system proxy left pointing at a stopped core
/// (`attention`) each have their own colour and symbol.
struct StatusOrb: View {
    let state: Core.State
    /// Stopped, but something is wrong (the system proxy still points at Sluice).
    var attention = false
    private var color: Color { attention ? DS.warn : state.tone }
    private var symbol: String {
        if attention { return "exclamationmark" }
        switch state {
        case .running, .stopped: return "power"
        case .starting: return "ellipsis"
        case .failed: return "exclamationmark"
        }
    }
    var body: some View { StateOrb(symbol: symbol, tone: color, pulsing: state == .running && !attention) }
}

/// The tier-1 state mark of a page's hero card (activity, egress guard, the desktop guard card),
/// drawn as a Liquid Glass button: a disc of glass with a rim of light along its top-leading and
/// bottom-trailing edges and a little light gathered at the bottom, as glass refracts it.
///
/// - Lit (a state colour): tinted glass. Light: the colour as a solid lens under a white symbol.
///   Dark: a deep translucent lens with the symbol in the colour, so it never turns pastel-on-white.
/// - Off (`DS.off` / `DS.ink3`): clear glass with the symbol in quiet ink — nothing lit.
/// - Working (`pulsing`): a still ring of the colour around the lens; when it starts working, one
///   sweep of light crosses the lens and stops. Nothing loops (see `StatusDot`).
struct StateOrb: View {
    let symbol: String
    let tone: Color
    var pulsing = false
    var size: CGFloat = 36
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Bumped when the mark starts working: plays the one sweep of light.
    @State private var sweeps = 0

    private var dark: Bool { colorScheme == .dark }
    private var lit: Bool { tone != DS.off && tone != DS.ink3 }
    /// The lens colour. Amber text is deepened for contrast and goes muddy as a fill; the fill
    /// takes its brighter step.
    private var lens: Color { tone == DS.warn ? DS.warnFill : tone }

    var body: some View {
        ZStack {
            if pulsing {
                Circle().strokeBorder(tone.opacity(dark ? 0.32 : 0.28), lineWidth: 1).padding(-5)
                    .transition(.float)
            }
            // Not the system's glass: its tint is greyed in an inactive window, and a state mark
            // must keep its colour wherever the window is (seen on macOS 26, 2026-12-03).
            GlassLens(tint: lit ? lens : nil, size: size, sweeps: sweeps)
            Image(systemName: symbol)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(lit ? (dark ? lens : Color.white) : DS.ink3)
                .shadow(color: lit && !dark ? Color.black.opacity(0.18) : .clear, radius: 0.5, y: 0.5)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: size, height: size)
        .animation(DS.spring, value: symbol)
        .animation(DS.spring, value: pulsing)
        .animation(.easeOut(duration: 0.25), value: lit)
        .onChange(of: pulsing) { _, working in if working && !reduceMotion { sweeps += 1 } }
        .accessibilityHidden(true)
    }
}

/// A disc of Liquid Glass, the body of `StateOrb` and of the empty-state mark: a rim of light
/// along the top-leading and bottom-trailing edges and a little light gathered at the bottom, as
/// glass refracts it. With a `tint` it is a lit lens of that colour (solid in light, a deep
/// translucent lens in dark); without one it is clear glass. `sweeps` plays one sweep of light
/// across it each time it changes, and nothing else moves.
struct GlassLens: View {
    var tint: Color?
    var size: CGFloat
    var sweeps = 0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let circle = Circle()
        return ZStack {
            if let tint {
                circle.fill(tint.opacity(dark ? 0.20 : 1))
                circle.fill(LinearGradient(stops: [.init(color: .white.opacity(dark ? 0.06 : 0.24), location: 0),
                                                   .init(color: .white.opacity(0), location: 0.5),
                                                   .init(color: .black.opacity(dark ? 0 : 0.10), location: 1)],
                                           startPoint: .top, endPoint: .bottom))
            } else {
                circle.fill(dark ? AnyShapeStyle(Color.white.opacity(0.07))
                                 : AnyShapeStyle(LinearGradient(colors: [.white, Color(white: 0.94)], startPoint: .top, endPoint: .bottom)))
            }
            // Light gathered at the bottom of the lens: white through a light lens, the lens
            // colour itself through a dark one.
            let gathered: Color = tint.map { dark ? $0.opacity(0.32) : .white.opacity(0.22) } ?? .white.opacity(dark ? 0.05 : 0.6)
            circle.fill(RadialGradient(colors: [gathered, gathered.opacity(0)],
                                       center: UnitPoint(x: 0.5, y: 1.0), startRadius: 0, endRadius: size * 0.55))
            circle.fill(.clear).overlay {
                LinearGradient(colors: [.white.opacity(0), .white.opacity(dark ? 0.22 : 0.42), .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                    .frame(width: size * 0.45, height: size * 1.6).rotationEffect(.degrees(22))
                    .keyframeAnimator(initialValue: -1.2, trigger: sweeps) { content, x in
                        content.offset(x: x * size)
                    } keyframes: { _ in
                        CubicKeyframe(1.2, duration: 0.9)
                    }
            }
            .clipShape(circle)
            // The rim: bright along the top-leading edge, a softer return along the bottom-trailing.
            let lit = tint != nil
            circle.strokeBorder(LinearGradient(stops: [.init(color: .white.opacity(lit ? (dark ? 0.34 : 0.62) : (dark ? 0.20 : 1)), location: 0),
                                                       .init(color: .white.opacity(dark ? 0.03 : 0.06), location: 0.5),
                                                       .init(color: .white.opacity(lit ? (dark ? 0.16 : 0.30) : (dark ? 0.08 : 0.5)), location: 1)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
            // The edge against the card: a hairline that holds clear glass on a white card.
            circle.strokeBorder(tint.map { dark ? DS.hairline : $0.opacity(0.5) } ?? DS.hairline, lineWidth: 0.5)
        }
        .frame(width: size, height: size)
        .compositingGroup()
        // Lift: a soft shadow of the lens colour in light; dark cards stay matte (no glow).
        .shadow(color: dark ? .black.opacity(0.35) : (tint.map { $0.opacity(0.24) } ?? .black.opacity(0.10)),
                radius: dark ? 3 : (tint == nil ? 4 : 5), y: dark ? 1.5 : (tint == nil ? 1.5 : 3))
        .accessibilityHidden(true)
    }
}

/// The one icon container used everywhere (sidebar, cards, rows): an SF Symbol in a
/// continuous rounded square. At rest it is a quiet grey tile; when on, it fills with
/// the accent and the glyph turns white and filled.
struct IconTile: View {
    @Environment(\.colorScheme) private var colorScheme
    let symbol: String
    var on = false
    var size: CGFloat = 30
    /// Fill when on; the accent unless the tile marks a warning or an error.
    var tone: Color = DS.accentSolid
    /// A category hue for the resting tile: a light wash behind a symbol in that hue.
    var tint: Color?
    var body: some View {
        if (colorScheme == .dark) {
            ThemedGlyph(symbol: symbol, tint: on ? tone : tint, size: size).accessibilityHidden(true)
        } else {
            clear
        }
    }

    private var clear: some View {
        Color.clear
            // A bare symbol, no tile: its tone when on, its category hue or the calm slate blue
            // (`DS.iconRest`) at rest. Same weight as the IP card's globe.
            .overlay {
                Image(systemName: symbol)
                    .symbolVariant(on ? .fill : .none)
                    .font(.system(size: max(13, size * 0.52), weight: .semibold))
                    .foregroundStyle(on ? tone : (tint ?? DS.iconRest))
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: size, height: size)
            .animation(DS.highlight, value: on)
            // Decorative: the label next to it already says what it is.
            .accessibilityHidden(true)
    }
}


/// Toolbar capsule with a status dot, for the System Proxy / Enhanced Mode buttons.
struct TogglePill: View {
    let title: String
    var icon = "circle"
    let on: Bool
    /// On, but not doing its job (e.g. system proxy set while the core is stopped).
    var warning = false
    /// In the window toolbar (36 pt, as Finder's items); elsewhere the regular 24 pt.
    var toolbar = false
    let action: () -> Void

    var body: some View {
        // On is the accent, like every switch; green is kept for checks that passed.
        let tone: Color = warning ? DS.warn : on ? DS.accent : DS.ink2
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .symbolEffect(.bounce, value: on)
                // The system button font (13 pt regular), as every glass button's title.
                Text(title)
                Circle().fill(on || warning ? tone : DS.ink3.opacity(0.5)).frame(width: 6, height: 6).frame(width: 10, height: 10)
            }
            .foregroundStyle(on || warning ? tone : DS.ink)
            .animation(DS.highlight, value: on)
        }
        // An ordinary glass button: toolbar size in the toolbar, regular in content.
        .buttonStyle(SecondaryCapsuleStyle(compact: toolbar))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct EnhancedModePill: View {
    @Environment(Core.self) var core
    var body: some View {
        TogglePill(title: "增强模式", icon: "shield.lefthalf.filled", on: core.displayedEnhancedModeOn, toolbar: true) {
            core.requestEnhancedMode(!core.displayedEnhancedModeOn)
        }
        .disabled(!core.canRequestTakeover)
        .actionHelp("增强模式", detail: "增强模式以 root 运行内核以接管不遵循系统代理的应用（首次需批准辅助程序）")
    }
}

/// The core's state as one quiet line under the sidebar: a dot and a word. The window's
/// toolbar already shows the takeover; this only says whether Sluice itself is running.
struct SystemProxyButton: View {
    @Environment(Core.self) var core
    var body: some View {
        Button { core.setSystemProxy(!core.displayedSystemProxyOn) } label: {
            Label(core.displayedSystemProxyOn ? "关闭代理" : "开启系统代理", systemImage: core.displayedSystemProxyOn ? "power" : "network")
        }
        .disabled(!core.canRequestTakeover)
        .actionHelp(core.displayedSystemProxyOn ? "关闭代理" : "开启系统代理", detail: core.displayedSystemProxyOn ? "关闭系统代理" : "开启系统代理，自动启动代理服务")
    }
}

struct AnyButtonStyle: ButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: ButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}



func latencyStyle(_ latency: Int?) -> (String, Color) {
    let color: Color
    switch LatencyClassification(milliseconds: latency) {
    case .untested: color = DS.ink3
    case .good: color = DS.ok
    case .ok: color = DS.warn
    case .slow, .timeout: color = DS.fail
    }
    return (latencyText(latency), color)
}

/// Latency as quiet text: a small dot and the figure in the state colour, no fill.
/// Untested reads as a faint dash so a grid of untested nodes stays calm.
struct LatencyBadge: View {
    let latency: Int?
    var testing = false
    /// Sized to its text and empty until tested, for chips that hug their content.
    var compact = false
    var body: some View {
        let (text, color) = latencyStyle(latency)
        let untested = latency == nil
        HStack(spacing: 5) {
            if !untested { Circle().fill(color).frame(width: 5, height: 5) }
            if !(compact && untested) {
                // The dot carries the state; the figure stays in text colour so a long list of
                // ordinary latencies reads calm. Only a failure turns the words red.
                Text(untested ? "—" : text).font(DS.caption.monospacedDigit())
                    .foregroundStyle(untested ? DS.ink3.opacity(0.7) : (latency ?? 0) < 0 ? DS.fail : DS.ink2)
                    .liveFigure(Double(latency ?? -1))
            }
        }
        .animation(DS.highlight, value: untested)
        .frame(width: compact ? nil : 64, alignment: .trailing)
        .opacity(testing ? 0.5 : 1)
        .animation(DS.highlight, value: testing)
        .accessibilityLabel(testing ? "\(text)，正在重新测试" : text)
    }
}

/// Both panes share the same test state, including progress across pane changes.
struct TestAllLatencyButton: View {
    @Environment(Core.self) private var core
    var help = "测试当前配置的节点延迟，每次最多同时测试 4 个节点"

    var body: some View {
        Button { core.testAll() } label: {
            HStack(spacing: 6) {
                if core.isMeasuringLatency {
                    ProgressView().controlSize(.small)
                    Text(core.automaticLatencyTotal > 0 ? "正在测试… \(core.automaticLatencyTotal - core.automaticLatencyRemaining)/\(core.automaticLatencyTotal)" : "正在测试…")
                        .monospacedDigit().frame(minWidth: 100, alignment: .trailing)
                } else {
                    Label("测试延迟", systemImage: "speedometer")
                }
            }
        }
        .glassButton()
        .disabled(!core.canTestNodes || core.isMeasuringLatency)
        .adaptiveAction("测试延迟", help: help)
    }
}


/// Solid page colour: a quiet off-white in light mode, deep graphite in dark mode.
/// The window background: the page colour lit by two very soft glows, so glass surfaces
/// have something to refract and the layers read apart. Static, so it costs nothing to draw.
struct Backdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        // Always the opaque page; nothing of the desktop shows through.
        solid.ignoresSafeArea()
    }

    private var solid: some View {
        let dark = scheme == .dark
        return LinearGradient(colors: [DS.page, DS.pageDeep], startPoint: .top, endPoint: .bottom)
            .overlay {
                // The faintest trace of the accent at the top, spread across the whole window.
                // Paper, not glass: one broad warm light from the top that fades down the
                // page. No hue of its own, so the background stays a warm white (or warm
                // graphite) and never drifts toward blue or violet.
                GeometryReader { g in
                    let reach = max(g.size.width, g.size.height)
                    RadialGradient(colors: [Color.white.opacity(dark ? 0.035 : 0.18), .clear],
                                   center: UnitPoint(x: 0.5, y: -0.1), startRadius: 0, endRadius: reach * 0.8)
                }
            }
            .ignoresSafeArea()
    }
}

/// Keeps every scroll view in its window on thin overlay scrollers, even with a mouse attached:
/// the always-visible legacy scroller draws its own grey track down the side of the page.
final class OverlayScrollerHost: NSView {
    var vivid = true
    private var observer: NSObjectProtocol?
    private var lastWalk: CFTimeInterval = 0
    private var trailingWalk = false
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer); self.observer = nil }
        guard let window else { return }
        // Configure the window the moment the view joins it, before it is first drawn, so it never
        // flashes the system's opaque white background.
        Self.configure(window, vivid: vivid)
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: window, queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                // didUpdate fires on every event; new scroll views only appear with new pages, so
                // a walk at most every half second is plenty and keeps typing and scrolling light.
                guard let self, let root = window?.contentView?.superview else { return }
                let now = CACurrentMediaTime()
                guard now - self.lastWalk > 0.5 else {
                    // Skipped: walk once more just after the window settles, so a page that
                    // appeared in between never shows the legacy scroller.
                    if !self.trailingWalk {
                        self.trailingWalk = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak window] in
                            guard let self else { return }
                            self.trailingWalk = false
                            self.lastWalk = CACurrentMediaTime()
                            if let root = window?.contentView?.superview { Self.apply(root) }
                        }
                    }
                    return
                }
                self.lastWalk = now
                Self.apply(root)
            }
        }
        Self.apply(window.contentView?.superview ?? self)
    }
    static func configure(_ window: NSWindow, vivid: Bool) {
        // A sheet's frame draws the system's opaque sheet frost under its content; hide it so
        // the sheet's own glass (see SheetSurface) is what shows.
        if vivid, window.isSheet, let frame = window.contentView?.superview {
            for case let effect as NSVisualEffectView in frame.subviews { effect.isHidden = true }
        }
        if window.isOpaque == vivid { window.isOpaque = !vivid }
        let background: NSColor = vivid ? .clear : .windowBackgroundColor
        if window.backgroundColor != background { window.backgroundColor = background }
    }
    private static func apply(_ view: NSView) {
        if let scroll = view as? NSScrollView, scroll.scrollerStyle != .overlay {
            // Switching the scroller style relays out the clip view; keep the reading position.
            let origin = scroll.contentView.bounds.origin
            scroll.scrollerStyle = .overlay
            scroll.autohidesScrollers = true
            scroll.contentView.scroll(to: origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        for child in view.subviews { apply(child) }
    }
    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

/// Makes the hosting window transparent for the vivid glass style, opaque otherwise.
struct WindowGlass: NSViewRepresentable {
    var vivid: Bool
    func makeNSView(context: Context) -> OverlayScrollerHost {
        let host = OverlayScrollerHost(); host.vivid = vivid; return host
    }
    func updateNSView(_ view: OverlayScrollerHost, context: Context) {
        view.vivid = vivid
        if let window = view.window { OverlayScrollerHost.configure(window, vivid: vivid) }
    }
}





/// The width of the page area beside the sidebar, so the window toolbar can give way (shorter
/// subtitle, notice as an icon) instead of macOS moving its items into an overflow menu.
private struct PageWidthKey: EnvironmentKey { static let defaultValue: CGFloat = .infinity }
extension EnvironmentValues {
    var pageWidth: CGFloat {
        get { self[PageWidthKey.self] }
        set { self[PageWidthKey.self] = newValue }
    }
}

extension View {
    /// A list scrolling inside a card or popover, where trailing controls (remove buttons,
    /// return marks) reach the edge: no scroll bar drawn over them. Page-level scroll areas
    /// keep theirs in the page margin.
    func nestedScroll() -> some View { scrollIndicators(.never) }

    /// Scroll areas end on the system's hard edge (HIG → Scroll views: for dense text and tables),
    /// not the soft progressive blur, which smears every line of text near the top.
    @ViewBuilder func sharpScrollEdges() -> some View {
        if #available(macOS 26, *) { scrollEdgeEffectStyle(.hard, for: .all) } else { self }
    }
}

/// A search field shaped like the other glass controls.
struct SearchField: View {
    @FocusState private var focused: Bool
    let prompt: String
    @Binding var text: String
    /// Fixed width; nil fills the available width.
    var width: CGFloat? = 240
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(DS.ink2)
            // The field's own prompt, not a label drawn over it: an input method composing text
            // (pinyin) has not committed any yet, and a drawn label stayed under the composition.
            QuietTextField(text: $text, prompt: Text(L(prompt)), focus: $focused).textFieldStyle(.plain)
                .lineLimit(1).accessibilityLabel(L(prompt))
                .onExitCommand { text = ""; focused = false }
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(DS.ink3) }
                    .buttonStyle(InlineIconStyle()).actionHelp("清除搜索", detail: "清空搜索内容，显示全部结果")
            }
        }
        .background {
            Button("") { focused = true }.keyboardShortcut("f").hidden().accessibilityHidden(true)
        }
        .font(.body) // the system field font, 13 pt
        .padding(.horizontal, 12)
        .frame(width: width, height: DS.controlHeight)
        .frame(maxWidth: width == nil ? .infinity : nil)
        // The glass sits behind the field, not around it: text rendered inside a glass effect
        // takes on its vibrancy and reads soft; drawn on top it stays sharp.
        .controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), interactive: false)
        // While it filters, a ring says the list is narrowed.
        .overlay(ControlShape()
            .strokeBorder(!text.isEmpty ? DS.accent.opacity(0.7) : focused ? DS.accent.opacity(0.45) : Color.clear, lineWidth: 1.5))
        .animation(DS.spring, value: text.isEmpty)
        .animation(DS.highlight, value: focused)
    }
}

/// A text field whose placeholder is always the faintest grey. macOS honours the prompt's colour
/// only while the field is being edited, and draws an unfocused prompt nearly as bright as text,
/// so the field draws the placeholder itself when it is not focused. While focused it keeps the
/// native prompt: an input method composing text (pinyin) has committed nothing yet, and a drawn
/// label would stay under the composition. Typed text is ink.
struct QuietTextField: View {
    @Binding var text: String
    let prompt: Text
    var axis: Axis = .horizontal
    /// The caller's focus, when it moves focus itself (⌘F, sheets); otherwise the field's own.
    var focus: FocusState<Bool>.Binding?
    @FocusState private var ownFocus: Bool

    var body: some View {
        let focused = focus?.wrappedValue ?? ownFocus
        let field = TextField("", text: $text, prompt: focused ? prompt.foregroundColor(DS.ink3) : nil, axis: axis)
            .foregroundStyle(DS.ink)
            // The resting prompt is drawn over the field as a whole, outside any inset its text
            // field style adds; a style that pads the text reports its inset and font
            // (`FieldPromptLayout`), so the prompt starts where typed text does.
            .overlayPreferenceValue(FieldPromptLayout.self, alignment: axis == .vertical ? .topLeading : .leading) { layout in
                if !focused && text.isEmpty {
                    // Its natural width, as the native prompt draws: the field's text inset would
                    // otherwise cut a prompt that fits by a few points.
                    restingPrompt(layout)
                        .lineLimit(1).fixedSize(horizontal: axis == .horizontal, vertical: false)
                        .padding(.leading, layout?.leading ?? 0)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        if let focus { field.focused(focus) } else { field.focused($ownFocus) }
    }

    @ViewBuilder private func restingPrompt(_ layout: FieldPromptLayout.Layout?) -> some View {
        if let font = layout?.font { prompt.foregroundColor(DS.ink3).font(font) }
        else { prompt.foregroundColor(DS.ink3) }
    }
}

/// How a text field style lays out its text (leading inset and font), reported to a
/// `QuietTextField` drawn through it so its resting prompt lines up with typed text.
enum FieldPromptLayout: PreferenceKey {
    struct Layout: Equatable { var leading: CGFloat; var font: Font? }
    static let defaultValue: Layout? = nil
    static func reduce(value: inout Layout?, nextValue: () -> Layout?) { value = value ?? nextValue() }
}

/// Segmented control: the system's segmented control on macOS 26; before that a glass track
/// whose selected segment is a thumb that slides between options.
struct GlassSegmented<T: Hashable>: View {
    let options: [(T, String, String?)]
    @Binding var selection: T
    @Environment(\.onCard) private var onCard
    @Environment(\.onHero) private var onHero
    @Environment(\.isEnabled) private var enabled
    @State private var hovered: T?
    var body: some View {
        if #available(macOS 26, *) {
            // The system's segmented control (HIG → Segmented controls): its own glass track,
            // grey selection, height and 13 pt title, as Finder's view switcher.
            Picker("", selection: $selection.animation(DS.slide)) {
                ForEach(options, id: \.0) { value, title, icon in
                    if let icon { Label(title, systemImage: icon).tag(value) } else { Text(title).tag(value) }
                }
            }
            .pickerStyle(.segmented).labelsHidden()
        } else {
            legacy
        }
    }

    private var legacy: some View {
        let index = options.firstIndex { $0.0 == selection } ?? 0
        let thumbShape = RoundedRectangle(cornerRadius: DS.controlRadius - 2, style: .continuous)
        return HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title, icon in
                let on = value == selection
                // An unchosen segment answers the pointer with a faint well, so it reads as one
                // that can be picked; the chosen one already sits on the thumb.
                let pointed = enabled && !on && hovered == value
                Button { withAnimation(DS.slide) { selection = value } } label: {
                    HStack(spacing: 5) {
                        if let icon { Image(systemName: icon).font(.system(size: 11, weight: .semibold)) }
                        Text(title)
                    }
                    .font((on ? DS.smallStrong : DS.small))
                    // On a hero card: white words, the chosen one dark on a white thumb.
                    .foregroundStyle(onHero ? (on ? Color(red: 0.30, green: 0.20, blue: 0.75) : Color.white) : (on ? DS.accent : DS.ink))
                    .frame(maxWidth: .infinity).frame(height: DS.legacyControlHeight - 4)
                    .background(Color.primary.opacity(pointed ? 0.05 : 0), in: thumbShape)
                    .contentShape(thumbShape)
                }
                .buttonStyle(PressableStyle())
                .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovered = inside ? value : (hovered == value ? nil : hovered) } }
            }
        }
        // Disabled reads as disabled: the words fade and the chosen one loses its accent, so a
        // control that cannot be used right now never looks like one that ignores the click.
        .saturation(enabled ? 1 : 0)
        .opacity(enabled ? 1 : 0.5)
        // One thumb under every segment, moved by its offset: it slides the same way in both
        // directions, at the same pace, whichever segment is picked (or set from outside).
        .background(alignment: .leading) {
            GeometryReader { geo in
                let count = CGFloat(max(options.count, 1))
                let width = (geo.size.width - 2 * (count - 1)) / count
                // The selection lifts out of the track: white with a soft shadow.
                Color.clear.wellSurface(onHero ? Color.white.opacity(0.95) : DS.selectionFill(onCard: onCard), in: thumbShape)
                    .shadow(color: .black.opacity(0.10), radius: 2, y: 0.5)
                    .glassSurface(thumbShape, clear: true)
                    .frame(width: width, height: geo.size.height)
                    .offset(x: CGFloat(index) * (width + 2))
                    .animation(DS.slide, value: index)
            }
        }
        .padding(2)
        // The track is the context's glass control surface; the white thumb lifts out of it.
        .controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), interactive: false)
    }
}

extension View {
    /// Header above the pane's content; content scrolls under nothing, so headers stay crisp on glass.
    func paneHeader<H: View>(@ViewBuilder _ header: () -> H) -> some View {
        VStack(spacing: 0) { header(); self }.alignPageScrollContent()
    }

    /// Content surface. On macOS 26 a Liquid Glass card over a light surface tint, so text keeps
    /// its contrast; before that a crisp card with a hairline and a soft shadow. `material: false`
    /// keeps the plain card for long scrolling tables, where live glass would cost frames.
    func glass(radius: CGFloat = DS.radius, highlighted: Bool = false, material: Bool = true) -> some View {
        modifier(CardSurface(radius: radius, highlighted: highlighted, material: material))
    }


    /// Liquid Glass behind a control that already draws its own fill (macOS 26); nothing before.
    /// The fill stays underneath, so the control keeps its colour and contrast while the glass
    /// adds the refraction, highlight and press response.
    @ViewBuilder
    func glassSurface<S: Shape>(_ shape: S, tint: Color? = nil, interactive: Bool = false, enabled: Bool = true, clear: Bool = false) -> some View {
        modifier(GlassSurfaceModifier(shape: shape, tint: tint, interactive: interactive, enabled: enabled, clear: clear))
    }

    @ViewBuilder
    fileprivate func rawGlass<S: Shape>(_ shape: S, tint: Color?, interactive: Bool, enabled: Bool, clear: Bool) -> some View {
        if #available(macOS 26, *), enabled {
            // `clear` is the see-through variant, for surfaces on the glass window itself.
            let kind = clear ? Glass.clear : Glass.regular
            let base = tint.map { kind.tint($0) } ?? kind
            glassEffect(interactive ? base.interactive() : base, in: shape)
        } else {
            self
        }
    }

    /// Apple's clear Liquid Glass tinted with `tint` (a plain fill before macOS 26).
    func solidSurface<S: Shape>(_ shape: S, tint: Color, interactive: Bool = false) -> some View {
        modifier(SolidSurface(shape: shape, tint: tint, interactive: interactive))
    }

    /// A solid surface (panel, thumb, bar) whose fill follows the glass slider.
    func surfaceFill<S: Shape>(_ color: Color, in shape: S) -> some View {
        modifier(SurfaceFill(color: color, shape: shape))
    }
    /// A rectangular fill inside a rounded card (table headers, panels). Plain colour on the
    /// slider's curve rather than glass: glass renders outside its parent's clip, so it would
    /// poke square corners out of the card it sits in.
    func surfaceFill(_ color: Color) -> some View {
        modifier(PlainFill(color: color))
    }

    /// A well, tile or selection fill that follows the glass slider.
    func wellSurface<S: Shape>(_ fill: Color, in shape: S) -> some View {
        modifier(WellSurface(fill: fill, shape: shape))
    }

    /// Glass push button; `prominent` tints it with the accent colour.
    @ViewBuilder
    func glassButton(prominent: Bool = false, large: Bool = false) -> some View {
        if prominent { buttonStyle(PrimaryCapsuleStyle(large: large)) } else { buttonStyle(SecondaryCapsuleStyle(large: large)) }
    }

    /// A pull-down menu drawn as the same glass push button as its neighbours, so a menu and a
    /// button side by side read as one row of controls; a chevron after the title marks it as
    /// one that opens a menu.
    @ViewBuilder
    func glassMenu(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            // The system's glass pull-down, with its own indicator (a menu ignores a primitive
            // button style, so the system style is set on the menu itself).
            systemGlassMenu(prominent ? .prominent : .standard)
        } else {
            // A custom button style draws no system indicator: the style adds the chevron itself.
            Group {
                if prominent { menuStyle(.button).buttonStyle(LegacyPrimaryCapsuleStyle(chevron: true)) }
                else { menuStyle(.button).buttonStyle(LegacySecondaryCapsuleStyle(chevron: true)) }
            }
            .menuIndicator(.hidden).fixedSize()
        }
    }

    /// An inline text action (Expand, Copy body): plain caption text in the accent colour, or in
    /// faint ink for a destructive or dismissive one (Clear all, Skip this version).
    func inlineLink(faint: Bool = false) -> some View {
        buttonStyle(InlineLinkStyle(faint: faint)).font(DS.caption)
    }

    /// A row's icon-only pull-down (the "…" menu): a bare symbol with glass on hover (`MoreIconStyle`).
    func roundMenu() -> some View {
        menuStyle(.button).buttonStyle(MoreIconStyle()).menuIndicator(.hidden).fixedSize()
    }

    /// A popover on the sheet surface instead of the system's frosted material, so lists and
    /// details that open from a page look like the page (docs/design-language.md, Surfaces).
    func solidPopover<Content: View>(isPresented: Binding<Bool>, arrowEdge: Edge = .top,
                                     @ViewBuilder content: @escaping () -> Content) -> some View {
        popover(isPresented: isPresented, arrowEdge: arrowEdge) {
            // macOS 26: the system's glass popover (HIG → Popovers); a solid sheet before.
            if #available(macOS 26, *) {
                content().environment(\.onCard, true)
            } else {
                content().presentationBackground(DS.sheet).environment(\.onCard, true)
            }
        }
    }

    /// An accent-tinted action that is not the main one (`TintedCapsuleStyle`).
    func tintedButton(compact: Bool = true) -> some View { buttonStyle(TintedCapsuleStyle(compact: compact)) }

    /// A pull-down menu in the tinted style.
    @ViewBuilder
    func tintedMenu(compact: Bool = true) -> some View {
        if #available(macOS 26, *) {
            systemGlassMenu(.tinted)
        } else {
            menuStyle(.button).buttonStyle(LegacyTintedCapsuleStyle(compact: compact)).menuIndicator(.hidden).fixedSize()
        }
    }

    /// A grouped card inside a sheet or popover: the card colour and a hairline, no shadow, so
    /// it sits on the page background as settings groups do without stacking a second frame
    /// inside the window's own.
    func groupedCard(radius: CGFloat = DS.smallRadius) -> some View {
        environment(\.onCard, true)
        .background {
            RoundedRectangle(cornerRadius: radius, style: .continuous).fill(DS.surface)
                .shadow(color: .black.opacity(0.045), radius: 7, y: 2)
                .shadow(color: .black.opacity(0.03), radius: 1, y: 0.5)
        }
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(DS.hairline, lineWidth: 0.6))
    }

    /// Scrolling content fades out under a sheet's fixed header and footer instead of being
    /// cut by a line.
    /// A glass container for tables, lists and editors, inset by the gutter.
    func glassPanel() -> some View {
        scrollContentBackground(.hidden)
            .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
            .glass(material: false)
            .entrance(0)
            .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
    }
}






/// A page's first row, under the toolbar: what the page shows (filters, search) on the left,
/// what it does (buttons) on the right. It is only a small gap when there is neither.
struct PageHeaderRow<Leading: View, Actions: View>: View {
    let hasLeading: Bool
    let hasActions: Bool
    @ViewBuilder var leading: Leading
    @ViewBuilder var actions: Actions

    var body: some View {
        // Notices live in the window toolbar (`NoticeStrip`), never in this row.
        if hasLeading || hasActions {
            HStack(spacing: 12) {
                if hasLeading { HStack(spacing: 10) { leading }.glassButton() }
                Spacer(minLength: 0)
                if hasActions {
                    AdaptiveToolbar { HStack(spacing: 8) { actions }.glassButton().fixedSize() }.layoutPriority(1)
                }
            }
            .frame(minHeight: 30)
            .padding(.horizontal, DS.gutter).padding(.top, 12).padding(.bottom, 12)
            .alignedWithPageScroll()
        } else {
            Color.clear.frame(height: 12)
        }
    }
}

struct PaneHeader<Leading: View, Trailing: View>: View {
    let title: String
    var subtitle: String?
    var compact = false
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.pageActive) private var pageActive
    var body: some View {
        if compact {
            AdaptiveToolbar(spacing: 12) {
                Text(title).font(DS.labelStrong)
                if let subtitle { Text(subtitle).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1) }
                HStack(spacing: 8) { leading }.glassButton()
                Spacer(minLength: 8)
                HStack(spacing: 8) { trailing }.glassButton()
            }.padding(.horizontal, 12).padding(.vertical, 10)
        } else {
            // The title and subtitle sit in the window toolbar, beside the sidebar button; the
            // page keeps its filters and actions as its first row.
            PageHeaderRow(hasLeading: Leading.self != EmptyView.self, hasActions: Trailing.self != EmptyView.self) { leading } actions: { trailing }
            // The window keeps the title for Mission Control and the Window menu; the toolbar
            // shows it at 20 pt, the subtitle beside it on the same line. Only the page on
            // screen speaks for the window: pages kept alive behind it add nothing.
            .modifier(WindowTitle(title: L(title), item: toolbarTitle, active: pageActive))
        }
    }

    /// Width left for the subtitle beside the title, the notice and the mode buttons.
    private var subtitleRoom: CGFloat {
        guard pageWidth.isFinite else { return 420 }
        let notice: CGFloat = pageWidth < 1000 ? 60 : 300
        return min(420, pageWidth - notice - 300 - CGFloat(title.count) * 18 - 70)
    }

    private var toolbarTitle: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(L(title)).font(DS.sheetTitle).foregroundStyle(DS.ink)
                .lineLimit(1).fixedSize()
            // The subtitle takes only what the notice and the modes leave, and goes when that is
            // too little: a toolbar item asking for more than fits is moved into an overflow menu.
            if let subtitle, !subtitle.isEmpty, subtitleRoom >= 90 {
                Text(subtitle).font(DS.small).monospacedDigit().foregroundStyle(DS.ink2)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: subtitleRoom, alignment: .leading)
            }
        }
        // Lines up with the page content below (the gutter), not with the sidebar's edge.
        .padding(.leading, 20)
    }



}

extension PaneHeader where Leading == EmptyView {
    init(title: String, subtitle: String? = nil, compact: Bool = false, @ViewBuilder trailing: () -> Trailing) {
        self.init(title: title, subtitle: subtitle, compact: compact, leading: { EmptyView() }, trailing: trailing)
    }
}

extension PaneHeader where Leading == EmptyView, Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, compact: Bool = false) {
        self.init(title: title, subtitle: subtitle, compact: compact, leading: { EmptyView() }, trailing: { EmptyView() })
    }
}

/// Rounded card on the pane background.
struct CardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(DS.cardPadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .glass()
    }
}

extension View {
    func card() -> some View { modifier(CardModifier()) }
}

/// A page fades and rises a few points into place when it opens.
struct PaneAppear: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    func body(content: Content) -> some View {
        // A page fades in; its cards add the only movement (Entrance).
        content
            .opacity(shown || reduceMotion ? 1 : 0)
            .onAppear { withAnimation(.easeOut(duration: 0.18)) { shown = true } }
    }
}

/// Content rises into place when a pane opens, each piece a beat after the last.
struct Entrance: ViewModifier {
    let index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false
    func body(content: Content) -> some View {
        content
            .opacity(shown || reduceMotion ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 6)
            .onAppear { withAnimation(DS.entrance.delay(Double(min(index, 6)) * 0.035)) { shown = true } }
    }
}

extension View {
    func entrance(_ index: Int) -> some View { modifier(Entrance(index: index)) }
}


/// Card caption with a tinted symbol, e.g. "↑ 上传".
struct CardTitle: View {
    let text: String
    let icon: String
    /// The card's category hue; nil keeps the quiet grey symbol.
    var tint: Color?
    var body: some View {
        Label {
            Text(text).font(DS.heading).foregroundStyle(DS.ink2)
        } icon: {
            if let tint {
                ThemedGlyph(symbol: icon, tint: tint, size: 22)
            } else {
                Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(DS.ink3)
            }
        }
        .labelStyle(BadgeLabelStyle())
    }
}

struct BadgeLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) { configuration.icon; configuration.title }
    }
}

/// Section heading in the System Settings manner: small, secondary, above a group of cards.
/// What a page's settings mean, said once under the content as System Settings does: quiet
/// grey text, no box and no icon, so the page opens on the work rather than an explanation.
/// A link may lead to the page the note talks about. Notices that report a state the user may
/// need to act on stay as `GuideStrip`s at the top.
struct PageFootnote: View {
    let text: String
    var action: (String, () -> Void)? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(L(text)).font(DS.small).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            if let action { Button(L(action.0), action: action.1).inlineLink() }
        }
        .padding(.horizontal, 4).padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SectionTitle: View {
    let text: String
    var color: Color = .secondary
    var body: some View {
        Text(text).font(DS.heading).monospacedDigit().foregroundStyle(DS.ink2)
            .padding(.top, 8).padding(.bottom, 2).padding(.leading, 1)
    }
}

/// A figure with its unit set right after it ("9.3 MB/s"). The pair reserves `width`
/// so neighbours don't shift as digits change, but the unit always hugs the number.
struct BigNumber: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: String
    var unit: String = ""
    var width: CGFloat = 120
    var size: CGFloat = 24
    var body: some View {
        // Figure and unit stay within a 3:2 size ratio so the unit reads as part of the value.
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(verbatim: value).liveFigure(Double(value) ?? 0)
                .id(unit).font(DS.figure(size)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65)
            if !unit.isEmpty {
                Text(unit).font(DS.labelStrong).foregroundStyle(DS.ink2).fixedSize()
            }
        }
        .frame(width: width, alignment: .leading)
    }
}

/// The displayed number interpolates between samples. A unit change starts a new
/// number view, so KB and MB are never interpolated as if they were the same unit.
extension View {
    /// A figure that changes in place (a rate, a count, a latency, a share): its digits roll to
    /// the new value, up or down as it moved, once per change (`DS.figureChange`). The one way
    /// every live number moves; a count-up drawn frame by frame kept the rates redrawing all
    /// the time. Reduce Motion shows the new value at once.
    func liveFigure(_ value: Double) -> some View { modifier(LiveFigure(value: value)) }
}

private struct LiveFigure: ViewModifier {
    let value: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .contentTransition(reduceMotion ? .identity : .numericText(value: value))
            .animation(reduceMotion ? nil : DS.figureChange, value: value)
    }
}

// MARK: activity

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

// MARK: overview

/// A drag reports cumulative translation, so every update uses the original size.
struct PaneResize {
    private var origin: Double?
    var isDragging: Bool { origin != nil }

    mutating func update(current: Double, translation: Double, range: ClosedRange<Double>) -> Double {
        let start = origin ?? min(max(current.isFinite ? current : range.lowerBound, range.lowerBound), range.upperBound)
        guard translation.isFinite else { return start }
        origin = start
        return min(max(start + translation, range.lowerBound), range.upperBound)
    }

    mutating func end() { origin = nil }
}

/// A pane whose width the user drags from its leading or trailing edge; the width is
/// remembered per `key`. Double-click the handle to restore the default.
struct ResizablePane<Content: View>: View {
    let key: String
    let defaultWidth: CGFloat
    let range: ClosedRange<CGFloat>
    /// The edge the handle sits on, i.e. the side facing the neighbouring pane.
    var edge: HorizontalEdge = .leading
    @ViewBuilder var content: Content
    @AppStorage private var stored: Double
    @State private var resize = PaneResize()
    @State private var hovering = false

    init(key: String, defaultWidth: CGFloat, range: ClosedRange<CGFloat>, edge: HorizontalEdge = .leading, @ViewBuilder content: () -> Content) {
        self.key = key; self.defaultWidth = defaultWidth; self.range = range; self.edge = edge
        self.content = content()
        _stored = AppStorage(wrappedValue: Double(defaultWidth), "pane.width.\(key)")
    }

    var body: some View {
        let width = min(max(stored.isFinite ? CGFloat(stored) : defaultWidth, range.lowerBound), range.upperBound)
        content
            .frame(width: width)
            .overlay(alignment: edge == .leading ? .leading : .trailing) {
                Color.clear.frame(width: 10)
                    .contentShape(Rectangle())
                    .overlay {
                        Capsule().fill(DS.accent.opacity(hovering || resize.isDragging ? 0.55 : 0))
                            .frame(width: 3).padding(.vertical, 20)
                    }
                    // Centred in the gap between this pane and its neighbour.
                    .offset(x: edge == .leading ? -DS.gap / 2 - 5 : DS.gap / 2 + 5)
                    .onHover { inside in
                        guard hovering != inside else { return }
                        hovering = inside
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            let delta = edge == .leading ? -value.translation.width : value.translation.width
                            stored = resize.update(current: Double(width), translation: Double(delta),
                                                   range: Double(range.lowerBound)...Double(range.upperBound))
                        }
                        .onEnded { _ in resize.end() })
                    .onDisappear {
                        resize.end()
                        if hovering { NSCursor.pop(); hovering = false }
                    }
                    .onTapGesture(count: 2) { withAnimation(DS.spring) { stored = Double(defaultWidth) } }
                    .appHelp(L("拖动调整宽度，双击恢复默认"))
            }
    }
}

extension View {
    /// The system draws no title in the toolbar (macOS 15+); pages draw their own.
    @ViewBuilder func hidingSystemToolbarTitle() -> some View {
        if #available(macOS 15, *) {
            // The toolbar draws no band of its own: the page colour runs up behind the title,
            // so the title bar and the page read as one surface.
            toolbar(removing: .title).toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else { self }
    }
}


/// The page's title in the window toolbar and as the window title, while the page is shown.
private struct WindowTitle<Item: View>: ViewModifier {
    let title: String
    let item: Item
    let active: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if active {
            content
                .navigationTitle(title)
                .toolbar {
                    if #available(macOS 26, *) {
                        ToolbarItem(placement: .navigation) { item }.sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .navigation) { item }
                    }
                }
        } else {
            content
        }
    }
}

/// Liquid Glass, except in Aurora dark, where surfaces are matte (glass reads as a bright
/// smear on near-black).
private struct GlassSurfaceModifier<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    let enabled: Bool
    let clear: Bool
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.rawGlass(shape, tint: tint, interactive: interactive, enabled: enabled && !InterfaceTheme.matte(scheme), clear: clear)
    }
}

/// A slider in the app's own look, for a whole-number setting: the quota track (`DS.quotaTrack`),
/// the chosen part in the accent, and a white knob with a contact shadow that takes an accent
/// ring under the pointer, while dragging and when focused. `alertTail` tints the part past the
/// knob amber (the range that triggers an alert). The value follows the drag; `commit` is called
/// once it is set (drag end, arrow keys, VoiceOver), so work that follows a change runs once.
struct AccentSlider: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let label: String
    /// Values marked on the track (the common choices), as small dots.
    var marks: [Int] = []
    var alertTail = false
    let commit: (Int) -> Void
    @Environment(\.isEnabled) private var enabled
    @Environment(\.previewHover) private var previewHover
    @State private var hovering = false
    @State private var dragging = false
    @FocusState private var focused: Bool
    private let knob: CGFloat = 18
    private let track: CGFloat = 6

    private func clamp(_ value: Int) -> Int { min(range.upperBound, max(range.lowerBound, value)) }

    var body: some View {
        GeometryReader { geometry in
            let span = max(1, geometry.size.width - knob)
            let fraction = CGFloat(clamp(value) - range.lowerBound) / CGFloat(max(1, range.upperBound - range.lowerBound))
            let centre = knob / 2 + span * fraction
            let place = { (mark: Int) in knob / 2 + span * CGFloat(mark - range.lowerBound) / CGFloat(max(1, range.upperBound - range.lowerBound)) }
            let lifted = enabled && (hovering || previewHover || dragging || focused)
            ZStack(alignment: .leading) {
                Capsule().fill(DS.quotaTrack).frame(height: track)
                if alertTail {
                    Capsule().fill(DS.warn.opacity(enabled ? 0.22 : 0.12))
                        .frame(width: max(track, geometry.size.width - centre + track / 2), height: track)
                        .offset(x: centre - track / 2)
                }
                Capsule().fill(enabled ? DS.accent : DS.ink3.opacity(0.5)).frame(width: max(track, centre), height: track)
                ForEach(marks.filter(range.contains), id: \.self) { mark in
                    Circle().fill(mark <= value ? Color.white.opacity(0.75) : DS.ink3.opacity(0.55))
                        .frame(width: 3, height: 3).offset(x: place(mark) - 1.5)
                }
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.10), lineWidth: 0.5))
                    .shadow(color: .black.opacity(dragging ? 0.26 : 0.18), radius: dragging ? 4 : 2, y: 1)
                    .background(Circle().fill(DS.accent.opacity(focused ? 0.35 : 0.22)).padding(lifted ? -4 : 0))
                    .frame(width: knob, height: knob)
                    .scaleEffect(dragging ? 1.08 : 1)
                    .offset(x: centre - knob / 2)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    if !dragging { withAnimation(DS.spring) { dragging = true } }
                    value = step(drag.location.x, span: span)
                }
                .onEnded { drag in
                    withAnimation(DS.spring) { dragging = false }
                    commit(step(drag.location.x, span: span))
                })
            .animation(dragging ? nil : DS.spring, value: value)
            .animation(DS.spring, value: lifted)
        }
        .frame(height: 24)
        .onHover { hovering = $0 }
        .focusable(enabled)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { commit(clamp(value - 1)); return .handled }
        .onKeyPress(.rightArrow) { commit(clamp(value + 1)); return .handled }
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue("\(clamp(value))%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: commit(clamp(value + 1))
            case .decrement: commit(clamp(value - 1))
            @unknown default: break
            }
        }
    }

    private func step(_ x: CGFloat, span: CGFloat) -> Int {
        let fraction = min(1, max(0, (x - knob / 2) / span))
        return clamp(range.lowerBound + Int((fraction * CGFloat(range.upperBound - range.lowerBound)).rounded()))
    }
}

/// What a list shows while it loads: its own rows as quiet bars in the shape of the rows to
/// come, under one line saying what is loading. The rows then fade in where the bars were, so
/// the page does not jump (a spinner in an empty box grew into the list when the rows came).
/// Still: no shimmer loops; the small spinner in the line is the only motion.
struct LoadingRows: View {
    let label: String
    var rows = 6
    var rowHeight: CGFloat = 30
    /// The columns, as shares of the row's width (the list's own, so the bars sit under its
    /// headers); each bar fills part of its column.
    var columns: [CGFloat] = [0.06, 0.20, 0.50, 0.24]
    var zebra = true
    /// Rows differ a little in length, as real ones do.
    private static let lengths: [CGFloat] = [1, 0.78, 0.92, 0.66, 0.86, 0.72, 0.95, 0.8]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L(label)).font(DS.small).foregroundStyle(DS.ink3)
            }
            .padding(.horizontal, 12).frame(height: rowHeight)
            GeometryReader { geometry in
                let width = max(0, geometry.size.width - 24 - CGFloat(max(0, columns.count - 1)) * 12)
                VStack(spacing: 0) {
                    ForEach(0..<rows, id: \.self) { row in
                        HStack(spacing: 12) {
                            ForEach(columns.indices, id: \.self) { column in
                                let columnWidth = (width * columns[column]).rounded()
                                let fill = column == 0 ? 0.4 : 0.62 * Self.lengths[(row + column) % Self.lengths.count]
                                RoundedRectangle(cornerRadius: 3, style: .continuous).fill(DS.quotaTrack)
                                    .frame(width: max(12, (columnWidth * fill).rounded()), height: 8)
                                    .frame(width: columnWidth, alignment: .leading)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12).frame(height: rowHeight)
                        .background(zebra && row % 2 == 1 ? DS.zebra : .clear)
                    }
                }
            }
            .frame(height: rowHeight * CGFloat(rows))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(label))
    }
}

/// `LoadingRows` for pages of cards (the policy groups): quiet cards with a title bar and two
/// lines, as many as a first screen holds.
struct LoadingCards: View {
    let label: String
    var count = 6
    var minimum: CGFloat = 260
    var height: CGFloat = 112

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L(label)).font(DS.small).foregroundStyle(DS.ink3)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: DS.gap)], spacing: DS.gap) {
                ForEach(0..<count, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 10) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(DS.quotaTrack).frame(width: 96, height: 10)
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(DS.quotaTrack).frame(height: 8)
                            .padding(.trailing, index % 2 == 0 ? 40 : 72)
                        RoundedRectangle(cornerRadius: 3, style: .continuous).fill(DS.quotaTrack).frame(width: 140, height: 8)
                        Spacer(minLength: 0)
                    }
                    .padding(14).frame(height: height).frame(maxWidth: .infinity, alignment: .leading)
                    .glass()
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(label))
    }
}
