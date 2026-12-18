import SluiceMenuKit
import XCTest
@testable import SluiceApp

/// The nodes page's status line reads the one latency judgement every page uses (`Verdict.latency`).
@MainActor final class NodeVerdictsTests: XCTestCase {
    /// Counts say only whether nodes answer (2026-12-11): a slow node is available; its speed
    /// is the reading's colour, never a counted word.
    func testCountsSayOnlyWhetherNodesAnswer() {
        let counts = NodeVerdicts([120, 299, 300, 499, 500, 720, -1, nil, nil])
        XCTAssertEqual(counts.available, 6)
        XCTAssertEqual(counts.failed, 1)
        XCTAssertEqual(counts.untested, 2)
    }

    /// The only latency word left is 失败; a failed test is counted where its reading says it.
    func testOnlyATimeoutHasAWord() {
        for ms in stride(from: -1, through: 900, by: 25) {
            let judged = Verdict.latency(ms)
            XCTAssertEqual(judged?.word != nil, ms < 0, "\(ms) ms")
            XCTAssertEqual(NodeVerdicts([ms]).failed == 1, LatencyReading(milliseconds: ms).text == L("失败"), "\(ms) ms")
        }
    }

    func testNothingTestedHasNoVerdicts() {
        let counts = NodeVerdicts([nil, nil])
        XCTAssertEqual(counts.available + counts.failed, 0)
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

    /// A pass without a round trip answers: the source's "N / M 可用" and the status line count it
    /// alike (the source row once counted only figures, 3 / 5 beside a status line of 4), and it
    /// sorts after the figures, before the untested.
    func testAPassWithoutARoundTripCountsAsAvailableEverywhere() {
        let rows = [34, LatencyValue.noRoundTrip, -1, nil, 266].enumerated().map { index, ms in
            NodeRow(record: NodeRecord(line: "N\(index) = trojan, h, 443, password=x", id: "\(index)", section: "Proxy"), latency: ms, testing: false, region: "")
        }
        let section = NodeTableSection(id: "proxy", title: "仅此配置", rows: rows)
        XCTAssertEqual(NodeSourceAvailability.text(section), "3 / 5 可用")
        XCTAssertEqual(NodeVerdicts(rows.map(\.latency)).available, 3)
        XCTAssertEqual(rows.sorted(using: NodeSort.comparators("latency")).map(\.latency), [34, 266, LatencyValue.noRoundTrip, nil, -1])
    }
}
