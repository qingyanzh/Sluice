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

    /// Each segment of `GlassSegmented` takes all the width it is offered, so a call without a
    /// width of its own stretches across its whole row (the profile page's 概况 / 配置文本 did).
    /// Every call states one: a fixed width, a maximum, or `maxWidth: .infinity` where filling a
    /// column is meant.
    func testSegmentedControlsHaveAWidth() throws {
        var found: [String] = []
        for (name, text) in try sources() {
            let lines = text.components(separatedBy: "\n")
            for (number, line) in lines.enumerated() where line.contains("GlassSegmented(") && !line.contains("struct GlassSegmented") {
                let following = lines[number..<min(lines.count, number + 4)].joined(separator: "\n")
                if !following.contains(".frame(width:") && !following.contains(".frame(maxWidth:") { found.append("\(name):\(number + 1)") }
            }
        }
        XCTAssertEqual(found, [], "give GlassSegmented a width")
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

    /// An icon-only button has a spoken name: `actionHelp` (name and tooltip) or an
    /// `accessibilityLabel`. `appHelp` only adds a hint, so VoiceOver would read the symbol's
    /// name ("minus circle fill").
    func testIconOnlyButtonsHaveAName() throws {
        let iconLabel = try NSRegularExpression(pattern: #"label:\s*\{\s*Image\(systemName:[^\n]*?\)[^}\n]*\}"#)
        var found: [String] = []
        for (name, text) in try sources() {
            let ns = text as NSString
            for match in iconLabel.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let end = match.range.location + match.range.length
                let after = ns.substring(with: NSRange(location: end, length: min(320, ns.length - end)))
                if after.contains("actionHelp") || after.contains("accessibilityLabel") { continue }
                let before = ns.substring(to: match.range.location)
                if before.suffix(400).contains("accessibilityLabel") { continue }
                found.append("\(name):\(before.components(separatedBy: "\n").count)")
            }
        }
        XCTAssertEqual(found, [], "name icon-only buttons with actionHelp or accessibilityLabel")
    }

    /// Text fields with a placeholder use `QuietTextField`: macOS ignores a prompt's colour on an
    /// unfocused field and draws it nearly as bright as text.
    func testPromptedFieldsUseQuietTextField() throws {
        var found: [String] = []
        for (name, text) in try sources() where name != "Components.swift" {
            for (number, line) in text.components(separatedBy: "\n").enumerated() where line.contains("TextField(") && line.contains("prompt:") && !line.contains("QuietTextField(") {
                found.append("\(name):\(number + 1)")
            }
        }
        XCTAssertEqual(found, [], "use QuietTextField for a field with a placeholder")
    }
}
