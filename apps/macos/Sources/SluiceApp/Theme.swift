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
            let tone = Self.tone(for: symbol, tint: tint)
            let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
            Image(systemName: symbol)
                .symbolVariant(.fill)
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(tone.gradient, in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
                .shadow(color: tone.glow.opacity(0.28), radius: 4, y: 2)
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
