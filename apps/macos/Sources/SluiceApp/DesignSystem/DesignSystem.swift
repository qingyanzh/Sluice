import AppKit
import SwiftUI
import SluiceMenuKit
import SluicePalette

// Sluice's design system: colour levels, type, surfaces, buttons, alerts and empty states.
// Every view in the app draws from these; nothing else defines colours or surfaces.

/// Shared layout, colour, type and motion tokens for the macOS interface.
enum DS {
    static let gutter: CGFloat = 20
    static let gap: CGFloat = 12
    /// Between elements in one line: an icon and its text, fields side by side.
    static let inline: CGFloat = 8
    static let cardPadding: CGFloat = 16
    /// Table row heights, our own measure (the system's content table has one, 24 pt, which
    /// reads too tight). One height for every row of a table, as Finder's list: SwiftUI's `Table`
    /// places a parent row's disclosure triangle at the base height (`defaultMinListRowHeight`)
    /// before it measures the row, so a parent row taller than the base leaves it off centre
    /// (measured). A parent row (subscription, policy group) and the rows under it alike.
    static let tableGroupRowHeight: CGFloat = 36
    static let tableRowHeight: CGFloat = 36
    /// The native tables on a card (the nodes page): a node's row, and its source's above it.
    static let cardRowHeight: CGFloat = 32
    static let cardGroupHeight: CGFloat = 40
    /// The panel's live lists hold thousands of rows and are read by the screenful: closer rows.
    static let panelRowHeight: CGFloat = 26
    /// How far a row's stripe, hover and selection stay from the card's edge.
    static let cardRowInset: CGFloat = 8
    /// A page's margin beside its cards. The same with and without an inspector: with two, the
    /// title jumped sideways from page to page.
    static let pageMargin: CGFloat = 20
    /// What a table row adds around its cells (SwiftUI's `Table`, measured): a cell this much
    /// shorter than a row height makes the row that high.
    static let tableRowPadding: CGFloat = 8
    /// The narrowest a page gets beside the sidebar and the inspector (`MainView`'s detail column).
    /// It makes the window no narrower than 1120, so names keep their tags and readings beside an
    /// open inspector.
    static let pageMinWidth: CGFloat = 568
    /// What the page's column asks of the split view. macOS 26 adds an open inspector to it twice,
    /// once for the page and once for the window: the columns came out 348 pt wider than the window
    /// and, centred in it, put the sidebar past its left edge (seen in a real window on GitHub's
    /// macOS 26 runner). There the window's own minimum (`windowMinWidth`) alone keeps the
    /// page its room.
    static var pageColumnMinWidth: CGFloat {
        if #available(macOS 27, *) { pageMinWidth } else { 0 }
    }
    /// The widest column of a form page. The window has no widest (it was 1280 from
    ///), so tables use a large screen; a form's rows would part from their controls.
    static let formMaxWidth: CGFloat = 1068
    /// The main window's narrowest: the sidebar, the page's minimum and the inspector, so the
    /// inspector opens without widening the window.
    static let windowMinWidth: CGFloat = sidebarWidth + pageMinWidth + inspectorWidth
    /// The window inspector's width as the split view first gives it (it does not shrink it to
    /// its minimum when the window is narrow, so the window's minimum counts this). 340: at 300 a
    /// reading and its value ("成功率 96% · 建立耗时 275 ms", a carrier's name) broke onto two
    /// right-aligned lines beside their label.
    static let inspectorWidth: CGFloat = 340
    /// The panel's inspector: the request tables need their room at the panel's narrowest, and a
    /// request's detail reads in label-over-value rows that fit 300.
    static let panelInspectorWidth: CGFloat = 300
    static let sidebarWidth: CGFloat = 212
    /// A search field in a window's toolbar (the panel's).
    static let toolbarSearchWidth: CGFloat = 170
    static let navigationRowHeight: CGFloat = 32
    static let radius: CGFloat = 12
    static let smallRadius: CGFloat = 9
    /// Buttons, fields and segmented controls: macOS-style rounded rectangles.
    static let controlRadius: CGFloat = 7
    /// Tags, chips, key caps and small selection pills inside rows.
    static let tagRadius: CGFloat = 5
    static let largeControlHeight: CGFloat = 28
    /// Every control in the window toolbar: one height, near 13 pt text.
    static let toolbarControlHeight: CGFloat = 28
    static let spring = Animation.spring(response: 0.32, dampingFraction: 0.82)
    /// Hover and selection: a tint fading in or out. Short and without overshoot, so moving
    /// along a list or a row of buttons feels immediate (`rowHighlight`, every button style).
    static let highlight = Animation.easeOut(duration: 0.15)
    /// The same two in AppKit's terms, in seconds: a tint fading, and rows or a view moving.
    @MainActor static var fadeTime: TimeInterval { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15 }
    @MainActor static var moveTime: TimeInterval { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.3 }
    /// The animation, or none with Reduce Motion (System Settings › Accessibility › Display).
    @MainActor static func motion(_ animation: Animation) -> Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : animation
    }

    // MARK: Colours
    //
    // Two inks for words and a third for what is empty or unavailable; one theme blue; green, orange
    // and red for how something is doing (`StatusPalette`); neutral greys for every ground. The
    // values are written once, at the tokens below.

    /// Sluice's sapphire, the released 2.1.8's: the theme blue
    /// whatever accent the system has, applied to every window with `.tint(DS.accent)`.
    static let accent = Color(nsColor: StatusPalette.accent.color)
    /// The theme blue as a fill under white text (2.1.8's): deeper in dark mode, where the text
    /// blue is too light to carry white.
    static let accentSolid = tone(light: 0x3262BF, dark: 0x4A72DE)
    /// Whether macOS's Increase Contrast is on for `appearance` (System Settings › Accessibility ›
    /// Display). The system then reports the high-contrast variant of the appearance, and every
    /// dynamic colour is resolved again, so turning it on or off applies at once.
    static func increasedContrast(_ appearance: NSAppearance) -> Bool {
        let variants: [NSAppearance.Name] = [.accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]
        return appearance.bestMatch(from: variants + [.aqua, .darkAqua]).map { variants.contains($0) } ?? false
    }
    /// A colour with its own light and dark tone (sRGB hex), and optionally stronger tones for
    /// Increase Contrast: the custom inks and edges do not follow that setting by themselves, as
    /// the system's colours do.
    private static func tone(light: UInt32, dark: UInt32, contrast: (light: UInt32, dark: UInt32)? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let strong = DS.increasedContrast(appearance) ? contrast : nil
            let v = isDark ? (strong?.dark ?? dark) : (strong?.light ?? light)
            return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    /// Text inks, the released 2.1.8's: opaque and deep, so secondary text
    /// stays readable on every surface (the system's translucent label colours read too faint).
    /// Primary text: titles, names and every important word.
    // Neutral greys, as the Claude settings measure (#181818 / #646464 at the glyphs' darkest pixels): the blue-tinted
    // inks before (#1D232C / #5A5F66) read colder and harder beside the white cards.
    static let ink = tone(light: 0x1A1A1A, dark: 0xE8E8E8, contrast: (0x000000, 0xFFFFFF))
    /// The second ink, the only other one for text that works (after Claude Duet,
    /// which measures two: #262626 and #6B6B6B): descriptions, details under a name, other
    /// columns, units, read-only values, hints. Still above 4.5:1. The 2.1.8 ink between this
    /// and the title's (#454A52) is gone: with three near-black inks every line read alike.
    static let ink2 = tone(light: 0x646464, dark: 0xAAAAAA, contrast: (0x404040, 0xC8C8C8))
    /// `ink2` on a selected row's wash, where it would fall under 4.5:1 in dark.
    static let ink2Chosen = tone(light: 0x505058, dark: 0xC8CAD2, contrast: (0x303030, 0xE0E0E0))
    /// Empty and unavailable: a "—" with nothing behind it, a step not reached, a switch that is
    /// off (Duet's disabled rows measure #939393). Never for words that must be read.
    static let inkFaint = tone(light: 0x9B9B9B, dark: 0x6E6E6E, contrast: (0x6E6E6E, 0x9E9E9E))
    /// Border of secondary buttons and fields: visible enough to read as clickable.
    static let stroke = Color.primary.opacity(0.14)

    /// How something is doing, in words and in fills (`StatusPalette`). Views take them through
    /// `Verdict.color` and `.fill`; a latency is judged in the same colours.
    static let ok = Color(nsColor: StatusPalette.okText.color)
    static let okFill = Color(nsColor: StatusPalette.okFill.color)
    static let warn = Color(nsColor: StatusPalette.warnText.color)
    static let warnFill = Color(nsColor: StatusPalette.warnFill.color)
    static let fail = Color(nsColor: StatusPalette.failText.color)
    static let failFill = Color(nsColor: StatusPalette.failFill.color)
    /// The unfilled part of every quota bar and ring (account quotas, subscription traffic) and
    /// of the token usage share bars (source, model, account):
    /// one light grey, whatever colour the fill is, so the remainder reads as neutral track.
    static let quotaTrack = Color.primary.opacity(0.08)

    /// The quota scale, by the share left (0–1): the accent blue from 20% (the one line
    /// `SubscriptionHealth.lowRemaining`), below it the released 2.1.8's muted red
    /// (the verdict red), darkening slightly as the quota runs out; the system
    /// red read too loud on a bar. The health word warns from the same line.
    static func quotaTint(remaining: Double) -> Color {
        let share = min(1, max(0, remaining))
        guard SubscriptionHealth.isLow(remaining: share) else { return accent }
        let brightness = 0.94 + 0.06 * share / SubscriptionHealth.lowRemaining
        func shade(_ component: CGFloat) -> CGFloat {
            let linear = component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
            let dimmed = linear * brightness
            return dimmed <= 0.0031308 ? 12.92 * dimmed : 1.055 * pow(dimmed, 1 / 2.4) - 0.055
        }
        // The verdict red (the card's ring), a little deeper as the quota runs out.
        return Color(nsColor: NSColor(name: nil) { appearance in
            let tone = StatusPalette.failFill
            let v = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? tone.dark : tone.light
            func c(_ shift: UInt32) -> CGFloat { shade(CGFloat((v >> shift) & 0xFF) / 255) }
            return NSColor(srgbRed: c(16), green: c(8), blue: c(0), alpha: 1)
        })
    }

    /// Chart series in a fixed order: system colours.
    static let series: [Color] = [accent, Color(nsColor: .systemTeal), Color(nsColor: .systemPurple), Color(nsColor: .systemPink)]
    /// Chart marks that are not chosen: a neutral grey, so the chosen one in the accent is the only
    /// colour. A colour is not faded into a second one (a red faded to pink, a blue
    /// faded to pale blue, both rejected), but for `chartUnchosen`.
    static let chartRest = Color.primary.opacity(0.16)
    /// The bars beside the chosen one where every bar can be chosen (Token 用量): the accent at 35%
    /// over the card. Mixed here rather than drawn translucent, so grid lines never show through.
    static let chartUnchosen = tone(light: 0xB8C9E9, dark: 0x495574)
    /// A bar's or ring's empty track: neutral grey, the same under every fill colour.
    static let barTrack = quotaTrack

    static let off = ink2
    /// A stronger inset fill (hover, pressed): the system's.
    static let wellStrong = Color(nsColor: .tertiarySystemFill)
    /// A control's resting fill: the system's.
    static let control = Color(nsColor: .quaternarySystemFill)
    /// A push button's resting and pressed fill: the system's second and first fills (8% and 10%
    /// of black or white). The two under them (3% and 5%) left a button on a white card reading
    /// as bare words.
    static let button = Color(nsColor: .secondarySystemFill)
    static let buttonPressed = Color(nsColor: .systemFill)
    /// A selection on the page: the system's.
    static let selectionOnPage = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    /// A selection on a card: the system's.
    static let selectionOnCard = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    static func selectionFill(onCard: Bool) -> Color { onCard ? selectionOnCard : selectionOnPage }
    /// A text field's background: the system's.
    static let field = Color(nsColor: .textBackgroundColor)
    /// A text field's edge: the system separator.
    static let fieldStroke = Color(nsColor: .separatorColor)
    /// A text field's edge under the pointer: the system separator.
    static let fieldHoverStroke = Color(nsColor: .separatorColor)
    /// Icons beside titles and options are bare symbols, no tile: the IP card's globe sets the
    /// size (`iconGlyph`, 15 pt semibold). At rest they take the second ink; on, active or
    /// selected the accent (or their state colour).
    static let iconRest = ink2
    static let iconGlyph = Font.body.weight(.semibold)

    /// The window's background: the system's.
    static let page = Color(nsColor: .windowBackgroundColor)
    /// A settings-style page (`WideForm`): a light grey
    /// page so the groups stand out as white cards; in dark mode the page is the window's dark
    /// and the cards one step lighter, as in System Settings.
    static let formPage = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 0.11, alpha: 1)
            : NSColor(srgbRed: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF4 / 255, alpha: 1)
    })
    /// A text field on a form card: white on the white card (its edge marks it); one step above
    /// the card in dark mode, never the near-black text background.
    static let formField = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 0.235, alpha: 1) : .white
    })
    /// A group's card on `formPage`: white; in dark mode a sheet of light over the page, so the
    /// card has the page's own tint (a grey of its own beside the blue-tinted sidebar read as
    /// another app's window).
    static let formCard = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.055) : .white
    })
    /// The light along a dark card's top edge; light mode sets cards off by their shadow instead.
    static let cardShine = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.10) : .clear
    })
    /// Words on an ink-filled label (a chart's reading under the pointer).
    static let onInk = tone(light: 0xFFFFFF, dark: 0x1E1E20)
    static let surface = Color(nsColor: .controlBackgroundColor)
    /// A layer floating over the page (the command palette): one step brighter than a card,
    /// so it separates by tone, not by blur, and small text keeps its contrast on scaled displays.
    static let floating = Color(nsColor: .windowBackgroundColor)
    /// Sheets: the settings pages' light grey (`formPage`), their fields and panels white on it
    /// (`FormCardField`, `onFormCard`), as every form in the app (“有的弹窗还是白色
    /// 背景 灰色框”; a white sheet with the system's grey-edged fields read as another app).
    static let sheet = formPage
    /// Margin of sheet content, header and footer alike.
    static let sheetInset: CGFloat = 20
    /// The card edge: a hairline, darker on light, lighter on dark. With Increase Contrast it is
    /// a clear line, so cards stay apart from the page (at 6% they all but vanish).
    static let hairline = Color(nsColor: NSColor(name: nil) { a in
        let alpha: CGFloat = DS.increasedContrast(a) ? 0.35 : 0.075
        return a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(alpha) : NSColor.black.withAlphaComponent(alpha)
    })
    // MARK: Rows of a table
    /// Between a table's titles and its first row, so a selected first row does not touch the line.
    static let tableLead: CGFloat = 4
    static let tableFooter: CGFloat = 28
    /// The system sets a borderless menu's title in by this much (measured on macOS 27.2).
    static let borderlessMenuInset: CGFloat = 3
    /// A table's ground and every second row: the system's own pair, as Finder's list. In dark the
    /// ground is deeper than the page's, so the inspector beside it stands forward.
    static let tableGround = Color(nsColor: .alternatingContentBackgroundColors[0])
    static let rowStripe = Color(nsColor: .alternatingContentBackgroundColors[1])
    static let rowHover = Color(nsColor: rowTone(light: 0.075, dark: 0.09))
    /// The selected row: a wash of the theme blue, so the row's own colours (a flag, a failure)
    /// stay readable; grey while the window is not in front, as the system's.
    static let rowSelected = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(srgbRed: 0x7D / 255, green: 0xA2 / 255, blue: 1, alpha: 0.27)
            : NSColor(srgbRed: 0x34 / 255, green: 0x64 / 255, blue: 0xC1 / 255, alpha: 0.17)
    })
    static let rowSelectedIdle = Color(nsColor: rowTone(light: 0.085, dark: 0.10))
    private static func rowTone(light: CGFloat, dark: CGFloat) -> NSColor {
        NSColor(name: nil) { a in
            a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: dark) : NSColor(white: 0, alpha: light)
        }
    }

    /// A chart's or bar's ordinary mark: neutral, readable on a card and on a selected row.
    static let mark = tone(light: 0xB4B4BA, dark: 0x74747C)

    /// The selected sidebar row: the card colour on the page.
    static let selection = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua]) == .darkAqua ? NSColor.white.withAlphaComponent(0.09) : NSColor(srgbRed: 0xF6 / 255, green: 0xF8 / 255, blue: 0xFA / 255, alpha: 1)
    })

    /// Type: macOS text styles only (Apple HIG → Typography).
    /// Roles map to `Font.TextStyle`; the old names below are aliases until every call site
    /// uses a role name. No view writes a point size.
    static let display = Font.title2.weight(.semibold)          // 17: the one headline reading per screen
    static let toolbarTitle = Font.title3.weight(.semibold)     // 15: sheet and window titles, a table's groups
    static let heading = Font.headline                          // 13 bold: section titles
    static let body = Font.body                                 // 13: tables, lists, buttons, forms
    static let bodyStrong = Font.body.weight(.medium)           // 13 medium: selection, named objects
    static let callout = Font.callout                           // 12: a second line under a name
    static let groupTitle = Font.title3.weight(.semibold)       // 15 semibold: a group's own row in a table
    /// 12: at 11 the descriptions under every title were the first thing hard to read.
    static let footnote = Font.callout                          // 12: descriptions, status lines, notes, counts
    static let code = Font.system(.callout, design: .monospaced)                          // 12
    static let codeStrong = Font.system(.callout, design: .monospaced).weight(.medium)    // 12 medium
    static let codeSmall = Font.system(.callout, design: .monospaced).weight(.medium)     // 12 medium

    // Exceptions: the sidebar the user kept, the command palette, fixed-size badges.
    static let navigation = Font.system(size: 14, weight: .medium)
    static let searchField = Font.title3
    static let regionCode = Font.system(size: 10, weight: .bold, design: .rounded)

    // Derived from the roles: a medium footnote, and numbers read at a glance (digits even).
    static let captionStrong = Font.callout.weight(.medium)
    static let figure = display.monospacedDigit()
    /// Figures people come to a page for, one scale everywhere: the page's one total, the readings
    /// beside it (tokens by kind, the current rates, a quota left), and the label over each.
    static let heroFigure = Font.system(.largeTitle, design: .rounded).weight(.semibold).monospacedDigit()   // 26
    /// The activity page's one lead figure, the download rate over its chart. A size of its own, one
    /// step over the readings beside it: the design's 42 pt outweighed the page in a real window.
    static let leadFigure = Font.system(size: 30, weight: .semibold).monospacedDigit()
    /// A card's one reading (nodes that answer, a node's latency): the system's large title.
    static let cardFigure = Font.largeTitle.weight(.semibold).monospacedDigit()                             // 26
    /// The lesser readings under it.
    static let cardReading = Font.title3.weight(.semibold).monospacedDigit()                                // 15
    static let accountLabel = Font.caption
    static let meterHeight: CGFloat = 4
    static let statFigure = Font.system(.title2, design: .rounded).weight(.semibold).monospacedDigit()       // 17
    static let statLabel = footnote
    /// The activity page's lead sentence and section titles (Claude's usage page: 15 medium).
    static let usageLead = Font.title3.weight(.medium)
    /// AppKit's side of the type scale: a system text style at the size the system gives it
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
            Label(error.title, systemImage: Verdict.problem.mark)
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

