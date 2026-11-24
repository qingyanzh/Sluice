import XCTest
@testable import SluiceApp

final class SubscriptionSkippedTests: XCTestCase {
    private func status(_ json: String) throws -> SubscriptionStatus {
        try JSONDecoder().decode(SubscriptionStatus.self, from: Data(json.utf8))
    }

    func testDecodesSkippedEntriesAndOlderCoresWithout() throws {
        let old = try status(#"{"group":"A","url":"https://a.example/sub","node_count":3,"notices":[],"change":null}"#)
        XCTAssertEqual(old.skipped, [])
        let fresh = try status(#"""
        {"group":"A","url":"https://a.example/sub","node_count":1,"notices":[],"change":null,
         "skipped":[{"name":"香港 Hy1","key":"node-type:hysteria","reason":"hysteria not supported"},
                    {"name":"日本 smux","key":"node-option:smux","reason":"unsupported YAML ss node option \"smux\""}]}
        """#)
        XCTAssertEqual(fresh.skipped.map(\.name), ["香港 Hy1", "日本 smux"])
    }

    func testExplainsByKeyWithoutRelyingOnTheParserMessage() {
        XCTAssertEqual(SkippedNode.explain("node-type:hysteria"), "暂不支持 Hysteria v1 协议")
        XCTAssertEqual(SkippedNode.explain("node-type:something"), "暂不支持 something 协议")
        XCTAssertEqual(SkippedNode.explain("node-option:smux"), "暂不支持 smux 多路复用")
        XCTAssertEqual(SkippedNode.explain("node-option:obfs"), "暂不支持 参数 obfs")
        XCTAssertEqual(SkippedNode.explain("node:invalid"), "节点参数无效")
        XCTAssertEqual(SkippedNode.explain(""), "节点参数无效")
    }

    func testReportsOnlyKeyCountsAcrossSources() throws {
        let a = try status(#"{"group":"A","url":"u","node_count":0,"notices":[],"change":null,"skipped":[{"name":"n1","key":"node-type:hysteria","reason":"r"},{"name":"n2","key":"node-type:hysteria","reason":"r"}]}"#)
        let b = try status(#"{"group":"B","url":"v","node_count":0,"notices":[],"change":null,"skipped":[{"name":"secret-name","key":"node-option:smux","reason":"secret.example"}]}"#)
        let counts = SkippedNode.reportCounts([a, b])
        XCTAssertEqual(counts, ["node-type:hysteria": 2, "node-option:smux": 1])
    }
}

final class PolicyGroupNoteTests: XCTestCase {
    func testRegionsUnavailableNoteNamesWhatIsLeftAndOlderCoresHaveNone() throws {
        let decode = { (json: String) in try JSONDecoder().decode(PolicyGroup.self, from: Data(json.utf8)) }
        let ai = try decode(#"{"group":"@Sluice%20模板/group/AI","type":"select","selected":"默认出口","note":"regions-unavailable","options":[{"name":"默认出口","latency_ms":null}]}"#)
        XCTAssertTrue(ai.noteText?.contains("只能经由 默认出口") == true, ai.noteText ?? "nil")
        let old = try decode(#"{"group":"AI","type":"select","selected":"美国","options":[{"name":"美国","latency_ms":null}]}"#)
        XCTAssertNil(old.noteText)
        let unknown = try decode(#"{"group":"AI","type":"select","selected":"美国","note":"something-new","options":[]}"#)
        XCTAssertNil(unknown.noteText)
    }
}
