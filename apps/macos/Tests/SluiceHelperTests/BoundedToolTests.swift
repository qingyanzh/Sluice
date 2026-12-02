import Foundation
import XCTest
@testable import SluiceHelper

final class BoundedToolTests: XCTestCase {
    func testSleepIsTerminatedAtTheDeadline() {
        let before = ProcessInfo.processInfo.systemUptime
        let result = BoundedTool.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.05)
        XCTAssertNotEqual(result.0, 0)
        XCTAssertTrue(result.1.contains("timed out"), result.1)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - before, 1.5)
    }

    func testStdinIsFedWhileOutputIsDrainedAndThenClosed() {
        let payload = String(repeating: "0123456789abcdef", count: 16 * 1024)
        let result = BoundedTool.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], input: payload)
        XCTAssertEqual(result.0, 0, result.1)
        XCTAssertEqual(result.1, payload)
        let empty = BoundedTool.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], timeout: 0.5)
        XCTAssertEqual(empty.0, 0, empty.1)
        XCTAssertEqual(empty.1, "")
    }

    func testBothOutputStreamsCannotDeadlockOnFullPipes() {
        let script = "i=0; while [ $i -lt 10000 ]; do printf 'stdout\\n'; printf 'stderr\\n' >&2; i=$((i + 1)); done"
        let result = BoundedTool.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], timeout: 3)
        XCTAssertEqual(result.0, 0, result.1)
        XCTAssertEqual(result.1.components(separatedBy: "stdout\n").count - 1, 10000)
        XCTAssertEqual(result.1.components(separatedBy: "stderr\n").count - 1, 10000)
    }

    func testUnlimitedOutputFailsWithBoundedMemory() {
        let result = BoundedTool.run(executable: URL(fileURLWithPath: "/usr/bin/yes"), arguments: ["fixture"], timeout: 2)
        XCTAssertNotEqual(result.0, 0)
        XCTAssertTrue(result.1.contains("output limit exceeded"), String(result.1.suffix(150)))
        XCTAssertLessThanOrEqual(result.1.utf8.count, BoundedTool.outputLimit + 100)
    }

    func testClosedStdinCannotSignalTheHelperOrSilentlyTruncateInput() {
        let result = BoundedTool.run(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [],
                                     input: String(repeating: "x", count: BoundedTool.inputLimit))
        XCTAssertNotEqual(result.0, 0)
        XCTAssertTrue(result.1.contains("input"), result.1)
    }

    func testInvalidRequestsNeverRunAProgram() {
        XCTAssertNotEqual(BoundedTool.run(executable: URL(fileURLWithPath: "/bin/true"), arguments: [], timeout: 0).0, 0)
        XCTAssertNotEqual(BoundedTool.run(executable: URL(fileURLWithPath: "/bin/true"), arguments: [], timeout: .nan).0, 0)
        XCTAssertNotEqual(BoundedTool.run(executable: URL(fileURLWithPath: "/does-not-exist"), arguments: []).0, 0)
        XCTAssertNotEqual(BoundedTool.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                         input: String(repeating: "x", count: BoundedTool.inputLimit + 1)).0, 0)
    }
}
