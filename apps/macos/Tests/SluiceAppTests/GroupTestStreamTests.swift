import XCTest
@testable import SluiceApp

final class GroupTestStreamTests: XCTestCase {
    func testSplitUTF8FramesPublishEachResultAndKeepFinalConfigOrder() throws {
        let frames = """
        {"kind":"result","name":"日本","latency_ms":123,"error":null,"test_url":"https://example.test/check"}
        {"kind":"result","name":"香港","latency_ms":null,"error":"超时"}
        {"kind":"complete","tested":"Proxy","selected":"日本","results":[{"name":"香港","latency_ms":null,"error":"超时"},{"name":"日本","latency_ms":123}]}
        """
        var parser = GroupTestStreamParser()
        var names: [String] = []
        for byte in frames.utf8 {
            if let event = try parser.append(byte), case .result(let option, _) = event { names.append(option.name) }
        }
        XCTAssertEqual(names, ["日本", "香港"])
        guard case .complete(let result) = try parser.finish() else { return XCTFail("The last frame must complete the group") }
        XCTAssertEqual(result.results.map(\.name), ["香港", "日本"])
        XCTAssertEqual(result.selected, "日本")
        XCTAssertNil(try parser.finish())
    }

    func testInvalidResultFrameIsNotReportedAsSuccessfulCompletion() throws {
        var parser = GroupTestStreamParser()
        for byte in #"{"kind":"result","name":"HK","latency_ms":17}"#.utf8 { _ = try parser.append(byte) }
        guard case .result(let value, _) = try parser.finish() else { return XCTFail("Expected an individual result") }
        XCTAssertEqual(value.latencyMs, 17)
        var invalid = GroupTestStreamParser()
        for byte in #"{"kind":"unknown"}"#.utf8 { _ = try invalid.append(byte) }
        XCTAssertThrowsError(try invalid.finish())
    }
}
