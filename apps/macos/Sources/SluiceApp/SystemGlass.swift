import SwiftUI

// Buttons follow Apple's Liquid Glass (Human Interface Guidelines → Materials, Buttons): glass
// belongs to the control layer, so a toolbar item or a desktop card's button is the system's
// glass button, and a button in content, rows and dialogs is the system's bordered push button
// (2026-12-09). Either way height, font, shape, hover and press come from AppKit exactly as in
// Finder. Sluice sets only the role (prominent, tinted words, icon) and the size class.
//
// Sizes are the system's control sizes (measured from AppKit on macOS 26): small 20 pt,
// regular 24 pt, large 28 pt, extra large 36 pt (toolbar items, as Finder's); the title is
// the system font at 13 pt regular in every size. See docs/design-system.md 6.

/// The control size a Sluice button asks the system for.
enum GlassButtonSize {
    /// Buttons in content, rows and dialogs: the system's regular size (24 pt).
    case regular
    /// A page's or dialog's one main action: the system's large size (28 pt).
    case large
    /// Window toolbar items, the size Finder's toolbar uses (36 pt).
    case toolbar

    /// The label box inside every system glass button at these sizes; regular, large and
    /// extra large add 4, 6 and 10 pt above and below it (24, 28 and 36 pt in all).
    static let content: CGFloat = 16

    var control: ControlSize {
        switch self {
        case .regular: .regular
        case .large: .large
        case .toolbar: .large  // 28 pt: one height for the whole toolbar, near 13 pt text (docs/design-system.md 6.1)
        }
    }
}

/// The role a button plays; each maps to one system style.
enum GlassButtonRole {
    /// The one main action: `.glassProminent`, tinted with the accent.
    case prominent
    /// Every other action: clear `.glass`.
    case standard
    /// An accent-worded action that is not the main one: `.glass` with accent words.
    case tinted
}

/// The system Liquid Glass button for a role and size.
private struct SystemGlassButton: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let role: GlassButtonRole
    let size: GlassButtonSize
    var fill = false
    var chevron = false
    var circle = false
    @Environment(\.onHero) private var onHero
    @Environment(\.isEnabled) private var enabled

    @Environment(\.glassControls) private var glassControls
    @Environment(\.formRows) private var inRows

    var body: some View {
        // Glass only on the control layer (docs/design-system.md 0.3, 6.1, 2026-12-09): the window
        // toolbar and what floats over content (desktop cards). In content, rows and dialogs a
        // button is the system's bordered push button, so its look, press and inactive-window
        // state are the system's own, as in System Settings and Finder.
        if size == .toolbar || glassControls { glass } else { bordered }
    }

    private var label: some View {
        HStack(spacing: 4) {
            configuration.label
            if chevron {
                // A pull-down says it opens a menu, as the system's own pull-downs do.
                Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .modifier(TintedWords(on: role == .tinted && enabled))
    }

    @ViewBuilder private var bordered: some View {
        let button = Button(role: configuration.role) { configuration.trigger() } label: {
            label.frame(maxWidth: fill ? .infinity : nil)
        }
        .controlSize(size.control)
        .buttonBorderShape(circle ? .circle : .automatic)
        if circle {
            // A symbol alone in content: borderless, neutral ink (design-system.md 6.1, class 7);
            // as a washed capsule it read as an action (VM 12-15, the group editor's “−”).
            button.buttonStyle(.borderless).foregroundStyle(DS.ink2)
        } else if onHero {
            button.buttonStyle(.bordered).tint(nil)
        } else {
            // The theme's buttons in content (12-12, user: the grey bezels read as unfinished):
            // the main action solid theme blue, the others theme-blue words on a faint wash. In a
            // page's or the settings' rows there is no main action: each row's button is the
            // wash (user 12-18: “设置里面还存在多种样式的按钮”, solid, washed and bare symbols in
            // one list); the solid one is a dialog's confirming button.
            button.buttonStyle(ThemeButtonStyle(prominent: role == .prominent && !inRows, size: inRows ? .regular : size))
        }
    }

    @ViewBuilder private var glass: some View {
        let button = Button(role: configuration.role) { configuration.trigger() } label: {
            label
            // The system's content box (16 pt, measured on macOS 26): the style adds its own
            // margins per size, so a title set in a smaller font or a 12 pt symbol still gives
            // a button of the system's height, and an icon-only one a true circle.
            .frame(width: circle ? GlassButtonSize.content : nil, height: circle ? GlassButtonSize.content : nil)
            .frame(minHeight: GlassButtonSize.content)
            .frame(maxWidth: fill ? .infinity : nil)
        }
        .font(.body)
        .controlSize(size.control)
        .buttonBorderShape(circle ? .circle : .capsule)
        // On a coloured hero card the main action stays clear glass: an accent lens on a
        // gradient would read as a second colour block.
        if role == .prominent && !onHero {
            button.buttonStyle(.glassProminent).tint(DS.accentSolid)
        } else {
            // Clear glass. Every window sets `.tint(DS.accent)` at its root (for switches and
            // segmented controls), and the system tints `.glass` with an inherited tint: without
            // this every secondary button would turn into an accent lens.
            button.buttonStyle(.glass).tint(nil)
        }
    }
}

private struct GlassControlsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Controls on the glass layer (desktop cards floating over other windows): buttons and
    /// menus stay the system's Liquid Glass. Everywhere else in content they are bordered.
    var glassControls: Bool {
        get { self[GlassControlsKey.self] }
        set { self[GlassControlsKey.self] = newValue }
    }
}

