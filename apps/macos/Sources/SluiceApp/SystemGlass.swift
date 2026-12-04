import SwiftUI

// Buttons follow Apple's Liquid Glass (Human Interface Guidelines → Materials, Buttons): on
// macOS 26 every push button is the system's own glass button, so its height, font, capsule
// shape, glass, hover and press come from AppKit exactly as in Finder. Sluice sets only the
// role (prominent, tinted words, icon) and the size class; it never redraws the glass.
// Before macOS 26 the earlier hand-drawn styles (`Legacy…`) stand in.
//
// Sizes are the system's control sizes (measured from AppKit on macOS 26): small 20 pt,
// regular 24 pt, large 28 pt, extra large 36 pt (toolbar items, as Finder's); the title is
// the system font at 13 pt regular in every size. See docs/design-language.md, "Controls".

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

/// The system Liquid Glass button for a role and size (macOS 26), or `legacy` before.
private struct SystemGlassButton<Legacy: ButtonStyle>: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let role: GlassButtonRole
    let size: GlassButtonSize
    var fill = false
    var chevron = false
    var circle = false
    let legacy: Legacy
    @Environment(\.onHero) private var onHero
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        if #available(macOS 26, *) {
            let button = Button(role: configuration.role) { configuration.trigger() } label: {
                HStack(spacing: 4) {
                    configuration.label
                    if chevron {
                        // A pull-down says it opens a menu, as the system's own pull-downs do.
                        Image(systemName: "chevron.down").imageScale(.small).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .modifier(TintedWords(on: role == .tinted && enabled))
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
        } else {
            Button(role: configuration.role) { configuration.trigger() } label: { configuration.label }
                .buttonStyle(legacy)
        }
    }
}

/// The page's or dialog's main action.
struct PrimaryCapsuleStyle: PrimitiveButtonStyle {
    var large = false
    var fill = false
    var chevron = false
    func makeBody(configuration: Configuration) -> some View {
        SystemGlassButton(configuration: configuration, role: .prominent, size: large ? .large : .regular, fill: fill, chevron: chevron,
                          legacy: LegacyPrimaryCapsuleStyle(large: large, fill: fill, chevron: chevron))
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
                          fill: fill, chevron: chevron,
                          legacy: LegacySecondaryCapsuleStyle(large: large, compact: compact, fill: fill, chevron: chevron))
    }
}

/// An accent-worded action that is not the main one (several may share a card).
struct TintedCapsuleStyle: PrimitiveButtonStyle {
    var compact = true
    func makeBody(configuration: Configuration) -> some View {
        SystemGlassButton(configuration: configuration, role: .tinted, size: .regular, legacy: LegacyTintedCapsuleStyle(compact: compact))
    }
}

/// A round icon-only button: a glass circle at the system's regular size.
struct RoundIconStyle: PrimitiveButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        SystemGlassButton(configuration: configuration, role: prominent ? .prominent : .standard, size: .regular, circle: true,
                          legacy: LegacyRoundIconStyle(prominent: prominent))
    }
}

extension View {
    /// A pull-down menu as the system's glass button (macOS 26). SwiftUI draws a `Menu` as a
    /// filled pop-up whatever button style it is given, so the menu is borderless with the
    /// system indicator and sits on the system's interactive Liquid Glass, at exactly the
    /// regular glass button's metrics (16 pt content, 4 pt above and below, 12 pt at the sides).
    @available(macOS 26, *)
    func systemGlassMenu(_ role: GlassButtonRole, toolbar: Bool = false) -> some View {
        modifier(SystemGlassMenu(role: role, toolbar: toolbar))
    }
}

@available(macOS 26, *)
private struct SystemGlassMenu: ViewModifier {
    let role: GlassButtonRole
    var toolbar = false
    @Environment(\.isEnabled) private var enabled
    func body(content: Content) -> some View {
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
        if #available(macOS 26, *) {
            background { Color.clear.glassEffect(.regular.tint(tint), in: Capsule()) }
        } else {
            background { ZStack { Capsule().fill(DS.controlFill(onCard: false)); Capsule().fill(tint) } }
        }
    }
}

/// The outline of a control's surface: a capsule on macOS 26 (the system's glass controls),
/// the rounded rectangle before. Anything drawn on a control's edge (a focus or filter ring)
/// takes this shape, so it always follows the surface under it.
struct ControlShape: InsettableShape {
    var inset: CGFloat = 0
    func path(in rect: CGRect) -> Path {
        if #available(macOS 26, *) {
            Capsule(style: .continuous).inset(by: inset).path(in: rect)
        } else {
            RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).inset(by: inset).path(in: rect)
        }
    }
    func inset(by amount: CGFloat) -> ControlShape { ControlShape(inset: inset + amount) }
}
