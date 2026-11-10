import XCTest
import SluiceCodexShared
@testable import SluiceApp

@MainActor
private final class SwitchFixture: CodexDesktopSession {
    var isRunning = true
    var events: [String] = []
    var quitError: Error?
    var activationError: Error?
    var openError: Error?
    var cancel = false
    var cancelAfterQuit = false
    var mismatchedReply = false
    var backgroundRunning = false
    var backgroundChecksRemaining = 0
    var currentID = "a"
    var warning: String?

    var snapshot: CodexSnapshot {
        CodexSnapshot(accounts: ["a", "b"].map { CodexAccount(id: $0, label: $0, email: $0 + "@example.com", workspace: $0) },
                      currentID: currentID, desktopRunning: isRunning || backgroundRunning, credentialWarning: warning)
    }
    func quitAndWait(cancelled: @escaping @MainActor () -> Bool) async throws {
        events.append("quit")
        if let quitError { throw quitError }
        isRunning = false
        if cancelAfterQuit { cancel = true }
    }
    func open() async throws {
        events.append("open")
        if let openError { throw openError }
        isRunning = true
    }
    func run(_ id: String = "b", phase: @escaping (CodexAccountSwitching.Phase) -> Void = { _ in }) async throws -> CodexAccountSwitching.Outcome {
        try await CodexAccountSwitching.run(to: id, desktop: self,
            status: {
                self.events.append("status")
                var snapshot = self.snapshot
                if !self.isRunning && self.backgroundChecksRemaining > 0 {
                    self.backgroundChecksRemaining -= 1; snapshot.desktopRunning = true
                }
                return snapshot
            }, activate: { id in
                self.events.append("activate")
                XCTAssertFalse(self.isRunning, "Authentication must only change after the desktop has exited")
                if let error = self.activationError { throw error }
                if !self.mismatchedReply { self.currentID = id }
                return self.snapshot
            }, cancelled: { self.cancel }, pause: {}, phase: phase)
    }
}

final class CodexAccountSwitchingTests: XCTestCase {
    @MainActor func testRunningDesktopDoesNotDisableAnotherAccount() {
        let fixture = SwitchFixture()
        XCTAssertTrue(CodexAccountSwitching.canSwitch(to: "b", in: fixture.snapshot))
        XCTAssertFalse(CodexAccountSwitching.canSwitch(to: "a", in: fixture.snapshot))
        XCTAssertFalse(CodexAccountSwitching.canSwitch(to: "missing", in: fixture.snapshot))
        fixture.warning = "unsupported credentials"
        XCTAssertFalse(CodexAccountSwitching.canSwitch(to: "b", in: fixture.snapshot))
    }

    @MainActor func testRunningDesktopQuitsThenSwitchesThenReopens() async throws {
        let fixture = SwitchFixture()
        var phases: [CodexAccountSwitching.Phase] = []
        let result = try await fixture.run { phases.append($0) }
        XCTAssertEqual(fixture.events, ["status", "quit", "status", "activate", "open"])
        XCTAssertEqual(phases, [.checking, .closing, .activating, .opening])
        XCTAssertEqual(result.snapshot.currentID, "b")
        XCTAssertTrue(result.snapshot.desktopRunning)
        XCTAssertFalse(result.requiresManualOpen)
    }

    @MainActor func testClosedDesktopSwitchesAndOpensWithoutQuitRequest() async throws {
        let fixture = SwitchFixture(); fixture.isRunning = false
        _ = try await fixture.run()
        XCTAssertEqual(fixture.events, ["status", "activate", "open"])
    }

    @MainActor func testAlreadyCurrentAccountIsCheckedFreshWithoutRestart() async throws {
        let fixture = SwitchFixture(); fixture.currentID = "b"
        let result = try await fixture.run()
        XCTAssertTrue(result.alreadyCurrent)
        XCTAssertEqual(fixture.events, ["status"])
    }

    @MainActor func testQuitRefusalNeverActivates() async {
        let fixture = SwitchFixture(); fixture.quitError = CodexFailure("quit declined")
        do { _ = try await fixture.run(); XCTFail("Quit refusal must reject the switch") } catch {}
        XCTAssertEqual(fixture.events, ["status", "quit"])
        XCTAssertEqual(fixture.currentID, "a")
    }

    @MainActor func testIndependentCLIRejectionReopensDesktopWithoutChangingAccount() async {
        let fixture = SwitchFixture(); fixture.activationError = CodexFailure("independent CLI is running")
        do { _ = try await fixture.run(); XCTFail("A CLI guard must still reject activation") } catch {}
        XCTAssertEqual(fixture.events, ["status", "quit", "status", "activate", "open"])
        XCTAssertEqual(fixture.currentID, "a"); XCTAssertTrue(fixture.isRunning)
    }

    @MainActor func testCancelAfterQuitRestoresDesktopWithoutActivating() async {
        let fixture = SwitchFixture(); fixture.cancelAfterQuit = true
        do { _ = try await fixture.run(); XCTFail("Cancelled") } catch {}
        XCTAssertEqual(fixture.events, ["status", "quit", "open"])
        XCTAssertEqual(fixture.currentID, "a")
    }

    @MainActor func testCredentialWarningIsHandledBeforeQuitting() async {
        let fixture = SwitchFixture(); fixture.warning = "file credentials required"
        do { _ = try await fixture.run(); XCTFail("Unsupported credentials") } catch {}
        XCTAssertEqual(fixture.events, ["status"])
    }

    @MainActor func testFailedReopenKeepsSuccessfulActivationAndReportsManualOpen() async throws {
        let fixture = SwitchFixture(); fixture.openError = CodexFailure("launch failed")
        let result = try await fixture.run()
        XCTAssertEqual(result.snapshot.currentID, "b")
        XCTAssertTrue(result.requiresManualOpen)
        XCTAssertEqual(fixture.events, ["status", "quit", "status", "activate", "open"])
    }

    @MainActor func testMismatchedActivationResponseIsNotReportedAsSuccess() async {
        let fixture = SwitchFixture(); fixture.mismatchedReply = true
        do { _ = try await fixture.run(); XCTFail("Activation was not confirmed") } catch {}
        XCTAssertEqual(fixture.events, ["status", "quit", "status", "activate", "open"])
        XCTAssertEqual(fixture.currentID, "a")
    }

    @MainActor func testDesktopChildrenGetTimeToExitBeforeActivation() async throws {
        let fixture = SwitchFixture(); fixture.backgroundChecksRemaining = 2
        _ = try await fixture.run()
        XCTAssertEqual(fixture.events, ["status", "quit", "status", "status", "status", "activate", "open"])
        XCTAssertEqual(fixture.currentID, "b")
    }

    @MainActor func testBackgroundProcessThatDoesNotExitBlocksActivation() async {
        let fixture = SwitchFixture(); fixture.backgroundRunning = true
        do { _ = try await fixture.run(); XCTFail("A live background writer must prevent activation") } catch {}
        XCTAssertFalse(fixture.events.contains("activate"))
        XCTAssertEqual(fixture.events.last, "open")
        XCTAssertEqual(fixture.currentID, "a")
    }

    @MainActor func testIndependentCLIWithoutDesktopIsRejectedBeforeActivation() async {
        let fixture = SwitchFixture(); fixture.isRunning = false; fixture.backgroundRunning = true
        do { _ = try await fixture.run(); XCTFail("Independent CLI still running") } catch {}
        XCTAssertEqual(fixture.events, ["status"])
        XCTAssertEqual(fixture.currentID, "a")
    }
}