/// The page's or dialog's main action.
struct PrimaryCapsuleStyle: PrimitiveButtonStyle {
    var large = false
    var fill = false
    var chevron = false
    func makeBody(configuration: Configuration) -> some View {
        SystemGlassButton(configuration: configuration, role: .prominent, size: large ? .large : .regular, fill: fill, chevron: chevron)
    }
}

/// Every other push button. `compact` is a window toolbar item.
struct SecondaryCapsuleStyle: PrimitiveButtonStyle {
    var large = false
    var compact = false
    var fill = false
    var chevron = false
    func makeBody(configuration: Configuration) -> some View {
        SystemGlassButton(configuration: configuration, role: .standard, size: compact ? .toolbar : large ? .large : .regular,
                          fill: fill, chevron: chevron)
    }
}

/// An accent-worded action that is not the main one (several may share a card).
struct TintedCapsuleStyle: PrimitiveButtonStyle {
    var compact = true
    func makeBody(configuration: Configuration) -> some View {
        SystemGlassButton(configuration: configuration, role: .tinted, size: .regular)
    }
}

/// A round icon-only button: a glass circle at the system's regular size.
struct RoundIconStyle: PrimitiveButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        SystemGlassButton(configuration: configuration, role: prominent ? .prominent : .standard, size: .regular, circle: true)
    }
}

extension View {
    /// A pull-down menu as the system's glass button (macOS 26). SwiftUI draws a `Menu` as a
    /// filled pop-up whatever button style it is given, so the menu is borderless with the
    /// system indicator and sits on the system's interactive Liquid Glass, at exactly the
    /// regular glass button's metrics (16 pt content, 4 pt above and below, 12 pt at the sides).
    func systemGlassMenu(_ role: GlassButtonRole, toolbar: Bool = false) -> some View {
        modifier(SystemGlassMenu(role: role, toolbar: toolbar))
    }
}

