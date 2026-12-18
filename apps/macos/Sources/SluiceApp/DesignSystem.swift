import AppKit
import SwiftUI

// Sluice's design system: colour levels, type, surfaces, buttons, alerts and empty states.
// Every view in the app draws from these; nothing else defines colours or surfaces.

/// Shared layout, colour, type and motion tokens for the macOS interface.
/// See docs/design-system.md for the rules that use them.
enum DS {
    static let gutter: CGFloat = 20
    static let gap: CGFloat = 12
    /// Between elements in one line: an icon and its text, fields side by side.
    static let inline: CGFloat = 8
    static let cardPadding: CGFloat = 16
    static let sectionGap: CGFloat = 24
    /// Table row heights, our own measure (the system's content table has one, 24 pt, which
    /// reads too tight). One height for every row of a table, as Finder's list: SwiftUI's `Table`
    /// places a parent row's disclosure triangle at the base height (`defaultMinListRowHeight`)
    /// before it measures the row, so a parent row taller than the base leaves it off centre
    /// (measured). A parent row (subscription, policy group) and the rows under it alike.
    static let tableGroupRowHeight: CGFloat = 36
    static let tableRowHeight: CGFloat = 36
    /// What a table row adds around its cells (SwiftUI's `Table`, measured): a cell this much
    /// shorter than a row height makes the row that high.
    static let tableRowPadding: CGFloat = 8
    /// The narrowest a page gets beside the sidebar and the inspector (`MainView`'s detail column).
    static let pageMinWidth: CGFloat = 480
    /// The main window's widest, with or without the inspector (user 12-17).
    static let windowMaxWidth: CGFloat = 1280
    /// The main window's narrowest: the sidebar, the page's minimum and the inspector, so the
    /// inspector opens without widening the window.
    static let windowMinWidth: CGFloat = sidebarWidth + pageMinWidth + inspectorWidth
    /// The window inspector's width as the split view first gives it (it does not shrink it to
    /// its minimum when the window is narrow, so the window's minimum counts this).
    static let inspectorWidth: CGFloat = 300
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
    /// Every control in the window toolbar: one height, near 13 pt text (docs/design-system.md 6.1).
    static let toolbarControlHeight: CGFloat = 28
    static let legacyCompactControlHeight: CGFloat = 24
    static let legacyLargeControlHeight: CGFloat = 30
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.82)
    /// Hover and selection: a tint fading in or out. Short and without overshoot, so moving
    /// along a list or a row of buttons feels immediate (`rowHighlight`, every button style).
    static let highlight = Animation.easeOut(duration: 0.15)
    /// A figure changing in place (`liveFigure`): its digits roll to the new value.
    static let figureChange = Animation.spring(response: 0.36, dampingFraction: 0.9)

    // MARK: Slate & Sapphire palette
    //
    // Every colour is defined in OKLCH and converted once (lightness, chroma, hue). One cool
    // slate hue (H 258) runs through every neutral, the backgrounds and the inks alike, in even
    // lightness steps, so layers read as one family; sapphire is the single action colour;
    // state colours share one lightness and chroma band per mode, so none shouts. Text colours
    // hold 4.5:1 on every surface they sit on; chart series were checked for colour-blind
    // separation (docs/design-system.md 6).
    //
    //   layer        light      dark       OKLCH L light / dark
    //   page         #ECEFF3    #0E1114    0.950 / 0.175   window background
    //   sheet        #F0F2F5    #131519    0.960 / 0.195   dialogs and popovers
    //   surface      #F6F8FA    #171A1E    0.978 / 0.215   cards and lists
    //   field        #F9FAFC    #1B1E22    0.985 / 0.235   dialog inputs and choices
    //   well         #E8EBEF    #202328    0.938 / 0.255   grouped content inside a card
    //   wellStrong   #DFE3E9    #282C31    0.915 / 0.290   hover, pressed
    //   ink          #1D232C    #E9EBEF    titles, labels, every number
    //   ink2         #5A5F66    #9AA2B3    descriptions, details, units, hints
    //   inkFaint     #8C9096    #6E7480    empty and unavailable
    //   accent       #3464C1    #84ACF5    action, selection, current page, proxied traffic
    //   ok           #1B7A4E    #68C894    a check passed, health
    //   warn         #9C5E07    #EFB05C    needs attention
    //   fail         #BB3F44    #F08687    failure, blocked
    //   info         #526C85    #A1BBD3    information, distinct from the accent
    //   teal / violet / magenta            categories: direct, identity, requests
    //
    // State colours colour text and dots, and fill a surface only for a real alert.

    /// Sluice's sapphire, the released 2.1.8's (design-system.md 6.4, 2026-12-09): the theme blue
    /// whatever accent the system has, applied to every window with `.tint(DS.accent)`.
    static let accent = tone(light: 0x3464C1, dark: 0x7DA2FF)
    /// Category hue: the system purple.
    static let violet = Color(nsColor: .systemPurple)
    /// Filled primary controls: the theme blue, flat.
    static let accentGradient = LinearGradient(colors: [accent, accent], startPoint: .top, endPoint: .bottom)
    /// The theme blue as a fill under white text (2.1.8's): deeper in dark mode, where the text
    /// blue is too light to carry white.
    static let accentSolid = tone(light: 0x3262BF, dark: 0x4A72DE)
    /// A colour with its own light and dark tone (sRGB hex).
    private static func tone(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let v = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    /// Text inks, the released 2.1.8's (design-system.md 6.2): opaque and deep, so secondary text
    /// stays readable on every surface (the system's translucent label colours read too faint).
    /// Primary text: titles, names and every important word.
    // Neutral greys, as the Claude settings measure (#181818 / #646464 at the glyphs' darkest pixels, user 12-17): the blue-tinted
    // inks before (#1D232C / #5A5F66) read colder and harder beside the white cards.
    static let ink = tone(light: 0x1A1A1A, dark: 0xE8E8E8)
    /// The second ink, the only other one for text that works (user 12-17, after Claude Duet,
    /// which measures two: #262626 and #6B6B6B): descriptions, details under a name, other
    /// columns, units, read-only values, hints. Still above 4.5:1. The 2.1.8 ink between this
    /// and the title's (#454A52) is gone: with three near-black inks every line read alike.
    static let ink2 = tone(light: 0x646464, dark: 0x9E9E9E)
    /// Empty and unavailable: a "—" with nothing behind it, a step not reached, a switch that is
    /// off (Duet's disabled rows measure #939393). Never for words that must be read.
    static let inkFaint = tone(light: 0x9B9B9B, dark: 0x6E6E6E)
    /// Border of secondary buttons and fields: visible enough to read as clickable.
    static let stroke = Color.primary.opacity(0.14)

    /// Verdict colours: the released 2.1.8's green, amber and red (design-system.md 6.4); views take
    /// them through `Verdict.color`.
    static let ok = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 91 / 255, green: 212 / 255, blue: 160 / 255, alpha: 1) : NSColor(srgbRed: 27 / 255, green: 122 / 255, blue: 78 / 255, alpha: 1) })
    /// Attention: amber.
    static let warn = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 241 / 255, green: 184 / 255, blue: 102 / 255, alpha: 1) : NSColor(srgbRed: 156 / 255, green: 94 / 255, blue: 7 / 255, alpha: 1) })
    /// Attention as a fill: a brighter amber.
    static let warnFill = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 241 / 255, green: 184 / 255, blue: 102 / 255, alpha: 1) : NSColor(srgbRed: 208 / 255, green: 138 / 255, blue: 30 / 255, alpha: 1) })
    /// Problem: red.
    static let fail = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(srgbRed: 240 / 255, green: 128 / 255, blue: 128 / 255, alpha: 1) : NSColor(srgbRed: 187 / 255, green: 63 / 255, blue: 68 / 255, alpha: 1) })
    /// The unfilled part of every quota bar and ring (account quotas, subscription traffic) and
    /// of the token usage share bars (source, model, account):
    /// one light grey, whatever colour the fill is, so the remainder reads as neutral track.
    static let quotaTrack = Color.primary.opacity(0.08)

    /// The quota scale, by the share left (0–1): the accent blue from 20% (the one line
    /// `SubscriptionHealth.lowRemaining`, user 2026-12-13), below it the released 2.1.8's muted red
    /// (the verdict red, #BB3F44 / #F08687), darkening slightly as the quota runs out; the system
    /// red read too loud on a bar (user, 2026-12-09). The health word warns from the same line.
    static func quotaTint(remaining: Double) -> Color {
        let share = min(1, max(0, remaining))
        guard SubscriptionHealth.isLow(remaining: share) else { return accent }
        let brightness = 0.94 + 0.06 * share / SubscriptionHealth.lowRemaining
        func shade(_ component: CGFloat) -> CGFloat {
            let linear = component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
            let dimmed = linear * brightness
            return dimmed <= 0.0031308 ? 12.92 * dimmed : 1.055 * pow(dimmed, 1 / 2.4) - 0.055
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            let v: UInt32 = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0xF08687 : 0xBB3F44
            return NSColor(srgbRed: shade(CGFloat((v >> 16) & 0xFF) / 255), green: shade(CGFloat((v >> 8) & 0xFF) / 255),
                           blue: shade(CGFloat(v & 0xFF) / 255), alpha: 1)
        })
    }

    /// Category hue: the system teal.
    static let teal = Color(nsColor: .systemTeal)
    /// Category hue: the system pink.
    static let magenta = Color(nsColor: .systemPink)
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

    /// Chart series in a fixed order: system colours (design-system.md 6.4).
    static let series: [Color] = [accent, Color(nsColor: .systemTeal), Color(nsColor: .systemPurple), Color(nsColor: .systemPink)]
    /// Traffic is one thing in two directions: download in sapphire, upload in a lighter
    /// sapphire (labelled with its figure, so it may sit under 3:1).
    static let trafficDown = series[0]
    /// Upload beside download: the accent, lighter.
    static let trafficUp = accent.opacity(0.5)
    /// Chart marks that are not chosen: a neutral grey, so the chosen one in the accent is the only
    /// colour. No colour is ever faded into a second one (user 12-18: a red faded to pink, a blue
    /// faded to pale blue, both rejected).
    static let chartRest = Color.primary.opacity(0.16)
    /// A bar's or ring's empty track: neutral grey, the same under every fill colour (user 12-18).
    static let barTrack = quotaTrack

    static let off = ink2
    /// A quiet inset fill: the system's.
    static let well = Color(nsColor: .quaternarySystemFill)
    /// A stronger inset fill (hover, pressed): the system's.
    static let wellStrong = Color(nsColor: .tertiarySystemFill)
    /// A control's resting fill: the system's.
    static let control = Color(nsColor: .quaternarySystemFill)
    /// A control under the pointer: the system's.
    static let controlLift = Color(nsColor: .tertiarySystemFill)
    /// A raised control on the page: the system's.
    static let controlRaisedOnPage = Color(nsColor: .tertiarySystemFill)
    /// The context's raised tone, for hover: white on a card, a gentle step on the page.
    static func controlRaised(onCard: Bool) -> Color { onCard ? controlLift : controlRaisedOnPage }
    /// A selection on the page: the system's.
    static let selectionOnPage = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    /// A selection on a card: the system's.
    static let selectionOnCard = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    static func selectionFill(onCard: Bool) -> Color { onCard ? selectionOnCard : selectionOnPage }
    /// A control on a card: the system's.
    static let controlOnCard = Color(nsColor: .quaternarySystemFill)
    /// The context's fill for a glass button or a selection.
    static func controlFill(onCard: Bool) -> Color { onCard ? controlOnCard : control }
    /// A text field's background: the system's.
    static let field = Color(nsColor: .textBackgroundColor)
    /// A text field's edge: the system separator.
    static let fieldStroke = Color(nsColor: .separatorColor)
    /// A text field's edge under the pointer: the system separator.
    static let fieldHoverStroke = Color(nsColor: .separatorColor)
    static let fieldHighlight = Color.white.opacity(0.12)
    /// Accent backgrounds: a wash behind guidance and selection, a fill behind icons and chips.
    static let accentWash = accent.opacity(0.07)
    /// Icons beside titles and options are bare symbols, no tile: the IP card's globe sets the
    /// size (`iconGlyph`, 15 pt semibold). At rest they take the second ink; on, active or
    /// selected the accent (or their state colour).
    static let iconRest = ink2
    static let iconGlyph = Font.body.weight(.semibold)

    /// The window's background: the system's (design-system.md 6.3).
    static let page = Color(nsColor: .windowBackgroundColor)
    static let pageDeep = page
    /// A settings-style page (`WideForm`, user 12-17 after Claude Duet's settings): a light grey
    /// page so the groups stand out as white cards; in dark mode the page is the window's dark
    /// and the cards one step lighter, as in System Settings.
    static let formPage = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 0.11, alpha: 1) : NSColor(white: 0xF7 / 255.0, alpha: 1)
    })
    /// A text field on a form card: white on the white card (its edge marks it); one step above
    /// the card in dark mode, never the near-black text background.
    static let formField = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 0.235, alpha: 1) : .white
    })
    /// A group's card on `formPage`: white, with the hairline edge.
    static let formCard = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 0.185, alpha: 1) : .white
    })
    static let surface = Color(nsColor: .controlBackgroundColor)
    /// A layer floating over the page (the command palette): one step brighter than a card,
    /// so it separates by tone, not by blur, and small text keeps its contrast on scaled displays.
    static let floating = Color(nsColor: .windowBackgroundColor)
    /// Every other row of a long table: a shade under the card, never a stripe of colour.
    static let zebra = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.025) : NSColor.black.withAlphaComponent(0.028)
    })
    /// Sheets: the settings pages' light grey (`formPage`), their fields and panels white on it
    /// (`FormCardField`, `onFormCard`), as every form in the app (user 12-18: “有的弹窗还是白色
    /// 背景 灰色框”; a white sheet with the system's grey-edged fields read as another app).
    static let sheet = formPage
    /// Margin of sheet content, header and footer alike.
    static let sheetInset: CGFloat = 20
    /// The card edge: a hairline, darker on light, lighter on dark.
    static let hairline = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.06) : NSColor.black.withAlphaComponent(0.06)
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

    /// Type: macOS text styles only (Apple HIG → Typography; docs/design-system.md 6.6).
    /// Roles map to `Font.TextStyle`; the old names below are aliases until every call site
    /// uses a role name. No view writes a point size.
    static let display = Font.title2.weight(.semibold)          // 17: the one headline reading per screen
    static let toolbarTitle = Font.title3.weight(.semibold)     // 15: page, sheet and window titles
    static let heading = Font.headline                          // 13 bold: section titles
    static let body = Font.body                                 // 13: tables, lists, buttons, forms
    static let bodyStrong = Font.body.weight(.medium)           // 13 medium: selection, named objects
    static let callout = Font.callout                           // 12: a second line under a name
    static let groupTitle = Font.title3.weight(.semibold)       // 15 semibold: a group's own row in a table
    static let footnote = Font.subheadline                      // 11: headers, status lines, notes, counts
    static let code = Font.system(.callout, design: .monospaced)                          // 12
    static let codeStrong = Font.system(.callout, design: .monospaced).weight(.medium)    // 12 medium
    static let codeSmall = Font.system(.subheadline, design: .monospaced).weight(.medium) // 11 medium

    // Exceptions (6.6): the sidebar the user kept, the command palette, fixed-size badges.
    static let navigation = Font.system(size: 14, weight: .medium)
    static let navigationSelected = Font.system(size: 14, weight: .semibold)
    static let searchField = Font.title3
    static let micro = Font.system(size: 10, weight: .semibold)
    static let regionCode = Font.system(size: 10, weight: .bold, design: .rounded)

    // Derived from the roles: a medium footnote, and numbers read at a glance (digits even).
    static let captionStrong = Font.subheadline.weight(.medium)
    static let figureSmall = Font.body.weight(.semibold).monospacedDigit()
    static let figure = display.monospacedDigit()
    /// A page's lead figure (Token 用量's total): digits at `display`'s visual size. Latin digits
    /// stand about 0.7 em tall and Chinese 0.88 em, so a total at 17 pt read a size smaller than
    /// the activity page's 17 pt title beside it (user 12-18: “大小也不统一”); 22 pt matches it.
    static let leadFigure = Font.title.weight(.semibold).monospacedDigit()
    /// The activity page's lead sentence and section titles (Claude's usage page: 15 medium).
    static let usageLead = Font.title3.weight(.medium)
    /// The usage rows' bar track: the reference's pale blue-grey, a step lighter in dark mode.
    static let usageTrack = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.1) : NSColor(srgbRed: 0.91, green: 0.93, blue: 0.965, alpha: 1)
    })
    /// The activity page's surface: white as the reference's, the card colour in dark mode.

    /// AppKit text drawn beside SwiftUI body text (the help panel): the body style's size.
    static var smallPointSize: CGFloat { NSFont.preferredFont(forTextStyle: .body).pointSize }
    /// AppKit's side of the type scale (6.6): a system text style at the size the system gives it
    /// (on macOS body is 13 pt), with a weight, or with digits of one width for times and counts.
    static func appKitFont(_ style: NSFont.TextStyle, weight: NSFont.Weight = .regular, monospacedDigits: Bool = false) -> NSFont {
        let size = NSFont.preferredFont(forTextStyle: style).pointSize
        return monospacedDigits ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
    }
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
                    if highlighted { shape.strokeBorder(DS.fieldHoverStroke, lineWidth: 1) }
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
                    shape.strokeBorder(DS.fieldHoverStroke, lineWidth: 1)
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
            .background { shape.fill(DS.surface) }
            .clipShape(shape)
            .overlay(shape.strokeBorder(DS.hairline, lineWidth: 0.75))
    }
}

