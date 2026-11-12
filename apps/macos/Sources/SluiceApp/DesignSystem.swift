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
    static let radius: CGFloat = 16
    static let smallRadius: CGFloat = 11
    /// Buttons, fields and segmented controls: macOS-style rounded rectangles.
    static let controlRadius: CGFloat = 9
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
    //   page       #F7F7F8    #151618   window background
    //   surface    #FCFCFD    #1D1E21   cards, lists, sheets
    //   well       #F6F6F8    #26272B   tiles and fields inside a card
    //   ink        #1E222A    #E6E8EC   titles, labels, important text
    //   ink2       #565A63    #A9ACB3   supporting text
    //   ink3       #8C8F96    #7E8188   hints, placeholders
    //   accent     #3560D0    #6F98F0   action, selection, current page, proxy traffic
    //   solid      #3B63CC    #3A64CC   accent fills under white text
    //   ok         #2F8662    #56B385   working, direct
    //   warn       #B86E00    #E9A23B   amber warning, readable on light and dark surfaces
    //   fail       #C24A52    #E8737A   failure, reject
    //   info       #1F7F99    #5CC6DB   informational, distinct from the accent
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
    static let accent = dynamic(light: hex(0x3560D0), dark: hex(0x6F98F0))
    /// The accent as a solid fill under white text (primary buttons, badges): the dark-mode
    /// accent is bright for text on black, too light to carry white text.
    static let accentSolid = dynamic(light: hex(0x3B63CC), dark: hex(0x3A64CC))
    /// Text inks: ink is titles, labels and every important word — a deep ink, not the
    /// system's translucent label colour; ink2 is helper text; ink3 is the faintest text
    /// allowed (placeholders, hints).
    static let ink = dynamic(light: hex(0x1E222A), dark: hex(0xE6E8EC))
    static let ink2 = dynamic(light: hex(0x565A63), dark: hex(0xA9ACB3))
    static let ink3 = dynamic(light: hex(0x8C8F96), dark: hex(0x7E8188))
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
    // The quota palette uses a brighter blue baseline to keep yellow recognizable
    // at the low end of its range. The three bases have similar relative luminance.
    private static let quotaBlue = (light: hex(0x84B6FC), dark: hex(0x92BDFB))
    private static let quotaRed = (light: hex(0xFA97A5), dark: hex(0xFEA0AE))
    private static let quotaYellow = (light: hex(0xD5B01A), dark: hex(0xDDB725))

    static func quotaTint(remaining: Double) -> Color {
        let percent = min(100, max(0, remaining))
        let base = switch percent {
        case ..<20: quotaRed
        case 20...50: quotaYellow
        default: quotaBlue
        }
        // Use one scale across all three hues, in linear light, so crossing a threshold
        // doesn't make a lower quota look brighter. Keep enough luminance in dark mode.
        let brightness = 0.65 + 0.35 * percent / 100
        func shade(_ component: CGFloat) -> CGFloat {
            let linear = component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
            let dimmed = linear * brightness
            return dimmed <= 0.0031308 ? 12.92 * dimmed : 1.055 * pow(dimmed, 1 / 2.4) - 0.055
        }
        return dynamic(light: (shade(base.light.0), shade(base.light.1), shade(base.light.2)),
                       dark: (shade(base.dark.0), shade(base.dark.1), shade(base.dark.2)))
    }

    static let off = ink2
    /// L2 inset fills inside a card: one quiet well for tiles and fields, one stronger for
    /// hover and pressed. Solid, so they read the same on every card.
    static let well = dynamic(light: hex(0xF6F6F8), dark: hex(0x26272B))
    static let wellStrong = dynamic(light: hex(0xEEEEF1), dark: hex(0x2E2F33))
    /// Accent backgrounds: a wash behind guidance and selection, a fill behind icons and chips.
    static let accentWash = accent.opacity(0.07)
    static let accentFill = accent.opacity(0.12)
    /// Informational tone: a calm blue-grey, distinct from the sapphire action colour.
    static let info = dynamic(light: hex(0x4A6585), dark: hex(0x9DB3CF))

    /// Colour levels. L0 the window, L1 cards, L2 wells inside cards (`well`), L3 the
    /// system's own controls.
    static let page = dynamic(light: hex(0xF7F7F8), dark: hex(0x151618))
    static let pageDeep = page
    static let surface = dynamic(light: hex(0xFCFCFD), dark: hex(0x1D1E21))
    /// The card edge: a hairline, darker on light, lighter on dark.
    static let hairline = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.06)
    })
    static let rimTop = hairline
    /// The selected sidebar row: the card colour on the page.
    static let selection = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.09) : NSColor.white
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
    static func figure(_ size: CGFloat) -> Font { .system(size: size, weight: .medium).monospacedDigit() }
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
                shape.fill(DS.surface)
                    .overlay(shape.fill(LinearGradient(colors: [.white.opacity(dark ? 0.03 : 0.55), .clear],
                                                       startPoint: .top, endPoint: .bottom)))
            }
            // Content such as table headers keeps to the card's rounded corners.
            .clipShape(shape)
            .overlay {
                // Edge: a hairline all round, lit brighter along the top like light on a bevel.
                shape.strokeBorder(DS.hairline, lineWidth: 0.5)
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(dark ? 0.08 : 0.9), .clear],
                                                  startPoint: .top, endPoint: .center), lineWidth: 0.5)
                if highlighted {
                    shape.strokeBorder(DS.accent.opacity(0.7), lineWidth: 1.5)
                }
            }
            // Two shadows: a tight contact shadow for the edge, a wide soft one for lift.
            .shadow(color: .black.opacity(dark ? 0.28 : 0.045), radius: 0.75, y: 0.5)
            .shadow(color: .black.opacity(dark ? 0.18 : 0.035), radius: dark ? 12 : 10, y: dark ? 4 : 3)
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
            // A card (L1) washed with the state colour, edged in it, with a 3 pt leading bar.
            .background { ZStack { shape.fill(DS.surface); shape.fill(tone.opacity(0.07)) } }
            .overlay(alignment: .leading) {
                UnevenRoundedRectangle(topLeadingRadius: DS.radius, bottomLeadingRadius: DS.radius, style: .continuous)
                    .fill(tone).frame(width: 3)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(tone.opacity(0.24), lineWidth: 0.75))
    }
}

