import Synchronization
import XCTest
@testable import SluiceHelper

final class CoreLogWriterTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Tests are not root: flags are recorded instead of set.
    private let calls = LockedCalls()
    private var recorded: LogProtection { .recording(into: calls) }

    private func archives(_ dir: URL, _ stream: String = "core") -> [String] {
        LogArchive.list(in: dir.path, stream: stream).map(\.name)
    }

    private func gunzip(_ file: URL) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        p.arguments = ["-dc", file.path]
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "gzip must read the archive")
        return String(decoding: data, as: UTF8.self)
    }

    func testRotatesIntoGzipArchivesDuringOneRunIncludingLargeWrites() throws {
        let dir = try directory(), path = dir.appendingPathComponent("core.log").path
        let writer = try RotatingCoreLog(path: path, limit: 10, protection: recorded)
        try writer.write(Data("0123456789abcdefghijXYZ".utf8))
        let names = archives(dir)
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(try names.map { try gunzip(dir.appendingPathComponent($0)) }, ["0123456789", "abcdefghij"])
        XCTAssertTrue(names.allSatisfy { $0.hasPrefix("core-") && $0.hasSuffix(".log.gz") })
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "XYZ")
        try writer.write(Data("1234567".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)).count, 10)
    }

    func testFolderArchivesAndCurrentFileAreProtectedAndLiftedOnlyAroundARemoval() throws {
        let dir = try directory(), path = dir.appendingPathComponent("core.log").path
        let writer = try RotatingCoreLog(path: path, limit: 10, protection: recorded)
        try writer.write(Data("0123456789X".utf8))
        let archive = dir.appendingPathComponent(archives(dir)[0]).path
        let all = calls.all
        XCTAssertTrue(all.contains { $0.path == dir.path && $0.kind == .folder }, "the folder is append-only")
        XCTAssertTrue(all.contains { $0.path == archive && $0.kind == .archive }, "each archive is immutable")
        XCTAssertTrue(all.contains { $0.path == path && $0.kind == .current }, "the current file is append-only")
        XCTAssertFalse(all.contains { $0.path == archive && $0.kind == .none }, "a kept archive is never lifted")
        // The only lifts: the current file and the folder, right before the file is archived and removed,
        // and the folder put back right after.
        let lifted = all.enumerated().filter { $0.element.kind == .none }
        XCTAssertEqual(lifted.map(\.element.path), [path, dir.path])
        let afterRemoval = all[(lifted.last!.offset + 1)...]
        XCTAssertEqual(afterRemoval.first?.path, dir.path)
        XCTAssertEqual(afterRemoval.first?.kind, .folder)
        XCTAssertEqual(all.last.map { $0.path == dir.path && $0.kind == .none }, false, "the folder never stays open")
    }

    func testKeptArchivesThatArrivedUnprotectedAreProtected() throws {
        let dir = try directory()
        let name = "core-\(LogArchive.formatter().string(from: Date().addingTimeInterval(-3600))).log.gz"
        try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        _ = try RotatingCoreLog(path: dir.appendingPathComponent("core.log").path, protection: recorded)
        XCTAssertTrue(calls.all.contains { $0.path == dir.appendingPathComponent(name).path && $0.kind == .archive })
    }

    func testTheRealFlagsAreRootOnly() throws {
        // As a normal user root's flags are refused; the call must not throw or crash. The
        // enforcement itself (sudo rm -rf fails) is checked as root in scripts/vm/logvault.sh.
        let file = try directory().appendingPathComponent("f")
        try Data("x".utf8).write(to: file)
        let result = LogProtection.system.set(file.path, .archive)
        if geteuid() == 0 {
            XCTAssertTrue(result)
            var st = stat(); lstat(file.path, &st)
            XCTAssertNotEqual(st.st_flags & UInt32(SF_IMMUTABLE), 0)
            XCTAssertTrue(LogProtection.system.set(file.path, .none))
        } else {
            XCTAssertFalse(result)
        }
    }

    func testRetentionKeepsThreeDaysAlwaysDropsPastSevenAndCapsTheMiddle() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        var policy = LogVaultPolicy.standard
        policy.cap = 100
        func entry(_ hours: Double, _ size: Int) -> LogArchive.Entry {
            LogArchive.Entry(name: "core-\(hours).log.gz", date: now.addingTimeInterval(-hours * 3600), size: size)
        }
        let young = [entry(1, 500), entry(71, 500)]                 // over the cap, but inside 72 h
        let middle = [entry(100, 60), entry(80, 60)]                // the older one goes for the cap
        let old = [entry(169, 1)]                                   // past 7 days
        let doomed = LogArchive.expired(old + middle.sorted { $0.date < $1.date } + young, policy: policy, now: now)
        XCTAssertEqual(Set(doomed.map(\.name)), ["core-169.0.log.gz", "core-100.0.log.gz", "core-80.0.log.gz"])
        XCTAssertTrue(LogArchive.expired(young, policy: policy, now: now).isEmpty, "never inside 72 hours")
        XCTAssertEqual(LogVaultPolicy.standard.floor, 72 * 3600)
        XCTAssertEqual(LogVaultPolicy.standard.keep, 7 * 24 * 3600)
    }

    func testPruningRemovesOnlyExpiredArchivesOfItsOwnStream() throws {
        let dir = try directory()
        let formatter = LogArchive.formatter(), now = Date()
        let old = "core-\(formatter.string(from: now.addingTimeInterval(-8 * 24 * 3600))).log.gz"
        let recent = "core-\(formatter.string(from: now.addingTimeInterval(-3600))).log.gz"
        let other = "events-\(formatter.string(from: now.addingTimeInterval(-9 * 24 * 3600))).log.gz"
        for name in [old, recent, other] { try Data("x".utf8).write(to: dir.appendingPathComponent(name)) }
        _ = try RotatingCoreLog(path: dir.appendingPathComponent("core.log").path, protection: recorded)
        XCTAssertEqual(archives(dir), [recent])
        XCTAssertEqual(archives(dir, "events").count, 1, "another stream keeps its own retention")
        XCTAssertTrue(calls.all.contains { $0.path == dir.appendingPathComponent(old).path && $0.kind == .none })
    }

    func testGzipMatchesTheSystemToolForEmptyAndLargeInput() throws {
        let dir = try directory()
        for (name, text) in [("empty", ""), ("large", String(repeating: "line 0123456789 abcdef\n", count: 50_000))] {
            let file = dir.appendingPathComponent(name + ".gz")
            try XCTUnwrap(Gzip.compress(Data(text.utf8))).write(to: file)
            XCTAssertEqual(try gunzip(file), text)
        }
    }

    func testRecreatesDeletedFileAndDirectoryWithoutRestarting() throws {
        let dir = try directory()
        let path = dir.appendingPathComponent("logs/core.log").path
        let writer = try RotatingCoreLog(path: path, protection: recorded)
        try writer.write(Data("before\n".utf8))
        try FileManager.default.removeItem(atPath: path)
        try writer.write(Data("after file removal\n".utf8))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "after file removal\n")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("logs"))
        try writer.write(Data("after directory removal\n".utf8))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "after directory removal\n")
    }

    func testDetectsReplacementEvenIfNewFileIsLargerAndPreservesStartupErrors() throws {
        let dir = try directory(), path = dir.appendingPathComponent("core.log").path
        try Data("old final error".utf8).write(to: URL(fileURLWithPath: path))
        let writer = try RotatingCoreLog(path: path, protection: recorded)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "old final error", "a new run keeps the last run's errors")
        try writer.write(Data("first".utf8))
        try Data("replacement".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        try writer.write(Data(" appended".utf8))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "replacement appended")
    }

    func testRefusesSymlinkInsertedAfterCleanupAndRecoversAfterItIsRemoved() throws {
        let dir = try directory(), path = dir.appendingPathComponent("core.log").path
        let victim = dir.appendingPathComponent("victim")
        try Data("untouched".utf8).write(to: victim)
        let writer = try RotatingCoreLog(path: path, protection: recorded)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: victim.path)
        XCTAssertThrowsError(try writer.write(Data("bad".utf8)))
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "untouched")
        try FileManager.default.removeItem(atPath: path)
        try writer.write(Data("recovered".utf8))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "recovered")
    }

    func testPipeCapturesBothOutputStreamsThroughEOF() throws {
        let path = try directory().appendingPathComponent("core.log").path
        let writer = try RotatingCoreLog(path: path, protection: recorded)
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
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "stdout\nstderr\n")
    }

    /// A tool the core had started can outlive it and keep the pipe open: the output ends with the
    /// core all the same, so the next one can start (T-86, 12-22: it never did).
    func testTheOutputEndsWithTheProcessThoughAnotherHoldsThePipe() throws {
        let pipe = Pipe(), process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 20 & printf \"$!\""]
        process.standardOutput = pipe; process.standardError = pipe
        try process.run()
        try pipe.fileHandleForWriting.close()
        let text = Mutex(Data()), ended = expectation(description: "the output ended")
        DispatchQueue.global().async {
            try? drainPipe(pipe.fileHandleForReading, ended: { !process.isRunning }) { data in text.withLock { $0.append(data) } }
            ended.fulfill()
        }
        wait(for: [ended], timeout: 8)
        let holder = try XCTUnwrap(Int32(String(decoding: text.withLock { $0 }, as: UTF8.self)))
        XCTAssertEqual(kill(holder, SIGKILL), 0, "the other process still held the pipe")
    }

    /// A running core's output reaches the file at once, not after 64 KB or exit (diagnostics
    /// bundles used to miss the minutes before they were taken).
    func testOutputReachesTheFileWhileTheProcessKeepsRunning() throws {
        let path = try directory().appendingPathComponent("core.log").path
        let writer = try RotatingCoreLog(path: path, protection: recorded)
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
                if (try? String(contentsOfFile: path, encoding: .utf8)) == "first line\n" { written.fulfill() }
            }
        }
        wait(for: [written], timeout: 5)
        XCTAssertTrue(process.isRunning)
        process.terminate(); process.waitUntilExit()
    }

    func testAdoptingOldUnboundedLogAndAPreviousFileArchivesTheirNewestPart() throws {
        let dir = try directory(), path = dir.appendingPathComponent("core.log").path
        try Data(repeating: 97, count: 100).write(to: URL(fileURLWithPath: path))
        try Data("from the old layout".utf8).write(to: dir.appendingPathComponent("core.previous.log"))
        _ = try RotatingCoreLog(path: path, limit: 10, protection: recorded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("core.previous.log").path))
        let texts = try archives(dir).map { try gunzip(dir.appendingPathComponent($0)) }
        XCTAssertEqual(Set(texts), ["from the old layout", String(repeating: "a", count: 40)])
    }

    /// Restarts append after a marker instead of rotating, so many short runs stay in the log.
    func testANewRunAppendsAfterAMarkerAndOnlySizeRotates() throws {
        let path = try directory().appendingPathComponent("core.log").path
        for run in 1...3 {
            let writer = try RotatingCoreLog(path: path, limit: 1000, protection: recorded, runMarker: "=== run \(run) ===")
            try writer.write(Data("output \(run)\n".utf8))
        }
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "=== run 1 ===\noutput 1\n\n=== run 2 ===\noutput 2\n\n=== run 3 ===\noutput 3\n")
        XCTAssertTrue(archives(URL(fileURLWithPath: path).deletingLastPathComponent()).isEmpty)
        try Data(repeating: 97, count: 1000).write(to: URL(fileURLWithPath: path))
        _ = try RotatingCoreLog(path: path, limit: 1000, protection: recorded, runMarker: "=== full ===")
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "=== full ===\n", "a full file is rotated before the new run")
    }
}
