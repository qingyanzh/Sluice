import AppKit
import SwiftUI

/// Sluice's two looks, chosen by the appearance: light is Clear (清澈), the calm blue-and-white
/// design; dark is Dark Cards (深色卡片), in the manner of iOS Wallet — a near-black page, solid
/// graphite cards and one saturated gradient card per page for the figure that matters. Both keep
/// the system's Liquid Glass for the navigation layer (sidebar, toolbar, controls).
enum InterfaceTheme: String, CaseIterable, Hashable {
    case minimal, vivid

    /// The look being drawn: dark cards whenever the app draws dark.
    static var current: InterfaceTheme {
        NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .vivid : .minimal
    }

    /// Dark Cards is matte: solid near-black surfaces with no glass, rim light or glow, which read
    /// as bright smears on black.
    static func matte(_ scheme: ColorScheme) -> Bool { scheme == .dark && current == .vivid }
}

/// Root views follow the appearance setting (applied app-wide, so colours resolved outside SwiftUI
/// agree) and are drawn again when it changes, so every surface switches at once.
struct ThemeRoot: ViewModifier {
    @AppStorage("appearance") private var appearance = Appearance.system
    @Environment(\.colorScheme) private var scheme

    private var chosen: Appearance {
        ProcessInfo.processInfo.environment["SLUICE_APPEARANCE"].flatMap(Appearance.init(rawValue:)) ?? appearance
    }

    init() { _ = ThemeAccent.install }

    func body(content: Content) -> some View {
        // No `.id` rebuild: recreating the window's split view on a change of appearance left
        // the sidebar under the title bar. Views read `colorScheme`, so they follow by themselves.
        content
            .buttonStyle(NeutralButtonStyle())
            .preferredColorScheme(chosen.scheme)
            .onAppear { apply() }
            .onChange(of: appearance) { apply() }
    }

    private func apply() {
        // On every window, never on the application: an appearance set on `NSApplication` makes
        // the system's progress bars drop their tint for the system accent (checked in a front
        // window, 2026-12-09: a quota running out stayed blue with 浅色 chosen). The window
        // keeps it; `preferredColorScheme` sets it on windows opened later.
        let appearance = (chosen.scheme == .dark ? NSAppearance.Name.darkAqua : chosen.scheme == .light ? .aqua : nil).flatMap(NSAppearance.init(named:))
        NSApplication.shared.appearance = nil
        for window in NSApplication.shared.windows { window.appearance = appearance }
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

    /// A service's own colour, as its wallet card: the brand where it has one, else a steady pick.
    static func brand(_ name: String) -> HeroTone {
        let key = name.lowercased()
        let known: [(String, HeroTone)] = [("chatgpt", .green), ("openai", .green), ("codex", .green), ("claude", .orange),
                                           ("anthropic", .orange), ("gemini", .blue), ("google", .blue), ("telegram", .teal),
                                           ("perplexity", .teal), ("mail", .blue), ("deepseek", .violet), ("grok", .graphite)]
        if let hit = known.first(where: { key.contains($0.0) }) { return hit.1 }
        let palette: [HeroTone] = [.violet, .blue, .teal, .green, .orange]
        return palette[key.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % palette.count]
    }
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
    @Environment(\.colorScheme) private var colorScheme
    let tone: HeroTone
    var padding: CGFloat = DS.cardPadding
    func body(content: Content) -> some View {
        if (colorScheme == .dark) {
            let shape = RoundedRectangle(cornerRadius: DS.radius + 2, style: .continuous)
            content
                .padding(padding)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .environment(\.onCard, true)
                .background {
                    shape.fill(DS.surface)
                    shape.fill(LinearGradient(colors: [tone.colors[0].opacity(0.16), tone.colors[0].opacity(0.0)],
                                              startPoint: .top, endPoint: .init(x: 0.5, y: 0.7)))
                }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(DS.hairline, lineWidth: 0.5)
                    shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.10), .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.25)), lineWidth: 0.75)
                }
                // The tone follows the state (starting, running, failed) as a crossfade, not a jump.
                .animation(.easeOut(duration: 0.3), value: tone)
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

/// A bare SF Symbol beside a title or option, with the same treatment in either appearance.
/// A supplied tint has semantic meaning; an ordinary symbol follows the surrounding text.
struct ThemedGlyph: View {
    @Environment(\.onHero) private var onHero
    let symbol: String
    var tint: Color? = nil
    var size: CGFloat = 26
    var filled = false

    var body: some View {
        // A content symbol follows its text. A caller may supply a verdict's tint, but a
        // category or an ordinary icon never becomes a decorative accent tile in dark mode.
        Image(systemName: symbol)
            .symbolVariant(filled ? .fill : .none)
            .font(.system(size: max(13, size * 0.56), weight: .semibold))
            .foregroundStyle(onHero ? Color.white : (tint ?? DS.iconRest))
            .frame(width: size, height: size)
    }
}


// MARK: Navigation


/// The theme blue as this application's own accent (design-system.md 6.4, 2026-12-09): the colour
/// AppKit draws a focused selection, a focus ring and a default control in. The sidebar's blue
/// selection is drawn by AppKit from `NSColor.controlAccentColor` and
/// `selectedContentBackgroundColor`, which a SwiftUI `.tint` does not reach; without this it was
/// the system blue beside the theme blue everywhere else. In this process only; the person's
/// system accent and other applications are untouched.
enum ThemeAccent {
    /// Installed once, from the first `ThemeRoot` (the application and the review windows alike).
    static let install: Void = {
        let pairs: [(Selector, Selector)] = [
            (#selector(getter: NSColor.controlAccentColor), #selector(NSColor.sluiceThemeAccent)),
            (#selector(getter: NSColor.selectedContentBackgroundColor), #selector(NSColor.sluiceThemeSelection)),
        ]
        for (system, theme) in pairs {
            guard let a = class_getClassMethod(NSColor.self, system), let b = class_getClassMethod(NSColor.self, theme) else { continue }
            method_exchangeImplementations(a, b)
        }
    }()

    /// 2.1.8's theme blue: the text and tint tone, and the deeper fill under white text.
    static let accent = NSColor(name: "SluiceThemeAccent") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0x7D / 255, green: 0xA2 / 255, blue: 0xFF / 255, alpha: 1)
            : NSColor(srgbRed: 0x34 / 255, green: 0x64 / 255, blue: 0xC1 / 255, alpha: 1)
    }
    static let selection = NSColor(name: "SluiceThemeSelection") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0x4A / 255, green: 0x72 / 255, blue: 0xDE / 255, alpha: 1)
            : NSColor(srgbRed: 0x32 / 255, green: 0x62 / 255, blue: 0xBF / 255, alpha: 1)
    }
}

extension NSColor {
    @objc class func sluiceThemeAccent() -> NSColor { ThemeAccent.accent }
    @objc class func sluiceThemeSelection() -> NSColor { ThemeAccent.selection }
}