private struct SystemGlassMenu: ViewModifier {
    let role: GlassButtonRole
    var toolbar = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.glassControls) private var glassControls
    @ViewBuilder func body(content: Content) -> some View {
        if toolbar || glassControls {
            let glass: Glass = role == .prominent ? .regular.tint(DS.accentSolid).interactive() : .regular.interactive()
            content
                .menuStyle(.borderlessButton).menuIndicator(.visible)
                .font(.body)
                .foregroundStyle(role == .prominent ? AnyShapeStyle(Color.white) : role == .tinted && enabled ? AnyShapeStyle(DS.accent) : AnyShapeStyle(.primary))
                // A borderless menu draws its title in the inherited tint (the windows' accent): the
                // title takes the role's colour instead, as the glass buttons beside it.
                .tint(role == .prominent ? Color.white : role == .tinted ? DS.accent : DS.ink)
                .frame(minHeight: GlassButtonSize.content)
                .padding(.horizontal, 12).padding(.vertical, toolbar ? (DS.toolbarControlHeight - GlassButtonSize.content) / 2 : 4)
                .glassEffect(enabled ? glass : .regular, in: Capsule())
                .opacity(enabled ? 1 : 0.5)
                .fixedSize()
        } else {
            // In content: the same theme capsule as the buttons beside it (`ThemeButtonStyle`).
            // The system's bordered pull-down was grey beside blue-washed buttons (user, 12-15:
            // grey, blue and white buttons on one page). A menu ignores a custom button style,
            // so it is borderless on the theme's surface.
            let prominent = role == .prominent
            content
                .menuStyle(.borderlessButton).menuIndicator(.visible)
                .font(.body)
                .foregroundStyle(!enabled ? DS.ink2 : prominent ? Color.white : DS.accent)
                .tint(!enabled ? DS.ink2 : prominent ? Color.white : DS.accent)
                .frame(minHeight: GlassButtonSize.content)
                .padding(.horizontal, 12).padding(.vertical, 4)
                .background { ThemeCapsule(prominent: prominent, destructive: false, enabled: enabled, pressed: false) }
                .contentShape(Capsule())
                // The keyboard focus ring is the system pop-up's own (a rectangle inside the
                // capsule): a capsule ring drawn here only added a second one (VM 12-15).
                .fixedSize()
        }
    }
}

/// Accent words for a tinted action; every other title keeps the system's own colour, which
/// also dims it in an inactive window as the system's buttons do.
private struct TintedWords: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.foregroundStyle(DS.accent) } else { content }
    }
}

extension View {
    /// A toolbar item that is not a button (the notice strip): the system's Liquid Glass in a
    /// capsule, tinted with `tint` (macOS 26); before, `tint` on the toolbar's control fill.
    @ViewBuilder
    func toolbarGlass() -> some View {
        background { Color.clear.glassEffect(.regular, in: Capsule()) }
    }
}

/// The outline of a control's surface: a capsule on macOS 26 (the system's glass controls),
/// the rounded rectangle before. Anything drawn on a control's edge (a focus or filter ring)
/// takes this shape, so it always follows the surface under it.
struct ControlShape: InsettableShape {
    var inset: CGFloat = 0
    func path(in rect: CGRect) -> Path {
        Capsule(style: .continuous).inset(by: inset).path(in: rect)
    }
    func inset(by amount: CGFloat) -> ControlShape { ControlShape(inset: inset + amount) }
}

/// The surface of the theme's push button and pull-down (`ThemeButtonStyle`, `systemGlassMenu`
/// in content): one capsule, so a button and a menu side by side are one kind of control.
struct ThemeCapsule: View {
    let prominent: Bool
    let destructive: Bool
    let enabled: Bool
    let pressed: Bool
    var body: some View {
        let hue = destructive ? Verdict.problem.color : DS.accent
        // Disabled: the same capsule, faded (user 12-18: a grey capsule read as another kind of
        // button beside the washed ones).
        // A disabled main action is the washed one faded too: a faded solid blue with white words
        // still read as usable in dark mode (review 12-18).
        Capsule().fill(!enabled ? AnyShapeStyle(hue.opacity(0.06))
                       : prominent ? AnyShapeStyle(destructive ? Verdict.problem.color : DS.accentSolid)
                       // A destructive one: red words on the neutral fill, never a pink capsule (user 12-18).
                       : destructive ? AnyShapeStyle(Color(nsColor: pressed ? .tertiarySystemFill : .quaternarySystemFill))
                       : AnyShapeStyle(hue.opacity(pressed ? 0.22 : 0.12)))
            .overlay { if prominent && pressed { Capsule().fill(Color.black.opacity(0.12)) } }
    }
}


