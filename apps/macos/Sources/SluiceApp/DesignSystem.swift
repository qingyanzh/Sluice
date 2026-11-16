import AppKit
import SwiftUI

// Sluice's design system: colour levels, type, surfaces, buttons, alerts and empty states.
// Every view in the app draws from these; nothing else defines colours or surfaces.

/// Shared layout, colour, type and motion tokens for the macOS interface.
/// See docs/design-language.md for the rules that use them.
enum DS {
    static let gutter: CGFloat = 28
    static let gap: CGFloat = 16
    static let cardPadding: CGFloat = 20
    static let sectionGap: CGFloat = 24
    static let sidebarWidth: CGFloat = 212
    static let navigationRowHeight: CGFloat = 44
    static let dashboardCardHeight: CGFloat = 224
    static let radius: CGFloat = 18
    static let smallRadius: CGFloat = 12
    /// Buttons, fields and segmented controls: macOS-style rounded rectangles.
    static let controlRadius: CGFloat = 10
    /// Control heights: fields, segmented tabs and buttons share one height per size,
    /// so controls standing in a row line up and none reads as squashed.
    static let controlHeight: CGFloat = 34
    static let compactControlHeight: CGFloat = 28
    static let largeControlHeight: CGFloat = 36
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.82)
    /// Entrance: cards rise into place one after another.
    static let entrance = Animation.spring(response: 0.5, dampingFraction: 0.86)

    // MARK: Sapphire palette
    //
    // One brand blue taken from the app icon, cool-tinted neutrals in fixed steps, and
    // muted state colours tuned to sit beside it. Every colour has a light and a dark value.
    //
    //   layer      light      dark
    //   page       #EBECEE    #131313   window background
    //   surface    #F2F3F5    #1D1D1D   cards and lists
    //   sheet      #EDEEF0    #181818   dialogs and popovers
    //   well       #E8E9EB    #272727   grouped content inside a card
    //   field      #F0F2F5    #232427   dialog inputs and choices
    //   ink        #1E222A    #E6E8EC   titles, labels, important text
    //   ink2       #4F535B    #B2B5BC   supporting text
    //   ink3       #72767D    #9195A0   hints, placeholders
    //   accent     #3560D0    #7AA0F5   action, selection, current page, proxy traffic
    //   solid      #3B63CC    #3A64CC   accent fills under white text
    //   violet     #6A4FE0    #9C86F7   the second stop of accent gradients and the backdrop glow
    //   ok         #2F8662    #56B385   working, direct
    //   warn       #B86E00    #E9A23B   amber warning, readable on light and dark surfaces
    //   fail       #C24A52    #E8737A   failure, reject
    //   info       #4A6585    #9DB3CF   informational, distinct from the accent
    //
    // State colours are muted so they sit beside the accent instead of competing with it;
    // they colour text and dots, and fill a surface only for a real alert.

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let c = a.bestMatch(from: [.darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }
    private static func hex(_ v: UInt32) -> (CGFloat, CGFloat, CGFloat) {
        (CGFloat((v >> 16) & 0xFF) / 255, CGFloat((v >> 8) & 0xFF) / 255, CGFloat(v & 0xFF) / 255)
    }

    /// Sapphire from the app icon, for text, icons and selection.
    static let accent = dynamic(light: hex(0x3560D0), dark: hex(0x7AA0F5))
    /// The accent's companion: gradients run from sapphire into this violet. Never used alone.
    static let violet = dynamic(light: hex(0x6A4FE0), dark: hex(0x9C86F7))
    /// Filled primary controls: sapphire lit from the top-left, deepening into violet.
    static let accentGradient = LinearGradient(
        colors: [dynamic(light: hex(0x4A78EC), dark: hex(0x4C7AEA)), dynamic(light: hex(0x3B5BD6), dark: hex(0x3C5CD2)),
                 dynamic(light: hex(0x5647D2), dark: hex(0x5446CC))],
        startPoint: .topLeading, endPoint: .bottomTrailing)
    /// The accent as a solid fill under white text (primary buttons, badges): the dark-mode
    /// accent is bright for text on black, too light to carry white text.
    static let accentSolid = dynamic(light: hex(0x3B63CC), dark: hex(0x3A64CC))
    /// Text inks: ink is titles, labels and every important word — a deep ink, not the
    /// system's translucent label colour; ink2 is helper text; ink3 is the faintest text
    /// allowed (placeholders, hints).
    static let ink = dynamic(light: hex(0x1E222A), dark: hex(0xE6E8EC))
    static let ink2 = dynamic(light: hex(0x4F535B), dark: hex(0xB2B5BC))
    static let ink3 = dynamic(light: hex(0x72767D), dark: hex(0x9195A0))
    /// Border of secondary buttons and fields: visible enough to read as clickable.
    static let stroke = Color.primary.opacity(0.14)

    /// State colour grammar. Blue (accent) is action, selection, current page and proxy
    /// traffic; green is confirmed working or direct; orange is attention; red is failure
    /// or reject; grey is off, unconfigured or no data.
    static let ok = dynamic(light: hex(0x2F8662), dark: hex(0x56B385))
    static let warningColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 233 / 255, green: 162 / 255, blue: 59 / 255, alpha: 1)
            : NSColor(srgbRed: 184 / 255, green: 110 / 255, blue: 0, alpha: 1)
    }
    static let warn = Color(nsColor: warningColor)
    static let fail = dynamic(light: hex(0xC24A52), dark: hex(0xE8737A))
    private static let quotaRed = (light: hex(0xB52D3B), dark: hex(0xDD5C6D))

    static func quotaTint(remaining: Double) -> Color {
        let percent = min(100, max(0, remaining))
        // A broad solid fill looks denser than thin status text in the same green.
        // Blend the quota fill slightly with its track to bring their perceived tones closer.
        guard percent <= 50 else { return ok.opacity(0.94) }
        guard percent < 20 else { return accent }
        let base = quotaRed
        let brightness = 0.94 + 0.06 * percent / 20
        func shade(_ component: CGFloat) -> CGFloat {
            let linear = component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
            let dimmed = linear * brightness
            return dimmed <= 0.0031308 ? 12.92 * dimmed : 1.055 * pow(dimmed, 1 / 2.4) - 0.055
        }
        return dynamic(light: (shade(base.light.0), shade(base.light.1), shade(base.light.2)),
                       dark: (shade(base.dark.0), shade(base.dark.1), shade(base.dark.2)))
    }

    /// Category hues: they say what kind of thing a card, tile or figure is, never how it
    /// is doing. Kept apart from the state colours (green, orange, red) so a category is
    /// never read as a status. Used at low strength: a tinted tile behind a symbol, a
    /// series in a chart. Text stays ink.
    static let teal = dynamic(light: hex(0x1B8589), dark: hex(0x58C2C4))
    static let magenta = dynamic(light: hex(0xA6478A), dark: hex(0xDD8CC2))
    /// The four category hues in a fixed order: traffic, connections, subscriptions, requests.
    enum Hue { case sapphire, teal, violet, magenta
        var color: Color {
            switch self {
            case .sapphire: DS.accent
            case .teal: DS.teal
            case .violet: DS.violet
            case .magenta: DS.magenta
            }
        }
    }

    static let off = ink2
    /// L2 inset fills inside a card: one quiet well for tiles and fields, one stronger for
    /// hover and pressed. Solid, so they read the same on every card.
    static let well = dynamic(light: hex(0xE8E9EB), dark: hex(0x272727))
    static let wellStrong = dynamic(light: hex(0xE1E2E4), dark: hex(0x303030))
    /// Dialog inputs: a cool, near-sheet fill in light mode, lifted gently off the dark sheet
    /// in dark mode. The quiet outline separates the field from the surrounding form.
    static let field = dynamic(light: hex(0xF0F2F5), dark: hex(0x232427))
    static let fieldStroke = dynamic(light: hex(0xDCE0E6), dark: hex(0x3A3C41))
    static let fieldHoverStroke = dynamic(light: hex(0xC4CBD6), dark: hex(0x52565F))
    static let fieldHighlight = Color.white.opacity(0.12)
    /// Accent backgrounds: a wash behind guidance and selection, a fill behind icons and chips.
    static let accentWash = accent.opacity(0.07)
    static let accentFill = accent.opacity(0.12)
    /// Informational tone: a calm blue-grey, distinct from the sapphire action colour.
    static let info = dynamic(light: hex(0x4A6585), dark: hex(0x9DB3CF))

    /// Colour levels. L0 the window, L1 cards, L2 wells inside cards (`well`), L3 the
    /// system's own controls.
    static let page = dynamic(light: hex(0xEBECEE), dark: hex(0x131313))
    static let pageDeep = page
    static let surface = dynamic(light: hex(0xF2F3F5), dark: hex(0x1D1D1D))
    /// Every other row of a long table: a shade under the card, never a stripe of colour.
    static let zebra = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.03) : NSColor.black.withAlphaComponent(0.028)
    })
    /// Sheets and popovers: one small step under the card colour, so cards stand out by
    /// their edge and a soft shadow rather than by a change of colour.
    static let sheet = dynamic(light: hex(0xEDEEF0), dark: hex(0x181818))
    /// Margin of sheet content, header and footer alike.
    static let sheetInset: CGFloat = 24
    /// The card edge: a hairline, darker on light, lighter on dark.
    static let hairline = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.055)
    })
    static let rimTop = hairline
    /// The selected sidebar row on the sidebar glass: translucent, so it never shows as a
    /// solid patch of a different grey.
    static let sidebarSelection = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.09) : NSColor.white.withAlphaComponent(0.6)
    })
    /// The selected sidebar row: the card colour on the page.
    static let selection = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.09) : NSColor(srgbRed: 0xF2 / 255, green: 0xF3 / 255, blue: 0xF5 / 255, alpha: 1)
    })

    /// Typography hierarchy: semibold titles, medium emphasis, regular body and
    /// supporting text. Views choose a role instead of overriding its weight.
    static let title = Font.system(size: 22, weight: .semibold)
    /// The page title in the window toolbar.
    static let sheetTitle = Font.system(size: 18, weight: .semibold)
    static let display = Font.system(size: 20, weight: .semibold)
    static let heading = Font.system(size: 15, weight: .semibold)
    static let navigation = Font.system(size: 14, weight: .medium)
    static let navigationSelected = Font.system(size: 14, weight: .semibold)
    static let label = Font.system(size: 14, weight: .regular)
    static let labelStrong = Font.system(size: 14, weight: .medium)
    static let small = Font.system(size: 13, weight: .regular)
    static let smallStrong = Font.system(size: 13, weight: .medium)
    static let caption = Font.system(size: 12, weight: .regular)
    static let code = Font.system(size: 12, weight: .regular, design: .monospaced)
    static let codeStrong = Font.system(size: 12, weight: .medium, design: .monospaced)
    static func figure(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold, design: .rounded).monospacedDigit() }
}

