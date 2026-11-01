import XCTest
@testable import SluiceApp

@MainActor final class HelperRecoveryTests: XCTestCase {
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
