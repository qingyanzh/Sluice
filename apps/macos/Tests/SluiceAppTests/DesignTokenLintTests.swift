import XCTest

/// The design language (`docs/design-language.md`) says every radius, button style and text
/// style comes from `DS`. This reads the app's sources and fails on a new exception, so the
/// interface cannot drift back one literal at a time.
final class DesignTokenLintTests: XCTestCase {
    private func sources() throws -> [(String, String)] {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/SluiceApp").standardized
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "DesignSystem.swift" }
        return try files.map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    /// Radii of 5 pt and more are tokens (`DS.radius`, `smallRadius`, `controlRadius`,
    /// `tagRadius`); smaller ones draw bars and thumbnails and stay as they are.
    func testCornerRadiiComeFromTokens() throws {
        let literal = try NSRegularExpression(pattern: #"cornerRadius: ([0-9]+(?:\.[0-9]+)?)"#)
        var found: [String] = []
        for (name, text) in try sources() {
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                for match in literal.matches(in: line, range: range) {
                    let value = Double((line as NSString).substring(with: match.range(at: 1))) ?? 0
                    if value >= 5 { found.append("\(name):\(number + 1)") }
                }
            }
        }
        XCTAssertEqual(found, [], "use a DS radius token")
    }

    /// Buttons use the app's styles (`glassButton`, `RoundIconStyle`, `inlineLink`, …); `.plain`
    /// stays for whole-row taps.
    func testNoSystemButtonStyles() throws {
        let forbidden = [".buttonStyle(.bordered", ".buttonStyle(.borderless", ".buttonStyle(.link", ".buttonStyle(.borderedProminent", "textFieldStyle(.roundedBorder"]
        var found: [String] = []
        for (name, text) in try sources() {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where forbidden.contains(where: line.contains) {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use the app's button and field styles")
    }

    /// Text uses `DS` type tokens; a point size of its own is only for a symbol or emoji
    /// (the line or the one before it names an `Image`, a flag, or a glyph sized from `size`).
    func testTextUsesTypeTokens() throws {
        var found: [String] = []
        for (name, text) in try sources() {
            let lines = text.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where line.contains("Text(") && line.contains(".font(.system(size:") {
                if line.contains("flag") || line.contains("emoji") || line.contains("size *") { continue }
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, ["NodeBrowser.swift:383"], "text uses a DS type token (the region-code badge is the one exception)")
    }
}