/// How strong Sluice's Liquid Glass is, from 0 to 1, set with the slider in Settings › Appearance.
/// Every property follows the slider linearly, so the change is even across its whole range:
///   0  flat — cards are the page colour, no rim, no shadow; the window is opaque.
///   1  glass — the window is clear frosted glass over the desktop, and cards and every other
///      component are transparent Liquid Glass on it.
/// A card on the glass curve. Low on the slider it is the page colour itself, so cards and
/// background are one surface; going up its fill thins out and Liquid Glass, a light rim and a
/// soft shadow take over, until at the top it is clear glass on the glass window. Hovering
/// brightens the rim and lifts it a little; highlighted cards get an accent glow.
struct CardSurface: ViewModifier {
    let radius: CGFloat
    let highlighted: Bool
    let material: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let dark = scheme == .dark
        content
            // L1: a card a step lighter than the page, with a faint top-lit sheen so it reads
            // as a raised sheet rather than a flat white box.
            .background {
                // One step above the page in the same cool-neutral grey: no white sheen.
                shape.fill(DS.surface)
                    .overlay(shape.fill(LinearGradient(colors: [.white.opacity(dark ? 0.035 : 0.05), .clear],
                                                       startPoint: .top, endPoint: .bottom)))
            }
            // Content such as table headers keeps to the card's rounded corners.
            .clipShape(shape)
            .overlay {
                // Edge: a hairline all round, lit brighter along the top like light on a bevel.
                shape.strokeBorder(DS.hairline, lineWidth: 0.5)
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(dark ? 0.14 : 0.35), .clear],
                                                  startPoint: .top, endPoint: .center), lineWidth: 0.5)
                if highlighted {
                    shape.strokeBorder(DS.accent.opacity(0.55), lineWidth: 1)
                }
            }
            // The card stands out by light, not by colour: a crisp contact shadow under the
            // edge, a mid shadow that grounds it and a wide soft one that lifts it. All three
            // are a neutral grey, so the page never takes a tint. They are cast by a shape
            // behind the card, never by the card's content: a shadow on the content would
            // give every letter a faint offset copy and make text look soft.
            .background {
                shape.fill(DS.surface)
                    .shadow(color: .black.opacity(dark ? 0.40 : 0.06), radius: 0.6, y: 0.5)
                    .shadow(color: Color(red: 0.17, green: 0.17, blue: 0.17).opacity(dark ? 0.26 : 0.055),
                            radius: 5, y: 2)
                    .shadow(color: Color(red: 0.17, green: 0.17, blue: 0.17).opacity(dark ? 0.30 : 0.06),
                            radius: dark ? 22 : 20, y: dark ? 10 : 9)
            }
    }
}