/// The theme's push button in content (design-system.md 6.1, 12-12): the user found the
/// system's grey bezel heavy and unfinished beside the theme blue. A capsule of the system's
/// height: a page's main action is solid theme blue with white words; every other action is
/// theme-blue words on a faint theme wash; a destructive one the same in the error red; a
/// disabled one grey words on the faintest fill. Pressed darkens the wash. Glass stays on the
/// control layer (toolbar, floating cards).
struct ThemeButtonStyle: ButtonStyle {
    var prominent = false
    var size: GlassButtonSize = .regular
    @Environment(\.isEnabled) private var enabled
    /// `.controlSize(.small)` (a row's minor action) keeps its smaller size and text.
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let destructive = configuration.role == .destructive
        let hue = destructive ? Verdict.problem.color : DS.accent
        let small = controlSize == .small || controlSize == .mini
        let height: CGFloat = size == .large ? 28 : small ? 20 : 24
        configuration.label
            // Words only in content: “导出诊断信息…” and “描述问题并发送…” carried symbols while every
            // other content button did not (user 12-17). A label that chose its own style (an
            // icon-only button) keeps it; menus are not drawn by this style.
            .labelStyle(.titleOnly)
            .font(small ? DS.footnote : DS.body)
            .lineLimit(1)
            .foregroundStyle(!enabled ? AnyShapeStyle(hue.opacity(0.45)) : prominent ? AnyShapeStyle(Color.white) : AnyShapeStyle(hue))
            .padding(.horizontal, size == .large ? 16 : small ? 8 : 12)
            .frame(minHeight: height)
            .background { ThemeCapsule(prominent: prominent, destructive: destructive, enabled: enabled, pressed: configuration.isPressed) }
            .contentShape(Capsule())
    }
}

extension View {
    /// Every switch in the app: the system's, at its mini size, in the theme blue. Rows mixed the
    /// regular, small and mini sizes, and a regular switch beside 13 pt text and a 14 pt symbol read
    /// as oversized (user 12-17: “上面图标这么小 下面的开关这么大”). One size, as System Settings.
    func sluiceSwitch() -> some View { toggleStyle(.switch).controlSize(.mini).tint(DS.accent) }

    /// Content buttons drawn by the theme (`ThemeButtonStyle`): for a page's form, an inspector,
    /// a sheet. Not for the window toolbar, which keeps the system's glass items.
    func themeButtons() -> some View { buttonStyle(ThemeButtonStyle()) }
}

/// The theme blue's roles (design-system.md 6.4): the only ways a view outside the shared styles
/// takes the accent, each named for what it marks, as `Verdict` names the judgement colours.
/// System controls take it through `.tint(DS.accent)` at the window root; links through
/// `inlineLink()` or `InspectorLink`; buttons through `ThemeButtonStyle`. Labels, counts, ordinary
/// icons, capsules and badges have no role here: they are ink (6.2).
enum AccentRole {
    /// Words that open something, where the system link would lose the colour.
    case link
    /// A switch or choice drawn by hand that is on: a pinned card's pin, the toolbar's system
    /// proxy and enhanced mode, a page state button (in the toolbar `.tint` resolves to the
    /// system accent, so these name the theme blue, 12-12); a hand-drawn radio, check or
    /// chosen card (12-14). Not a list's selected row (`SystemMark.selection`, 3.1) and not
    /// keyboard focus (`SystemMark.focus`).
    case on
    /// The notifications' unread mark.
    case unread
    /// The filled part of a share or progress bar (`ThemeBar`).
    case progress
    /// The activity page's exit-guard line in the exit flow (7.4).
    case guarded
    /// The one data colour on a chart: the chosen mark, the rest neutral (visual direction 5,
    /// 12-17: per-series hues read as lilac, pink and teal that meant nothing).
    case data

    var color: Color { DS.accent }
}

/// What the system itself marks, in the system's colours, which follow the user's system accent
/// rather than the theme blue (design-system.md 3.1, 6.4).
enum SystemMark {
    /// A row or tile selected in a list drawn by hand, as a table's selected row: the system's
    /// selection colour, its unemphasised grey while the window is not in front.
    static func selection(activeWindow: Bool = true) -> Color {
        Color(nsColor: activeWindow ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor)
    }
    /// Where keyboard input or a drop lands: a field's focus ring, an insertion line, the
    /// guide's ring around what to press.
    static var focus: Color { Color(nsColor: .keyboardFocusIndicatorColor) }
}

