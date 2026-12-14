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
        if onHero {
            button.buttonStyle(.bordered).tint(nil)
        } else {
            // The theme's buttons in content (12-12, user: the grey bezels read as unfinished):
            // the main action solid theme blue, the others theme-blue words on a faint wash.
            button.buttonStyle(ThemeButtonStyle(prominent: role == .prominent, size: size))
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
        } else if role == .prominent {
            // In content: the system's pull-down button, bordered like the buttons beside it.
            content.menuStyle(.button).buttonStyle(.borderedProminent).tint(DS.accentSolid).menuIndicator(.visible).fixedSize()
        } else {
            content.menuStyle(.button).buttonStyle(.bordered).tint(nil).menuIndicator(.visible).fixedSize()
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
    func toolbarGlass(tint: Color) -> some View {
        background { Color.clear.glassEffect(.regular.tint(tint), in: Capsule()) }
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

/// The default for every button that names no style of its own (set on each window's root,
/// `themeRoot`): the system's automatic button, as it would be, with the system's neutral bezel and
/// words. The windows tint everything with the theme blue for switches and selection (6.4), and
/// macOS 26 tints a plain button and a pop-up with it too: blue words on a blue-washed bezel
/// (seen on 重新检测 and 打开引导, 2026-12-09).
struct NeutralButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) { configuration.trigger() } label: { configuration.label }
            .buttonStyle(.automatic)
            .tint(nil)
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
            .font(small ? DS.footnote : DS.body)
            .lineLimit(1)
            .foregroundStyle(!enabled ? DS.ink3 : prominent ? Color.white : hue)
            .padding(.horizontal, size == .large ? 16 : small ? 8 : 12)
            .frame(minHeight: height)
            .background {
                Capsule().fill(!enabled ? AnyShapeStyle(Color(nsColor: .quaternarySystemFill))
                               : prominent ? AnyShapeStyle(destructive ? Verdict.problem.color : DS.accentSolid)
                               : AnyShapeStyle(hue.opacity(configuration.isPressed ? 0.22 : 0.12)))
            }
            .overlay { if prominent && configuration.isPressed { Capsule().fill(Color.black.opacity(0.12)) } }
            .contentShape(Capsule())
    }
}

extension View {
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
