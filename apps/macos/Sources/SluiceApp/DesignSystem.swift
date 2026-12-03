import AppKit
import SwiftUI

// Sluice's design system: colour levels, type, surfaces, buttons, alerts and empty states.
// Every view in the app draws from these; nothing else defines colours or surfaces.

/// Shared layout, colour, type and motion tokens for the macOS interface.
/// See docs/design-language.md for the rules that use them.
enum DS {
    static let gutter: CGFloat = 20
    static let gap: CGFloat = 10
    static let cardPadding: CGFloat = 14
    static let sectionGap: CGFloat = 16
    static let sidebarWidth: CGFloat = 212
    /// The narrowest the sidebar can be dragged: labels, counts and the status footer still fit.
    static let sidebarMinWidth: CGFloat = 176
    /// Space above each sidebar group's title, between the last row of one group and the next.
    static let sidebarGroupGap: CGFloat = 8
    static let navigationRowHeight: CGFloat = 32
    static let dashboardCardHeight: CGFloat = 196
    static let radius: CGFloat = 12
    static let smallRadius: CGFloat = 9
    /// Buttons, fields and segmented controls: macOS-style rounded rectangles.
    static let controlRadius: CGFloat = 7
    /// Tags, chips, key caps and small selection pills inside rows.
    static let tagRadius: CGFloat = 5
    /// Control heights: the system's own control sizes on macOS 26 (measured from AppKit),
    /// so fields and custom controls line up with the system glass buttons beside them:
    /// regular 24 pt, large 28 pt, and 36 pt for window toolbar items, as in Finder.
    static let controlHeight: CGFloat = 24
    static let largeControlHeight: CGFloat = 28
    static let toolbarControlHeight: CGFloat = 36
    /// The hand-drawn buttons before macOS 26 (`Legacy…` styles) keep their own sizes.
    static let legacyControlHeight: CGFloat = 28
    static let legacyCompactControlHeight: CGFloat = 24
    static let legacyLargeControlHeight: CGFloat = 30
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.82)
    /// Hover and selection: a tint fading in or out. Short and without overshoot, so moving
    /// along a list or a row of buttons feels immediate (`rowHighlight`, every button style).
    static let highlight = Animation.easeOut(duration: 0.15)
    /// A figure changing in place (`liveFigure`): its digits roll to the new value.
    static let figureChange = Animation.spring(response: 0.36, dampingFraction: 0.9)
    /// A segmented control's thumb sliding to the picked segment: slower than `spring`, so the move is seen.
    static let slide = Animation.spring(response: 0.5, dampingFraction: 0.86)
    /// Entrance: cards rise into place one after another.
    static let entrance = Animation.spring(response: 0.5, dampingFraction: 0.86)

    // MARK: Slate & Sapphire palette
    //
    // Every colour is defined in OKLCH and converted once (lightness, chroma, hue). One cool
    // slate hue (H 258) runs through every neutral, the backgrounds and the inks alike, in even
    // lightness steps, so layers read as one family; sapphire is the single action colour;
    // state colours share one lightness and chroma band per mode, so none shouts. Text colours
    // hold 4.5:1 on every surface they sit on; chart series were checked for colour-blind
    // separation (docs/design-language.md, "Colour").
    //
    //   layer        light      dark       OKLCH L light / dark
    //   page         #ECEFF3    #0E1114    0.950 / 0.175   window background
    //   sheet        #F0F2F5    #131519    0.960 / 0.195   dialogs and popovers
    //   surface      #F6F8FA    #171A1E    0.978 / 0.215   cards and lists
    //   field        #F9FAFC    #1B1E22    0.985 / 0.235   dialog inputs and choices
    //   well         #E8EBEF    #202328    0.938 / 0.255   grouped content inside a card
    //   wellStrong   #DFE3E9    #282C31    0.915 / 0.290   hover, pressed
    //   ink          #1D232C    #E9EBEF    titles, labels, every number
    //   ink2         #454A52    #B9C0CC    supporting text, units
    //   ink3         #5A5F66    #9AA2B3    hints, placeholders
    //   accent       #3464C1    #84ACF5    action, selection, current page, proxied traffic
    //   ok           #1B7A4E    #68C894    a check passed, health
    //   warn         #9C5E07    #EFB05C    needs attention
    //   fail         #BB3F44    #F08687    failure, blocked
    //   info         #526C85    #A1BBD3    information, distinct from the accent
    //   teal / violet / magenta            categories: direct, identity, requests
    //
    // State colours colour text and dots, and fill a surface only for a real alert.

    /// A colour for both appearances, and its light and dark tones in the Aurora theme
    /// (`InterfaceTheme.vivid`); without them Aurora uses the Clear tones.
    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat),
                                vivid: (light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat))? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let isDark = a.bestMatch(from: [.darkAqua]) == .darkAqua
            // Dark mode is the Dark Cards look: its own tones. Light mode is always Clear.
            if let vivid, isDark {
                let c = vivid.dark
                return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
            }
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }
    private static func hex(_ v: UInt32) -> (CGFloat, CGFloat, CGFloat) {
        (CGFloat((v >> 16) & 0xFF) / 255, CGFloat((v >> 8) & 0xFF) / 255, CGFloat(v & 0xFF) / 255)
    }

    /// Sapphire from the app icon, for text, icons and selection.
    static let accent = dynamic(light: hex(0x3464C1), dark: hex(0x84ACF5), vivid: (hex(0x5A48F5), hex(0x7DA2FF)))
    /// Identity: accounts, plans, the licence, process rules (a category hue, never a state).
    static let violet = dynamic(light: hex(0x6E55B8), dark: hex(0xAE9FEF), vivid: (hex(0x7B57F0), hex(0xB3A6FF)))
    /// Filled primary controls: one sapphire lit from above, a lighter top falling to a deeper
    /// base, as light falls on a glass button. One hue (no drift into indigo), so it reads as a
    /// material rather than a decoration. Dark Cards keep their flat sapphire.
    static let accentGradient = LinearGradient(
        colors: [dynamic(light: hex(0x3B7AD3), dark: hex(0x3F7CD2), vivid: (hex(0x6A5BFF), hex(0x4A72DE))),
                 dynamic(light: hex(0x2F5DBF), dark: hex(0x3561C2), vivid: (hex(0x5544EE), hex(0x4A72DE)))],
        startPoint: .top, endPoint: .bottom)
    /// The accent as a solid fill under white text (primary buttons, badges): the dark-mode
    /// accent is bright for text on black, too light to carry white text.
    static let accentSolid = dynamic(light: hex(0x3262BF), dark: hex(0x3B6AC5), vivid: (hex(0x5544EE), hex(0x4A72DE)))
    /// Text inks: ink is titles, labels and every important word — a deep ink, not the
    /// system's translucent label colour; ink2 is helper text; ink3 is the faintest text
    /// allowed (placeholders, hints).
    static let ink = dynamic(light: hex(0x1D232C), dark: hex(0xE9EBEF), vivid: (hex(0x17151F), hex(0xE8ECF4)))
    static let ink2 = Color(nsColor: NSColor(name: nil) { a in
        // Dark Cards: translucent white, so it reads the same on black and on a coloured card.
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(srgbRed: 0xB9 / 255, green: 0xC0 / 255, blue: 0xCC / 255, alpha: 1)
            : NSColor(srgbRed: CGFloat((0x454A52 >> 16) & 0xFF) / 255, green: CGFloat((0x454A52 >> 8) & 0xFF) / 255, blue: CGFloat(0x454A52 & 0xFF) / 255, alpha: 1)
    })
    static let ink3 = Color(nsColor: NSColor(name: nil) { a in
        // Dark Cards: translucent white, so it reads the same on black and on a coloured card.
        // #9AA2B3: above 4.5:1 on the dark card colour even on a zebra row (WCAG AA for small text).
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(srgbRed: 0x9A / 255, green: 0xA2 / 255, blue: 0xB3 / 255, alpha: 1)
            : NSColor(srgbRed: CGFloat((0x5A5F66 >> 16) & 0xFF) / 255, green: CGFloat((0x5A5F66 >> 8) & 0xFF) / 255, blue: CGFloat(0x5A5F66 & 0xFF) / 255, alpha: 1)
    })
    /// Border of secondary buttons and fields: visible enough to read as clickable.
    static let stroke = Color.primary.opacity(0.14)

    /// State colour grammar. Blue (accent) is action, selection, current page and proxy
    /// traffic; green is confirmed working or direct; orange is attention; red is failure
    /// or reject; grey is off, unconfigured or no data.
    static let ok = dynamic(light: hex(0x1B7A4E), dark: hex(0x68C894), vivid: (hex(0x0E9E5E), hex(0x5BD4A0)))
    static let warningColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 0xF1 / 255, green: 0xB8 / 255, blue: 0x66 / 255, alpha: 1) :
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0xEF / 255, green: 0xB0 / 255, blue: 0x5C / 255, alpha: 1)
            : NSColor(srgbRed: 0x9C / 255, green: 0x5E / 255, blue: 0x07 / 255, alpha: 1)
    }
    static let warn = Color(nsColor: warningColor)
    /// Amber as a fill (quota bars, meters). The text amber is deepened to read at 4.5:1,
    /// which turns muddy across a broad bar; fills take this brighter step of the same hue.
    static let warnFill = dynamic(light: hex(0xD08A1E), dark: hex(0xEFB05C), vivid: (hex(0xF5850A), hex(0xF1B866)))
    static let fail = dynamic(light: hex(0xBB3F44), dark: hex(0xF08687), vivid: (hex(0xE23A44), hex(0xF08080)))
    private static let quotaRed = (light: hex(0xBB3F44), dark: hex(0xF08687))
    /// Below this share left (percent) a quota turns red.
    static let quotaLow = 40.0

    /// The unfilled part of every quota bar and ring (account quotas, subscription traffic) and
    /// of the token usage share bars (source, model, account):
    /// one light grey, whatever colour the fill is, so the remainder reads as neutral track.
    static let quotaTrack = Color.primary.opacity(0.08)

    /// The quota scale, by what is left: the accent blue from 40%, red below, darkening slightly
    /// as the quota runs out. Subscription traffic uses the same line (red once less than 40% of
    /// the plan is left, i.e. more than 60% used).
    static func quotaTint(remaining: Double) -> Color {
        let percent = min(100, max(0, remaining))
        guard percent < quotaLow else { return accent }
        let base = quotaRed
        let brightness = 0.94 + 0.06 * percent / quotaLow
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
    static let teal = dynamic(light: hex(0x00787D), dark: hex(0x5DC3C9), vivid: (hex(0x0A9BC2), hex(0x6CCFD6)))
    static let magenta = dynamic(light: hex(0xA2457E), dark: hex(0xE593C2), vivid: (hex(0xD93F92), hex(0xE89BC8)))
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

    /// Chart series, in this fixed order: sapphire, teal, violet, magenta (the same order as
    /// `Hue`). Lighter in light mode and deeper in dark mode than the text tints of the same
    /// hue, so marks sit in the chart band; checked as a set for colour-blind separation.
    /// Values beside a mark stay in ink; the mark only says which series it is.
    static let series: [Color] = [
        dynamic(light: hex(0x3664BE), dark: hex(0x5C8AE1), vivid: (hex(0x5865F2), hex(0x6E97FF))), dynamic(light: hex(0x008F8C), dark: hex(0x008F8C), vivid: (hex(0x0EA5E9), hex(0xF1B866))),
        dynamic(light: hex(0x643F9F), dark: hex(0x9D7DDC), vivid: (hex(0xA855F7), hex(0xA98BFF))), dynamic(light: hex(0xB94F87), dark: hex(0xAF4D80), vivid: (hex(0xE0569C), hex(0x5BD4A0))),
    ]
    /// Traffic is one thing in two directions: download in sapphire, upload in a lighter
    /// sapphire (labelled with its figure, so it may sit under 3:1).
    static let trafficDown = series[0]
    static let trafficUp = dynamic(light: hex(0x8FA9DD), dark: hex(0x3E5F9E), vivid: (hex(0xB4B9F8), hex(0xF1B866)))

    static let off = ink2
    /// L2 inset fills inside a card: one quiet well for tiles and fields, one stronger for
    /// hover and pressed. Solid, so they read the same on every card.
    /// On the white surfaces these are a whisper of cool tone, kept for small things only
    /// (icon tiles, chips, tracks); lists inside a card sit on the card with hairlines between rows.
    static let well = dynamic(light: hex(0xF3F5F8), dark: hex(0x202328), vivid: (hex(0xF1EFF8), hex(0x262D3B)))
    static let wellStrong = dynamic(light: hex(0xEBEEF2), dark: hex(0x282C31), vivid: (hex(0xE6E3F2), hex(0x2E3647)))
    /// Secondary buttons keep their own fill (the colours they had before the surfaces turned
    /// white), so a button still reads as a control on a white card.
    /// The secondary fill for buttons and selections on the page: a neutral white just above
    /// the page tone (never a cool blue-grey, which showed through the glass), and the white it
    /// lifts to under the pointer. Buttons on cards have no fill (`onCard`).
    static let control = dynamic(light: hex(0xF5F5F3), dark: hex(0x1A1A1C), vivid: (hex(0xFFFFFF), hex(0x262D3B)))
    static let controlLift = dynamic(light: hex(0xFFFFFF), dark: hex(0x222225), vivid: (hex(0xFFFFFF), hex(0x2E3647)))
    /// A selected segment or a hovered control on the page: a gentle step above the page tone,
    /// not a bright white.
    static let controlRaisedOnPage = dynamic(light: hex(0xFCFCFB), dark: hex(0x222225), vivid: (hex(0xFFFFFF), hex(0x2A3142)))
    /// The context's raised tone, for hover: white on a card, a gentle step on the page.
    static func controlRaised(onCard: Bool) -> Color { onCard ? controlLift : controlRaisedOnPage }
    /// The selected segment or row: in tune with its background but not the same. On the warm
    /// page a soft warm white a step above it; on a white card a white in the card's own family.
    /// Both lift on a faint shadow. No warm tone on a card.
    static let selectionOnPage = dynamic(light: hex(0xFAFAF8), dark: hex(0x26272B), vivid: (hex(0xFFFFFF), hex(0x2A3142)))
    static let selectionOnCard = dynamic(light: hex(0xFFFFFF), dark: hex(0x24262A), vivid: (hex(0xF3F1FC), hex(0x2E3647)))
    static func selectionFill(onCard: Bool) -> Color { onCard ? selectionOnCard : selectionOnPage }
    /// The fill for buttons and selections on a card: white, in the card's own white family
    /// (a touch brighter than the card), so a control on a card belongs to it.
    static let controlOnCard = dynamic(light: hex(0xFFFFFF), dark: hex(0x202226), vivid: (hex(0xF7F6FC), hex(0x2A3142)))
    /// The context's fill for a glass button or a selection.
    static func controlFill(onCard: Bool) -> Color { onCard ? controlOnCard : control }
    /// Dialog inputs: a cool, near-sheet fill in light mode, lifted gently off the dark sheet
    /// in dark mode. The quiet outline separates the field from the surrounding form.
    static let field = dynamic(light: hex(0xFFFFFF), dark: hex(0x1B1E22), vivid: (hex(0xFFFFFF), hex(0x262D3B)))
    static let fieldStroke = dynamic(light: hex(0xD3D8DE), dark: hex(0x34383E), vivid: (hex(0xD9D5E8), hex(0x364055)))
    static let fieldHoverStroke = dynamic(light: hex(0xB8BEC7), dark: hex(0x4B5058), vivid: (hex(0xBDB7D6), hex(0x4A5672)))
    static let fieldHighlight = Color.white.opacity(0.12)
    /// Accent backgrounds: a wash behind guidance and selection, a fill behind icons and chips.
    static let accentWash = accent.opacity(0.07)
    /// Informational tone: a calm blue-grey, distinct from the sapphire action colour.
    static let info = dynamic(light: hex(0x526C85), dark: hex(0xA1BBD3), vivid: (hex(0x5C6890), hex(0x9DB0CC)))
    /// Icons beside titles and options are bare symbols, no tile: the IP card's globe sets the
    /// size (`iconGlyph`, 15 pt semibold). At rest they take this calm slate blue; on, active or
    /// selected the accent (or their state colour); a card may give its icon a category hue.
    static let iconRest = info
    static let iconGlyph = Font.system(size: 13, weight: .semibold)

    /// Colour levels. In light mode the window is a faint warm white and cards, sheets and
    /// popovers a softened white just above it: a small step, so they separate without a grey
    /// and without glare, close to the sidebar's tone. Dark mode keeps a darker window under lighter cards.
    static let page = dynamic(light: hex(0xF5F5F3), dark: hex(0x0E1114), vivid: (hex(0xF2F1F7), hex(0x171B24)))
    static let pageDeep = page
    /// Over the sidebar's glass: the page tone, translucent, so the sidebar and the page sit
    /// close together while the glass still shows.
    static let sidebarWash = Color(nsColor: NSColor(name: nil) { a in
        // Translucent in both looks, so the sidebar stays the system's Liquid Glass.
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(srgbRed: 0x1B / 255, green: 0x20 / 255, blue: 0x29 / 255, alpha: 0.82)
            : NSColor(srgbRed: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF3 / 255, alpha: 0.6)
})
    static let surface = dynamic(light: hex(0xFAFAF9), dark: hex(0x171A1E), vivid: (hex(0xFFFFFF), hex(0x212734)))
    /// A layer floating over the page (the command palette): one step brighter than a card,
    /// so it separates by tone, not by blur, and small text keeps its contrast on scaled displays.
    static let floating = dynamic(light: hex(0xFAFAF9), dark: hex(0x1D2126), vivid: (hex(0xFFFFFF), hex(0x2A3142)))
    /// Every other row of a long table: a shade under the card, never a stripe of colour.
    static let zebra = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.025) : NSColor.black.withAlphaComponent(0.028)
    })
    /// Sheets and popovers: white like the cards in light mode (fields and cards inside stand
    /// out by their outline); one small step under the card colour in dark mode.
    static let sheet = dynamic(light: hex(0xFAFAF9), dark: hex(0x131519), vivid: (hex(0xFAF9FD), hex(0x1D222E)))
    /// Margin of sheet content, header and footer alike.
    static let sheetInset: CGFloat = 20
    /// The card edge: a hairline, darker on light, lighter on dark.
    static let hairline = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.07) : NSColor(srgbRed: 0x10 / 255, green: 0x18 / 255, blue: 0x28 / 255, alpha: 0.075)
    })
    static let rimTop = hairline
    /// The selected sidebar row on the sidebar glass: translucent, so it never shows as a
    /// solid patch of a different grey.
    static let sidebarSelection = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.09) : NSColor.white.withAlphaComponent(0.6)
    })
    /// The selected sidebar row: the card colour on the page.
    static let selection = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.09) : NSColor(srgbRed: 0xF6 / 255, green: 0xF8 / 255, blue: 0xFA / 255, alpha: 1)
    })

    /// Typography hierarchy: semibold titles, medium emphasis, regular body and
    /// supporting text. Views choose a role instead of overriding its weight.
    static let title = Font.system(size: 20, weight: .semibold)
    /// The page title in the window toolbar.
    static let sheetTitle = Font.system(size: 16, weight: .semibold)
    static let display = Font.system(size: 18, weight: .semibold)
    static let heading = Font.system(size: 14, weight: .semibold)
    static let navigation = Font.system(size: 14, weight: .medium)
    static let navigationSelected = Font.system(size: 14, weight: .semibold)
    static let label = Font.system(size: 14, weight: .regular)
    static let labelStrong = Font.system(size: 14, weight: .medium)
    static let smallPointSize: CGFloat = 13
    static let small = Font.system(size: smallPointSize, weight: .regular)
    static let smallStrong = Font.system(size: smallPointSize, weight: .medium)
    static let caption = Font.system(size: 12, weight: .regular)
    static let captionStrong = Font.system(size: 12, weight: .medium)
    /// Uppercase identifiers in tables and rows (HTTPS, DOMAIN-SUFFIX, VLESS): one tag style.
    static let tag = Font.system(size: 11, weight: .semibold, design: .monospaced)
    /// Counts on badges and the smallest status words on desktop cards.
    static let micro = Font.system(size: 10.5, weight: .semibold)
    static let code = Font.system(size: 12.5, weight: .regular, design: .monospaced)
    static let codeStrong = Font.system(size: 12.5, weight: .medium, design: .monospaced)
    /// Code in a secondary ink (ink2/ink3): medium, as regular monospaced glyphs in a grey read
    /// as hairlines on a light card. The main value next to it stays `code`.
    static let codeSecondary = Font.system(size: 12.5, weight: .medium, design: .monospaced)
    /// Secondary code beside a value: rule numbers, options, examples. Always in a quiet ink, so
    /// medium for the same reason as `codeSecondary`.
    static let codeSmall = Font.system(size: 11.5, weight: .medium, design: .monospaced)
    /// A node's two-letter region code in its small badge (`NodeRegionMark`).
    static let regionCode = Font.system(size: 10, weight: .bold, design: .rounded)
    /// Code typed into a field (a licence key, a pasted line).
    static let codeField = Font.system(size: 13, weight: .regular, design: .monospaced)
    /// The command palette's search line.
    static let searchField = Font.system(size: 16, weight: .regular)
    /// Numbers people read at a glance. Three sizes only: `figureSmall` on compact cards,
    /// `figure` in tiles and cards, `figureLarge` for a page's headline value; their units are
    /// `labelStrong` (or the matching `figureUnit`) in ink2, the number itself in ink.
    static let figureSmall = figure(15)
    static let figureMedium = figure(20)
    static let figureLarge = figure(24)
    static func figureUnit(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold, design: .rounded) }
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
/// Whether a view sits on a card (or a sheet or popover, which share the card colour) rather
/// than on the window's page. Secondary buttons and selection thumbs read it: on a card they
/// are plain glass with no fill; on the page they carry the secondary fill (`DS.control`).
private struct OnCardKey: EnvironmentKey { static let defaultValue = false }
private struct PreviewHoverKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Draws the button styles as if the pointer were over them, so snapshot images can show
    /// hover, which a still image otherwise never catches. Never set in the app.
    var previewHover: Bool {
        get { self[PreviewHoverKey.self] }
        set { self[PreviewHoverKey.self] = newValue }
    }
}
extension EnvironmentValues {
    var onCard: Bool {
        get { self[OnCardKey.self] }
        set { self[OnCardKey.self] = newValue }
    }
}

