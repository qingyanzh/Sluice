import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// Text colours against the surfaces they sit on, in both appearances: every text tone meets
/// WCAG AA for small text (4.5:1), on cards and on the darker or lighter zebra rows, and the
/// three tones stay distinct.
final class ContrastTests: XCTestCase {
    private func resolved(_ color: Color, _ appearance: NSAppearance.Name) -> NSColor {
        var result = NSColor.black
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            result = NSColor(color).usingColorSpace(.sRGB)!
        }
        return result
    }

    private func luminance(_ c: NSColor) -> Double {
        func channel(_ v: CGFloat) -> Double { let v = Double(v); return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * channel(c.redComponent) + 0.7152 * channel(c.greenComponent) + 0.0722 * channel(c.blueComponent)
    }

    private func ratio(_ a: NSColor, _ b: NSColor) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// The surface with a zebra row's tint laid over it.
    private func zebra(_ surface: NSColor, dark: Bool) -> NSColor {
        let (overlay, alpha): (CGFloat, CGFloat) = dark ? (1, 0.025) : (0, 0.028)
        func mix(_ v: CGFloat) -> CGFloat { v * (1 - alpha) + overlay * alpha }
        return NSColor(srgbRed: mix(surface.redComponent), green: mix(surface.greenComponent), blue: mix(surface.blueComponent), alpha: 1)
    }

    func testTextTonesMeetAAOnEverySurface() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let dark = appearance == .darkAqua
            let surfaces = [("page", resolved(DS.page, appearance)), ("surface", resolved(DS.surface, appearance))]
            for (surfaceName, surface) in surfaces + surfaces.map({ ("\($0.0) zebra", zebra($0.1, dark: dark)) }) {
                for (inkName, ink) in [("ink", DS.ink), ("ink2", DS.ink2), ("ink3", DS.ink3)] {
                    let value = ratio(resolved(ink, appearance), surface)
                    XCTAssertGreaterThanOrEqual(value, 4.5, "\(inkName) on \(surfaceName), \(appearance.rawValue): \(value)")
                }
            }
            let card = resolved(DS.surface, appearance)
            let tones = [DS.ink, DS.ink2, DS.ink3].map { ratio(resolved($0, appearance), card) }
            XCTAssertGreaterThan(tones[0], tones[1] * 1.2, "ink and ink2 stay apart, \(appearance.rawValue)")
            XCTAssertGreaterThan(tones[1], tones[2] * 1.2, "ink2 and ink3 stay apart, \(appearance.rawValue)")
        }
    }
}
