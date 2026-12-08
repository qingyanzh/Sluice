import XCTest
@testable import SluiceApp

/// Strings built with interpolation (`L("覆盖 \(n) 个应用 · \(m) 个域名")`) are translated by
/// template (`Localization.Table`). `scripts/ui/impact.py` cannot check them (it skips every
/// literal with `\(`), so the English guard page showed “共 0 次” and “覆盖 0 个应用 · 2 domains”
/// (found in the test VM, 2026-12-07). These two checks close that class.
final class InterpolatedLocalizationTests: XCTestCase {
    private static let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func englishKeys() throws -> [String: String] {
        let url = Self.app.appendingPathComponent("Localization/en.lproj/Localizable.strings")
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
    }

    /// A whole-line template wins over translating only some of its “ · ” parts.
    func testATemplateForTheWholeLineBeatsAPartialSplit() {
        let table = Localization.Table([
            "覆盖 %lld 个应用 · %lld 个域名": "Covers %lld apps · %lld domains",
            "%lld 个域名": "%lld domains",
            "系统代理": "System Proxy", "已开启": "On",
        ])
        XCTAssertEqual(table.lookup("覆盖 0 个应用 · 2 个域名"), "Covers 0 apps · 2 domains")
        XCTAssertEqual(table.lookup("系统代理 · 已开启"), "System Proxy · On", "parts that all translate still join")
        XCTAssertEqual(table.lookup("系统代理 · 未知的话"), "System Proxy · 未知的话", "no template: the parts that translate still do")
        let nodes = Localization.Table(["%lld 个节点": "%lld nodes", "%@ 个节点": "%@ nodes"])
        XCTAssertEqual(nodes.lookup("香港 01 · 3 个节点"), "香港 01 · 3 nodes", "a user's Chinese name keeps its part; a one-part template does not swallow the line")
        let cased = Localization.Table(["%@ 个请求": "%@ requests", "%lld 个请求": "%lld Requests"])
        XCTAssertEqual(cased.lookup("12 个请求"), "12 requests", "equal templates: the same one every launch")
    }

    /// Every `L("…\(x)…")` with Chinese in it has an English key for its shape (any placeholder
    /// in each `\(…)`), so `L` can translate it by template.
    func testEveryInterpolatedStringHasAnEnglishTemplate() throws {
        let specifier = try NSRegularExpression(pattern: "%(?:\\d+\\$)?(?:@|lld|ld|d|u|llu|f|\\.\\d+f)")
        let shapes = Set(try englishKeys().keys.map {
            specifier.stringByReplacingMatches(in: $0, range: NSRange($0.startIndex..., in: $0), withTemplate: "\u{0}")
        })
        let sources = Self.app.appendingPathComponent("Sources/SluiceApp")
        var missing: [String] = []
        for case let url as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)! where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            // `appHelp` translates its text with `L` too.
            for (line, shape) in Self.interpolatedLiterals(in: text, after: "L(\"") + Self.interpolatedLiterals(in: text, after: ".appHelp(\"")
            where shape.unicodeScalars.contains(where: Localization.isIdeograph) && !shapes.contains(shape) {
                missing.append("\(url.lastPathComponent):\(line): \(shape.replacingOccurrences(of: "\u{0}", with: "%@"))")
            }
        }
        XCTAssertEqual(missing, [], "add these to Localization/en.lproj/Localizable.strings")
    }

    /// The string literals right after `prefix` that interpolate, each as its text with every
    /// `\(…)` (nested parentheses and string literals included) replaced by NUL.
    static func interpolatedLiterals(in text: String, after prefix: String) -> [(Int, String)] {
        let chars = Array(text), needle = Array(prefix)
        var out: [(Int, String)] = [], i = 0, line = 1
        while i < chars.count {
            if chars[i] == "\n" { line += 1 }
            guard i + needle.count <= chars.count, Array(chars[i..<i + needle.count]) == needle,
                  i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_") else { i += 1; continue }
            var j = i + needle.count, shape = "", interpolates = false, closed = false
            while j < chars.count {
                let c = chars[j]
                if c == "\\", j + 1 < chars.count, chars[j + 1] == "(" {
                    interpolates = true
                    var depth = 0, k = j + 1, inString = false
                    while k < chars.count {
                        let d = chars[k]
                        if inString { if d == "\\" { k += 2; continue }; if d == "\"" { inString = false } }
                        else if d == "\"" { inString = true }
                        else if d == "(" { depth += 1 }
                        else if d == ")" { depth -= 1; if depth == 0 { break } }
                        k += 1
                    }
                    shape.append("\u{0}"); j = k + 1; continue
                }
                if c == "\\", j + 1 < chars.count { shape.append(chars[j + 1] == "n" ? "\n" : chars[j + 1]); j += 2; continue }
                if c == "\"" { closed = true; break }
                if c == "\n" { break }
                shape.append(c); j += 1
            }
            if closed, interpolates { out.append((line, shape)) }
            i = j + 1
        }
        return out
    }

    /// The notification list's level words (`AppEventLevel.title`) reach `L` as plain strings, so
    /// no literal scan sees them: “警告 · Current” in the English list (test VM, 2026-12-07).
    func testEveryEventLevelHasEnglish() throws {
        let keys = try englishKeys()
        for level in [AppEventLevel.info, .status, .warning, .error, .critical] {
            XCTAssertNotNil(keys[level.title], level.title)
        }
    }
}
