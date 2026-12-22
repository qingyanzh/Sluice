import SluiceMenuKit
import AppKit
import Charts
import ServiceManagement
import SwiftUI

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
/// only; icons and names), measured in the running window.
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
    /// Every segmented control in content: the chosen segment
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
    /// details that open from a page look like the page.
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
    /// window, no row of controls in the page. Pages move here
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
            .modifier(WindowTitle(title: title, active: pageActive))
        }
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

/// A block drawn on the page itself: no fill, no shadow; a hairline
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
    /// A figure that changes every second is swapped as it is, in digits of one width, as Activity
    /// Monitor does: the rolling, blurred digits read as jumping (user 12-19: “数字跳动太不自然”).
    func body(content: Content) -> some View {
        content.monospacedDigit().contentTransition(.identity)
    }
}

// MARK: activity

extension String {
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

/// The system's search field (`NSSearchField`): its magnifier, clear button, Escape and focus ring
/// are the system's. In a toolbar item (placed where the page puts it; SwiftUI's `.searchable`
/// always sits at the far right) and in content (`SearchField`).
/// A search field that can hand a click to someone else instead of taking the keyboard (the
/// sidebar's field on a page with nothing to search opens the command palette). Only a click: the
/// window giving it the keyboard on its own must not open anything.
final class ClickReportingSearchField: NSSearchField {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseDown(with: event) }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { onClick != nil || super.acceptsFirstMouse(for: event) }
}

