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
            .motion(DS.highlight, value: on)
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
    /// system blue in dark (the panel's 应用/主机, settings' 中/大). One neutral lift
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
        // its words black or white (批量选择, 添加条件).
        // Disabled, both take the system's disabled text colour (`LinkWords`): a colour set on
        // the button replaces the link's own disabled grey, and without one the neutral tint drew
        // 全部添加 with every candidate already added in dark ink, as an action.
        if faint { buttonStyle(.borderless).modifier(LinkWords(ink: DS.ink2)).font(DS.footnote) } else { buttonStyle(.link).modifier(LinkWords(ink: AccentRole.link.color)).font(DS.footnote) }
    }

    /// A menu that is a window toolbar item: the toolbar draws it, as its neighbours; the arrow
    /// says it opens a choice (hidden for an actions menu such as 更多).
    func toolbarMenu(indicator: Bool = true) -> some View {
        // A menu's symbol came out a size smaller than the button's beside it.
        menuStyle(.automatic).menuIndicator(indicator ? .visible : .hidden).imageScale(.large)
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
    /// The page's own column (a form's, the activity page's): its name starts where the cards do.
    var column: CGFloat = .infinity
    /// The page writes its name itself, with more beside it than `trailing` (the nodes page).
    var titled = true
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing
    @Environment(\.pageActive) private var pageActive
    @Environment(\.pageWidth) private var pageWidth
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
                    // The page declares its toolbar items itself (`PageToolbar`); its name and, at the
                    // right, what it holds are over its content, on every page alike.
                    Group {
                        if titled {
                            PageTitleRow(title: title) { HStack(spacing: DS.gap) { trailing }.font(DS.footnote).foregroundStyle(DS.ink2) }
                                .padding(.horizontal, DS.pageMargin)
                                .frame(maxWidth: column)
                                .frame(maxWidth: .infinity)
                                .background(PageSurface())
                        } else { Color.clear.frame(height: 0) }
                    }
                    .toolbar(removing: pageActive ? .title : nil)
                    // The toolbar keeps the system's own background. Hidden, to show the page's ground,
                    // folding the sidebar held the app for three to six seconds on one page or
                    // another (test VM, macOS 27.2): AppKit laid the window out again and again.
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
    /// Monitor does: the rolling, blurred digits read as jumping.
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

/// A pane at the bottom of a page, its height dragged at its top edge and remembered.
struct BottomPane<Content: View>: View {
    let defaultHeight: CGFloat
    let minimum: CGFloat
    @ViewBuilder var content: Content
    @AppStorage private var stored: Double
    @State private var resize = PaneResize()
    @State private var hovering = false

    init(key: String, defaultHeight: CGFloat, minimum: CGFloat, @ViewBuilder content: () -> Content) {
        self.defaultHeight = defaultHeight; self.minimum = minimum
        self.content = content()
        _stored = AppStorage(wrappedValue: Double(defaultHeight), "pane.height.\(key)")
    }

    var body: some View {
        let height = max(minimum, stored.isFinite ? CGFloat(stored) : defaultHeight)
        content
            .frame(minHeight: minimum, idealHeight: height, maxHeight: height)
            .overlay(alignment: .top) {
                Rectangle().fill(hovering || resize.isDragging ? DS.ink2 : DS.hairline).frame(height: 1)
                    .overlay { Color.clear.frame(height: 9).contentShape(Rectangle())
                        .onHover { inside in
                            guard hovering != inside else { return }
                            hovering = inside
                            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                        }
                        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { stored = resize.update(current: Double(height), translation: Double(-$0.translation.height), range: Double(minimum)...1200) }
                            .onEnded { _ in resize.end() })
                        .onTapGesture(count: 2) { withMotion(DS.spring) { stored = Double(defaultHeight) } }
                    }
            }
            .layoutPriority(1)
            .onDisappear {
                resize.end()
                if hovering { NSCursor.pop(); hovering = false }
            }
    }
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
                    .onTapGesture(count: 2) { withMotion(DS.spring) { stored = Double(defaultWidth) } }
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
                        .background(row % 2 == 1 ? DS.rowStripe : .clear)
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

/// A page's background: `DS.formPage`, and in dark mode the window's own material over it, which
/// takes the desktop's tint as the sidebar beside it does. A colour drawn there, the system's
/// `windowBackgroundColor` included, stays a neutral grey, beside the sidebar's tint.
struct PageSurface: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        ZStack {
            DS.formPage
            if scheme == .dark { WindowMaterial() }
        }
        .ignoresSafeArea()
    }
}

private struct WindowMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView { Self.make() }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
    static func make() -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .windowBackground
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }
}

/// A page's name over its content, and what is going on at the right. A page that has it leaves its
/// title out of the toolbar.
struct PageTitleRow<Status: View>: View {
    let title: String
    @ViewBuilder var status: Status
    static var height: CGFloat { 52 }
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(LocalizedStringKey(title)).font(DS.pageTitle).foregroundStyle(DS.ink).lineLimit(1).fixedSize()
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            status
        }
        .frame(height: Self.height)
    }
}

extension View {
    /// A field for a machine value: the code face once something is typed, the body face while it
    /// shows its prompt, which is words (“系统 DNS”, “IP 或网段”); the field's font is the prompt's
    /// too, and Chinese in the code face read oddly spaced.
    func codeInput(_ text: String) -> some View { font(text.isEmpty ? DS.body : DS.code) }
}

/// The mark before a page's lead title (活动's verdict, 出口守护's state): a white symbol on a solid
/// tile in the verdict's colour, so the state reads from across the room; grey when there is
/// nothing to judge.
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

/// A short list to choose one row of, in a dialog or a pane, selected as the app's tables show it.
/// The system's `List` draws its solid accent over whatever a row asks for.
struct PickList<Item, ID: Hashable, Row: View>: View {
    let items: [Item]
    let id: KeyPath<Item, ID>
    @Binding var selection: ID?
    @ViewBuilder let row: (Item) -> Row
    @FocusState private var focused: Bool
    /// What the key handler reads: the system keeps the handler of the first drawing, whose own
    /// `selection` and `items` never change.
    @State private var latest = Latest()

    private final class Latest { var ids: [ID] = []; var selection: ID? }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(items, id: id) { item in
                        let own = item[keyPath: id]
                        row(item).padding(.horizontal, 8).padding(.vertical, 4).frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                            .background(selection == own ? DS.rowSelected : .clear, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                            .contentShape(Rectangle())
                            .onTapGesture { selection = own; focused = true }
                            .accessibilityElement(children: .combine).accessibilityAddTraits(selection == own ? [.isButton, .isSelected] : .isButton)
                            .accessibilityAction { selection = own }
                    }
                }
                .padding(4)
            }
            .focusable(interactions: .edit).focusEffectDisabled().focused($focused)
            // Not `onMoveCommand`: the scroll view takes the arrows to scroll before it is asked.
            .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                guard let next = Self.moved(latest.ids, from: latest.selection, down: press.key == .downArrow) else { return .ignored }
                selection = next
                proxy.scrollTo(next)
                return .handled
            }
            .onChange(of: selection, initial: true) { latest.selection = selection }
            .onChange(of: items.map { $0[keyPath: id] }, initial: true) { _, ids in latest.ids = ids }
        }
    }

    /// The row an arrow key goes to: the first or last one when none is chosen, none past the ends.
    static func moved(_ ids: [ID], from: ID?, down: Bool) -> ID? {
        guard let from, let at = ids.firstIndex(of: from) else { return down ? ids.first : ids.last }
        return ids[min(max(at + (down ? 1 : -1), 0), ids.count - 1)]
    }
}