/// The title and symbol of every empty state: the title in ink, the symbol in the hint grey. Left to
/// the system, some titles drew grey and some black, and the symbols in three greys.
struct EmptyLabel: View {
    let title: String
    let symbol: String
    init(_ title: String, _ symbol: String) { self.title = title; self.symbol = symbol }
    var body: some View {
        Label { Text(L(title)).foregroundStyle(DS.ink) } icon: { Image(systemName: symbol).foregroundStyle(DS.inkFaint) }
    }
}

/// The one empty state of every pane, list and inspector: the system's own
/// (`ContentUnavailableView`), its symbol, title, what to do, and its buttons. The usual reasons have their own names below, so
/// each is said the same way everywhere.
struct EmptyState<Actions: View>: View {
    /// Nil while the list is being read: a spinner in the symbol's place.
    let icon: String?
    let title: String
    let detail: String
    /// Its one button is what the page is waiting for (the first module, the first guard), so it
    /// is the page's main button. Not for two choices of equal weight, nor for a button that only
    /// clears a filter, reads again or repeats a toolbar command.
    let mainAction: Bool
    let actions: Actions

    /// Buttons of a page's own (a command that may be disabled); they take the theme's style here.
    init(icon: String?, title: String, detail: String = "", mainAction: Bool = false, @ViewBuilder actions: () -> Actions) {
        self.icon = icon; self.title = title; self.detail = detail; self.mainAction = mainAction; self.actions = actions()
    }

