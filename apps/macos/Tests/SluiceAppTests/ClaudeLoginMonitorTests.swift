import XCTest
import SluiceClaudeShared
@testable import SluiceApp

final class ClaudeLoginMonitorTests: XCTestCase {
    @MainActor func testWaitsForSignInThenReturnsAccountMetadata() async throws {
        var attempts = 0
        var pauses = 0
        let account = try await ClaudeLoginMonitor.waitForAccount(fetch: {
            attempts += 1
            if attempts == 1 { throw ClaudeUsage.Failure.desktopLoginPending }
            return ClaudeDesktopUsageResult(snapshot: .init(session: nil, week: nil, checkedAt: .now),
                                            email: "person@example.test", plan: "Pro")
        }, pause: { pauses += 1 })
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(pauses, 1)
        XCTAssertEqual(account.email, "person@example.test")
        XCTAssertEqual(account.plan, "Pro")
    }

    @MainActor func testPermissionFailureDoesNotRetryOrHideTheError() async {
        do {
            _ = try await ClaudeLoginMonitor.waitForAccount(fetch: {
                throw ClaudeUsage.Failure(message: "keychain-access-required")
            }, pause: { XCTFail("Permission failures must not be polled") })
            XCTFail("Expected an access failure")
        } catch {
            XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, "keychain-access-required")
        }
    }

    @MainActor func testCancellationStopsPolling() async {
        do {
            _ = try await ClaudeLoginMonitor.waitForAccount(fetch: {
                throw ClaudeUsage.Failure.desktopLoginPending
            }, pause: { throw CancellationError() })
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