struct CardSurface: ViewModifier {
    let radius: CGFloat
    let highlighted: Bool
    let material: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if InterfaceTheme.matte(scheme) {
            // Aurora dark: a solid, matte card a step above the black page, larger corners, no
            // sheen, rim or shadow — depth comes from tone alone, as in iOS dark interfaces.
            let shape = RoundedRectangle(cornerRadius: radius + 2, style: .continuous)
            content
                .environment(\.onCard, true)
                .background(shape.fill(DS.surface))
                .clipShape(shape)
                .overlay {
                    // Depth by tone: a faint edge, lit along the top, never a shadow.
                    shape.strokeBorder(DS.hairline, lineWidth: 0.5)
                    shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.09), .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.25)), lineWidth: 0.75)
                    if highlighted { shape.strokeBorder(DS.accent.opacity(0.55), lineWidth: 1) }
                }
        } else {
            lit(content)
        }
    }

    private func lit(_ content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let dark = scheme == .dark
        return content
            .environment(\.onCard, true)
            // L1: a card a step lighter than the page, with a faint top-lit sheen so it reads
            // as a raised sheet rather than a flat white box.
            .background {
                // One step above the page in the same neutral: solid in both looks, so content
                // stays crisp; glass belongs to the navigation layer above it.
                shape.fill(DS.surface)
                    .overlay(shape.fill(LinearGradient(colors: [.white.opacity(dark ? 0.035 : 0.05), .clear],
                                                       startPoint: .top, endPoint: .bottom)))
            }
            // Content such as table headers keeps to the card's rounded corners.
            .clipShape(shape)
            .overlay {
                // Edge: a hairline all round, lit brighter along the top like light on a bevel.
                shape.strokeBorder(DS.hairline, lineWidth: 0.5)
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(dark ? 0.12 : 0.35), .clear],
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
                    .shadow(color: Color(red: 0x1D / 255, green: 0x23 / 255, blue: 0x2C / 255).opacity(dark ? 0.26 : 0.055),
                            radius: 5, y: 2)
                    .shadow(color: Color(red: 0x1D / 255, green: 0x23 / 255, blue: 0x2C / 255).opacity(dark ? 0.30 : 0.06),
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
            // A notice sits among cards and must not outweigh them: the title is a label, not
            // a heading; the detail says why in one line.
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(DS.labelStrong).foregroundStyle(DS.ink)
                Text(detail).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            // Buttons take the page's control fill, not the card's: on the tinted surface (and on
            // dark matte cards) a card-filled button had no edge and read as plain words.
            HStack(spacing: 8) { actions }.environment(\.onCard, false)
        }
        .padding(.vertical, 12).padding(.leading, 12).padding(.trailing, 12)
        .modifier(AlertSurface(tone: tone))
        .transition(.reveal)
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
        let error = NoticeCatalog.explain(raw)
        VStack(alignment: .leading, spacing: 6) {
            Label(error.title, systemImage: "exclamationmark.triangle.fill")
                .font(DS.smallStrong).foregroundStyle(DS.fail)
                .fixedSize(horizontal: false, vertical: true)
            if let hint = error.reason {
                Text(hint).font(DS.small).foregroundStyle(DS.ink2).padding(.leading, 18)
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
                .quietPanel(in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if let detail = error.raw, detail != error.title {
                DisclosureGroup("详细信息", isExpanded: $open) {
                    Text(detail).font(DS.codeSecondary).foregroundStyle(DS.ink2)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(DS.caption).foregroundStyle(DS.ink2).padding(.leading, 18)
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
            // The symbol on a disc of clear glass, the same lens as the state marks (`GlassLens`).
            ZStack {
                GlassLens(size: 44)
                Image(systemName: icon).font(.system(size: 17, weight: .medium)).foregroundStyle(DS.iconRest)
            }
            .padding(.bottom, 8)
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
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}


// A button style's own `@State` and `@Environment` are installed only when the style is
// handed straight to `.buttonStyle`. Wrapped (`AnyButtonStyle`) or not, the styles below keep
// them in a body view instead, so hover and the disabled look work wherever they are used.

/// A 30 pt round icon button: the accent gradient when it starts something, otherwise the
/// context's glass control surface (`controlSurface`).
struct LegacyRoundIconStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, prominent: prominent) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var pointer = false
        @Environment(\.previewHover) private var previewHover
        private var hovering: Bool { pointer || previewHover }
        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(prominent ? Color.white : DS.ink2)
                .frame(width: 30, height: 30)
                .background(prominent ? AnyShapeStyle(DS.accentGradient) : AnyShapeStyle(Color.clear), in: Circle())
                .modifier(RoundIconSurface(prominent: prominent, hovering: hovering && enabled))
                .opacity(enabled ? 1 : 0.45)
                // One press feedback everywhere: 97 % and a slight fade; hover changes only the tone.
                .pressFeedback(configuration.isPressed, fade: 0.85)
                .animation(DS.highlight, value: hovering)
                .onHover { pointer = $0 }
        }
    }
}

/// The "more" (…) menu beside a card's buttons: a bare symbol at rest, so it does not compete
/// with the buttons next to it; a small glass capsule appears under it only on hover.
struct MoreIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @State private var pointer = false
        @Environment(\.previewHover) private var previewHover
        private var hovering: Bool { pointer || previewHover }
        var body: some View {
            configuration.label
                .font(.body)
                .foregroundStyle(hovering && enabled ? DS.ink : DS.ink3)
                // The system's regular control size, a circle, as the round glass buttons beside it.
                .frame(width: DS.controlHeight, height: DS.controlHeight)
                .background {
                    if hovering && enabled { Color.clear.controlSurface(Circle()).transition(.opacity) }
                }
                .contentShape(Circle())
                .opacity(enabled ? 1 : 0.45)
                .pressFeedback(configuration.isPressed, fade: 0.85)
                .animation(DS.highlight, value: hovering)
                .onHover { pointer = $0 }
        }
    }
}

