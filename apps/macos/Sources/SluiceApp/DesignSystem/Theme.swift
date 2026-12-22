import AppKit
import SwiftUI

/// Sluice's two looks, chosen by the appearance: light is Clear (清澈), the calm blue-and-white
/// design; dark is Dark Cards (深色卡片), in the manner of iOS Wallet — a near-black page, solid
/// graphite cards and one saturated gradient card per page for the figure that matters. Both keep
/// the system's Liquid Glass for the navigation layer (sidebar, toolbar, controls).
enum InterfaceTheme: String, CaseIterable, Hashable {
    case minimal, vivid

    /// The look being drawn: dark cards whenever the app draws dark.
    @MainActor static var current: InterfaceTheme {
        NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .vivid : .minimal
    }

    /// Dark Cards is matte: solid near-black surfaces with no glass, rim light or glow, which read
    /// as bright smears on black.
    @MainActor static func matte(_ scheme: ColorScheme) -> Bool { scheme == .dark && current == .vivid }
}

/// Root views follow the appearance setting (applied app-wide, so colours resolved outside SwiftUI
/// agree) and are drawn again when it changes, so every surface switches at once.
struct ThemeRoot: ViewModifier {
    @AppStorage("appearance") private var appearance = Appearance.system
    @Environment(\.colorScheme) private var scheme

    private var chosen: Appearance {
        ProcessInfo.processInfo.environment["SLUICE_APPEARANCE"].flatMap(Appearance.init(rawValue:)) ?? appearance
    }

    func body(content: Content) -> some View {
        // No `.id` rebuild: recreating the window's split view on a change of appearance left
        // the sidebar under the title bar. Views read `colorScheme`, so they follow by themselves.
        content
            // Every button that names no style of its own is the theme's (`ThemeButtonStyle`):
            // the system's grey bezel only showed where a view forgot `themeButtons()` (the
            // settings window, popovers, inspectors), one more kind of button.
            // Toolbar items name `.automatic`, icon buttons `.borderless`, links `.link`.
            .buttonStyle(ThemeButtonStyle())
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
        // Not the menu bar's own windows: the status item draws a template image the menu bar
        // tints for its own look; given the app's Light it drew the speed black on a dark menu
        // bar.
        for window in NSApplication.shared.windows where !Self.belongsToMenuBar(window) { window.appearance = appearance }
    }
}

extension ThemeRoot {
    /// The status item's window and its menus' windows (AppKit's private classes, by name).
    static func belongsToMenuBar(_ window: NSWindow) -> Bool {
        let name = NSStringFromClass(type(of: window))
        return name.contains("StatusBar") || name.contains("NSMenuWindow") || window.level == .statusBar || window.level == .popUpMenu
    }
}

extension View {
    func themeRoot() -> some View { modifier(ThemeRoot()) }
}

// MARK: Glyphs

/// A bare SF Symbol beside a title or option, with the same treatment in either appearance.
/// A supplied tint has semantic meaning; an ordinary symbol follows the surrounding text.
struct ThemedGlyph: View {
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
            .foregroundStyle(tint ?? DS.iconRest)
            .frame(width: size, height: size)
    }
}

// MARK: Navigation