/// A solid surface in `tint` (the name is kept for the call sites).
struct SolidSurface<S: Shape>: ViewModifier {
    let shape: S
    let tint: Color
    var interactive = false
    func body(content: Content) -> some View { content.background(tint, in: shape) }
}

/// Any solid surface: panel, thumb, bar.
struct SurfaceFill<S: Shape>: ViewModifier {
    let color: Color
    let shape: S
    func body(content: Content) -> some View { content.background(color, in: shape) }
}

struct PlainFill: ViewModifier {
    let color: Color
    func body(content: Content) -> some View { content.background(color) }
}

/// L2: wells, tiles and selections inside a card.
struct WellSurface<S: Shape>: ViewModifier {
    let fill: Color
    let shape: S
    func body(content: Content) -> some View { content.background(fill, in: shape) }
}

/// An inline call-out: what is wrong or missing, why it matters, and the fix.
/// The one alert surface: a light wash of the state colour, a matching hairline, a 4 pt
/// leading bar and the icon in a solid badge — clearly an alert, never a slab of colour.
struct AlertSurface: ViewModifier {
    let tone: Color
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DS.radius, style: .continuous)
        content
            // A card (L1) with the faintest wash of the state colour and a matching hairline;
            // the icon carries the state, so there is no bar down the side.
            .background { ZStack { shape.fill(DS.surface); shape.fill(tone.opacity(0.045)) } }
            .clipShape(shape)
            .overlay(shape.strokeBorder(tone.opacity(0.16), lineWidth: 0.75))
    }
}

