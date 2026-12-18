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
        case .running: Verdict.ok.color
        case .starting: Verdict.checking.color
        case .stopped: DS.off
        case .failed: Verdict.problem.color
        }
    }
}

/// The tier-1 state mark of a page's hero card (activity, egress guard, the desktop guard card),
/// drawn as a Liquid Glass button: a disc of glass with a rim of light along its top-leading and
/// bottom-trailing edges and a little light gathered at the bottom, as glass refracts it.
///
/// - Lit (a state colour): tinted glass. Light: the colour as a solid lens under a white symbol.
///   Dark: a deep translucent lens with the symbol in the colour, so it never turns pastel-on-white.
/// - Off (`DS.off` / `DS.ink2`): clear glass with the symbol in quiet ink — nothing lit.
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
    private var lit: Bool { tone != DS.off && tone != DS.ink2 }
    /// The lens colour. Amber text is deepened for contrast and goes muddy as a fill; the fill
    /// takes its brighter step.
    private var lens: Color { tone }

    var body: some View {
        ZStack {
            if pulsing {
                Circle().strokeBorder(tone.opacity(dark ? 0.32 : 0.28), lineWidth: 1).padding(-4)
                    .transition(.float)
            }
            // Not the system's glass: its tint is greyed in an inactive window, and a state mark
            // must keep its colour wherever the window is (seen on macOS 26, 2026-12-03).
            GlassLens(tint: lit ? lens : nil, size: size, sweeps: sweeps)
            Image(systemName: symbol)
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundStyle(lit ? (dark ? lens : Color.white) : DS.ink2)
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
    var tone: Color = DS.ink2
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
        let tone: Color = warning ? Verdict.attention.color : on ? AccentRole.on.color : DS.ink2
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .symbolEffect(.bounce, value: on)
                // The system button font (13 pt regular), as every glass button's title.
                Text(title)
                Circle().fill(on || warning ? tone : DS.ink2.opacity(0.5)).frame(width: 6, height: 6).frame(width: 10, height: 10)
            }
            .foregroundStyle(on || warning ? tone : DS.ink)
            .animation(DS.highlight, value: on)
        }
        // In the toolbar the system draws it, as its neighbours; elsewhere a glass button.
        .modifier(PillStyle(toolbar: toolbar))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A page that declares the window toolbar itself (`PaneHeader(inToolbar:)`): the main window
/// then adds none of its own items, so one declaration fixes the whole order.
struct PageOwnsToolbar: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct PillStyle: ViewModifier {
    let toolbar: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if toolbar { content } else { content.buttonStyle(SecondaryCapsuleStyle(compact: toolbar)) }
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
    case .untested, .noRoundTrip: color = DS.ink2
    case .good: color = Verdict.ok.color
    case .ok: color = Verdict.attention.color
    case .slow, .timeout: color = Verdict.problem.color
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
        // No figure: not tested, or passed without a round trip (no dot, 6.4).
        let untested = latency == nil || LatencyClassification(milliseconds: latency) == .noRoundTrip
        HStack(spacing: 4) {
            if !untested { Circle().fill(color).frame(width: 5, height: 5) }
            if !(compact && untested) {
                // The dot carries the state; the figure stays in text colour so a long list of
                // ordinary latencies reads calm. Only a failure turns the words red.
                Text(untested ? "—" : text).font(DS.footnote.monospacedDigit())
                    .foregroundStyle(untested ? DS.ink2.opacity(0.7) : LatencyClassification(milliseconds: latency) == .timeout ? Verdict.problem.color : DS.ink2)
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
    var help = "测试当前配置中节点的延迟，最多同时测试 4 个节点"
    /// A window toolbar item: the system draws it; the name stays, the progress is in the help.
    var toolbar = false

    var body: some View {
        if toolbar {
            Button { core.testAll() } label: {
                Label(LocalizedStringKey(AppCommand.testLatency.title), systemImage: core.isMeasuringLatency ? "hourglass" : AppCommand.testLatency.icon)
            }
            .disabled(!core.canTestNodes || core.isMeasuringLatency)
            .actionHelp(core.isMeasuringLatency ? "正在测试…" : core.testLatencyTitle() ?? "测试延迟",
                        detail: core.isMeasuringLatency && core.automaticLatencyTotal > 0
                            ? "\(core.automaticLatencyTotal - core.automaticLatencyRemaining)/\(core.automaticLatencyTotal)" : help)
        } else {
            glassBody
        }
    }

    private var glassBody: some View {
        Button { core.testAll() } label: {
            HStack(spacing: 8) {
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


/// A system background for standalone previews and surfaces without a system container.
/// Main windows, sheets and their safe areas keep the backgrounds supplied by AppKit.
struct Backdrop: View {
    var body: some View { Color(nsColor: .windowBackgroundColor) }
}

/// The width of the page area beside the sidebar, so the window toolbar can give way (shorter
/// subtitle, notice as an icon) instead of macOS moving its items into an overflow menu.
private struct PageWidthKey: EnvironmentKey { static let defaultValue: CGFloat = .infinity }
/// The window toolbar shows its items' names under the icons (`ToolbarShowsTextReader`, read once
/// in the main window), so a page can fit its items to the room each display mode leaves.
private struct ToolbarShowsTextKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var toolbarShowsText: Bool {
        get { self[ToolbarShowsTextKey.self] }
        set { self[ToolbarShowsTextKey.self] = newValue }
    }
}

/// Page widths at which a toolbar item takes its wider form, one for each display mode (icons
/// only; icons and names), measured in the running window (docs/design-system.md 7.1).
struct ToolbarFit {
    let iconsOnly: CGFloat
    let withText: CGFloat
    func fits(pageWidth: CGFloat, showsText: Bool) -> Bool { pageWidth >= (showsText ? withText : iconsOnly) }
}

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
}

/// A search field shaped like the other glass controls.
struct SearchField: View {
    let prompt: String
    @Binding var text: String
    /// Fixed width; nil fills the available width.
    var width: CGFloat? = 240
    var onSubmit: (() -> Void)?
    @State private var focusRequest = 0
    /// The system's search field (2026-12-09: no longer a drawn magnifier beside a plain field):
    /// its clear button and Escape are the system's; ⌘F puts the caret in it.
    var body: some View {
        SystemSearchField(prompt: prompt, text: $text, onSubmit: onSubmit, focusRequest: focusRequest)
            .accessibilityLabel(L(prompt))
            .background {
                Button("") { focusRequest += 1 }.keyboardShortcut("f").hidden().accessibilityHidden(true)
            }
            .frame(width: width)
            .frame(maxWidth: width == nil ? .infinity : nil)
    }
}

/// A system text field with optional caller-owned focus. Prompts and input-method
/// composition are drawn by the field, including its inactive and accessibility states.
struct QuietTextField: View {
    @Binding var text: String
    let prompt: Text
    var axis: Axis = .horizontal
    var focus: FocusState<Bool>.Binding?
    @FocusState private var ownFocus: Bool

    var body: some View {
        let field = TextField("", text: $text, prompt: prompt, axis: axis)
        if let focus { field.focused(focus) } else { field.focused($ownFocus) }
    }
}

/// Segmented control: the system's segmented control, its own track, thumb and motion.
struct GlassSegmented<T: Hashable>: View {
    let options: [(T, String, String?)]
    @Binding var selection: T
    var body: some View {
        // The system's segmented control (HIG → Segmented controls): its own glass track,
        // grey selection, height and 13 pt title, as Finder's view switcher.
        Picker("", selection: $selection) {
            ForEach(options, id: \.0) { value, title, icon in
                if let icon { Label(title, systemImage: icon).tag(value) } else { Text(title).tag(value) }
            }
        }
        .pickerStyle(.segmented).labelsHidden()
        .neutralSegments()
    }
}

extension View {
    /// Every segmented control in content (design-system.md 6.1, class 选择): the chosen segment
    /// lifted on the grey track, as Finder's. In content the system fills it with the accent (the
    /// window's tint or the system blue); `.controlColor` kept it grey in light only and turned
    /// system blue in dark (VM 12-15: the panel's 应用/主机, settings' 中/大). One neutral lift
    /// per appearance instead.
    func neutralSegments() -> some View { tint(Color(nsColor: Self.segmentLift)) }
}

private extension View {
    static var segmentLift: NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 0.40, alpha: 1) : .white
        }
    }
}

extension View {
    /// Header above the pane's content; content scrolls under nothing, so headers stay crisp on glass.
    func paneHeader<H: View>(@ViewBuilder _ header: () -> H) -> some View {
        // The page's content buttons are the theme's (`ThemeButtonStyle`); the header's toolbar
        // items keep the system's.
        VStack(spacing: 0) { header(); self.themeButtons() }.alignPageScrollContent()
    }

