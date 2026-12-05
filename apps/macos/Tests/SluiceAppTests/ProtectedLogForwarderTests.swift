import XCTest
import SluiceHelperShared
@testable import SluiceApp

final class ProtectedLogForwarderTests: XCTestCase {
    final class Sink: @unchecked Sendable {
        let lock = NSLock()
        var chunks: [(HelperLogStream, String)] = []
        var failuresLeft = 0
        func take(_ stream: HelperLogStream, _ data: Data) throws {
            lock.lock(); defer { lock.unlock() }
            if failuresLeft > 0 { failuresLeft -= 1; throw URLError(.cannotConnectToHost) }
            chunks.append((stream, String(decoding: data, as: UTF8.self)))
        }
        var text: [HelperLogStream: String] {
            lock.lock(); defer { lock.unlock() }
            return chunks.reduce(into: [:]) { $0[$1.0, default: ""] += $1.1 }
        }
    }

    func testDeliversEachStreamInOrderAndRetriesAfterAFailure() async throws {
        let sink = Sink(); sink.failuresLeft = 1
        let forwarder = ProtectedLogForwarder(retry: .milliseconds(10)) { try sink.take($0, $1) }
        await forwarder.enqueue(.core, Data("one\n".utf8))
        await forwarder.enqueue(.events, Data("event\n".utf8))
        await forwarder.enqueue(.core, Data("two\n".utf8))
        for _ in 0..<200 where sink.text[.core] != "one\ntwo\n" || sink.text[.events] != "event\n" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sink.text[.core], "one\ntwo\n")
        XCTAssertEqual(sink.text[.events], "event\n")
        let pending = await forwarder.pendingBytes(.core)
        XCTAssertEqual(pending, 0)
        let lastError = await forwarder.lastError
        XCTAssertNil(lastError, "a delivered chunk clears the earlier failure")
    }

    func testAppendKeepsTheCallersOrder() async throws {
        let sink = Sink()
        let forwarder = ProtectedLogForwarder(retry: .milliseconds(10)) { try sink.take($0, $1) }
        let expected = (0..<500).map { "line \($0)\n" }.joined()
        for i in 0..<500 { forwarder.append(.core, Data("line \(i)\n".utf8)) }
        for _ in 0..<300 where sink.text[.core] != expected { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(sink.text[.core], expected)
    }

    func testWithoutAHelperOnlyTheNewestWholeLinesWait() async {
        let forwarder = ProtectedLogForwarder(limit: 10, retry: .seconds(60)) { _, _ in throw URLError(.cannotConnectToHost) }
        await forwarder.enqueue(.core, Data("aaaa\nbbbb\ncccc\n".utf8))
        let pending = await forwarder.pendingBytes(.core)
        XCTAssertEqual(pending, 10, "oldest whole line dropped: bbbb\\ncccc\\n")
    }

    func testOnlyTheAppsOwnJournalForwards() {
        XCTAssertNotNil(EventJournal.standard.forward)
        XCTAssertNil(EventJournal(url: URL(fileURLWithPath: "/tmp/x")).forward)
        XCTAssertFalse(ProtectedLogForwarder.shared.enabled, "a test run never writes the real store")
    }
}
