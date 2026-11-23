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

extension GroupTestStreamTests {
    func testSilentProbeCancellationAndDeadlineKillAndReapTheChild() async throws {
        for cancel in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let binary = root.appendingPathComponent("probe"), pidFile = root.appendingPathComponent("pid")
            let script = "#!/bin/sh\ntrap '' TERM\nprintf '%s' \"$$\" > '\(pidFile.path)'\nwhile :; do :; done\n"
            try script.write(to: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            let started = ContinuousClock.now
            let task = Task { try await GroupProbeStream.run(binary: binary, config: "unused", group: "unused", timeout: cancel ? 10 : 2) { _ in } }
            while !FileManager.default.fileExists(atPath: pidFile.path), started.duration(to: .now) < .seconds(2) { try await Task.sleep(for: .milliseconds(10)) }
            if cancel { task.cancel() }
            do { _ = try await task.value; XCTFail("silent probe must stop") }
            catch {
                if cancel { XCTAssertTrue(error is CancellationError) }
                if !FileManager.default.fileExists(atPath: pidFile.path) { XCTFail("probe failed before launch: \(error)") }
            }
            XCTAssertLessThan(started.duration(to: .now), .seconds(5))
            let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile)))
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
        }
    }
}
