import XCTest
@testable import SluiceApp

@MainActor
final class ClaudeRestoreLifetimeTests: XCTestCase {
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("owned work did not reach the expected state")
    }

    func testStoppingCancelsTheDelayedCheckAndRejectsNewWork() async {
        let work = ClaudeRestoreWork()
        var entered = false, checks = 0
        work.start()
        work.run("log") {
            entered = true
            do { try await Task.sleep(for: .seconds(60)); try Task.checkCancellation() } catch { return }
            checks += 1
        }
        await settle { entered }
        work.stop()
        work.run("other") { checks += 1 }
        await settle { work.pending == 0 }
        XCTAssertEqual(checks, 0)
    }

    func testRestartWaitsForAllRetiringWorkBeforeAnyNewKey() async {
        let work = ClaudeRestoreWork()
        var release: CheckedContinuation<Void, Never>?
        var paused = false, effects = 0, retired = 0
        work.retired = { retired += 1 }
        work.start()
        work.run("align") {
            paused = true
            defer { paused = false }
            // A synchronous transaction may finish despite cancellation. Its
            // cleanup must precede any work in the new lifetime, across keys.
            await withCheckedContinuation { release = $0 }
            guard !Task.isCancelled else { return }
            effects += 1
        }
        await settle { release != nil }
        work.stop(); work.start()
        work.run("restore") { effects += 10 }
        XCTAssertEqual(work.pending, 1)
        XCTAssertTrue(paused)
        release?.resume()
        await settle { work.pending == 0 }
        XCTAssertFalse(paused)
        XCTAssertEqual(effects, 0)
        XCTAssertEqual(retired, 1)
        work.run("restore") { effects += 1 }
        await settle { work.pending == 0 }
        XCTAssertEqual(effects, 1)
        work.stop()
    }

    func testCancellationAfterProcessInspectionPreventsAccountMoves() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("Claude")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: old.appendingPathComponent("sentinel"))
        let task = Task.detached {
            var layout = ClaudeDataLayout(support: root)
            layout.inUse = { _ in false }
            layout.claudeRunning = {
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }
            do { try layout.activate(UUID()); return false }
            catch is CancellationError { return true }
            catch { return false }
        }
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(try Data(contentsOf: old.appendingPathComponent("sentinel")), Data("original".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.appendingPathComponent(ClaudeDataLayout.tagName).path))
    }
}