struct SystemSearchField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    /// Return in the field.
    var onSubmit: (() -> Void)?
    /// A change makes the field the window's first responder (⌘F).
    var focusRequest = 0
    /// A change gives the focus up, leaving the field.
    var blurRequest = 0
    /// The field took the keyboard (a click in it).
    var onBeginEditing: (() -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = ClickReportingSearchField()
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
        coordinator.onBeginEditing = onBeginEditing
        (field as? ClickReportingSearchField)?.onClick = onBeginEditing
        if field.placeholderString != L(prompt) { field.placeholderString = L(prompt) }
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
    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var onSubmit: (() -> Void)?
        var onBeginEditing: (() -> Void)?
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
    /// The window the column is in (`WindowInspectorColumn`).
    @ObservationIgnored fileprivate weak var window: NSWindow?
    @ObservationIgnored private var widthLimit: NSLayoutConstraint?

    /// The page on screen offers an inspector: what it shows, and whether people left it open.
    func attach(_ owner: String, shown: Bool, help: String, remember: @escaping (Bool) -> Void) {
        if self.owner != owner {
            if shown { keepWindowWidth() }
            Self.atOnce { self.owner = owner; isPresented = shown }
            showed[owner] = shown
            setColumnCollapsed(!shown)
        }
        // Unchanged values are not set again: each set tells the window to update.
        if self.help != help { self.help = help }
        self.remember = remember
    }
    /// Whether each page's inspector showed when the page was last on screen.
    @ObservationIgnored private var showed: [String: Bool] = [:]

    /// Called just before the window changes to the page `next` belongs to (nil: a page without
    /// an inspector): the column opens or closes now, beside the page being left. AppKit lays the
    /// whole window out as a column opens or closes; done once the new page was there, that page
    /// was laid out twice, and a switch between a page with an inspector and one without held the
    /// app 8 to 18 % longer (模块 and 节点: 300 ms instead of 246; VM release build, 12-22). Nothing is drawn in between.
    func prepare(for next: String?) {
        guard let next else {
            if owner != nil { setColumnCollapsed(true) }
            return
        }
        guard owner == nil, showed[next] == true else { return }
        keepWindowWidth()
        setColumnCollapsed(false)
        // A page that turns out to have nothing to inspect now (its last guard was removed).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            if let self, self.owner == nil { self.setColumnCollapsed(true) }
        }
    }
    func show(_ owner: String, _ view: some View) {
        guard self.owner == owner else { return }
        content = AnyView(view)
    }
    func detach(_ owner: String) {
        guard self.owner == owner else { return }
        Self.atOnce { self.owner = nil; content = nil }
        remember = nil
        // On the next turn, and only if no page took the column meanwhile: from one page with an
        // inspector to another it stays open, never closed and opened again.
        DispatchQueue.main.async { [weak self] in
            if let self, self.owner == nil { self.setColumnCollapsed(true) }
        }
    }
    /// The column opened or closed in AppKit at once, before SwiftUI asks for it: SwiftUI's own
    /// request comes animated whatever its transaction says, and the window laid itself out on
    /// every frame of the slide, the largest part of a switch between a page with an inspector
    /// and one without (659 samples, VM release build 12-19). Finding the column already where it
    /// should be, SwiftUI has nothing left to animate.
    /// The column as the switch says, after the window changed size: resized while it is still being
    /// laid out (at launch, with traffic already on the page), AppKit folds the column by itself and
    /// tells no one, so the switch said open over nothing until another page was visited (VM 12-21,
    /// 3.0.5 as well).
    func matchColumn() {
        guard owner != nil else { return }
        // Its room comes from the page, as when a page brings it: nothing else holds the window's
        // width since it has no widest (12-21).
        if isPresented { keepWindowWidth() }
        setColumnCollapsed(!isPresented)
    }
    private func setColumnCollapsed(_ collapsed: Bool) {
        guard let window else { return }
        for split in SplitColumnsKeepWindow.controllers(in: window) {
            for item in split.splitViewItems where item.behavior == .inspector && item.isCollapsed != collapsed {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    context.allowsImplicitAnimation = false
                    item.isCollapsed = collapsed
                }
            }
        }
    }
    /// A page that comes or goes brings its inspector with it at once; only people's own switch
    /// slides it. Sliding in with a page, the column pushed the whole split view aside and the
    /// sidebar moved up to 25 pt under the pointer and back (12-19, `WindowTourTests`).
    private static func atOnce(_ change: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }
    /// A column that comes without an animation takes its room by widening the window, whatever its
    /// `collapseBehavior` says (VM 12-19: 1180 pt became 1280 on the first page with an inspector;
    /// `perf.sh` checks it). Until it is laid out the content may not grow, so the page gives way.
    private func keepWindowWidth(for seconds: TimeInterval = 0.2) {
        guard widthLimit == nil, let content = window?.contentView, content.bounds.width > 0 else { return }
        let limit = content.widthAnchor.constraint(lessThanOrEqualToConstant: content.bounds.width)
        limit.isActive = true
        widthLimit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.widthLimit?.isActive = false
            self?.widthLimit = nil
        }
    }
    /// The window moved to another page: an inspector that is not that page's goes with the page
    /// it belonged to (VM 12-12: DNS, 模块 and others showed the nodes or policy inspector). The
    /// window decides this, not each page's disappearance, which a kept page never has.
    func keep(only owner: String?) {
        guard let current = self.owner, current != owner else { return }
        detach(current)
    }
    func toggle() { set(!isPresented) }
    func set(_ shown: Bool) {
        if shown { keepWindowWidth(for: 0.6) }
        isPresented = shown; remember?(shown)
        if let owner { showed[owner] = shown }
    }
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

/// The window's inspector: the system's inspector column on the window's split view, so the
/// toolbar gives it a section of its own with its switch alone in it.
/// Attached to the split view, not to the detail column: there (before 12-18) its section of the
/// toolbar took the page's items, it widened the window as it opened, and every page switch laid
/// the window out again. The main window and the panel use the same one, filled by the page on
/// screen (`WindowInspector`).
struct WindowInspectorColumn: ViewModifier {
    let inspector: WindowInspector
    /// The width the column first takes (`DS.inspectorWidth`, the panel's `DS.panelInspectorWidth`).
    var idealWidth: CGFloat = DS.inspectorWidth

    static let widthRange: ClosedRange<Double> = 280...460

    func body(content: Content) -> some View {
        content
            .environment(\.windowInspector, inspector)
            .background(HostWindow { inspector.window = $0 })
            .inspector(isPresented: Binding(
                get: { inspector.owner != nil && inspector.isPresented },
                // The system writes here too, on its own, while it lays the column out for another
                // page: taken for people's choice, that closed the inspector for good, and in the
                // panel the column closed and opened without end (12-19). Only a drag of its edge is
                // people's; the switch and ⌃⌘I go through `toggle`.
                set: { shown in
                    guard inspector.owner != nil, shown != inspector.isPresented, NSApp.currentEvent?.type == .leftMouseDragged else { return }
                    inspector.set(shown)
                })) {
                column
                    .inspectorColumnWidth(min: Self.widthRange.lowerBound, ideal: Double(idealWidth), max: Self.widthRange.upperBound)
                    .toolbar {
                        // Only over an open inspector: a page with none kept a switch that did
                        // nothing, and a closed one has its switch among the page's items.
                        if inspector.owner != nil, inspector.isPresented {
                            ToolbarSpacer(.flexible)
                            ToolbarItem(placement: .primaryAction) { InspectorSwitchButton(inspector: inspector) }
                        }
                    }
            }
    }

