import XCTest
@testable import SluiceApp

@MainActor final class HelperRecoveryTests: XCTestCase {
    func testCancellationIsNotAReasonToRepairHelperRegistration() async {
        var repairs = 0
        do {
            try await HelperRecovery.ensure(check: { throw CancellationError() }, repair: { repairs += 1 },
                first: .zero, within: .zero, pause: .zero)
            XCTFail("cancellation must propagate")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(repairs, 0)
    }
    func testTimedOutRequestDoesNotCancelOtherRepliesAndIgnoresItsLateReply() async throws {
        // No race between a timer and a reply: the slow request's reply is held until its timeout
        // has been seen, then sent late. (With a 20 ms timeout against an 80 ms reply, a loaded
        // machine ran the reply first: “Expected timeout”, VM CI 12-16.)
        let held = HeldReply<Int>()
        async let slow: Int = HelperClient.awaitReply(timeout: 0.05) { reply in held.keep(reply) }
        async let independent: Int = HelperClient.awaitReply(timeout: 10) { reply in
            DispatchQueue.global().async { reply(.success(42)) }
        }
        do { _ = try await slow; XCTFail("Expected timeout") }
        catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        held.send(.success(1))  // the late reply: harmless
        let answer = try await independent
        XCTAssertEqual(answer, 42)
        // A timeout after success is harmless too, and a second reply.
        let immediate: Int = try await HelperClient.awaitReply(timeout: 0.01) { reply in
            reply(.success(7)); reply(.failure(APIError(message: "late XPC error")))
        }
        XCTAssertEqual(immediate, 7)
        try await Task.sleep(for: .milliseconds(30))
    }

    func testHealthyHelperIsNeverReregistered() async throws {
        var checks = 0
        try await HelperRecovery.ensure(check: { checks += 1 }, repair: { XCTFail("Healthy helper must stay registered") })
        var starting = 0
        try await HelperRecovery.ensure(check: { starting += 1; if starting < 3 { throw APIError(message: "helper timed out") } },
                                        repair: { XCTFail("a helper still starting is not re-registered") },
                                        first: .seconds(2), within: .seconds(2), pause: .milliseconds(10))
        XCTAssertEqual(checks, 1)
    }
    func testStaleRegistrationIsRepairedOnceAndVerifiedWithRealReply() async throws {
        var checks = 0, repairs = 0
        try await HelperRecovery.ensure(check: {
            checks += 1
            if repairs == 0 { throw APIError(message: "helper timed out") }
        }, repair: { repairs += 1 }, first: .zero, within: .milliseconds(200), pause: .milliseconds(10))
        XCTAssertEqual(checks, 3, "the first check, one more within `first`, then the new registration")
        XCTAssertEqual(repairs, 1)
    }
    func testPersistentlyBrokenHelperReturnsActionableFailureInsteadOfLooping() async {
        var checks = 0, repairs = 0
        do {
            try await HelperRecovery.ensure(check: { checks += 1; throw APIError(message: "spawn failed") }, repair: { repairs += 1 },
                                            first: .milliseconds(30), within: .milliseconds(100), pause: .milliseconds(10))
            XCTFail("Expected failed health check")
        } catch { XCTAssertTrue(error.localizedDescription.contains("仍无法启动")) }
        XCTAssertGreaterThan(checks, 2, "checked again while launchd swaps the helpers")
        XCTAssertEqual(repairs, 1, "re-registered once, not in a loop")
    }

    func testAnOlderHelperIsUpdatedWithoutWaiting() async throws {
        var checks = 0, repairs = 0
        let started = ContinuousClock.now
        try await HelperRecovery.ensure(check: { checks += 1; if repairs == 0 { throw HelperClient.Outdated(version: "old") } },
                                        repair: { repairs += 1 }, first: .seconds(5), within: .seconds(2), pause: .milliseconds(10))
        XCTAssertEqual([checks, repairs], [2, 1])
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    /// 2026-11-28: after an update the first check after re-registering reached the old helper
    /// (an older version) or nothing yet, and the update was reported as failed.
    func testANewHelperThatAnswersAMomentLaterCounts() async throws {
        var checks = 0
        try await HelperRecovery.settle(check: {
            checks += 1
            if checks == 1 { throw HelperClient.Outdated(version: "old") }
            if checks == 2 { throw APIError(message: "helper timed out") }
        }, within: .seconds(2), pause: .milliseconds(10))
        XCTAssertEqual(checks, 3)
        do {
            try await HelperRecovery.settle(check: { throw HelperClient.Outdated(version: "old") }, within: .milliseconds(60), pause: .milliseconds(10))
            XCTFail("an old helper that never goes away is reported")
        } catch { XCTAssertTrue(error is HelperClient.Outdated, "the last failure: \(error)") }
    }
}

/// A reply kept to be sent later, from any thread.
private final class HeldReply<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: ((Result<T, Error>) -> Void)?
    func keep(_ reply: @escaping (Result<T, Error>) -> Void) { lock.withLock { self.reply = reply } }
    func send(_ result: Result<T, Error>) { lock.withLock { reply }?(result) }
}