/// A bare symbol that acts inline (remove a row, clear a field, dismiss a hint): the symbol as
/// drawn by its label, with at least the 20 × 20 pt hit area macOS asks of any control, and the
/// symbol coming up to ink under the pointer. Never a `.plain` icon button, whose hit area is
/// only the glyph (13 pt for a small "minus" was hard to hit).
struct InlineIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .frame(minWidth: 20, minHeight: 20)
                .contentShape(Rectangle())
                .brightness(hovering && enabled ? -0.15 : 0)
                .opacity(enabled ? 1 : 0.45)
                .pressFeedback(configuration.isPressed, fade: 0.85)
                .animation(DS.highlight, value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

/// Every plain, tappable surface (rows, tiles, segments) sinks slightly while pressed.
struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .pressFeedback(configuration.isPressed, fade: 0.85)
    }
}

/// A whole card or tile that opens something (a preset, a fact on a hero card): under the
/// pointer it lifts a point, its shadow deepens and its edge takes a faint accent rim; pressed,
/// it settles back and sinks a little. The card keeps its own surface (`glass()`); this only adds
/// the response, so a tappable card and a static one look alike until the pointer says otherwise.
struct TileButtonStyle: ButtonStyle {
    var radius: CGFloat = DS.radius
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, radius: radius) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let radius: CGFloat
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorScheme) private var scheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var pointer = false
        @Environment(\.previewHover) private var previewHover
        private var hovering: Bool { pointer || previewHover }
        var body: some View {
            // Dark cards draw their corners 2 pt larger (`CardSurface`); the rim follows.
            let shape = RoundedRectangle(cornerRadius: radius + (InterfaceTheme.matte(scheme) ? 2 : 0), style: .continuous)
            let lifted = hovering && enabled && !configuration.isPressed
            configuration.label
                .contentShape(shape)
                .overlay(shape.strokeBorder(DS.accent.opacity(lifted ? (scheme == .dark ? 0.40 : 0.28) : 0), lineWidth: 1))
                .background {
                    // A deeper shadow cast by a shape behind the tile, never by its text.
                    shape.fill(DS.surface)
                        .shadow(color: .black.opacity(lifted ? (scheme == .dark ? 0.35 : 0.10) : 0), radius: 10, y: 5)
                }
                .offset(y: lifted && !reduceMotion ? -1 : 0)
                .opacity(enabled ? 1 : 0.55)
                .animation(DS.highlight, value: lifted)
                .pressFeedback(configuration.isPressed, scale: 0.985)
                .onHover { pointer = $0 }
        }
    }
}

