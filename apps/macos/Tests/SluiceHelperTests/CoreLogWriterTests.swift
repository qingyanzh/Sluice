import XCTest
@testable import SluiceHelper

final class CoreLogWriterTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testRotatesDuringOneRunAndBoundsBothFilesIncludingLargeWrites() throws {
        let path = try directory().appendingPathComponent("core.log").path
        let writer = try RotatingCoreLog(path: path, limit: 10)
        try writer.write(Data("0123456789abcdefghijXYZ".utf8))
        XCTAssertEqual(try String(contentsOfFile: writer.previousPath), "abcdefghij")
        XCTAssertEqual(try String(contentsOfFile: path), "XYZ")
        try writer.write(Data("1234567".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)).count, 10)
    }

    func testRecreatesDeletedFileAndDirectoryWithoutRestarting() throws {
        let dir = try directory()
        let path = dir.appendingPathComponent("logs/core.log").path
        let writer = try RotatingCoreLog(path: path)
        try writer.write(Data("before\n".utf8))
        try FileManager.default.removeItem(atPath: path)
        try writer.write(Data("after file removal\n".utf8))
        XCTAssertEqual(try String(contentsOfFile: path), "after file removal\n")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("logs"))
        try writer.write(Data("after directory removal\n".utf8))
        XCTAssertEqual(try String(contentsOfFile: path), "after directory removal\n")
    }

    func testDetectsReplacementEvenIfNewFileIsLargerAndPreservesStartupErrors() throws {
        let dir = try directory(), path = dir.appendingPathComponent("core.log").path
        try Data("old final error".utf8).write(to: URL(fileURLWithPath: path))
        let writer = try RotatingCoreLog(path: path)
        XCTAssertEqual(try String(contentsOfFile: path), "old final error", "a new run keeps the last run's errors")
        try writer.write(Data("first".utf8))
        try Data("replacement".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        try writer.write(Data(" appended".utf8))
        XCTAssertEqual(try String(contentsOfFile: path), "replacement appended")
    }

    func testRefusesSymlinkInsertedAfterCleanupAndRecoversAfterItIsRemoved() throws {
        let dir = try directory(), path = dir.appendingPathComponent("core.log").path
        let victim = dir.appendingPathComponent("victim")
        try Data("untouched".utf8).write(to: victim)
        let writer = try RotatingCoreLog(path: path)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: victim.path)
        XCTAssertThrowsError(try writer.write(Data("bad".utf8)))
        XCTAssertEqual(try String(contentsOf: victim), "untouched")
        try FileManager.default.removeItem(atPath: path)
        try writer.write(Data("recovered".utf8))
        XCTAssertEqual(try String(contentsOfFile: path), "recovered")
    }

    func testPipeCapturesBothOutputStreamsThroughEOF() throws {
        let path = try directory().appendingPathComponent("core.log").path
        let writer = try RotatingCoreLog(path: path)
        let pipe = Pipe(), process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf 'stdout\\n'; printf 'stderr\\n' >&2"]
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        try pipe.fileHandleForWriting.close()
        try drainPipe(pipe.fileHandleForReading) { try writer.write($0) }
        process.waitUntilExit()
        try pipe.fileHandleForReading.close()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOfFile: path), "stdout\nstderr\n")
    }

    /// A running core's output reaches the file at once, not after 64 KB or exit (diagnostics
    /// bundles used to miss the minutes before they were taken).
    func testOutputReachesTheFileWhileTheProcessKeepsRunning() throws {
        let path = try directory().appendingPathComponent("core.log").path
        let writer = try RotatingCoreLog(path: path)
        let pipe = Pipe(), process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf 'first line\\n'; sleep 30"]
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        addTeardownBlock { if process.isRunning { process.terminate() } }
        try pipe.fileHandleForWriting.close()
        let written = expectation(description: "first line written")
        DispatchQueue.global().async {
            try? drainPipe(pipe.fileHandleForReading) { data in
                try writer.write(data)
                if (try? String(contentsOfFile: path)) == "first line\n" { written.fulfill() }
            }
        }
        wait(for: [written], timeout: 5)
        XCTAssertTrue(process.isRunning)
        process.terminate(); process.waitUntilExit()
    }

    func testAdoptingOldUnboundedLogEnforcesBudget() throws {
        let path = try directory().appendingPathComponent("core.log").path
        try Data(repeating: 97, count: 100).write(to: URL(fileURLWithPath: path))
        let writer = try RotatingCoreLog(path: path, limit: 10)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: writer.previousPath)).count, 10)
    }

    /// Restarts append after a marker instead of rotating, so many short runs stay in the log.
    func testANewRunAppendsAfterAMarkerAndOnlySizeRotates() throws {
        let path = try directory().appendingPathComponent("core.log").path
        for run in 1...3 {
            let writer = try RotatingCoreLog(path: path, limit: 1000, runMarker: "=== run \(run) ===")
            try writer.write(Data("output \(run)\n".utf8))
        }
        XCTAssertEqual(try String(contentsOfFile: path), "=== run 1 ===\noutput 1\n\n=== run 2 ===\noutput 2\n\n=== run 3 ===\noutput 3\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("previous.log").path))
        try Data(repeating: 97, count: 1000).write(to: URL(fileURLWithPath: path))
        _ = try RotatingCoreLog(path: path, limit: 1000, runMarker: "=== full ===")
        XCTAssertEqual(try String(contentsOfFile: path), "=== full ===\n", "a full file is rotated before the new run")
    }
}
