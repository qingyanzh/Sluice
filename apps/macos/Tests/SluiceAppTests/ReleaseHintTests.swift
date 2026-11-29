import Network
import XCTest
@testable import SluiceApp

final class ReleaseHintTests: XCTestCase {
    func testOnlyANewerBuildIsWorthACheckAndNotOverAndOver() {
        var gate = ReleaseHintGate(current: 100)
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(gate.wants(99, now: start))
        XCTAssertFalse(gate.wants(100, now: start))
        XCTAssertTrue(gate.wants(101, now: start))
        // Asking is what counts: a hint that could not be acted on is taken up next time.
        XCTAssertTrue(gate.wants(101, now: start))
        gate.asking(101, now: start)
        XCTAssertFalse(gate.wants(101, now: start.addingTimeInterval(600)))
        XCTAssertTrue(gate.wants(101, now: start.addingTimeInterval(ReleaseHintGate.retry)))
        // A later release does not wait for the earlier one's retry.
        XCTAssertTrue(gate.wants(102, now: start.addingTimeInterval(600)))
        gate.found(102)
        XCTAssertFalse(gate.wants(102, now: start.addingTimeInterval(ReleaseHintGate.retry * 3)))
        XCTAssertTrue(gate.wants(103, now: start))
    }

    func testABuildWithoutANumberNeverAsks() {
        XCTAssertFalse(ReleaseHintGate(current: .max).wants(20_261_129_092_303, now: Date()))
    }

    func testEachVersionIsAnnouncedOnce() {
        let name = "release-hint-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertTrue(UpdateAnnouncement.claim("2.1.4", defaults: defaults))
        XCTAssertFalse(UpdateAnnouncement.claim("2.1.4", defaults: defaults))
        XCTAssertTrue(UpdateAnnouncement.claim("2.1.5", defaults: defaults))
    }

    /// The header is read off ordinary `data(for:)` requests by the session itself, so no
    /// call site has to remember it: a 304 (the guard list's usual answer) included.
    func testTheServerSessionReportsTheHeaderOfEveryReply() async throws {
        for status in ["200 OK", "304 Not Modified"] {
            let listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                    let reply = "HTTP/1.1 \(status)\r\nx-sluice-latest-build: 20261129092303\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            let ready = expectation(description: "listening")
            listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
            listener.start(queue: .global())
            await fulfillment(of: [ready], timeout: 5)
            defer { listener.cancel() }

            let seen = expectation(description: "header \(status)")
            let observer = ReleaseHintObserver { build in
                XCTAssertEqual(build, 20_261_129_092_303)
                seen.fulfill()
            }
            let session = URLSession(configuration: .ephemeral, delegate: observer, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let url = URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/api/v1/guard/presets")!
            _ = try await session.data(for: URLRequest(url: url))
            await fulfillment(of: [seen], timeout: 5)
        }
    }

    func testTheSharedServerSessionCarriesTheObserver() {
        XCTAssertTrue(URLSession.sluiceServers.delegate is ReleaseHintObserver)
    }

    @MainActor func testABackgroundFindAnnouncesAndADownloadedUpdateAsksBeforeInstalling() {
        let driver = SluiceUpdateDriver(events: AppEvents())
        var installs = 0
        driver.offerDownloaded { installs += 1 }
        XCTAssertEqual(driver.phase, .ready)
        XCTAssertEqual(installs, 0)
        driver.later()
        XCTAssertEqual(installs, 0)
        XCTAssertFalse(driver.isPresenting)
        driver.offerDownloaded { installs += 1 }
        driver.install()
        XCTAssertEqual(installs, 1)
        driver.dismissUpdateInstallation()
    }
}