    var body: some View {
        ContentUnavailableView {
            // Each text its own ink: left to the system, the title drew grey
            // on a table and the inspector's root ink turned the description black.
            if let icon { EmptyLabel(title, icon) }
            else { Label { Text(L(title)).foregroundStyle(DS.ink) } icon: { ProgressView().controlSize(.large) } }
        } description: {
            if !detail.isEmpty { Text(L(detail)).foregroundStyle(DS.ink2) }
        } actions: {
            actions
        }
        // The theme's button, as everywhere in content: the system drew its grey bezel here on
        // table pages, which set no button style.
        .buttonStyle(ThemeButtonStyle(prominent: mainAction))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One or no button that always works.
struct EmptyStateButton: View {
    let action: (title: String, run: () -> Void)?
    var body: some View { if let action { Button(L(action.title), action: action.run) } }
}

extension EmptyState where Actions == EmptyStateButton {
    init(icon: String?, title: String, detail: String = "", action: (String, () -> Void)? = nil) {
        self.init(icon: icon, title: title, detail: detail) { EmptyStateButton(action: action.map { ($0.0, $0.1) }) }
    }

    /// The list is being read for the first time.
    static func loading(_ title: String) -> Self { Self(icon: nil, title: title) }

    /// Something is there, but the search or a filter hides all of it.
    static func noMatch(_ title: String, detail: String = "尝试其他关键词，或清除筛选", clear: String = "清除筛选", _ action: @escaping () -> Void) -> Self {
        Self(icon: Symbols.noMatch, title: title, detail: detail, action: (clear, action))
    }
    /// The same where only a search can hide it.
    static func noSearchMatch(_ title: String, _ action: @escaping () -> Void) -> Self {
        noMatch(title, detail: "尝试其他关键词，或清除搜索", clear: "清除搜索", action)
    }

    /// An inspector with nothing chosen.
    static func noSelection(_ title: String, detail: String) -> Self { Self(icon: Symbols.noSelection, title: title, detail: detail) }

    /// A list that fills only while the core runs; `detail` says what will be there.
    @MainActor static func notRunning(_ core: Core, detail: String) -> Self {
        core.state == .starting ? Self(icon: Symbols.notRunning, title: "Sluice 正在启动", detail: detail)
            : Self(icon: Symbols.notRunning, title: "Sluice 未运行", detail: detail, action: ("开启系统代理", { core.setSystemProxy(true) }))
    }
}

/// A short state word. The owner may supply an exception's colour; no coloured dot,
/// capsule or wash turns a normal count or setting into a verdict.
struct StatusBadge: View {
    let text: String
    var tone: Color = DS.ink2
    var body: some View {
        Text(text)
            .font(DS.footnote.weight(.medium))
            .foregroundStyle(tone)
            .lineLimit(1).truncationMode(.middle)
            .contentTransition(.opacity)
            .motion(DS.highlight, value: text)
    }
}

// MARK: Surfaces without fills
//
// No grey wells, no light-blue washes: a group inside a card is set off by a hairline, a tile
// or a highlighted row by Liquid Glass. Colour appears only where it means something (state
// badges, alerts, bars in their hue).
extension View {
    /// A group, code block or chip inside a card: the card's white with a hairline edge.
    /// The one card of forms, sheets and pages (`FormCardSurface`).
    func formCardSurface(_ radius: CGFloat = DS.radius) -> some View {
        modifier(FormCardSurface(radius: radius))
    }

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

struct FormCardSurface: ViewModifier {
    var radius: CGFloat = DS.radius
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background {
                if scheme == .dark { shape.fill(DS.formCard) } else {
                    shape.fill(DS.formCard)
                        .shadow(color: .black.opacity(0.05), radius: 1, y: 0.5)
                        .shadow(color: .black.opacity(0.045), radius: 9, y: 3)
                }
            }
            .overlay { shape.strokeBorder(DS.hairline, lineWidth: 0.5).allowsHitTesting(false) }
            .overlay {
                if scheme == .dark {
                    shape.strokeBorder(LinearGradient(colors: [DS.cardShine, .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.12)), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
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
            // The system's selection colour, as a table's selected row.
            shape.strokeBorder(SystemMark.selection(activeWindow: appearsActive).opacity(0.45), lineWidth: 1)
                .opacity(selected ? 1 : 0)
                .animation(motion, value: selected)
                .allowsHitTesting(false)
        }
    }
}

/// `withAnimation`, still with Reduce Motion. The two animations are `DS.spring` (things that move or
/// open) and `DS.highlight` (things that fade); `DesignTokenLintTests` keeps it to them.
@MainActor func withMotion<Result>(_ animation: Animation, _ change: () throws -> Result) rethrows -> Result {
    try withAnimation(DS.motion(animation), change)
}

private struct Motion<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View { content.animation(reduceMotion ? nil : animation, value: value) }
}

extension View {
    /// `animation(_:value:)`, still with Reduce Motion.
    func motion<Value: Equatable>(_ animation: Animation, value: Value) -> some View { modifier(Motion(animation: animation, value: value)) }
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
