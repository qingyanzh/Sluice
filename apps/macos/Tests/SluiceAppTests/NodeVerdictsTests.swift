import XCTest
@testable import SluiceApp

/// The nodes page's status line reads the one latency judgement every page uses (`Verdict.latency`).
final class NodeVerdictsTests: XCTestCase {
    func testCountsEachVerdictOnce() {
        let counts = NodeVerdicts([120, 299, 300, 499, 500, 720, -1, nil, nil])
        XCTAssertEqual(counts.normal, 2)
        XCTAssertEqual(counts.slow, 2)
        XCTAssertEqual(counts.verySlow, 2, "500 ms and over is 过慢 here as on every other page")
        XCTAssertEqual(counts.failed, 1)
        XCTAssertEqual(counts.untested, 2)
    }

    /// The page's counts and the colour of its readings come from the same judgement: every
    /// latency counted as slow reads in the attention colour, every very slow one in the problem's
    /// (the reading carries no word, 2026-12-11).
    func testCountsAgreeWithTheReadingsColour() {
        for ms in stride(from: 0, through: 900, by: 25) {
            let counts = NodeVerdicts([ms])
            let reading = LatencyReading(milliseconds: ms)
            XCTAssertEqual(counts.slow == 1, reading.verdict == .attention, "\(ms) ms")
            XCTAssertEqual(counts.verySlow == 1, reading.verdict == .problem, "\(ms) ms")
        }
    }

    func testNothingTestedHasNoVerdicts() {
        let counts = NodeVerdicts([nil, nil])
        XCTAssertEqual(counts.normal + counts.slow + counts.verySlow + counts.failed, 0)
        XCTAssertEqual(counts.untested, 2)
    }

    /// A header sort and the 筛选 menu's order are one stored value; latency sorts the failed last.
    func testSortRoundTripsAndLatencyPutsFailuresLast() {
        for key in ["original", "latency", "latency-desc", "name", "name-desc", "kind", "region-desc", "server"] {
            XCTAssertEqual(NodeSort.key(for: NodeSort.comparators(key)), key)
        }
        let rows = [-1, nil, 300, 40].enumerated().map { index, ms in
            NodeRow(record: NodeRecord(line: "N\(index) = trojan, h, 443, password=x", id: "\(index)", section: "Proxy"), latency: ms, testing: false, region: "")
        }
        XCTAssertEqual(rows.sorted(using: NodeSort.comparators("latency")).map(\.latency), [40, 300, nil, -1])
        XCTAssertEqual(NodeSort.menuChoice("latency-desc"), "", "a descending header sort is not one of the menu's three")
    }
}