    /// Content surface. On macOS 26 a Liquid Glass card over a light surface tint, so text keeps
    /// its contrast; before that a crisp card with a hairline and a soft shadow. `material: false`
    /// keeps the plain card for long scrolling tables, where live glass would cost frames.
    func glass(radius: CGFloat = DS.radius, highlighted: Bool = false, material: Bool = true) -> some View {
        modifier(CardSurface(radius: radius, highlighted: highlighted, material: material))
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

    /// Glass push button; `prominent` tints it with the accent colour.
    @ViewBuilder
    func glassButton(prominent: Bool = false, large: Bool = false) -> some View {
        if prominent { buttonStyle(PrimaryCapsuleStyle(large: large)) } else { buttonStyle(SecondaryCapsuleStyle(large: large)) }
    }

    /// A pull-down menu drawn as the same glass push button as its neighbours, so a menu and a
    /// button side by side read as one row of controls; a chevron after the title marks it as
    /// one that opens a menu.
    @ViewBuilder
    func glassMenu(prominent: Bool = false, toolbar: Bool = false) -> some View {
        // The system's glass pull-down, with its own indicator (a menu ignores a primitive
        // button style, so the system style is set on the menu itself).
        systemGlassMenu(prominent ? .prominent : .standard, toolbar: toolbar)
    }

    /// An inline text action (Expand, Copy body): plain caption text in the accent colour, or in
    /// faint ink for a destructive or dismissive one (Clear all, Skip this version).
    @ViewBuilder
    func inlineLink(faint: Bool = false) -> some View {
        // The system's link button (accent words, hand pointer) or, faint, its borderless button.
        // The link's theme blue set here: under the window's neutral tint the system link drew
        // its words black or white (VM 12-12: 批量选择, 添加条件).
        // Disabled, both take the system's disabled text colour (`LinkWords`): a colour set on
        // the button replaces the link's own disabled grey, and without one the neutral tint drew
        // 全部添加 with every candidate already added in dark ink, as an action (VM round 20).
        if faint { buttonStyle(.borderless).modifier(LinkWords(ink: DS.ink2)).font(DS.footnote) } else { buttonStyle(.link).modifier(LinkWords(ink: AccentRole.link.color)).font(DS.footnote) }
    }

    /// A menu that is a window toolbar item: the toolbar draws it, as its neighbours; the arrow
    /// says it opens a choice (hidden for an actions menu such as 更多).
    func toolbarMenu(indicator: Bool = true) -> some View {
        menuStyle(.automatic).menuIndicator(indicator ? .visible : .hidden)
    }

    func roundMenu() -> some View {
        // The system's borderless pull-down: a bare symbol, as a row's "…" menu in Finder.
        // Its symbol only, whatever label it is given (a Label without a style drew “… 更多”).
        menuStyle(.button).buttonStyle(.borderless).labelStyle(.iconOnly).foregroundStyle(DS.ink2).tint(DS.ink2).menuIndicator(.hidden).fixedSize()
    }

    /// A popover on the sheet surface instead of the system's frosted material, so lists and
    /// details that open from a page look like the page (docs/design-system.md 6).
    func solidPopover<Content: View>(isPresented: Binding<Bool>, arrowEdge: Edge = .top,
                                     @ViewBuilder content: @escaping () -> Content) -> some View {
        popover(isPresented: isPresented, arrowEdge: arrowEdge) {
            // macOS 26: the system's glass popover (HIG → Popovers); a solid sheet before.
            content().environment(\.onCard, true)
        }
    }

    /// An accent-tinted action that is not the main one (`TintedCapsuleStyle`).
    func tintedButton(compact: Bool = true) -> some View { buttonStyle(TintedCapsuleStyle(compact: compact)) }

    /// A pull-down menu in the tinted style.
    @ViewBuilder
    func tintedMenu(compact: Bool = true) -> some View {
        systemGlassMenu(.tinted)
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
                if hasLeading { HStack(spacing: 12) { leading }.glassButton() }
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
    /// The filters and actions go into the window toolbar, beside the title: one toolbar per
    /// window, no row of controls in the page (docs/design-system.md 3, 6.1). Pages move here
    /// one by one.
    var inToolbar = false
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.pageActive) private var pageActive
    var body: some View {
        if compact {
            AdaptiveToolbar(spacing: 12) {
                Text(title).font(DS.bodyStrong)
                if let subtitle { Text(subtitle).font(DS.body).foregroundStyle(DS.ink2).lineLimit(1) }
                HStack(spacing: 8) { leading }.glassButton()
                Spacer(minLength: 8)
                HStack(spacing: 8) { trailing }.glassButton()
            }.padding(.horizontal, 12).padding(.vertical, 12)
        } else {
            // The title and subtitle sit in the window toolbar, beside the sidebar button; the
            // page keeps its filters and actions as its first row, or hands them to the toolbar.
            Group {
                if inToolbar {
                    // The page declares its items itself (`PageToolbar`).
                    Color.clear.frame(height: 0)
                } else {
                    PageHeaderRow(hasLeading: Leading.self != EmptyView.self, hasActions: Trailing.self != EmptyView.self) { leading } actions: { trailing }
                }
            }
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
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(L(title)).font(DS.toolbarTitle).foregroundStyle(DS.ink)
                .lineLimit(1).fixedSize()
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
    @Environment(\.flatSurfaces) private var flat
    func body(content: Content) -> some View {
        if flat {
            content.flatBlock()
        } else {
            content
                .padding(DS.cardPadding)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .glass()
        }
    }
}

/// A block drawn on the page itself (design-system.md 4.7): no fill, no shadow; a hairline
/// above it and the page's own spacing set it apart. Pages migrated to the flat look set
/// `flatSurfaces`, and their `card()` and dashboard blocks draw this way.
private struct FlatSurfacesKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var flatSurfaces: Bool {
        get { self[FlatSurfacesKey.self] }
        set { self[FlatSurfacesKey.self] = newValue }
    }
}

extension View {
    func flatBlock() -> some View {
        padding(.top, DS.cardPadding).padding(.bottom, 4)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .overlay(alignment: .top) { Rectangle().fill(DS.hairline).frame(height: 1) }
    }
}

extension View {
    func card() -> some View { modifier(CardModifier()) }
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
                Image(systemName: icon).font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2)
            }
        }
        .labelStyle(BadgeLabelStyle())
    }
}