/// A row inside a card that opens something: the row highlight under the pointer, and the
/// faint chevron after it brightens. Pressed, it sinks slightly, as `PressableStyle`.
struct RowButtonStyle: ButtonStyle {
    var radius: CGFloat = DS.smallRadius
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, radius: radius) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let radius: CGFloat
        @Environment(\.isEnabled) private var enabled
        @State private var pointer = false
        @Environment(\.previewHover) private var previewHover
        private var hovering: Bool { pointer || previewHover }
        var body: some View {
            configuration.label
                .rowHighlight(selected: false, hovering: hovering && enabled, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .animation(DS.highlight, value: hovering)
                .pressFeedback(configuration.isPressed, scale: 0.985, fade: 0.85)
                .onHover { pointer = $0 }
        }
    }
}

/// `inlineLink()`: words that act. Under the pointer the words deepen (accent) or come up to
/// ink (faint) and the pointer becomes a hand; pressed, they fade a little.
struct InlineLinkStyle: ButtonStyle {
    var faint = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, faint: faint) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let faint: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var pushed = false
        @State private var pointer = false
        @Environment(\.previewHover) private var previewHover
        private var hovering: Bool { (pointer || previewHover) && enabled }
        var body: some View {
            configuration.label
                .foregroundStyle(faint ? (hovering ? DS.ink : DS.ink3) : DS.accent)
                .brightness(!faint && hovering ? -0.12 : 0)
                .opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.45)
                .contentShape(Rectangle())
                .animation(DS.highlight, value: hovering)
                .onHover { inside in
                    pointer = inside
                    // Pop only the cursor this link pushed.
                    if inside && enabled && !pushed { NSCursor.pointingHand.push(); pushed = true }
                    else if !inside && pushed { NSCursor.pop(); pushed = false }
                }
                .onDisappear { if pushed { NSCursor.pop(); pushed = false } }
        }
    }
}