    private var column: some View {
        Group {
            if let content = inspector.content { content } else { Color.clear }
        }
        // The inks of the page beside it.
        .foregroundStyle(DS.ink)
        .labeledContentStyle(InkLabeledContent())
        .themeButtons()
        // The inspector scrolls without a bar, as the pages do (`pageScroll`).
        .pageScroll()
        // The column's width is the column's, never its content's.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The page's own background under the column, its groups drawn as the page's
        // (user, 12-15: “右侧边栏背景能否和主窗口的一致”).
        .scrollContentBackground(.hidden)
        .background { InspectorSurface().ignoresSafeArea() }
    }
}

/// Tells which window a view is in.
private struct HostWindow: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    final class Reader: NSView {
        var found: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); found?(window) }
    }
    func makeNSView(context: Context) -> Reader { let view = Reader(); view.found = found; return view }
    func updateNSView(_ view: Reader, context: Context) {}
}

private struct WindowInspectorKey: EnvironmentKey { static let defaultValue: WindowInspector? = nil }
extension EnvironmentValues {
    /// The window's inspector (main window, panel); nil in windows without one.
    var windowInspector: WindowInspector? {
        get { self[WindowInspectorKey.self] }
        set { self[WindowInspectorKey.self] = newValue }
    }
}

/// The page's title in its bar (`PageBar`) and as the window's title, while the page is shown.
private struct WindowTitle: ViewModifier {
    let title: String
    let active: Bool
    func body(content: Content) -> some View {
        // Beside the header, not around it: see `FallbackTitle`.
        content.background { if active { Color.clear.navigationTitle(L(title)).accessibilityHidden(true) } }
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

private struct WindowToolbarIDKey: EnvironmentKey { static let defaultValue = "main" }
extension EnvironmentValues {
    /// The identifier of this window's toolbar (`"main"` in the main window).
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
    // The settings pages' light grey: the inspector's groups are white cards on it (`CardFormStyle`).
    var body: some View { DS.formPage }
}

extension View {
    /// A field for a machine value: the code face once something is typed, the body face while it
    /// shows its prompt, which is words (“系统 DNS”, “IP 或网段”); the field's font is the prompt's
    /// too, and Chinese in the code face read oddly spaced (VM 12-15).
    func codeInput(_ text: String) -> some View { font(text.isEmpty ? DS.body : DS.code) }
}

/// The mark before a page's lead title (活动's verdict, 出口守护's state): a white symbol on a solid
/// tile in the verdict's colour, so the state reads from across the room; grey when there is
/// nothing to judge (user 12-19: “图标文字纯黑白”).
struct LeadMark: View {
    let symbol: String
    let verdict: Verdict
    static let width: CGFloat = 40
    /// A verdict's glyph as the system's filled circle (`checkmark` → `checkmark.circle.fill`);
    /// a symbol of its own (a shield) as given.
    static func filled(_ symbol: String) -> String {
        switch symbol {
        case "checkmark", "exclamationmark", "xmark", "ellipsis": "\(symbol).circle.fill"
        case "pause.fill": "pause.circle.fill"
        case "arrow.clockwise": "arrow.clockwise.circle.fill"
        default: symbol
        }
    }
    var body: some View {
        // The system's status symbol, large and in the verdict's colour, no tile (as System
        // Settings' “你的 Mac 已是最新”): a bare glyph on a grey tile read as a placeholder.
        Image(systemName: Self.filled(symbol))
            .font(DS.heroFigure).imageScale(.large).symbolRenderingMode(.hierarchical)
            .foregroundStyle(verdict == .neutral || verdict == .checking ? DS.ink2 : verdict.color)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: Self.width, height: Self.width)
            .accessibilityHidden(true)
    }
}