struct BadgeLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) { configuration.icon; configuration.title }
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
            Text(L(text)).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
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
            .padding(.top, 8).padding(.bottom, 2).padding(.leading, 2)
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
                .id(unit).font(size <= 15 ? DS.figureSmall : DS.figure).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65)
            if !unit.isEmpty {
                Text(unit).font(DS.bodyStrong).foregroundStyle(DS.ink2).fixedSize()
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
                        Capsule().fill(DS.ink2.opacity(hovering || resize.isDragging ? 0.55 : 0))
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
    /// The system draws no title in the toolbar (macOS 15+); pages draw their own. The toolbar's
    /// background stays the system's: its scroll-edge effect over content scrolled under it, as
    /// Finder's (hiding it let the rows show through under the title and the search).
    @ViewBuilder func hidingSystemToolbarTitle() -> some View {
        toolbar(removing: .title)
    }
}


/// A page's own items in the window toolbar, as Finder's: the title alone on the left; on the
/// right each control its own system item (an icon, its name under it when the toolbar shows
/// text, a `ToolbarSpacer` between items so no two share a capsule), then the window's notices
/// and takeover switches, the enhanced mode last. The whole row in one place, so its order is
/// fixed (docs/design-system.md 3, 6.1).
struct PageToolbar<Items: CustomizableToolbarContent>: ViewModifier {
    let items: Items
    @Environment(Core.self) private var core
    @Environment(\.pageActive) private var active
    @Environment(\.windowToolbarID) private var toolbarID
    @Environment(\.windowInspector) private var inspector
    func body(content: Content) -> some View {
        // One branch whatever `active` is: an if/else here gave the page a new identity each time
        // it was shown or hidden, so a page kept alive (`MainView.keptAlive`, the panel's views)
        // was rebuilt from scratch on every switch anyway. A hidden page adds no items.
        content
            .toolbar(id: toolbarID) {
                if active {
                    ToolbarSpacer(.flexible)
                    // Each `PageItem` brings the gap after it.
                    items
                    // Identifiers of their own: while the pages swap, the main window's items and
                    // these are both in the toolbar for a moment, and one identifier twice is an
                    // AppKit exception.
                    WindowToolbarTail(core: core, owner: "page", takeover: false, inspector: inspector)
                }
            }
            .preference(key: PageOwnsToolbar.self, value: active)
    }
}

