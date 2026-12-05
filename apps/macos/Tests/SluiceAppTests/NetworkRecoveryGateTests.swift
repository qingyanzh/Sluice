import XCTest
@testable import SluiceApp

final class NetworkRecoveryGateTests: XCTestCase {
    func testBackoffSequenceGrowsAndCaps() {
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 0), 10)
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 1), 10)
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 2), 20)
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 3), 40)
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 4), 80)
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 5), 160)
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 6), 300)
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 7), 300)
        XCTAssertEqual(NetworkRecoveryGate.backoff(afterFailures: 20), 300)
    }

    func testFailureBlocksAttemptsUntilBackoffExpires() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var gate = NetworkRecoveryGate()
        XCTAssertTrue(gate.allowsAttempt(now: now))
        _ = gate.noteFailure(now: now) // 10s
        XCTAssertFalse(gate.allowsAttempt(now: now.addingTimeInterval(9)))
        XCTAssertTrue(gate.allowsAttempt(now: now.addingTimeInterval(10)))
    }

    func testSuccessAppliesCooldownAndClearsFailures() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var gate = NetworkRecoveryGate()
        _ = gate.noteFailure(now: now)
        _ = gate.noteFailure(now: now.addingTimeInterval(11))
        XCTAssertEqual(gate.failures, 2)
        gate.noteSuccess(now: now.addingTimeInterval(31))
        XCTAssertEqual(gate.failures, 0)
        // CooldownUntil is 31 + 10 = 41.
        XCTAssertFalse(gate.allowsAttempt(now: now.addingTimeInterval(40)))
        XCTAssertTrue(gate.allowsAttempt(now: now.addingTimeInterval(42)))
    }

    func testConsecutiveFailuresIncreaseBackoff() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var gate = NetworkRecoveryGate()
        XCTAssertEqual(gate.noteFailure(now: now), 10)
        XCTAssertEqual(gate.noteFailure(now: now.addingTimeInterval(10)), 20)
        XCTAssertEqual(gate.noteFailure(now: now.addingTimeInterval(30)), 40)
        XCTAssertEqual(gate.failures, 3)
        // A later success resets the backoff, not just the cooldown.
        gate.noteSuccess(now: now.addingTimeInterval(70))
        XCTAssertEqual(gate.failures, 0)
        XCTAssertTrue(gate.allowsAttempt(now: now.addingTimeInterval(81)))
    }

    /// Enhanced mode on its own (no system proxy) used to stay down after its core ended, the
    /// kill switch holding the Mac offline (2026-12-05).
    func testEnhancedModeThatEndedOnItsOwnIsRecoveredWithoutTheSystemProxy() {
        XCTAssertTrue(NetworkRecoveryGate.recovers(sluiceProxy: false, enhancedRunning: false, enhancedEndedUnexpectedly: true))
        XCTAssertTrue(NetworkRecoveryGate.recovers(sluiceProxy: true, enhancedRunning: false, enhancedEndedUnexpectedly: false))
        XCTAssertTrue(NetworkRecoveryGate.recovers(sluiceProxy: false, enhancedRunning: true, enhancedEndedUnexpectedly: false))
        XCTAssertFalse(NetworkRecoveryGate.recovers(sluiceProxy: false, enhancedRunning: false, enhancedEndedUnexpectedly: false),
                       "a stop the user asked for, with no system proxy, stays stopped")
    }
}
