import SwiftUI

/// The two looks of Sluice, each in light and dark: Clear (清澈), the calm blue-and-white of the
/// original design, and Aurora (极光), colourful in the manner of a premium iOS app — the figures
/// that matter on saturated gradient cards over a soft lilac (light) or near-black (dark) page.
enum InterfaceTheme: String, CaseIterable, Hashable {
    case minimal, vivid

    static let key = "interfaceTheme"

    var title: String { self == .minimal ? "清澈" : "极光" }
    var detail: String { self == .minimal ? "蓝白极简，安静克制" : "彩色渐变卡片，层次鲜明" }
    var icon: String { self == .minimal ? "drop" : "sparkles" }

    /// The theme every colour resolves against. Read when a colour is drawn, so changing it
    /// and redrawing (the root views key on the stored value) switches every surface at once.
    nonisolated(unsafe) static var current: InterfaceTheme = initial()

    private static func initial() -> InterfaceTheme {
        if let forced = ProcessInfo.processInfo.environment["SLUICE_THEME"].flatMap(InterfaceTheme.init(rawValue:)) { return forced }
        return UserDefaults.standard.string(forKey: key).flatMap(InterfaceTheme.init(rawValue:)) ?? .minimal
    }

    /// The colour scheme a window takes: both themes follow the appearance setting.
    func scheme(_ appearance: Appearance) -> ColorScheme? { appearance.scheme }
}

/// Root views key on the theme so every colour is drawn again when it changes.
struct ThemeRoot: ViewModifier {
    @AppStorage(InterfaceTheme.key) private var stored = InterfaceTheme.current.rawValue
    @AppStorage("appearance") private var appearance = Appearance.system
    func body(content: Content) -> some View {
        let theme = InterfaceTheme(rawValue: stored) ?? .minimal
        if InterfaceTheme.current != theme, ProcessInfo.processInfo.environment["SLUICE_THEME"] == nil { InterfaceTheme.current = theme }
        return content
            .id(InterfaceTheme.current)
            .preferredColorScheme(InterfaceTheme.current.scheme(
                ProcessInfo.processInfo.environment["SLUICE_APPEARANCE"].flatMap(Appearance.init(rawValue:)) ?? appearance))
    }
}

extension View {
    func themeRoot() -> some View { modifier(ThemeRoot()) }
}

// MARK: Hero cards

/// The colour of a hero card: what the figure on it is about.
enum HeroTone: Hashable {
    case violet, blue, green, orange, red, teal, graphite

    /// Top-leading to bottom-trailing, a saturated tone into a deeper one.
    var colors: [Color] {
        func c(_ v: UInt32) -> Color { Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255) }
        switch self {
        case .violet: return [c(0x7D5BFF), c(0x5A3FD6), c(0x3B2A9E)]
        case .blue: return [c(0x3F86FF), c(0x2B5CE6), c(0x1D3BAF)]
        case .green: return [c(0x2ECF86), c(0x17A566), c(0x0E7149)]
        case .orange: return [c(0xFFAA33), c(0xF5780F), c(0xC4500B)]
        case .red: return [c(0xFF6B6B), c(0xE5383F), c(0xA61E27)]
        case .teal: return [c(0x3FD3EA), c(0x1C9FD1), c(0x1567A8)]
        case .graphite: return [c(0x3B3B46), c(0x2A2A33), c(0x1E1E25)]
        }
    }
    var gradient: LinearGradient { LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing) }
    var glow: Color { colors[1] }
}

private struct OnHeroKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Inside a vivid hero card: controls turn to white glass, text to white.
    var onHero: Bool {
        get { self[OnHeroKey.self] }
        set { self[OnHeroKey.self] = newValue }
    }
}

/// The card for a page's leading figure: an ordinary card in the minimal theme, a gradient card
/// with white type and a soft glow of its own colour in the vivid theme.
struct HeroCard: ViewModifier {
    let tone: HeroTone
    var padding: CGFloat = DS.cardPadding
    func body(content: Content) -> some View {
        if InterfaceTheme.current == .vivid {
            let shape = RoundedRectangle(cornerRadius: DS.radius + 4, style: .continuous)
            content
                .padding(padding)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .foregroundStyle(.white)
                // Inks, icons and controls inside resolve as on a dark surface, in light mode too.
                .environment(\.colorScheme, .dark)
                .environment(\.onHero, true)
                .environment(\.onCard, true)
                .background {
                    shape.fill(tone.gradient)
                        .overlay(shape.fill(RadialGradient(colors: [.white.opacity(0.22), .clear], center: .topLeading, startRadius: 0, endRadius: 420)))
                        .shadow(color: tone.glow.opacity(0.38), radius: 22, y: 10)
                }
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom), lineWidth: 0.75))
                .clipShape(shape)
        } else {
            content.padding(padding).frame(maxWidth: .infinity, alignment: .topLeading).glass()
        }
    }
}

extension View {
    /// See `HeroCard`.
    func heroCard(_ tone: HeroTone, padding: CGFloat = DS.cardPadding) -> some View { modifier(HeroCard(tone: tone, padding: padding)) }

    /// Secondary text on a hero card: white at reduced strength in the vivid theme, ink2 otherwise.
    func heroSecondary(_ fallback: Color = DS.ink2) -> some View { modifier(HeroSecondary(fallback: fallback)) }
}