/// The one filled button: a soft accent capsule with white text.
struct LegacyPrimaryCapsuleStyle: ButtonStyle {
    /// The page's main action (start/stop on the home page) is one size up.
    var large = false
    /// Stretch to the container's width (a form's main action).
    var fill = false
    /// A pull-down (`glassMenu`): a small chevron after the title says it opens a menu.
    var chevron = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, large: large, fill: fill, chevron: chevron) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let large: Bool
        let fill: Bool
        let chevron: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.onHero) private var onHero
        @Environment(\.colorScheme) private var scheme
        @State private var pointer = false
        @Environment(\.previewHover) private var previewHover
        private var hovering: Bool { pointer || previewHover }
        var body: some View {
            HStack(spacing: 5) {
                configuration.label
                if chevron {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.white.opacity(0.85))
                        .accessibilityHidden(true)
                }
            }
                .font(large ? DS.labelStrong : DS.smallStrong)
                .lineLimit(1).fixedSize(horizontal: !fill, vertical: true)
                .foregroundStyle(onHero ? Color.black.opacity(0.85) : .white)
                .padding(.horizontal, large ? 14 : 12).padding(.vertical, 3)
                .frame(maxWidth: fill ? .infinity : nil, minHeight: large ? DS.legacyLargeControlHeight : DS.legacyControlHeight)
                .background {
                    let shape = RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
                    // A lit gradient with a bright top edge; the glow below says "this is the action".
                    // On a vivid hero card the main action is solid white, as on iOS cards.
                    shape.fill(onHero ? AnyShapeStyle(Color.white.opacity(0.94)) : AnyShapeStyle(DS.accentGradient))
                        .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.38), .white.opacity(0.04)],
                                                                   startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
                        .opacity(enabled ? 1 : 0.4)
                        // A tight contact shadow under the lens, not a glow around it; it lengthens a
                        // little under the pointer.
                        .shadow(color: DS.accentSolid.opacity(enabled && !InterfaceTheme.matte(scheme) ? (hovering ? 0.30 : 0.20) : 0), radius: hovering ? 5 : 2.5, y: hovering ? 2.5 : 1.5)
                }
                // The same look under clear Liquid Glass: its rim light and press response.
                .glassSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), interactive: enabled, clear: true)
                .brightness(hovering && enabled ? 0.07 : 0)
                .animation(DS.highlight, value: hovering)
                .onHover { pointer = $0 }
                .pressFeedback(configuration.isPressed, fade: 0.85)
        }
    }
}

