import XCTest
@testable import SluiceApp

final class CoreLogTailTests: XCTestCase {
    private func logFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("core.log")
    }

    func testLargeBacklogResumesAtBoundedTailAndMarksGap() throws {
        let file = try logFile()
        let data = Data(String(repeating: "historical log line\n", count: 100_000).utf8) + Data("most recent\n".utf8)
        try data.write(to: file)
        var tail = CoreLogTail()
        let result = tail.read(path: file.path)
        XCTAssertTrue(result.skipped)
        XCTAssertEqual(result.lines.last, "most recent")
        XCTAssertLessThanOrEqual(result.lines.count, 2000)
        XCTAssertEqual(tail.offset, UInt64(data.count))
        XCTAssertTrue(tail.read(path: file.path).lines.isEmpty)
    }

    func testRotationTruncationAndMissingFileResetCursorAndPartialLine() throws {
        let file = try logFile()
        try Data("old\npartial".utf8).write(to: file)
        var tail = CoreLogTail()
        XCTAssertEqual(tail.read(path: file.path).lines, ["old"])
        try FileManager.default.removeItem(at: file)
        XCTAssertTrue(tail.read(path: file.path).lines.isEmpty)
        try Data("new file with more bytes than before\n".utf8).write(to: file)
        let replacement = tail.read(path: file.path)
        XCTAssertTrue(replacement.skipped)
        XCTAssertEqual(replacement.lines, ["new file with more bytes than before"])
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: 0)
        try writer.write(contentsOf: Data("short\n".utf8)); try writer.close()
        let truncated = tail.read(path: file.path)
        XCTAssertTrue(truncated.skipped)
        XCTAssertEqual(truncated.lines, ["short"])
    }

    func testIncrementalSplittingPreservesUTF8AndBoundsUnterminatedLine() {
        let bytes = Data("第一行\n第二行\n".utf8)
        var splitter = CoreLogLines(), lines: [String] = []
        for byte in bytes { lines += splitter.append(Data([byte])) }
        XCTAssertEqual(lines, ["第一行", "第二行"])
        XCTAssertTrue(splitter.append(Data(repeating: 97, count: 4 * CoreLogLines.maxLineBytes)).isEmpty)
        XCTAssertEqual(splitter.partial.count, CoreLogLines.maxLineBytes)
        let truncated = splitter.append(Data("\nnext\n".utf8))
        XCTAssertTrue(truncated.first?.hasSuffix("[日志行过长，已截断]") == true)
        XCTAssertEqual(truncated.last, "next")
    }

    func testLinearSplitHandlesManyShortLinesAndFlushesFinalError() throws {
        var splitter = CoreLogLines()
        XCTAssertEqual(splitter.append(Data(String(repeating: "a\n", count: 100_000).utf8)).count, 100_000)
        let file = try logFile()
        try Data("first\nerror: final startup failure".utf8).write(to: file)
        var tail = CoreLogTail()
        XCTAssertEqual(tail.read(path: file.path, flush: true).lines, ["first", "error: final startup failure"])
    }
}
