import XCTest
@testable import SluiceApp

/// Every reason the core's egress guard writes on a decision (`src/router/guard.rs`; `src/guard.rs`
/// only matches fragments of them) has Chinese words in `ConnectionNote.guardText`, the one owner.
/// The interface once showed “出口守护: Proxy sends it directly (rule FINAL)”, the core's English.
final class GuardReasonWordsTests: XCTestCase {
    /// Sample values for the placeholders the core fills in.
    private let samples: [String: String] = [
        "node": "HK 01", "ips": "203.0.113.9", "ranges": "198.51.100.0/28", "label": "Proxy", "capability": "unsupported",
        "what": "a public DNS-over-HTTPS service",
    ]

    private func reasons() throws -> [String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var out: [String] = []
        for file in ["src/router/guard.rs", "src/guard.rs"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            // Test modules are not reasons the core writes.
            let body = text.components(separatedBy: "#[cfg(test)]\nmod ").first ?? text
            let literal = try NSRegularExpression(pattern: #""((?:[^"\\]|\\.)*)""#)
            for line in body.split(separator: "\n").map(String.init) {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"), !code.contains("warn!("), !code.contains("debug!("), !code.contains("info!("),
                      code.contains("guard_reject(") || code.contains("Note::new(\"guard\")") || code.contains("=> format!(")
                        || code.contains("let reason = format!(") || code.hasPrefix("\"guarded ") || code.hasPrefix("} else if") && code.contains("\"guarded ")
                else { continue }
                for m in literal.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                    let raw = String(line[Range(m.range(at: 1), in: line)!])
                    // Only sentences: not the note's kind or a JSON key.
                    guard raw.contains(" ") else { continue }
                    out.append(raw)
                }
            }
        }
        return out
    }

    private func filled(_ template: String) -> String {
        let placeholder = try! NSRegularExpression(pattern: #"\{([a-z_]*)[^}]*\}"#)
        var text = template
        while let m = placeholder.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) {
            let name = String(text[Range(m.range(at: 1), in: text)!])
            text.replaceSubrange(Range(m.range, in: text)!, with: samples[name] ?? "FINAL")
        }
        return text
    }

    func testEveryGuardReasonHasChineseWords() throws {
        let all = try reasons()
        XCTAssertGreaterThan(all.count, 12, "the scan must see the guard's reasons: \(all)")
        for template in all {
            let reason = filled(template)
            let words = ConnectionNote.guardWords(reason)
            XCTAssertNotNil(words, "no words for the core's reason “\(template)”")
            if let words {
                XCTAssertTrue(words.hasPrefix("出口守护"), words)
                XCTAssertFalse(words.contains(": "), "localized colon: \(words)")
            }
        }
        XCTAssertEqual(ConnectionNote.guardText("Proxy sends it directly (rule FINAL)"), "出口守护拦截：Proxy 直连发出（规\u{2060}则\u{00A0}FINAL）", "the rule keeps to one line")
    }
}