/// The secondary button: surface fill, a visible border and full-strength text, so it
/// reads as clickable next to helper text. Disabled is clearly faded (say why in `.help`).
struct LegacySecondaryCapsuleStyle: ButtonStyle {
    var large = false
    /// Toolbar status buttons share this style at the compact control height.
    var compact = false
    /// Stretch to the container's width (dialog actions).
    var fill = false
    /// A pull-down (`glassMenu`): a small chevron after the title says it opens a menu.
    var chevron = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, large: large, compact: compact, fill: fill, chevron: chevron) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let large: Bool
        let compact: Bool
        let fill: Bool
        let chevron: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var pointer = false
        @Environment(\.previewHover) private var previewHover
        private var hovering: Bool { pointer || previewHover }
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
            HStack(spacing: 5) {
                configuration.label
                if chevron {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(DS.ink2)
                        .accessibilityHidden(true)
                }
            }
                .font(large ? DS.labelStrong : DS.smallStrong)
                .lineLimit(1).fixedSize(horizontal: !fill, vertical: true)
                .foregroundStyle(DS.ink)
                .padding(.horizontal, compact ? 10 : large ? 18 : 14).padding(.vertical, compact ? 0 : 4)
                .frame(maxWidth: fill ? .infinity : nil,
                       minHeight: compact ? DS.legacyCompactControlHeight : large ? DS.legacyLargeControlHeight : DS.legacyControlHeight)
                // One shared fill, rim and clear glass for regular and toolbar buttons.
                // Keep the glass and hover shadow behind the label so its colour stays crisp.
                .background {
                    Color.clear.controlSurface(shape, interactive: enabled, lifted: hovering && enabled)
                        .shadow(color: .black.opacity(hovering && enabled ? 0.11 : 0), radius: 6, y: 2)
                }
                .contentShape(shape)
                .animation(DS.highlight, value: hovering)
                .opacity(enabled ? 1 : 0.55)
                .pressFeedback(configuration.isPressed, fade: 0.85)
                .onHover { pointer = $0 }
        }
    }
}