extension View {
    /// Primary text that must stay readable on a hero card: white there, ink elsewhere.
    func heroPrimary() -> some View { modifier(HeroPrimary()) }
}

private struct HeroPrimary: ViewModifier {
    @Environment(\.onHero) private var onHero
    func body(content: Content) -> some View { content.foregroundStyle(onHero ? Color.white : DS.ink) }
}

private struct HeroSecondary: ViewModifier {
    let fallback: Color
    @Environment(\.onHero) private var onHero
    func body(content: Content) -> some View {
        content.foregroundStyle(onHero ? AnyShapeStyle(Color.white.opacity(0.74)) : AnyShapeStyle(fallback))
    }
}

// MARK: Glyphs

/// A symbol beside a title or option. Clear: the bare symbol in its hue. Aurora: an iOS-style
/// rounded square in a gradient of that hue with the symbol in white, so every section carries
/// a spot of colour. Without a hue, Aurora picks one from the symbol, so each icon keeps its colour.
struct ThemedGlyph: View {
    let symbol: String
    var tint: Color? = nil
    var size: CGFloat = 26
    var filled = false

    static let palette: [HeroTone] = [.blue, .violet, .orange, .green, .teal, .red]

    var body: some View {
        if InterfaceTheme.current == .vivid {
            // Aurora keeps to one hue: a soft wash of the accent (or of a state colour, when the
            // icon stands for a state) behind the symbol in that colour. Colour says something;
            // it is not decoration.
            // Only a state colour (ok, attention, failure) survives; category hues fold into the accent.
            let color = tint.flatMap { [DS.ok, DS.warn, DS.warnFill, DS.fail].contains($0) ? $0 : nil } ?? DS.accent
            let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
            Image(systemName: symbol)
                .symbolVariant(filled ? .fill : .none)
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: size, height: size)
                .background(color.opacity(0.13), in: shape)
        } else {
            Image(systemName: symbol)
                .symbolVariant(filled ? .fill : .none)
                .font(.system(size: max(13, size * 0.56), weight: .semibold))
                .foregroundStyle(tint ?? DS.iconRest)
                .frame(width: size, height: size)
        }
    }

    /// The hero tone nearest a hue, or one picked steadily from the symbol's name.
    static func tone(for symbol: String, tint: Color?) -> HeroTone {
        if let tint {
            if tint == DS.ok { return .green }
            if tint == DS.fail { return .red }
            if tint == DS.warn || tint == DS.warnFill { return .orange }
            if tint == DS.teal { return .teal }
            if tint == DS.violet || tint == DS.magenta { return .violet }
            if tint == DS.accent || tint == DS.accentSolid || tint == DS.info || tint == DS.iconRest { return .blue }
        }
        let sum = symbol.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[sum % palette.count]
    }
}


// MARK: Aurora surfaces

/// Aurora's window: the page tone lit from the top by two wide, soft glows of the accent's own
/// family (violet, indigo), so the frosted cards over it pick up a little light. One hue, no
/// rainbow: the content carries the colour that means something. Static and opaque.
struct AuroraBackdrop: View {
    /// The sidebar takes a quieter wash of the same light.
    var sidebar = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let strength = sidebar ? 0.7 : 1.0
        GeometryReader { g in
            let reach = max(g.size.width, g.size.height)
            ZStack {
                DS.page
                glow(dark ? 0x6D5BFF : 0x8B7BFF, dark ? 0.30 : 0.30, at: UnitPoint(x: 0.08, y: -0.08), reach * 0.85, strength)
                glow(dark ? 0x4F6BFF : 0x9AA8FF, dark ? 0.14 : 0.20, at: UnitPoint(x: 1.0, y: 0.0), reach * 0.7, strength)
            }
        }
    }

    private func glow(_ hex: UInt32, _ opacity: Double, at center: UnitPoint, _ radius: CGFloat, _ strength: Double) -> some View {
        let color = Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
        return RadialGradient(colors: [color.opacity(opacity * strength), color.opacity(0)], center: center, startRadius: 0, endRadius: radius)
    }
}

/// Each page's own hue in Aurora: its sidebar icon, as in the iOS Settings list.
extension Pane {
    var tone: HeroTone {
        switch self {
        case .activity: .blue
        case .requests: .teal
        case .policy: .violet
        case .nodes: .blue
        case .subscriptions: .teal
        case .rule: .orange
        case .egressGuard: .green
        case .logs: .graphite
        case .dns: .teal
        case .profile: .red
        case .extensions: .orange
        case .overview: .graphite
        }
    }
}

/// A page's icon in the sidebar. Clear: the bare symbol. Aurora: a small squircle in the
/// page's own gradient with the symbol in white.
struct SidebarGlyph: View {
    let pane: Pane
    let on: Bool

    var body: some View {
        // Both styles draw bare symbols: the sidebar is for finding a page, and a column of
        // coloured tiles would compete with the content. The current page takes the accent.
        Image(systemName: pane.icon)
            .symbolVariant(on && InterfaceTheme.current == .vivid ? .fill : .none)
            .font(.system(size: 17, weight: .regular))
            .foregroundStyle(on ? DS.accent : DS.ink.opacity(0.72))
            .frame(width: 24, height: 24)
    }
}
