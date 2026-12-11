import SluiceMenuKit
import XCTest
@testable import SluiceApp

final class LatencyTests: XCTestCase {
    func testLatencyClassificationBoundaries() {
        let cases: [(Int?, LatencyClassification)] = [
            (nil, .untested), (-1, .timeout), (Int.min, .timeout), (LatencyValue.noRoundTrip, .noRoundTrip),
            (0, .good), (42, .good), (99, .good),
            (100, .ok), (150, .ok), (199, .ok),
            (200, .slow), (500, .slow), (Int.max, .slow),
        ]
        for (milliseconds, expected) in cases {
            XCTAssertEqual(LatencyClassification(milliseconds: milliseconds), expected, "\(String(describing: milliseconds))")
        }
    }

    func testLatencyLabelsDistinguishUntestedTimeoutAndMeasured() {
        XCTAssertEqual(latencyText(nil), "未测试")
        XCTAssertEqual(latencyText(-1), "失败")
        XCTAssertEqual(latencyText(0), "0 ms")
        XCTAssertEqual(latencyText(500), "500 ms")
        XCTAssertEqual(latencyText(LatencyValue.noRoundTrip), "—")
    }

    /// The one place a test becomes the latency shown: the round trip; a pass without one is
    /// its own value, never the first response; an older core's single figure stands.
    func testTheShownLatencyIsTheRoundTrip() throws {
        func decode(_ json: String) throws -> NodeTestResult { try JSONDecoder().decode(NodeTestResult.self, from: Data(json.utf8)) }
        let full = try decode(#"{"node":"HK","outbound":"HK","ok":true,"connect_ms":30,"first_response_ms":180,"rtt_ms":45,"rtt_unavailable":null,"latency_ms":180,"status":204,"error":null}"#)
        XCTAssertEqual(full.shownLatency, 45)
        XCTAssertEqual(full.firstResponseMs, 180)
        let closed = try decode(#"{"node":"HK","outbound":"HK","ok":true,"connect_ms":30,"first_response_ms":180,"rtt_ms":null,"rtt_unavailable":"Connection: close","latency_ms":180,"status":204,"error":null}"#)
        XCTAssertEqual(closed.shownLatency, LatencyValue.noRoundTrip)
        let failed = try decode(#"{"node":"HK","outbound":null,"ok":false,"connect_ms":null,"first_response_ms":null,"rtt_ms":null,"rtt_unavailable":null,"latency_ms":null,"status":null,"error":"refused"}"#)
        XCTAssertEqual(failed.shownLatency, LatencyValue.failed)
        let old = try decode(#"{"node":"HK","outbound":"HK","ok":true,"connect_ms":30,"latency_ms":180,"status":204,"error":null}"#)
        XCTAssertEqual(old.shownLatency, 180, "a core before the three readings")
    }

    func testGroupOptionsCarryTheRoundTripAndTheGroupsBasis() throws {
        let json = """
            {"group":"Auto","type":"url-test","selected":"HK","tolerance":100,"latency_metric":"rtt","options":[
                {"name":"HK","ok":true,"connect_ms":20,"first_response_ms":160,"rtt_ms":40,"rtt_unavailable":null,"latency_ms":160,"error":null},
                {"name":"JP","ok":true,"connect_ms":20,"first_response_ms":160,"rtt_ms":null,"rtt_unavailable":"closed","latency_ms":160,"error":null},
                {"name":"US","ok":false,"connect_ms":null,"first_response_ms":null,"rtt_ms":null,"rtt_unavailable":null,"latency_ms":-1,"error":"refused"},
                {"name":"SG","ok":null,"connect_ms":null,"first_response_ms":null,"rtt_ms":null,"rtt_unavailable":null,"latency_ms":null,"error":null}
            ]}
            """
        let group = try JSONDecoder().decode(PolicyGroup.self, from: Data(json.utf8))
        XCTAssertEqual(group.options.map(\.latencyMs), [40, LatencyValue.noRoundTrip, LatencyValue.failed, nil])
        XCTAssertEqual(group.options[1].rttUnavailable, "closed")
        XCTAssertEqual(group.latencyMetric, "rtt")
        XCTAssertEqual(PolicyGroupContext.selectionBasis(group), "往返延迟 · 容差 100 ms")
        // A group test's option becomes a test of that option with the same readings.
        let test = NodeTestResult(group.options[0], testURL: "u")
        XCTAssertEqual(test.shownLatency, 40)
        XCTAssertEqual(NodeTestResult(group.options[1], testURL: nil).shownLatency, LatencyValue.noRoundTrip)
        XCTAssertEqual(NodeTestResult(group.options[2], testURL: nil).shownLatency, LatencyValue.failed)
        // Passed without a round trip counts as available.
        XCTAssertEqual(NodeVerdicts(group.options.map(\.latencyMs)), NodeVerdicts([1, 1, -1, nil]))
    }

    func testOnlySelectGroupsAllowManualSwitching() throws {
        for type in ["select", "url-test", "fallback", "load-balance"] {
            let json = """
                {"group":"Proxy","type":"\(type)","selected":"HK","options":[
                    {"name":"HK","latency_ms":45},{"name":"US","latency_ms":-1},
                    {"name":"JP","latency_ms":null}
                ]}
                """
            let group = try JSONDecoder().decode(PolicyGroup.self, from: Data(json.utf8))
            XCTAssertEqual(group.isSelectable, type == "select")
            XCTAssertEqual(group.selected, "HK")
            XCTAssertEqual(group.options.map { LatencyClassification(milliseconds: $0.latencyMs) }, [.good, .timeout, .untested])
        }
    }
}