/// Between primary and secondary: an accent-coloured action that is not the one main action
/// (several may share a card, such as "Switch" for each account). Accent text on a soft
/// accent wash with an accent hairline; the wash deepens on hover.
struct LegacyTintedCapsuleStyle: ButtonStyle {
    var compact = true
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, compact: compact) }

    private struct Look: View {
        let configuration: ButtonStyleConfiguration
        let compact: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var pointer = false
        @Environment(\.previewHover) private var previewHover
        private var hovering: Bool { pointer || previewHover }
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
            configuration.label
                .font(DS.smallStrong)
                .lineLimit(1).fixedSize()
                .foregroundStyle(enabled ? DS.accent : DS.ink3)
                .padding(.horizontal, 12)
                .frame(minHeight: compact ? DS.legacyCompactControlHeight : DS.legacyControlHeight)
                // The context's glass control surface with accent words: no blue wash.
                .controlSurface(shape, interactive: enabled, lifted: hovering && enabled)
                .contentShape(shape)
                .pressFeedback(configuration.isPressed, fade: 0.85)
                .animation(DS.highlight, value: hovering)
                .onHover { pointer = $0 }
        }
    }
}

/// The one status chip used everywhere: a dot and a short label in a tinted capsule.
/// Every state carries its colour in the words, a light wash and a faint rim of the same
/// hue (green working, blue proxy or active, violet licence, orange attention, red failure),
/// so it reads at a glance; neutral states stay in secondary ink on a neutral wash (see
/// “Colour hierarchy” in docs/design-language.md).
struct StatusBadge: View {
    let text: String
    var tone: Color = .secondary
    @Environment(\.onHero) private var onHero
    private var neutral: Bool { tone == .secondary }
    var body: some View {
        if onHero {
            // On a coloured card: white text and dot on a white wash.
            HStack(spacing: 5) {
                Circle().fill(Color.white).frame(width: 6, height: 6)
                Text(text).font(DS.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9).frame(height: 22)
            .background(Color.white.opacity(0.2), in: Capsule())
        } else {
            plain
        }
    }

    private var plain: some View {
        HStack(spacing: 5) {
            Circle().fill(neutral ? DS.ink3.opacity(0.7) : tone).frame(width: 6, height: 6)
            Text(text).font(DS.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                .contentTransition(.opacity)
        }
        .foregroundStyle(neutral ? DS.ink2 : tone)
        .padding(.horizontal, 9).frame(height: 22)
        .background(neutral ? Color.clear : tone.opacity(0.10), in: Capsule())
        .overlay(Capsule().strokeBorder(neutral ? DS.hairline : tone.opacity(0.20), lineWidth: neutral ? 0.75 : 0.5))
        .animation(.easeOut(duration: 0.2), value: text)
    }
}

// MARK: Surfaces without fills
//
// No grey wells, no light-blue washes: a group inside a card is set off by a hairline, a tile
// or a highlighted row by Liquid Glass. Colour appears only where it means something (state
// badges, alerts, bars in their hue). See “Surfaces” in docs/design-language.md.
extension View {
    /// A group, code block or chip inside a card: the card's white with a hairline edge.
    func quietPanel<S: InsettableShape>(in shape: S) -> some View {
        overlay(shape.strokeBorder(DS.hairline, lineWidth: 0.75))
    }

    /// An icon tile or small badge-shaped surface: Liquid Glass (a hairline before macOS 26).
    @ViewBuilder
    func glassTile<S: InsettableShape>(in shape: S) -> some View {
        if #available(macOS 26, *) {
            background { Color.clear.glassEffect(.clear, in: shape) }
        } else {
            quietPanel(in: shape)
        }
    }

    /// The hovered or selected row of a list: lifted as a white sheet with a hairline and a
    /// soft shadow (glass on white reads grey); a selected row also gets an accent edge.
    /// Nothing at rest. The row itself never changes identity, so its state survives hovering.
    func rowHighlight<S: InsettableShape>(selected: Bool, hovering: Bool = false, in shape: S) -> some View {
        modifier(RowHighlight(selected: selected, hovering: hovering, shape: shape))
    }
}

extension View {
    /// The surface of every glass control (segmented tracks, pills, round and toolbar buttons,
    /// search fields): its context's fill (`DS.controlFill`, white on a card, near-white on the
    /// page) under Liquid Glass, with the same edge as the secondary buttons.
    func controlSurface<S: InsettableShape>(_ shape: S, interactive: Bool = true, lifted: Bool = false) -> some View {
        modifier(ControlSurface(shape: shape, interactive: interactive, lifted: lifted))
    }
}

private struct ControlSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let lifted: Bool
    @Environment(\.onCard) private var onCard
    @Environment(\.onHero) private var onHero
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            // The system's own Liquid Glass, as Finder's toolbar groups and search field: a
            // capsule (a circle when square) with no fill or stroke of ours, in light and dark.
            // Hover lifts the glass a little, as the system's glass buttons do.
            content.background {
                Color.clear.glassEffect(interactive ? Glass.regular.interactive() : Glass.regular, in: Capsule())
                    .brightness(lifted ? 0.03 : 0)
            }
        } else if onHero {
            // On a vivid hero card: white glass, so a control belongs to the gradient under it.
            content
                .background(Color.white.opacity(lifted ? 0.26 : 0.16), in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75))
        } else {
            plain(content)
        }
    }

    @ViewBuilder private func plain(_ content: Content) -> some View {
        if InterfaceTheme.matte(scheme) {
            // Aurora dark: a matte fill, no rim and no glass, as controls on iOS dark cards.
            // Lifted under the pointer: the stronger well and a faint light edge, which on a dark
            // card is what the eye reads as "raised" (a shadow does not show on near-black).
            // A faint light edge at rest too: on a tinted surface (a notice) the fill alone matched
            // the background and the button read as plain words.
            content.background(lifted ? DS.wellStrong : DS.controlFill(onCard: onCard), in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(lifted ? 0.14 : 0.07), lineWidth: 1))
        } else {
            glassy(content)
        }
    }

    private func glassy(_ content: Content) -> some View {
        // Exactly the secondary button's surface (`SecondaryCapsuleStyle`): the same fill, the
        // same 1 pt edge and the same glass, so every glass control on one background matches.
        content
            .solidSurface(shape, tint: lifted ? DS.controlRaised(onCard: onCard) : DS.controlFill(onCard: onCard), interactive: interactive)
            .overlay(shape.strokeBorder(lifted ? Color.primary.opacity(0.26) : DS.stroke, lineWidth: 1))
            .glassSurface(shape, interactive: interactive, clear: true)
    }
}

