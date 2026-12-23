import AppKit

/// The colours that carry a meaning, one definition for the main window, the panel, the status menu
/// and the desktop widgets. Green, orange and red say how something is doing and nothing else; the
/// theme blue is selection, switches, links and the main action.
///
/// Text and fills are two tones of one hue. A word needs 4.5:1 on every ground it sits on (white
/// cards, the grey page, a selected row); a dot or a bar needs 3:1 and reads better lighter
/// (`StatusPaletteTests` computes both). In dark mode one tone does both.
public enum StatusPalette {
    public struct Tone: Equatable, Sendable {
        public let light: UInt32, dark: UInt32
        public init(light: UInt32, dark: UInt32) { self.light = light; self.dark = dark }

        public var color: NSColor {
            let tone = self
            return NSColor(name: nil) { appearance in
                Self.srgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? tone.dark : tone.light)
            }
        }
        public static func srgb(_ value: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        }
    }

    public static let okText = Tone(light: 0x1F7A41, dark: 0x5CC884)
    public static let okFill = Tone(light: 0x34A05A, dark: 0x5CC884)
    public static let warnText = Tone(light: 0x8F5A06, dark: 0xF1B866)
    public static let warnFill = Tone(light: 0xC57F17, dark: 0xF1B866)
    public static let failText = Tone(light: 0xBC332E, dark: 0xF78A85)
    public static let failFill = Tone(light: 0xC93B36, dark: 0xF78A85)
    public static let accent = Tone(light: 0x3464C1, dark: 0x84A8FF)

    /// Under white figures (the status menu's latency badges): the text tones, the same in both
    /// appearances, since the lighter fills leave white at 3:1.
    public static let okBadge = Tone(light: okText.light, dark: okText.light)
    public static let warnBadge = Tone(light: warnText.light, dark: warnText.light)
    public static let failBadge = Tone(light: failText.light, dark: failText.light)
}
