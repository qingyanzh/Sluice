import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The text inks are the released 2.1.8's opaque tones: every tone meets
/// WCAG AA for small text (4.5:1) on the window and on a table's background, in both appearances,
/// and the three stay apart. The window colour is the system's.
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

    func testTextTonesMeetAAOnTheWindowAndTables() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (surfaceName, surface) in [("page", DS.page), ("surface", DS.surface)] {
                let back = resolved(surface, appearance)
                for (inkName, ink) in [("ink", DS.ink), ("ink2", DS.ink2)] {
                    let value = ratio(resolved(ink, appearance), back)
                    XCTAssertGreaterThanOrEqual(value, 4.5, "\(inkName) on \(surfaceName), \(appearance.rawValue): \(value)")
                }
            }
            let page = resolved(DS.page, appearance)
            let tones = [DS.ink, DS.ink2, DS.inkFaint].map { ratio(resolved($0, appearance), page) }
            XCTAssertGreaterThan(tones[0], tones[1] * 1.5, "ink and ink2 read as two levels, \(appearance.rawValue)")
            XCTAssertGreaterThan(tones[1], tones[2] * 1.3, "ink2 and the faint ink stay apart, \(appearance.rawValue)")
        }
    }

    private func over(_ top: NSColor, _ back: NSColor, by share: CGFloat? = nil) -> NSColor {
        let a = share ?? top.alphaComponent
        func mix(_ t: CGFloat, _ b: CGFloat) -> CGFloat { t * a + b * (1 - a) }
        return NSColor(srgbRed: mix(top.redComponent, back.redComponent), green: mix(top.greenComponent, back.greenComponent),
                       blue: mix(top.blueComponent, back.blueComponent), alpha: 1)
    }

    /// An ordinary button is seen to be one, at rest and more so pressed, on a card and on the page.
    func testButtonsStandOffTheirGround() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let page = resolved(DS.formPage, appearance), card = over(resolved(DS.formCard, appearance), page)
            let rest = resolved(DS.button, appearance), pressed = resolved(DS.buttonPressed, appearance)
            XCTAssertGreaterThanOrEqual(rest.alphaComponent, 0.07, appearance.rawValue)
            XCTAssertGreaterThan(pressed.alphaComponent, rest.alphaComponent, appearance.rawValue)
            for (name, ground) in [("card", card), ("page", page)] {
                let fill = over(rest, ground)
                XCTAssertGreaterThanOrEqual(ratio(fill, ground), 1.15, "\(name), \(appearance.rawValue)")
                XCTAssertGreaterThanOrEqual(ratio(resolved(DS.ink, appearance), fill), 4.5, "words on it, \(name), \(appearance.rawValue)")
            }
        }
    }

    /// The bars not chosen are the accent at 35% over the card, written out as an opaque tone.
    func testUnchosenBarsAreTheAccentOverTheCard() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let card = over(resolved(DS.formCard, appearance), resolved(DS.formPage, appearance))
            let wanted = over(resolved(DS.accent, appearance), card, by: 0.35), drawn = resolved(DS.chartUnchosen, appearance)
            for (a, b) in [(wanted.redComponent, drawn.redComponent), (wanted.greenComponent, drawn.greenComponent), (wanted.blueComponent, drawn.blueComponent)] {
                XCTAssertEqual(a, b, accuracy: 0.01, appearance.rawValue)
            }
        }
    }

    func testTheWindowIsTheSystemColour() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                XCTAssertEqual(NSColor(DS.page).usingColorSpace(.sRGB), NSColor.windowBackgroundColor.usingColorSpace(.sRGB))
            }
        }
    }
}