/// The state icon in a solid round badge, white glyph.
struct AlertBadge: View {
    let tone: Color
    let icon: String
    var body: some View {
        Image(systemName: icon).font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(tone, in: Circle())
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

/// A 26pt round icon button: accent when it starts something, quiet grey otherwise.
struct RoundIconStyle: ButtonStyle {
    var prominent = false
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(prominent ? Color.white : DS.ink2)
            .frame(width: 30, height: 30)
            .background(prominent ? AnyShapeStyle(DS.accent.gradient) : AnyShapeStyle(hovering ? DS.wellStrong : DS.well), in: Circle())
            // One press feedback everywhere: 97 % and a slight fade; hover changes only the tone.
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(DS.spring, value: configuration.isPressed)
            .animation(DS.spring, value: hovering)
            .onHover { hovering = $0 }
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
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(large ? DS.labelStrong : DS.smallStrong)
            .lineLimit(1).fixedSize(horizontal: !fill, vertical: true)
            .foregroundStyle(.white)
            .padding(.horizontal, large ? 18 : 14).padding(.vertical, 4)
            .frame(maxWidth: fill ? .infinity : nil, minHeight: large ? DS.largeControlHeight : DS.controlHeight)
            .background(DS.accentSolid.opacity(enabled ? 1 : 0.4), in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .glassSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), tint: enabled ? DS.accentSolid : nil, interactive: enabled)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(DS.spring, value: configuration.isPressed)
    }
}

/// The secondary button: surface fill, a visible border and full-strength text, so it
/// reads as clickable next to helper text. Disabled is clearly faded (say why in `.help`).
struct SecondaryCapsuleStyle: ButtonStyle {
    var large = false
    /// Stretch to the container's width (dialog actions).
    var fill = false
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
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

/// The one status chip used everywhere: a dot and a short label in a tinted capsule.
struct StatusBadge: View {
    let text: String
    var tone: Color = .secondary
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(tone).frame(width: 6, height: 6)
            Text(text).font(DS.caption).lineLimit(1).truncationMode(.middle)
                .contentTransition(.opacity)
        }
        .foregroundStyle(tone == .secondary ? DS.ink2 : tone)
        .padding(.horizontal, 9).frame(height: 22)
        .background(tone.opacity(tone == .secondary ? 0.08 : 0.10), in: Capsule())
        .animation(.easeOut(duration: 0.2), value: text)
    }
}
