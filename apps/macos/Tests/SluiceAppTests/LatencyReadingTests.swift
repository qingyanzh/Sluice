import AppKit
import XCTest
import SluiceMenuKit
@testable import SluiceApp

/// The one latency reading (design-system.md 6.4, 6.7, 12.5): the nodes table and the menu bar's
/// network quality row write it the same way.
final class LatencyReadingTests: XCTestCase {
    func testTheReadingsWords() {
        XCTAssertEqual(LatencyReading(milliseconds: 120).text, "120 ms")
        XCTAssertEqual(LatencyReading(milliseconds: 120).state, .normal)
        XCTAssertEqual(LatencyReading(milliseconds: 412).text, "412 ms · 偏慢")
        XCTAssertEqual(LatencyReading(milliseconds: 412).verdict, .attention)
        XCTAssertEqual(LatencyReading(milliseconds: 620).text, "620 ms · 很慢")
        XCTAssertEqual(LatencyReading(milliseconds: 620).verdict, .problem)
        XCTAssertEqual(LatencyReading(milliseconds: -1).text, "超时")
        XCTAssertEqual(LatencyReading(milliseconds: nil).text, "—")
        XCTAssertEqual(LatencyReading(milliseconds: 120, testing: true).text, "正在测试…")
        XCTAssertNil(LatencyReading(milliseconds: nil).verdict, "no reading has no verdict colour")
    }

    /// The menu bar's quality row, now read through `LatencyReading`, is word for word and
    /// colour for colour what it was (the 12-07 implementation, kept here as the reference).
    @MainActor func testTheMenuBarReadsExactlyAsBefore() {
        func before(_ milliseconds: Int?) -> (text: String, color: NSColor) {
            guard let judged = Verdict.latency(milliseconds) else { return (DisplayFormat.none, .secondaryLabelColor) }
            if judged.verdict == .ok { return (DisplayFormat.latency(milliseconds: milliseconds), .secondaryLabelColor) }
            let text = LatencyClassification(milliseconds: milliseconds) == .timeout
                ? judged.word : "\(DisplayFormat.latency(milliseconds: milliseconds)) · \(judged.word)"
            return (text, NSColor(judged.verdict.color))
        }
        for ms in [nil, -5, -1, 0, 1, 162, 299, 300, 412, 499, 500, 501, 1_234, 12_345] as [Int?] {
            let now = MenuBarStatusItem.qualityValue(ms), old = before(ms)
            XCTAssertEqual(now.text, old.text, "\(String(describing: ms))")
            XCTAssertEqual(now.color, old.color, "\(String(describing: ms))")
        }
    }
}
