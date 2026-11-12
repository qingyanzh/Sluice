import XCTest
@testable import SluiceApp

@MainActor final class HelperRecoveryTests: XCTestCase {
    func testTimedOutRequestDoesNotCancelOtherRepliesAndIgnoresItsLateReply() async throws {
        async let slow: Int = HelperClient.awaitReply(timeout: 0.02) { reply in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) { reply(.success(1)) }
        }
        async let independent: Int = HelperClient.awaitReply(timeout: 1) { reply in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { reply(.success(42)) }
        }
        do { _ = try await slow; XCTFail("Expected timeout") }
        catch { XCTAssertTrue(error.localizedDescription.contains("timed out")) }
        let answer = try await independent
        XCTAssertEqual(answer, 42)
        // Both the late reply and the timeout after success must be harmless.
        let immediate: Int = try await HelperClient.awaitReply(timeout: 0.01) { reply in
            reply(.success(7)); reply(.failure(APIError(message: "late XPC error")))
        }
        XCTAssertEqual(immediate, 7)
        try await Task.sleep(for: .milliseconds(30))
    }

    func testHealthyHelperIsNeverReregistered() async throws {
        var checks = 0
        try await HelperRecovery.ensure(check: { checks += 1 }, repair: { XCTFail("Healthy helper must stay registered") })
        XCTAssertEqual(checks, 1)
    }
    func testStaleRegistrationIsRepairedOnceAndVerifiedWithRealReply() async throws {
        var checks = 0, repairs = 0
        try await HelperRecovery.ensure(check: {
            checks += 1
            if checks == 1 { throw APIError(message: "helper timed out") }
        }, repair: { repairs += 1 })
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(repairs, 1)
    }
    func testPersistentlyBrokenHelperReturnsActionableFailureInsteadOfLooping() async {
        var checks = 0, repairs = 0
        do {
            try await HelperRecovery.ensure(check: { checks += 1; throw APIError(message: "spawn failed") }, repair: { repairs += 1 })
            XCTFail("Expected failed health check")
        } catch { XCTAssertTrue(error.localizedDescription.contains("仍无法启动")) }
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(repairs, 1)
    }
}