/// The state icon on a soft round wash of its colour.
struct AlertBadge: View {
    let tone: Color
    let icon: String
    var body: some View {
        Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(tone)
            .frame(width: 28, height: 28)
            .background(tone.opacity(0.12), in: Circle())
    }
}

struct Notice<Actions: View>: View {
    let tone: Color
    let icon: String
    let title: String
    let detail: String
    @ViewBuilder var actions: Actions
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            AlertBadge(tone: tone, icon: icon.replacingOccurrences(of: ".triangle.fill", with: "").replacingOccurrences(of: ".fill", with: ""))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(DS.heading).foregroundStyle(DS.ink)
                Text(detail).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions }
        }
        .padding(.vertical, 12).padding(.leading, 18).padding(.trailing, 14)
        .modifier(AlertSurface(tone: tone))
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

/// A failure told the way people need it: the first line says what went wrong in plain
/// Chinese; any lines after it are the core's own message, folded under 详细信息.
/// Format errors also show a correct example to copy.
struct ErrorText: View {
    let raw: String
    var example: String?
    @State private var open = false
    var body: some View {
        let error = FriendlyError.explain(raw)
        VStack(alignment: .leading, spacing: 6) {
            Label(error.headline, systemImage: "exclamationmark.triangle.fill")
                .font(DS.smallStrong).foregroundStyle(DS.fail)
                .fixedSize(horizontal: false, vertical: true)
            if let hint = error.hint {
                Text(hint).font(DS.small).foregroundStyle(DS.ink2).padding(.leading, 22)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let example, raw.contains("格式不正确") {
                HStack(spacing: 8) {
                    Text(example).font(DS.code).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(example, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(RoundIconStyle()).actionHelp("复制示例", detail: "复制示例内容到剪贴板")
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .wellSurface(DS.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if let detail = error.detail, detail != error.headline {
                DisclosureGroup("详细信息", isExpanded: $open) {
                    Text(detail).font(DS.code).foregroundStyle(DS.ink2)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(DS.caption).foregroundStyle(DS.ink2).padding(.leading, 22)
            }
        }
    }
}

/// The one empty-state component: an illustration, what is missing and why, one primary
/// action (and at most one secondary). Used by every empty pane and list.
struct EmptyState: View {
    let icon: String
    let title: String
    var detail: String = ""
    /// Optional next step, e.g. enabling the system proxy.
    var action: (String, () -> Void)?
    var secondary: (String, () -> Void)?
    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().fill(DS.well).frame(width: 56, height: 56)
                Image(systemName: icon).font(.system(size: 22, weight: .regular)).foregroundStyle(DS.ink3)
            }
            .padding(.bottom, 6)
            .accessibilityHidden(true)
            Text(title).font(DS.heading).foregroundStyle(DS.ink)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if !detail.isEmpty {
                Text(detail).font(DS.small).foregroundStyle(DS.ink2).multilineTextAlignment(.center)
                    .frame(maxWidth: 360).fixedSize(horizontal: false, vertical: true)
            }
            if action != nil || secondary != nil {
                HStack(spacing: 8) {
                    if let action { Button(action.0, action: action.1).glassButton(prominent: true) }
                    if let secondary { Button(secondary.0, action: secondary.1).glassButton() }
                }
                .padding(.top, 8)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void
    var body: some View {
        let error = FriendlyError.explain(message)
        HStack(alignment: .center, spacing: 12) {
            AlertBadge(tone: DS.fail, icon: "exclamationmark")
            VStack(alignment: .leading, spacing: 2) {
                Text(error.headline).font(DS.labelStrong).foregroundStyle(DS.ink)
                if let hint = error.hint { Text(hint).font(DS.small).foregroundStyle(DS.ink2) }
            }
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .help(error.detail ?? "")
            if let detail = error.detail {
                Button("复制详情") { copyText(detail) }.buttonStyle(.link).font(DS.small)
            }
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(RoundIconStyle())
                .actionHelp("关闭", detail: "关闭当前错误提示")
        }
        .padding(.vertical, 10).padding(.leading, 18).padding(.trailing, 10)
        .modifier(AlertSurface(tone: DS.fail))
        .padding(.horizontal, DS.gutter).padding(.top, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

// A button style's own `@State` and `@Environment` are installed only when the style is
// handed straight to `.buttonStyle`. Wrapped (`AnyButtonStyle`) or not, the styles below keep
// them in a body view instead, so hover and the disabled look work wherever they are used.

/// A 26pt round icon button: accent when it starts something, quiet grey otherwise.
struct RoundIconStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, prominent: prominent) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(prominent ? Color.white : DS.ink2)
                .frame(width: 30, height: 30)
                .background(prominent ? AnyShapeStyle(DS.accentGradient) : AnyShapeStyle(hovering ? DS.wellStrong : DS.well), in: Circle())
                // One press feedback everywhere: 97 % and a slight fade; hover changes only the tone.
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(DS.spring, value: configuration.isPressed)
                .animation(DS.spring, value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

/// Every plain, tappable surface (rows, tiles, segments) sinks slightly while pressed.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(DS.spring, value: configuration.isPressed)
    }
}

/// The one filled button: a soft accent capsule with white text.
struct PrimaryCapsuleStyle: ButtonStyle {
    /// The page's main action (start/stop on the home page) is one size up.
    var large = false
    /// Stretch to the container's width (a form's main action).
    var fill = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, large: large, fill: fill) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let large: Bool
        let fill: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(large ? DS.labelStrong : DS.smallStrong)
                .lineLimit(1).fixedSize(horizontal: !fill, vertical: true)
                .foregroundStyle(.white)
                .padding(.horizontal, large ? 18 : 14).padding(.vertical, 4)
                .frame(maxWidth: fill ? .infinity : nil, minHeight: large ? DS.largeControlHeight : DS.controlHeight)
                .background {
                    let shape = RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
                    // A lit gradient with a bright top edge; the glow below says "this is the action".
                    shape.fill(DS.accentGradient)
                        .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.04)],
                                                                   startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
                        .opacity(enabled ? 1 : 0.4)
                        .shadow(color: DS.accentSolid.opacity(enabled ? (hovering ? 0.42 : 0.26) : 0), radius: hovering ? 9 : 6, y: 3)
                }
                .brightness(hovering && enabled ? 0.04 : 0)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(.easeOut(duration: 0.16), value: hovering)
                .onHover { hovering = $0 }
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(DS.spring, value: configuration.isPressed)
        }
    }
}

/// The secondary button: surface fill, a visible border and full-strength text, so it
/// reads as clickable next to helper text. Disabled is clearly faded (say why in `.help`).
struct SecondaryCapsuleStyle: ButtonStyle {
    var large = false
    /// Stretch to the container's width (dialog actions).
    var fill = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, large: large, fill: fill) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let large: Bool
        let fill: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(large ? DS.labelStrong : DS.smallStrong)
                .lineLimit(1).fixedSize(horizontal: !fill, vertical: true)
                .foregroundStyle(DS.ink)
                .padding(.horizontal, large ? 18 : 14).padding(.vertical, 4)
                .frame(maxWidth: fill ? .infinity : nil, minHeight: large ? DS.largeControlHeight : DS.controlHeight)
                .solidSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous),
                               tint: hovering && enabled ? DS.well : DS.surface, interactive: enabled)
                .overlay(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous).strokeBorder(DS.stroke, lineWidth: 1))
                .glassSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), interactive: enabled)
                .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.55)
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(DS.spring, value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

/// Between primary and secondary: an accent-coloured action that is not the one main action
/// (several may share a card, such as "Switch" for each account). Accent text on a soft
/// accent wash with an accent hairline; the wash deepens on hover.
struct TintedCapsuleStyle: ButtonStyle {
    var compact = true
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, compact: compact) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let compact: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
            configuration.label
                .font(DS.smallStrong)
                .lineLimit(1).fixedSize()
                .foregroundStyle(enabled ? DS.accent : DS.ink3)
                .padding(.horizontal, 12)
                .frame(minHeight: compact ? DS.compactControlHeight : DS.controlHeight)
                .background(DS.accent.opacity(enabled ? (hovering ? 0.16 : 0.10) : 0.05), in: shape)
                .overlay(shape.strokeBorder(DS.accent.opacity(enabled ? 0.28 : 0.12), lineWidth: 0.75))
                .contentShape(shape)
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(DS.spring, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

/// The one status chip used everywhere: a dot and a short label in a tinted capsule.
/// A state in a capsule. Calm states (on, ready, checked) show their colour only as the dot,
/// with the words in secondary ink on a neutral wash; only warnings and failures tint the
/// words and the wash, so the eye goes to them first (see “Colour hierarchy” in
/// docs/design-language.md).
struct StatusBadge: View {
    let text: String
    var tone: Color = .secondary
    private var alarm: Bool { tone == DS.warn || tone == DS.fail }
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tone == .secondary ? DS.ink3.opacity(0.7) : tone).frame(width: 6, height: 6)
            Text(text).font(DS.caption).lineLimit(1).truncationMode(.middle)
                .contentTransition(.opacity)
        }
        .foregroundStyle(alarm ? tone : DS.ink2)
        .padding(.horizontal, 9).frame(height: 22)
        .background(alarm ? tone.opacity(0.11) : Color.primary.opacity(0.055), in: Capsule())
        .animation(.easeOut(duration: 0.2), value: text)
    }
}