/// The state icon on a soft round wash of its colour.
struct AlertBadge: View {
    let tone: Color
    let icon: String
    var body: some View {
        Image(systemName: icon).font(DS.iconGlyph).foregroundStyle(tone)
            .frame(width: 28, height: 28)
            .background(DS.quotaTrack, in: Circle())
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
                Text(title).font(DS.bodyStrong).foregroundStyle(DS.ink)
                Text(detail).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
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
    /// The core's words masked as everywhere (`PrivacyDisplay.redact`): they name servers and exits.
    @PrivacySetting private var privacy
    var body: some View {
        let error = NoticeCatalog.explain(privacy.redact(raw))
        VStack(alignment: .leading, spacing: 6) {
            Label(error.title, systemImage: "exclamationmark.triangle.fill")
                .font(DS.bodyStrong).foregroundStyle(Verdict.problem.color)
                .fixedSize(horizontal: false, vertical: true)
            if let hint = error.reason {
                Text(hint).font(DS.body).foregroundStyle(DS.ink2).padding(.leading, 18)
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
                        .buttonStyle(RoundIconStyle()).actionHelp("拷贝示例", detail: "将示例内容拷贝到剪贴板")
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .quietPanel(in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if let detail = error.raw, detail != error.title {
                DisclosureGroup("详细信息", isExpanded: $open) {
                    Text(detail).font(DS.codeStrong).foregroundStyle(DS.ink2)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(DS.footnote).foregroundStyle(DS.ink2).padding(.leading, 18)
            }
        }
    }
}

/// The one empty-state component: an illustration, what is missing and why, one primary
/// action (and at most one secondary). Used by every empty pane and list.
/// An empty, loading-free state: the system's own (`ContentUnavailableView`), its symbol, title,
/// what to do, and at most two plain buttons (an empty state never carries a solid accent, 6.4).
struct EmptyState: View {
    let icon: String
    let title: String
    var detail: String = ""
    /// Optional next step, e.g. enabling the system proxy.
    var action: (String, () -> Void)?
    var secondary: (String, () -> Void)?
    var body: some View {
        ContentUnavailableView {
            // Each text its own ink (design-system.md 6.2): left to the system, the title drew grey
            // on a table and the inspector's root ink turned the description black.
            Label { Text(title).foregroundStyle(DS.ink) } icon: { Image(systemName: icon).foregroundStyle(DS.ink2) }
        } description: {
            if !detail.isEmpty { Text(detail).foregroundStyle(DS.ink2) }
        } actions: {
            if let action { Button(action.0, action: action.1) }
            if let secondary { Button(secondary.0, action: secondary.1) }
        }
        // The theme's washed button, as everywhere in content: the system drew its grey bezel
        // here on table pages, which set no button style (review 12-18).
        .buttonStyle(ThemeButtonStyle())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}


/// A short state word. The owner may supply an exception's colour; no coloured dot,
/// capsule or wash turns a normal count or setting into a verdict.
struct StatusBadge: View {
    let text: String
    var tone: Color = DS.ink2
    @Environment(\.onHero) private var onHero
    var body: some View {
        Text(text)
            .font(DS.footnote.weight(.medium))
            .foregroundStyle(onHero ? Color.white : tone)
            .lineLimit(1).truncationMode(.middle)
            .contentTransition(.opacity)
            .animation(.easeOut(duration: 0.2), value: text)
    }
}

// MARK: Surfaces without fills
//
// No grey wells, no light-blue washes: a group inside a card is set off by a hairline, a tile
// or a highlighted row by Liquid Glass. Colour appears only where it means something (state
// badges, alerts, bars in their hue). See docs/design-system.md 6.
extension View {
    /// A group, code block or chip inside a card: the card's white with a hairline edge.
    func quietPanel<S: InsettableShape>(in shape: S) -> some View {
        overlay(shape.strokeBorder(DS.hairline, lineWidth: 0.75))
    }

    /// The hovered or selected row of a list: lifted as a white sheet with a hairline and a
    /// soft shadow (glass on white reads grey); a selected row also gets an accent edge.
    /// Nothing at rest. The row itself never changes identity, so its state survives hovering.
    func rowHighlight<S: InsettableShape>(selected: Bool, hovering: Bool = false, in shape: S) -> some View {
        modifier(RowHighlight(selected: selected, hovering: hovering, shape: shape))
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
    @Environment(\.appearsActive) private var appearsActive
    func body(content: Content) -> some View {
        let motion = reduceMotion ? nil : DS.highlight
        content.background {
            shape.fill(DS.selectionFill(onCard: onCard))
                .overlay(shape.strokeBorder(DS.hairline, lineWidth: 0.75))
                .opacity(selected || hovering ? 1 : 0)
                .animation(motion, value: selected || hovering)
        }
        .overlay {
            // The system's selection colour, as a table's selected row (design-system.md 3.1).
            shape.strokeBorder(SystemMark.selection(activeWindow: appearsActive).opacity(0.45), lineWidth: 1)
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


/// A table's alternating rows, only for a long list: under a few rows they filled the rest of the
/// page with empty stripes that read as a list still loading (user 12-18). A long list is where
/// they help the eye along a row, and there the rows cover the page.
enum TableStripes {
    static let from = 12
    static func shown(_ rows: Int) -> AlternatingRowBackgroundBehavior { rows >= from ? .enabled : .disabled }
}
