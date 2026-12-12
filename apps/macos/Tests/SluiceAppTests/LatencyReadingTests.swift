import AppKit
import XCTest
import SluiceMenuKit
@testable import SluiceApp

/// The one latency reading (design-system.md 6.4, 6.7, 12.5): the nodes table and the menu bar's
/// network quality row write it the same way.
final class LatencyReadingTests: XCTestCase {
    func testTheReadingsWords() {
        // Round-trip bands, 2026-12-11: under 100 ms normal, under 200 ms slower, then slow.
        XCTAssertEqual(LatencyReading(milliseconds: 42).text, "42 ms")
        XCTAssertEqual(LatencyReading(milliseconds: 42).state, .normal)
        XCTAssertEqual(LatencyReading(milliseconds: 142).text, "142 ms")
        XCTAssertEqual(LatencyReading(milliseconds: 142).verdict, .attention)
        XCTAssertEqual(LatencyReading(milliseconds: 260).text, "260 ms")
        XCTAssertEqual(LatencyReading(milliseconds: 260).verdict, .problem)
        // Passed without a round trip: a dash, not a failure and not untested.
        XCTAssertEqual(LatencyReading(milliseconds: LatencyValue.noRoundTrip).text, "—")
        XCTAssertEqual(LatencyReading(milliseconds: LatencyValue.noRoundTrip).state, .noRoundTrip)
        XCTAssertNil(LatencyReading(milliseconds: LatencyValue.noRoundTrip).verdict)
        XCTAssertEqual(LatencyReading(milliseconds: -1).text, "失败")
        XCTAssertEqual(LatencyReading(milliseconds: nil).text, "—")
        // Testing again keeps the last reading, dimmed (6.4); with none it says it is measuring.
        XCTAssertEqual(LatencyReading(milliseconds: 120, testing: true).text, "120 ms")
        XCTAssertTrue(LatencyReading(milliseconds: 120, testing: true).refreshing)
        XCTAssertEqual(LatencyReading(milliseconds: nil, testing: true).text, "正在测试…")
        XCTAssertFalse(LatencyReading(milliseconds: nil, testing: true).refreshing)
        XCTAssertNil(LatencyReading(milliseconds: nil).verdict, "no reading has no verdict colour")
    }

    /// A test that did not pass reads "失败" whatever went wrong (2026-12-11); the cause is the
    /// inspector's 原因 row, said precisely (a refused connection is not a timeout).
    /// "—" says why it has no figure: the core's state while it does not run, else untested.
    func testNoReadingSaysWhy() {
        XCTAssertEqual(LatencyCell.help(LatencyReading(milliseconds: nil), absence: L("内核未运行")), String(format: L("%@，暂无延迟读数"), L("内核未运行")))
        XCTAssertEqual(LatencyCell.help(LatencyReading(milliseconds: nil), absence: nil), L("尚未测试延迟"))
        XCTAssertEqual(LatencyCell.help(LatencyReading(milliseconds: 120), absence: L("内核未运行")), "120 ms", "a reading keeps its own words")
    }

    @MainActor func testAFailedTestReadsFailedAndKeepsItsReason() {
        XCTAssertEqual(Verdict.latency(-1)?.word, L("失败"))
        XCTAssertEqual(MenuBarStatusItem.latencyBadge(-1, testing: false), .latency(L("失败"), -1))
        XCTAssertEqual(NodeTestFailure.reason("connect to 203.0.113.6:1080: deadline has elapsed"), L("连接超时"))
        XCTAssertEqual(NodeTestFailure.reason("connect to upstream proxy: connect to 127.0.0.1:1099: Connection refused (os error 61)"), L("连接被拒绝"))
    }

    /// The menu bar's 网络质量 row is a node reading: the latency badge every node row has
    /// (12-12, user: “网络质量设计成和延迟一样”), its colour from the same thresholds.
    @MainActor func testTheMenuBarQualityIsALatencyBadge() {
        for ms in [nil, -5, -1, 1, 162, 299, 300, 412, 1_234] as [Int?] {
            XCTAssertEqual(MenuBarStatusItem.latencyBadge(ms, testing: false), .latency(LatencyReading(milliseconds: ms).text, ms), "\(String(describing: ms))")
        }
        // Passed without a round trip: the neutral dot, apart from never tested.
        XCTAssertNotEqual(MenuBarStatusItem.latencyBadge(LatencyValue.noRoundTrip, testing: false), MenuBarStatusItem.latencyBadge(nil, testing: false))
    }
}
