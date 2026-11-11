import XCTest
import SluiceCodexShared
@testable import SluiceApp

@MainActor
private final class LoginFixture: CodexDesktopSession {
    var isRunning = true
    var currentID: String? = "original"
    var events: [String] = []
    var cancel = false
    var quitFails = false
    var openFails = false
    var backgroundRunning = false
    var warning: String?
    var loginID = "new"
    var snapshot: CodexSnapshot {
        .init(accounts: [], currentID: currentID, desktopRunning: isRunning || backgroundRunning, credentialWarning: warning)
    }
    func quitAndWait(cancelled: @escaping @MainActor () -> Bool) async throws {
        events.append("quit")
        if quitFails { throw CodexFailure("quit declined") }
        isRunning = false
    }
    func open() async throws {
        events.append("open")
        if openFails { throw CodexFailure("open failed") }
        isRunning = true
    }
    func run(cancelWhileWaiting: Bool = false) async throws -> CodexSnapshot {
        try await CodexAccountLogin.run(desktop: self,
            status: { self.snapshot }, capture: { id in
                self.events.append("capture:" + id)
                return self.snapshot
            }, prepare: {
                self.events.append("backup-and-prepare")
                XCTAssertFalse(self.isRunning)
                self.currentID = nil
                return self.snapshot
            }, restore: { id in
                self.events.append("restore:" + id)
                self.currentID = id
            }, cancelled: { self.cancel }, pause: {
                self.events.append("pause")
                if cancelWhileWaiting { self.cancel = true }
                else if self.isRunning { self.currentID = self.loginID }
            })
    }
}

final class CodexAccountLoginTests: XCTestCase {
    @MainActor func testDesktopLoginQuitsPreparesOpensAndAutomaticallyCapturesNewLogin() async throws {
        let fixture = LoginFixture()
        let saved = try await fixture.run()
        XCTAssertEqual(saved.currentID, "new")
        XCTAssertEqual(fixture.events, ["quit", "backup-and-prepare", "open", "pause", "capture:new"])
    }

    @MainActor func testSigningBackIntoSameAccountStillCompletes() async throws {
        let fixture = LoginFixture(); fixture.loginID = "original"
        let saved = try await fixture.run()
        XCTAssertEqual(saved.currentID, "original")
        XCTAssertEqual(fixture.events.last, "capture:original")
    }

    @MainActor func testQuitRefusalAndIndependentCLILeaveOriginalLoginUntouched() async {
        let refused = LoginFixture(); refused.quitFails = true
        do { _ = try await refused.run(); XCTFail("Expected quit refusal") } catch {}
        XCTAssertEqual(refused.events, ["quit"])
        XCTAssertEqual(refused.currentID, "original")
        let cli = LoginFixture(); cli.isRunning = false; cli.backgroundRunning = true
        do { _ = try await cli.run(); XCTFail("Expected independent CLI rejection") } catch {}
        XCTAssertFalse(cli.events.contains("backup-and-prepare"))
        XCTAssertEqual(cli.currentID, "original")
    }

    @MainActor func testFailedOpenRestoresBackedUpAccount() async {
        let fixture = LoginFixture(); fixture.openFails = true
        do { _ = try await fixture.run(); XCTFail("Expected open failure") } catch {}
        XCTAssertEqual(fixture.currentID, "original")
        XCTAssertEqual(fixture.events.prefix(4), ["quit", "backup-and-prepare", "open", "restore:original"])
    }

    @MainActor func testCancelWhileWaitingDoesNotOverwriteDesktopLogin() async {
        let fixture = LoginFixture()
        do { _ = try await fixture.run(cancelWhileWaiting: true); XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(fixture.events.contains(where: { $0.hasPrefix("capture:") || $0.hasPrefix("restore:") }))
        XCTAssertTrue(fixture.isRunning)
    }

    @MainActor func testUnsupportedCredentialStorageStopsBeforeQuitting() async {
        let fixture = LoginFixture(); fixture.warning = "file credentials required"
        do { _ = try await fixture.run(); XCTFail("Expected storage rejection") } catch {}
        XCTAssertTrue(fixture.events.isEmpty)
    }
}