/// The main window's toolbar for a page that declares none of its own: the command search, the
/// notices and the takeover switches, on the right. Declared on every page (the items, not the
/// modifier, depend on the page), so switching pages never rebuilds the pages kept alive.
struct MainWindowToolbar: ViewModifier {
    /// One identifier for the window's toolbar: the system keeps the shown text (icon only, or
    /// icon and text) under it, the same on every page. Another window needs an identifier of
    /// its own (`windowToolbarID`): AppKit keeps toolbars that share one in step, so the main
    /// window swapping pages rewrote the request window's toolbar mid-layout and crashed the
    /// app (seen in the test VM, 2026-12-06).
    nonisolated static let id = "main"
    let pageOwnsToolbar: Bool
    /// The activity page keeps the takeover switches in its toolbar as well; every other page
    /// has them only in the sidebar.
    var takeover = false
    let openCommands: () -> Void
    @Environment(Core.self) private var core
    @Environment(\.windowInspector) private var inspector
    @ViewBuilder func body(content: Content) -> some View {
        content.toolbar(id: Self.id) {
            if !pageOwnsToolbar {
                ToolbarSpacer(.flexible)
                // The activity page opens the panel, where the traffic is watched (3.3).
                if takeover {
                    ToolbarItem(id: "window.panel", placement: .primaryAction) {
                        Button { core.showPanel() } label: { Label("面板", systemImage: "rectangle.split.3x1") }
                            .actionHelp("面板", detail: "在单独的窗口中查看请求、DNS、客户端、流量与日志  ⌥⌘R")
                            .buttonStyle(.automatic)
                    }
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
                // The command search (⌘K) only on the activity page, which has no search of its
                // own. A magnifier in the toolbar reads as a search of the page: on 重写与解密,
                // DNS, 代理服务 it opened the window-wide palette instead (user, 12-15). ⌘K and
                // 显示 → 命令面板… stay on every page.
                if takeover {
                    ToolbarItem(id: "commands", placement: .primaryAction) {
                        Button(action: openCommands) { Label("搜索", systemImage: "magnifyingglass") }
                            .actionHelp("搜索与命令", detail: "查找页面、策略组、节点和操作  ⌘K")
                            .buttonStyle(.automatic)
                    }
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
                WindowToolbarTail(core: core, owner: "window", takeover: takeover, inspector: inspector)
            }
        }
    }
}

/// One toolbar item of a page, with the gap after it, so no two items share a capsule
/// (docs/design-system.md 7.1). The content is the system's control: a `Label` button or menu,
/// a segmented picker, a search field.
struct PageItem<Content: View>: CustomizableToolbarContent {
    let id: String
    /// The gap after it. Without one the next item shares its glass capsule, as Mail groups its
    /// related buttons (reply, reply all, forward); with one a new group starts.
    var gap = true
    let content: Content
    init(_ id: String, gap: Bool = true, @ViewBuilder content: () -> Content) { self.id = id; self.gap = gap; self.content = content() }
    var body: some CustomizableToolbarContent {
        // The system's toolbar buttons, whatever the page's content buttons are (`themeButtons`).
        ToolbarItem(id: id, placement: .primaryAction) { content.buttonStyle(.automatic) }
        if gap { ToolbarSpacer(.fixed, placement: .primaryAction) }
    }
}

/// Side-by-side views of one page (最近/活动, 全部/路由/系统/问题, the outbound mode): the
/// system's segmented control by name when there is room, else one menu. The two forms are two
/// items with their own identifiers: an item whose content changes size in place is not laid
/// out again by the toolbar.
struct PageChoice<Value: Hashable>: CustomizableToolbarContent {
    let id: String
    /// The name of the choice (its label in the menu form and under the icon).
    let title: String
    let options: [(value: Value, name: String)]
    let selection: Binding<Value>
    let expanded: Bool
    var help: String = ""
    var symbol = "line.3.horizontal.decrease"
    /// Off: the system's disabled look; `help` says why.
    var enabled = true

    var body: some CustomizableToolbarContent {
        if expanded {
            PageItem("\(id).segments") {
                Picker(LocalizedStringKey(title), selection: selection) { choices }
                    .pickerStyle(.segmented)
                    .disabled(!enabled)
                    .actionHelp(title, detail: help)
            }
        } else {
            PageItem("\(id).menu") {
                Menu {
                    Picker(LocalizedStringKey(title), selection: selection) { choices }
                        .pickerStyle(.inline).labelsHidden()
                } label: {
                    Label(LocalizedStringKey(title), systemImage: symbol)
                }
                .toolbarMenu()
                .disabled(!enabled)
                .actionHelp(title, detail: help)
            }
        }
    }

    @ViewBuilder private var choices: some View {
        ForEach(options.indices, id: \.self) { index in
            Text(LocalizedStringKey(options[index].name)).tag(options[index].value)
        }
    }
}

/// The system's search field (`NSSearchField`): its magnifier, clear button, Escape and focus ring
/// are the system's. In a toolbar item (placed where the page puts it; SwiftUI's `.searchable`
/// always sits at the far right) and in content (`SearchField`).
struct SystemSearchField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    /// Return in the field.
    var onSubmit: (() -> Void)?
    /// A change makes the field the window's first responder (⌘F).
    var focusRequest = 0
    /// A change gives the focus up, leaving the field.
    var blurRequest = 0
    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = L(prompt)
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        context.coordinator.focus = focusRequest
        context.coordinator.blur = blurRequest
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        let coordinator = context.coordinator
        coordinator.text = $text
        coordinator.onSubmit = onSubmit
        if field.stringValue != text { field.stringValue = text }
        if coordinator.focus != focusRequest {
            coordinator.focus = focusRequest
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
        if coordinator.blur != blurRequest {
            coordinator.blur = blurRequest
            DispatchQueue.main.async { if field.currentEditor() != nil { field.window?.makeFirstResponder(nil) } }
        }
    }
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var onSubmit: (() -> Void)?
        var focus = 0
        var blur = 0
        init(text: Binding<String>) { self.text = text }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField { text.wrappedValue = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)), let onSubmit else { return false }
            onSubmit()
            return true
        }
    }
}