/// One choice of a `ThemePicker`: what it sets, its name (already in the interface language),
/// and optionally an icon, the menu section it is listed under and one line of help.
struct ThemeChoice<Value: Hashable> {
    let value: Value
    let title: String
    var icon: String? = nil
    var section: String? = nil
    var help: String? = nil
}

/// A choice of one value shown as its current value (design-system.md 6.1, class 4): the theme's
/// capsule, as the push buttons and pull-downs beside it, in place of the system pop-up, which drew
/// a grey bezel in content and a blue one where a window tint reached it (user, 12-15: grey, blue
/// and white buttons side by side). Each choice is a menu toggle, ticked when chosen; keyboard and
/// VoiceOver are the menu's. With `label` it is a form row (`LabeledContent`).
struct ThemePicker<Value: Hashable>: View {
    let title: String
    var label: Bool = false
    @Binding var selection: Value
    let choices: [ThemeChoice<Value>]
    var placeholder: String = ""

    private var current: String { choices.first { $0.value == selection }?.title ?? placeholder }

    var body: some View {
        if label {
            LabeledContent { menu } label: { Text(verbatim: title) }
        } else {
            menu
        }
    }

    private var menu: some View {
        let sections = choices.map(\.section).reduce(into: [String?]()) { if !$0.contains($1) { $0.append($1) } }
        return Menu {
            ForEach(sections.indices, id: \.self) { index in
                if let name = sections[index] {
                    Section(name) { items(in: sections[index]) }
                } else {
                    items(in: nil)
                }
            }
        } label: {
            // One text with the arrows inline, looked up in a table that does not exist: in the
            // app's own table the key "%@ %@" is a plain format, which wrote the image out as its
            // description (VM 12-15).
            Text("\(Text(verbatim: current))\u{2002}\(Image(systemName: "chevron.up.chevron.down"))", tableName: "ThemePickerLabel")
        }
        .menuIndicator(.hidden)
        .glassMenu()
        .fixedSize()
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: current))
    }

    @ViewBuilder private func items(in section: String?) -> some View {
        ForEach(choices.indices.filter { choices[$0].section == section }, id: \.self) { index in
            let choice = choices[index]
            Toggle(isOn: Binding(get: { selection == choice.value }, set: { if $0 { selection = choice.value } })) {
                if let icon = choice.icon { Label(choice.title, systemImage: icon) } else { Text(verbatim: choice.title) }
            }
            .help(choice.help ?? choice.title)
        }
        // A menu's items take the styles around the menu: a settings row's hidden labels and its
        // switch style turned every choice into a greyed, empty row that did nothing (VM 12-15).
        .labelsVisibility(.visible)
        .toggleStyle(.automatic)
    }
}

extension EnvironmentValues {
    /// Inside a page's or the settings' rows (`WideForm`): buttons there are all the washed kind.
    @Entry var formRows = false
}

/// Every control in a band, buttons and menus alike: the system's glass in a capsule, 36 pt
/// tall, the symbol or words in the body ink. One drawing: the system's glass button and its
/// menu drew two different shapes (a clear capsule, a grey pill; measured 12-18).
struct BandButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DS.body)
            .foregroundStyle(enabled ? DS.ink : DS.inkFaint)
            .frame(minWidth: 20, minHeight: 20)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .contentShape(Capsule())
            .glassEffect(.regular.interactive(), in: .capsule)
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// The quiet button of the activity page's lead (Claude's usage page: “Buy usage credits”): words
/// in the body ink on a pale grey, 7 pt corners.
struct UsageButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.titleOnly)
            .font(DS.body)
            .foregroundStyle(enabled ? DS.ink : DS.inkFaint)
            .padding(.horizontal, 12).padding(.vertical, 4)
            .frame(minHeight: 24)
            .background(Color(nsColor: configuration.isPressed ? .tertiarySystemFill : .quaternarySystemFill),
                        in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
    }
}
