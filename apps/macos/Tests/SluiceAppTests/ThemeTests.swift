import SwiftUI
import XCTest
@testable import SluiceApp

final class ThemeTests: XCTestCase {
    func testBothStylesFollowTheAppearanceSetting() {
        for theme in InterfaceTheme.allCases {
            XCTAssertNil(theme.scheme(.system))
            XCTAssertEqual(theme.scheme(.light), .light)
            XCTAssertEqual(theme.scheme(.dark), .dark)
        }
        XCTAssertEqual(InterfaceTheme.minimal.title, "清澈")
        XCTAssertEqual(InterfaceTheme.vivid.title, "极光")
    }

    func testGlyphTonesFollowTheirHueAndStayStablePerSymbol() {
        XCTAssertEqual(ThemedGlyph.tone(for: "x", tint: DS.ok), .green)
        XCTAssertEqual(ThemedGlyph.tone(for: "x", tint: DS.fail), .red)
        XCTAssertEqual(ThemedGlyph.tone(for: "x", tint: DS.accent), .blue)
        XCTAssertEqual(ThemedGlyph.tone(for: "globe", tint: nil), ThemedGlyph.tone(for: "globe", tint: nil))
        XCTAssertTrue(ThemedGlyph.palette.contains(ThemedGlyph.tone(for: "wifi", tint: nil)))
    }
}