/// The page's search: the system's search field as a toolbar item, shorter (another item) on a
/// narrow page.
struct PageSearch: CustomizableToolbarContent {
    let id: String
    let prompt: String
    let text: Binding<String>
    let full: Bool
    var body: some CustomizableToolbarContent {
        // The search and the window's own items leave the toolbar for its overflow menu last:
        // on a narrow window the page's other actions go first.
        if full {
            ToolbarItem(id: "\(id).search", placement: .primaryAction) { SystemSearchField(prompt: prompt, text: text).frame(width: 200) }
                .visibilityPriority(.high)
            ToolbarSpacer(.fixed, placement: .primaryAction)
        } else {
            // Short: the word alone; the page's longer prompt was cut (“名称、协议或服”, VM 12-15).
            ToolbarItem(id: "\(id).search.short", placement: .primaryAction) { SystemSearchField(prompt: "搜索", text: text).frame(width: 120) }
                .visibilityPriority(.high)
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
    }
}

/// A state that is on or off (follow the latest, pause updates, show a pane): a plain button,
/// its symbol in the accent while on and in the text colour while off; never greyed like a
/// disabled control, never a solid fill (docs/design-system.md 7.1).
struct PageStateButton: View {
    let title: String
    let symbol: String
    let on: Bool
    var help: String = ""
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(LocalizedStringKey(title), systemImage: symbol)
                .foregroundStyle(on ? AnyShapeStyle(AccentRole.on.color) : AnyShapeStyle(.primary))
        }
        .actionHelp(title, detail: help)
        .accessibilityValue(on ? Text("开") : Text("关"))
    }
}

/// Whether the window's toolbar shows the items' names under their icons (`NSToolbar.displayMode`,
/// the user's right-click choice), for a page that fits its items to the toolbar's width.
struct ToolbarShowsTextReader: NSViewRepresentable {
    @Binding var showsText: Bool
    func makeNSView(context: Context) -> Probe { Probe(showsText: $showsText) }
    func updateNSView(_ probe: Probe, context: Context) { probe.showsText = $showsText; probe.watch() }

    final class Probe: NSView {
        var showsText: Binding<Bool>
        private weak var watched: NSToolbar?
        private var observation: NSKeyValueObservation?
        private var windowObservation: NSKeyValueObservation?
        init(showsText: Binding<Bool>) { self.showsText = showsText; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // The window gets its toolbar after this view, and SwiftUI may replace it later.
            windowObservation = window?.observe(\.toolbar, options: [.initial, .new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.watch() }
            }
            watch()
        }
        /// Follows the window's current toolbar (the system may hand the window a new one).
        func watch() {
            guard let toolbar = window?.toolbar, toolbar !== watched else { return }
            watched = toolbar
            observation = toolbar.observe(\.displayMode, options: [.initial, .new]) { [weak self] toolbar, _ in
                let text = toolbar.displayMode != .iconOnly
                DispatchQueue.main.async {
                    guard let self, self.showsText.wrappedValue != text else { return }
                    self.showsText.wrappedValue = text
                }
            }
        }
    }
}