/// See `rowHighlight`: the context's control fill (`DS.controlFill`) under a hovered or
/// selected row, the same as the buttons beside it.
/// The one selection and hover look of rows, tiles and list choices. Both fade with
/// `DS.highlight` here, on the highlight's own layers, so every list answers the same way
/// however its rows are built (a plain button, a style, a tap gesture) and nothing else in the
/// row is swept into the animation.
private struct RowHighlight<S: InsettableShape>: ViewModifier {
    let selected: Bool
    let hovering: Bool
    let shape: S
    @Environment(\.onCard) private var onCard
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        let motion = reduceMotion ? nil : DS.highlight
        content.background {
            shape.fill(DS.selectionFill(onCard: onCard))
                .overlay(shape.strokeBorder(DS.hairline, lineWidth: 0.75))
                .opacity(selected || hovering ? 1 : 0)
                .animation(motion, value: selected || hovering)
        }
        .overlay {
            shape.strokeBorder(DS.accent.opacity(0.45), lineWidth: 1)
                .opacity(selected ? 1 : 0)
                .animation(motion, value: selected)
                .allowsHitTesting(false)
        }
    }
}

extension AnyTransition {
    /// In-flow content appearing (a notice, a banner, the settings a choice opens): it fades in
    /// and settles 6 pt into place while the layout around it opens with the change's animation.
    /// One small distance for every size, where `.move(edge: .top)` slid each block its own height.
    static var reveal: AnyTransition {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .opacity : .opacity.combined(with: .offset(y: -6))
    }

    /// A mark or a floating bar appearing over content (a count badge, the undo bar, a ring):
    /// it fades in from 92 %, never popping from nothing.
    static var float: AnyTransition {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.92))
    }
}

extension View {
    /// The one press feedback of every button style: it sinks to `scale` and fades to `fade`
    /// while pressed, on a spring. Only these two animate: a change the press causes (a new
    /// selection, a title) is not swept into the press's spring, so it follows its own rule
    /// (`rowHighlight` fades it) instead of springing in one list and snapping in the next.
    func pressFeedback(_ pressed: Bool, scale: CGFloat = 0.97, fade: Double = 1) -> some View {
        animation(DS.spring) { $0.scaleEffect(pressed ? scale : 1).opacity(pressed ? fade : 1) }
    }
}

/// A round icon button's surface: the accent gradient when prominent, otherwise the context's
/// glass control surface, lifted under the pointer.
private struct RoundIconSurface: ViewModifier {
    let prominent: Bool
    let hovering: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if prominent { content } else { content.controlSurface(Circle(), lifted: hovering) }
    }
}

/// The selected tab or segment of a hand-made strip: the context's selection tone
/// (`DS.selectionFill`) with a faint shadow, as in `GlassSegmented`.
struct SelectionFill<S: Shape>: View {
    let shape: S
    @Environment(\.onCard) private var onCard
    var body: some View {
        shape.fill(DS.selectionFill(onCard: onCard))
            .shadow(color: .black.opacity(0.10), radius: 2, y: 0.5)
    }
}
