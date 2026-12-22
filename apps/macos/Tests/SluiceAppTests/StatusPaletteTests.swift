import AppKit
import SluicePalette
import XCTest
@testable import SluiceApp

/// The status colours keep their contrast, and are written in one place.
final class StatusPaletteTests: XCTestCase {
    private func luminance(_ value: UInt32) -> Double {
        let parts = [16, 8, 0].map { shift -> Double in
            let c = Double((value >> UInt32(shift)) & 0xFF) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
    }
    private func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// The grounds words sit on: a white card, the grey page, the window, a selected row on a card;
    /// in dark mode the page, a card and a selected row (the row's wash over its card, computed).
    private let light: [UInt32] = [0xFFFFFF, 0xF2F2F4, 0xECECEC, 0xE9EEF8]
    private let dark: [UInt32] = [0x1C1C1C, 0x2C2C2E, 0x363D4D]

    func testWordsKeepFourAndAHalf() {
        for (name, tone) in [("ok", StatusPalette.okText), ("warn", StatusPalette.warnText), ("fail", StatusPalette.failText), ("accent", StatusPalette.accent)] {
            for ground in light { XCTAssertGreaterThanOrEqual(contrast(tone.light, ground), 4.5, "\(name) on \(String(ground, radix: 16))") }
            for ground in dark { XCTAssertGreaterThanOrEqual(contrast(tone.dark, ground), 4.5, "\(name) on \(String(ground, radix: 16))") }
        }
    }

    func testDotsAndBarsKeepThreeOnACard() {
        for (name, tone) in [("ok", StatusPalette.okFill), ("warn", StatusPalette.warnFill), ("fail", StatusPalette.failFill)] {
            XCTAssertGreaterThanOrEqual(contrast(tone.light, 0xFFFFFF), 3, name)
            XCTAssertGreaterThanOrEqual(contrast(tone.dark, 0x2C2C2E), 3, name)
        }
    }

    func testWhiteFiguresReadOnTheMenusBadges() {
        for tone in [StatusPalette.okBadge, StatusPalette.warnBadge, StatusPalette.failBadge] {
            XCTAssertGreaterThanOrEqual(contrast(0xFFFFFF, tone.light), 4.5)
            XCTAssertGreaterThanOrEqual(contrast(0xFFFFFF, tone.dark), 4.5)
        }
    }

    /// A second green, orange or red written elsewhere is how the window, the menu and the widgets
    /// came to have three sets of them.
    func testStatusColoursAreWrittenOnce() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let hex = try NSRegularExpression(pattern: #"0x([0-9A-Fa-f]{6})\b"#)
        let system = [".systemGreen", ".systemOrange", ".systemYellow", ".systemRed", "Color.green", "Color.orange", "Color.red", "Color.yellow"]
        // The appearance setting draws a tiny window, its three buttons included.
        let drawn = "ForEach([Color.red, .yellow, .green]"
        var found: [String] = []
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "StatusPalette.swift" {
            for (number, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated() {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") || line.contains(drawn) { continue }
                let colours = hex.matches(in: line, range: NSRange(line.startIndex..., in: line)).compactMap { Range($0.range(at: 1), in: line).flatMap { UInt32(line[$0], radix: 16) } }
                let hued = colours.contains { value in
                    let c = NSColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
                    return c.saturationComponent > 0.3 && (c.hueComponent < 0.47 || c.hueComponent > 0.94) && c.brightnessComponent > 0.3
                }
                if hued || system.contains(where: line.contains) { found.append("\(file.lastPathComponent):\(number + 1)") }
            }
        }
        XCTAssertEqual(found, [], "take it from StatusPalette (DS.ok, .warn, .fail and their fills)")
    }
}