/// The window's own items, the same on every page: notices, then the takeover switches, the
/// enhanced mode at the far right. Each its own capsule.
struct WindowToolbarTail: CustomizableToolbarContent {
    let core: Core
    /// Who declares them (`window` or `page`), part of each identifier.
    let owner: String
    /// The takeover switches too: on the activity page only (elsewhere they are in the sidebar).
    var takeover = true
    /// The window's inspector: its switch comes first here, on a page that has one. Part of the
    /// page's own row (a separate toolbar's item was put beside the title by the system).
    var inspector: WindowInspector? = nil
    var body: some CustomizableToolbarContent {
        if let inspector, inspector.owner != nil {
            ToolbarItem(id: "\(owner).inspector", placement: .primaryAction) {
                Button { withAnimation(DS.spring) { inspector.toggle() } } label: {
                    Label(L("检查器"), systemImage: "sidebar.right")
                }
                .buttonStyle(.automatic)
                .actionHelp(inspector.isPresented ? "隐藏检查器" : "显示检查器", detail: inspector.help)
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        ToolbarItem(id: "\(owner).notices", placement: .primaryAction) { NoticeStrip(events: core.events, toolbarButton: true).buttonStyle(.automatic) }
            .visibilityPriority(.high)
        // The takeover switches leave the toolbar for its overflow menu last.
        if takeover {
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(id: "\(owner).system-proxy", placement: .primaryAction) { SystemProxyToolbarSwitch().buttonStyle(.automatic) }
                .visibilityPriority(.high)
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(id: "\(owner).enhanced-mode", placement: .primaryAction) { EnhancedModeToolbarSwitch().buttonStyle(.automatic) }
                .visibilityPriority(.high)
        }
    }
}

/// System Proxy as a toolbar switch: the system's toggle, filled with the accent when on (the
/// takeover is the one solid accent the design keeps, docs/design-system.md 6.4), with the warning
/// colour when it is on but the core is not running.
struct SystemProxyToolbarSwitch: View {
    @Environment(Core.self) private var core
    var body: some View {
        TakeoverToolbarButton(title: "系统代理", icon: "network", on: core.displayedSystemProxyOn, warning: core.proxyWithoutCore) {
            core.setSystemProxy(!core.displayedSystemProxyOn)
        }
        .disabled(!core.canRequestTakeover || (core.summary.httpListen == nil && core.summary.socksListen == nil))
        .actionHelp("系统代理", detail: core.proxyWithoutCore ? "系统代理已开启，但内核未运行，网络请求将失败" : "将系统 HTTP/HTTPS/SOCKS 代理设置为 Sluice")
    }
}

/// A takeover switch in the activity page's toolbar, as the released 2.1.8 drew it
/// (design-system.md 3.2, 2026-12-09): the toolbar's own capsule, never filled; on, its icon,
/// name and the state dot after it take the theme blue, the warning colour when it is on but not
/// doing its job; off, the dot is grey.
struct TakeoverToolbarButton: View {
    let title: String
    let icon: String
    let on: Bool
    var warning = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            // The name inside the capsule, not a `Label`: the toolbar would print a label's title
            // again under the item when it shows text.
            HStack(spacing: 8) {
                Image(systemName: icon); Text(LocalizedStringKey(title))
                // 2.1.8's state dot after the name (user, 2026-12-09): blue on, grey off, the
                // warning colour when on but not doing its job; the words alone read too faint.
                // The theme blue itself: in the window toolbar `.tint` resolves to the system
                // accent, not the theme's (user, 12-12).
                Circle().fill(warning ? AnyShapeStyle(Verdict.attention.color) : on ? AnyShapeStyle(AccentRole.on.color) : AnyShapeStyle(DS.ink2.opacity(0.5)))
                    .frame(width: 6, height: 6).frame(width: 10, height: 10)
                    .accessibilityHidden(true)
            }
                // 13 pt regular, as every other word in the window (docs/design-system.md 6.2);
                // the toolbar would otherwise set its titles heavier.
                .font(DS.body)
                .foregroundStyle(warning ? AnyShapeStyle(Verdict.attention.color) : on ? AnyShapeStyle(AccentRole.on.color) : AnyShapeStyle(DS.ink))
                .animation(DS.highlight, value: on)
        }
        .tint(DS.accent)
        .accessibilityValue(on ? L("已开启") : L("已关闭"))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The takeover switches at the foot of the main window's sidebar, from macOS 26.1: one row
/// each, the system's switch on the right (the accent when on, the warning colour when the
/// system proxy is on without a running core). They belong to the window, not to a page.
struct SidebarTakeover: View {
    @Environment(Core.self) private var core
    /// The system list dims its rows in a window that is not in front; these rows follow it.
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        // Lined up with the system list above, measured on macOS 27 (design-system.md 3.1): group
        // titles from 14 pt, row icons centred on 29 pt, row text from 46 pt, rows 32 pt tall.
        VStack(alignment: .leading, spacing: 0) {
            Text("接管").font(DS.captionStrong).foregroundStyle(.tertiary).lineLimit(1)
                .padding(.leading, 2).padding(.top, 8).padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            row("系统代理", icon: "network", on: core.displayedSystemProxyOn,
                enabled: core.canRequestTakeover && (core.summary.httpListen != nil || core.summary.socksListen != nil),
                detail: core.proxyWithoutCore ? "系统代理已开启，但内核未运行，网络请求将失败" : "将系统 HTTP/HTTPS/SOCKS 代理设置为 Sluice") {
                core.setSystemProxy($0)
            }
            .guideAnchor(.systemProxy)
            row("增强模式", icon: "shield.lefthalf.filled", on: core.displayedEnhancedModeOn,
                enabled: core.canRequestTakeover,
                detail: "增强模式以 root 权限运行内核，接管不遵循系统代理的应用（首次使用需批准辅助程序）") {
                core.requestEnhancedMode($0)
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func row(_ title: String, icon: String, on: Bool, enabled: Bool, detail: String,
                     set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 4) {
            // The system's label levels, as the list's rows and titles use: a level lighter in a
            // window that is not in front, and unavailable reads as unavailable, as the toolbar's
            // switches do (docs/design-system.md 6.1). The icons are drawn as the list's above
            // (13 pt, quiet ink); never blue: these are switches, not places.
            Image(systemName: icon).font(DS.body)
                .foregroundStyle(enabled ? AnyShapeStyle(DS.ink.opacity(0.72)) : AnyShapeStyle(.tertiary)).frame(width: 26)
            Text(LocalizedStringKey(title)).font(DS.body)
                .foregroundStyle(!enabled ? AnyShapeStyle(.tertiary) : appearsActive ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)).lineLimit(1)
            Spacer(minLength: 0)
            Toggle(LocalizedStringKey(title), isOn: Binding(get: { on }, set: set))
                .sluiceSwitch().labelsHidden()
                .tint(DS.accent)
                .disabled(!enabled)
                // Unavailable reads as unavailable, as its label beside it does: on the dark
                // sidebar glass the system's disabled switch kept a full white knob and read as
                // on (VM 12-17, todo 33).
                .opacity(enabled ? 1 : 0.45)
        }
        .padding(.leading, 4).frame(height: DS.navigationRowHeight)
        .actionHelp(title, detail: detail)
    }
}

struct EnhancedModeToolbarSwitch: View {
    @Environment(Core.self) private var core
    var body: some View {
        TakeoverToolbarButton(title: "增强模式", icon: "shield.lefthalf.filled", on: core.displayedEnhancedModeOn) {
            core.requestEnhancedMode(!core.displayedEnhancedModeOn)
        }
        .disabled(!core.canRequestTakeover)
        .actionHelp("增强模式", detail: "增强模式以 root 权限运行内核，接管不遵循系统代理的应用（首次使用需批准辅助程序）")
    }
}

/// The main window's inspector (`.inspector` on the split view's detail column, as Apple places it):
/// the window owns the column and the switch above it; the page on screen gives what it shows.
/// At window level the toolbar gets a section above the column, so the switch sits over the
/// inspector and the page's own items stay over the content.
@Observable @MainActor final class WindowInspector {
    /// Who supplies the content now (a page's name); nil when the page on screen has none.
    private(set) var owner: String?
    private(set) var content: AnyView?
    var isPresented = false
    /// What the switch says in its help.
    private(set) var help = ""
    /// Told when people show or hide the inspector, so the page keeps its choice.
    @ObservationIgnored private var remember: ((Bool) -> Void)?

    /// The page on screen offers an inspector: what it shows, and whether people left it open.
    func attach(_ owner: String, shown: Bool, help: String, remember: @escaping (Bool) -> Void) {
        if self.owner != owner { self.owner = owner; isPresented = shown }
        // Unchanged values are not set again: each set tells the window to update.
        if self.help != help { self.help = help }
        self.remember = remember
    }
    func show(_ owner: String, _ view: some View) {
        guard self.owner == owner else { return }
        content = AnyView(view)
    }
    func detach(_ owner: String) {
        guard self.owner == owner else { return }
        self.owner = nil; content = nil; remember = nil
    }
    /// The window moved to another page: an inspector that is not that page's goes with the page
    /// it belonged to (VM 12-12: DNS, 模块 and others showed the nodes or policy inspector). The
    /// window decides this, not each page's disappearance, which a kept page never has.
    func keep(only owner: String?) {
        guard let current = self.owner, current != owner else { return }
        detach(current)
    }
    func toggle() { set(!isPresented) }
    func set(_ shown: Bool) { isPresented = shown; remember?(shown) }
}

/// A window's inspector column (`.inspector` on the window's root, so the system gives it a
/// section of the toolbar of its own, its switch right above it), filled by the page on screen
/// (`WindowInspector`). The main window and the panel use the same one.
/// A form row in the inspector: the name in body ink, the value in secondary ink at the trailing
/// edge, as the system's row lays them out; the system's own style draws both in vibrant label
/// colours (see `WindowInspectorColumn`).
struct InkLabeledContent: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            configuration.label.foregroundStyle(DS.ink)
            Spacer(minLength: 8)
            configuration.content.foregroundStyle(DS.ink2).multilineTextAlignment(.trailing)
        }
    }
}

