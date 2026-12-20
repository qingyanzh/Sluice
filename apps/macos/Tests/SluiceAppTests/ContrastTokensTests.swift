import AppKit
import XCTest
@testable import SluiceApp

/// The custom inks and the card edge take stronger tones under Increase Contrast
/// (`DS.increasedContrast`); the ordinary appearances keep the designed ones.
final class ContrastTokensTests: XCTestCase {
    func testOrdinaryAppearancesAreNotIncreasedContrast() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            XCTAssertFalse(DS.increasedContrast(appearance), name.rawValue)
        }
    }

    func testTheInksKeepTheirDesignedTones() throws {
        let appearance = try XCTUnwrap(NSAppearance(named: .aqua))
        var hex = 0
        appearance.performAsCurrentDrawingAppearance {
            if let color = NSColor(DS.ink2).usingColorSpace(.sRGB) {
                hex = Int((color.redComponent * 255).rounded()) << 16 | Int((color.greenComponent * 255).rounded()) << 8 | Int((color.blueComponent * 255).rounded())
            }
        }
        XCTAssertEqual(hex, 0x646464)
    }
}