/// The window's inspector column: beside the content, inside the window's frame, its width taken
/// from the page (docs/design-system.md 3.2). Not the system's `.inspector`: on macOS that
/// column widened the window as it opened (1000 → 1280 pt in the test VM), and coming and going
/// with the page it laid the whole window out again on every page switch, the sidebar and the
/// toolbar included (user 12-17: “侧边栏还会自己动”“界面切换起来全部卡顿”). The main window and the
/// panel use the same one; its switch is one of the toolbar's last items (`WindowToolbarTail`).
struct WindowInspectorColumn: ViewModifier {
    let inspector: WindowInspector
    /// The width people dragged the column to (260–420 pt, the system inspector's range before).
    @AppStorage("windowInspector.width") private var storedWidth = Double(DS.inspectorWidth)
    @State private var dragStart: Double?

    static let widthRange: ClosedRange<Double> = 260...420

    func body(content: Content) -> some View {
        let shown = inspector.owner != nil && inspector.isPresented
        GeometryReader { proxy in
            // The page keeps its minimum beside the sidebar; the column gives way first.
            let room = Double(proxy.size.width - DS.sidebarWidth - DS.pageMinWidth)
            let width = max(Self.widthRange.lowerBound, min(storedWidth, Self.widthRange.upperBound, room))
            HStack(spacing: 0) {
                content
                    .environment(\.windowInspector, inspector)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if shown {
                    column
                        .frame(width: width)
                        .frame(maxHeight: .infinity)
                        .overlay(alignment: .leading) { edge(width: width) }
                        .transition(.move(edge: .trailing))
                }
            }
            // The column comes and goes with the page in the frame that swaps the page; only the
            // switch (`toggle`, which keeps the owner) animates it (user 12-17: “界面动起来很不协调”).
            .animation(nil, value: inspector.owner)
        }
    }

    private var column: some View {
        Group {
            if let content = inspector.content { content } else { Color.clear }
        }
        // The inks of the page beside it (design-system.md 6.2).
        .foregroundStyle(DS.ink)
        .labeledContentStyle(InkLabeledContent())
        .themeButtons()
        // The inspector scrolls without a bar, as the pages do (`pageScroll`).
        .pageScroll()
        // The column's width is the column's, never its content's: content that sized it
        // would resize the page beside it as the selection changes.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The page's own background under the column, its groups drawn as the page's
        // (user, 12-15: “右侧边栏背景能否和主窗口的一致”).
        .scrollContentBackground(.hidden)
        .background { InspectorSurface().ignoresSafeArea() }
    }

    /// The column's leading edge: the separator line, and a strip that drags its width.
    private func edge(width: Double) -> some View {
        // Below the toolbar only: up through it, the line ran between the toolbar's items.
        Rectangle().fill(DS.stroke).frame(width: 1)
            .overlay {
                Color.clear.frame(width: 8).contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            let start = dragStart ?? width
                            if dragStart == nil { dragStart = width }
                            storedWidth = max(Self.widthRange.lowerBound, min(Self.widthRange.upperBound, start - value.translation.width))
                        }
                        .onEnded { _ in dragStart = nil })
                    .accessibilityHidden(true)
            }
    }
}

private struct WindowInspectorKey: EnvironmentKey { static let defaultValue: WindowInspector? = nil }
extension EnvironmentValues {
    /// The window's inspector (main window, panel); nil in windows without one.
    var windowInspector: WindowInspector? {
        get { self[WindowInspectorKey.self] }
        set { self[WindowInspectorKey.self] = newValue }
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
                    ToolbarItem(placement: .navigation) { item }.sharedBackgroundVisibility(.hidden)
                }
        } else {
            content
        }
    }
}

/// A whole-number setting using the system slider. Dragging previews the value, then
/// commits once on release; keyboard and accessibility changes commit as they arrive.
struct IntegerSlider: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let label: String
    let commit: (Int) -> Void
    @State private var editing = false

    private func clamp(_ value: Int) -> Int { min(range.upperBound, max(range.lowerBound, value)) }

    var body: some View {
        Slider(value: Binding(get: { Double(clamp(value)) }, set: { next in
            let next = clamp(Int(next.rounded()))
            value = next
            if !editing { commit(next) }
        }), in: Double(range.lowerBound)...Double(range.upperBound), step: 1) {
            Text(label)
        } onEditingChanged: { isEditing in
            editing = isEditing
            if !isEditing { commit(clamp(value)) }
        }
        .labelsHidden()
        .accessibilityLabel(label)
        .accessibilityValue(DisplayFormat.percent(Double(clamp(value)) / 100, rounding: .down))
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
                Text(L(label)).font(DS.body).foregroundStyle(DS.ink2)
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

private struct WindowToolbarIDKey: EnvironmentKey { static let defaultValue = MainWindowToolbar.id }
extension EnvironmentValues {
    /// The identifier of this window's toolbar (`MainWindowToolbar.id` in the main window).
    var windowToolbarID: String {
        get { self[WindowToolbarIDKey.self] }
        set { self[WindowToolbarIDKey.self] = newValue }
    }
}

/// A text link's words: its ink (theme blue, or faint) while it can be used; disabled, always
/// the system's disabled text colour, never the ink or the window tint's black.
struct LinkWords: ViewModifier {
    @Environment(\.isEnabled) private var enabled
    let ink: Color
    static let disabledInk = Color(nsColor: .disabledControlTextColor)
    func body(content: Content) -> some View {
        content.foregroundStyle(enabled ? ink : Self.disabledInk)
    }
}


/// The inspector column's background: the colour the page beside it renders in. The split view's
/// content column is the window background in light mode and a step lighter in dark mode (both
/// sampled in the test VM, macOS 27.2: #FFFFFF and #2F2F2F against #282828 for the plain window
/// background); no system colour drawn in the inspector renders as that step (the window, control
/// and text backgrounds all came out #282828, the inspector's own material #363636), so the step
/// is laid over the window background here. 12-15, user: “右侧边栏背景能否和主窗口的一致”.
struct InspectorSurface: View {
    static let darkLift = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.022) : .clear
    })
    // The settings pages' light grey: the inspector's groups are white cards on it (`CardFormStyle`).
    var body: some View { DS.formPage }
}


extension View {
    /// A field for a machine value: the code face once something is typed, the body face while it
    /// shows its prompt, which is words (“系统 DNS”, “IP 或网段”); the field's font is the prompt's
    /// too, and Chinese in the code face read oddly spaced (VM 12-15).
    func codeInput(_ text: String) -> some View { font(text.isEmpty ? DS.body : DS.code) }
}

/// The sidebar's switch, drawn as every other toolbar item: one glass circle with the icon in the
/// toolbar's ink. The system's own switch is a toggle, and on (the sidebar shown) it drew a
/// tinted capsule inside its circle, which the window's theme tint turned blue: two shapes, one
/// over the other (user 12-17: “隐藏边栏的按钮怎么设计成两个叠加了”). It sits over the sidebar
/// while the sidebar shows, and at the start of the content's toolbar while it is folded.
struct SidebarSwitch: ViewModifier {
    @Binding var visibility: NavigationSplitViewVisibility
    /// On the sidebar column (shown while it is open) or the content column (while folded).
    let inSidebar: Bool
    /// The window has a sidebar now (the panel's views without one show no switch).
    var available = true
    func body(content: Content) -> some View {
        let folded = visibility == .detailOnly
        content
            .toolbar(removing: .sidebarToggle)
            .toolbar {
                if available && inSidebar != folded {
                    ToolbarItem(placement: inSidebar ? .automatic : .navigation) {
                        Button {
                            withAnimation(DS.spring) { visibility = folded ? .all : .detailOnly }
                        } label: {
                            Label(L(folded ? "显示边栏" : "隐藏边栏"), systemImage: "sidebar.left")
                        }
                        .buttonStyle(.automatic)
                        .actionHelp(folded ? "显示边栏" : "隐藏边栏", detail: "⌃⌘S")
                    }
                }
            }
    }
}
