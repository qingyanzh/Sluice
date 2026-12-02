import XCTest
import SluiceClaudeShared
import SluiceCodexShared
@testable import SluiceApp

final class AccountUsageRefreshTests: XCTestCase {
    @MainActor func testCancelledAccountDetectionCannotPublishTimelineOrStartStatus() async throws {
        let name = "AccountCancel.\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var pending: CheckedContinuation<String?, Never>?
        var requests = 0
        let manager = CodexExtensionManager.preview(.init(accounts: [], currentID: nil, desktopRunning: false, credentialWarning: nil))
        let refresh = AccountUsageRefresh(defaults: defaults, codex: manager, claudeAvailable: { true },
            activeClaudeKey: { await withCheckedContinuation { pending = $0 } },
            claudeRequest: { _ in requests += 1; return .init(desktopStatus: .init(loggedIn: true, credentialID: "old")) })
        let work = Task { await refresh.tick() }
        while pending == nil { await Task.yield() }
        work.cancel(); pending?.resume(returning: "default")
        await work.value
        XCTAssertNil(refresh.activeClaudeProfile)
        XCTAssertNil(defaults.data(forKey: ClaudeAccountTimeline.key))
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(refresh.errors.isEmpty)
    }

    @MainActor func testCancelledStatusReplyCannotPublishGateOrError() async throws {
        let name = "StatusCancel.\(UUID().uuidString)", defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var pending: CheckedContinuation<ClaudeExtensionReply, Never>?
        var requests = 0
        let manager = CodexExtensionManager.preview(.init(accounts: [], currentID: nil, desktopRunning: false, credentialWarning: nil))
        let refresh = AccountUsageRefresh(defaults: defaults, codex: manager, claudeAvailable: { true }, activeClaudeKey: { "default" },
            claudeRequest: { _ in
                requests += 1
                if requests > 1 { return .init(desktopUsage: .init(snapshot: .init(session: nil, week: nil, checkedAt: .now), email: "old@test.example", plan: "Pro")) }
                return await withCheckedContinuation { pending = $0 }
            })
        let work = Task { await refresh.tick() }
        while pending == nil { await Task.yield() }
        work.cancel(); pending?.resume(returning: .init(desktopStatus: .init(loggedIn: true, credentialID: "old")))
        await work.value
        XCTAssertTrue(refresh.gates.isEmpty)
        XCTAssertTrue(refresh.errors.isEmpty)
        XCTAssertEqual(requests, 1)
        XCTAssertTrue(refresh.usage.isEmpty)
    }

    func testRefreshScheduleUsesThreeMinutesAndManualOrCachedUpdatesDelayAutomaticRefresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var schedule = AccountRefreshSchedule()
        XCTAssertTrue(schedule.isDue("a", checkedAt: nil, now: now))
        schedule.mark("a", at: now)
        XCTAssertFalse(schedule.isDue("a", checkedAt: nil, now: now.addingTimeInterval(179)))
        XCTAssertTrue(schedule.isDue("a", checkedAt: nil, now: now.addingTimeInterval(180)))
        XCTAssertFalse(schedule.isDue("a", checkedAt: now.addingTimeInterval(100), now: now.addingTimeInterval(180)))
        XCTAssertTrue(schedule.isDue("b", checkedAt: nil, now: now))
    }

    func testTheAccountCardRefreshesTheAccountInUseEveryThirtySeconds() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var schedule = AccountRefreshSchedule()
        schedule.mark("current", at: now)
        XCTAssertFalse(schedule.isDue("current", checkedAt: nil, now: now.addingTimeInterval(29), interval: AccountRefreshSchedule.cardInterval))
        XCTAssertTrue(schedule.isDue("current", checkedAt: nil, now: now.addingTimeInterval(30), interval: AccountRefreshSchedule.cardInterval))
        XCTAssertFalse(schedule.isDue("current", checkedAt: nil, now: now.addingTimeInterval(30)), "without the card: the regular three minutes")
    }

    @MainActor func testNothingRefreshesWhileTheMacIsAsleep() async {
        var asked = false
        let refresh = AccountUsageRefresh(defaults: UserDefaults(suiteName: "AccountSleep.\(UUID().uuidString)")!,
                                          claudeAvailable: { true }, activeClaudeKey: { asked = true; return "default" },
                                          claudeRequest: { _ in XCTFail("no request while asleep"); throw CodexFailure("asleep") })
        refresh.setPaused(true)
        await refresh.tick()
        XCTAssertFalse(asked, "a paused refresh does not even look for the open account")
        refresh.setPaused(false)
        XCTAssertFalse(refresh.paused)
    }

    func testClaudeRefreshGateRequiresLoginAndBlocksRejectedCredentialsUntilTheyChange() {
        var gate = ClaudeRefreshGate()
        XCTAssertFalse(gate.canRefresh)
        gate.update(.init(loggedIn: false)); XCTAssertFalse(gate.canRefresh)
        gate.update(.init(loggedIn: true, credentialID: "first")); XCTAssertTrue(gate.canRefresh)
        gate.reject(); XCTAssertFalse(gate.canRefresh)
        XCTAssertFalse(gate.isLoggedIn)
        gate.update(.init(loggedIn: true, credentialID: "first")); XCTAssertFalse(gate.canRefresh)
        gate.update(.init(loggedIn: true, credentialID: "new")); XCTAssertTrue(gate.canRefresh)
        gate.update(.init(loggedIn: true, apiBilling: true)); XCTAssertFalse(gate.canRefresh)
    }

    @MainActor func testSignedOutClaudeCannotRefreshManuallyOrAutomatically() async throws {
        let name = "AccountUsageRefreshTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var usageRequests = 0
        let manager = CodexExtensionManager.preview(.init(accounts: [], currentID: nil, desktopRunning: false, credentialWarning: nil))
        let refresh = AccountUsageRefresh(defaults: defaults, codex: manager, claudeAvailable: { true }, activeClaudeKey: { "default" }) { request in
            if request.action == .desktopUsage { usageRequests += 1 }
            return .init(desktopStatus: .init(loggedIn: false))
        }
        do { _ = try await refresh.refreshClaude("default"); XCTFail("Signed-out account must be blocked") } catch {}
        await refresh.tick()
        XCTAssertEqual(usageRequests, 0)
        XCTAssertFalse(refresh.gates["default"]?.canRefresh ?? true)
    }

    @MainActor func testValidClaudeRefreshesOncePerIntervalAndResumesAfterLoginChanges() async throws {
        let name = "AccountUsageRefreshTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var requests = 0
        var credential = "first"
        var expire = true
        let manager = CodexExtensionManager.preview(.init(accounts: [], currentID: nil, desktopRunning: false, credentialWarning: nil))
        let refresh = AccountUsageRefresh(defaults: defaults, codex: manager, claudeAvailable: { true }, activeClaudeKey: { "default" }) { request in
            if request.action == .desktopStatus { return .init(desktopStatus: .init(loggedIn: true, credentialID: credential)) }
            requests += 1
            if expire { throw ClaudeUsage.Failure.desktopExpired }
            return .init(desktopUsage: .init(snapshot: .init(session: .init(remaining: 80, reset: nil), week: nil, checkedAt: now),
                                            email: "person@example.test", plan: "Pro"))
        }
        await refresh.tick(now: now)
        XCTAssertEqual(requests, 1)
        await refresh.tick(now: now.addingTimeInterval(180))
        XCTAssertEqual(requests, 1, "Rejected credentials must not cause repeated quota requests")
        credential = "new"; expire = false
        await refresh.tick(now: now.addingTimeInterval(181))
        XCTAssertEqual(requests, 2)
        await refresh.tick(now: now.addingTimeInterval(300))
        XCTAssertEqual(requests, 2)
        await refresh.tick(now: now.addingTimeInterval(361))
        XCTAssertEqual(requests, 3)
        XCTAssertEqual(refresh.usage["default"]?.email, "person@example.test")
        refresh.claudeSuspended = true
        await refresh.tick(now: now.addingTimeInterval(541))
        XCTAssertEqual(requests, 3)
    }

    @MainActor func testOnlyTheRunningDesktopProfileRefreshesAndClosingItDisablesManualRefresh() async throws {
        let name = "AccountUsageRefreshTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let id = UUID()
        try defaults.set(JSONEncoder().encode([ClaudeAccountProfile(id: id, label: "")]), forKey: "claudeDesktop.profiles")
        var active: String? = id.uuidString
        var usageRequests = 0
        var statusRequests = 0
        let manager = CodexExtensionManager.preview(.init(accounts: [], currentID: nil, desktopRunning: false, credentialWarning: nil))
        let refresh = AccountUsageRefresh(defaults: defaults, codex: manager, claudeAvailable: { true }, activeClaudeKey: { active }) { request in
            XCTAssertEqual(request.directory?.lastPathComponent, id.uuidString)
            if request.action == .desktopStatus {
                statusRequests += 1
                return .init(desktopStatus: .init(loggedIn: true, credentialID: "fixture"))
            }
            usageRequests += 1
            XCTAssertEqual(request.allowInteraction, false, "Automatic requests must not open Keychain prompts")
            return .init(desktopUsage: .init(snapshot: .init(session: nil, week: nil, checkedAt: .now), email: "person@example.test", plan: "Pro"))
        }
        await refresh.tick()
        XCTAssertEqual(usageRequests, 1)
        XCTAssertTrue(refresh.gates[id.uuidString]?.canRefresh == true)
        XCTAssertFalse(refresh.gates["default"]?.canRefresh ?? true)
        active = nil
        let before = statusRequests
        await refresh.tick(now: .now.addingTimeInterval(180))
        XCTAssertEqual(usageRequests, 1)
        XCTAssertFalse(refresh.gates[id.uuidString]?.canRefresh ?? true)
        do { _ = try await refresh.refreshClaude(id.uuidString); XCTFail("Closed desktop must not refresh") } catch {}
        XCTAssertEqual(statusRequests, before, "Closed profiles need no credential worker")
        XCTAssertEqual(usageRequests, 1)
    }

    @MainActor func testDesktopClosingDuringPreflightDoesNotInvalidateSavedCredentials() async throws {
        let name = "AccountUsageRefreshTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var active: String? = "default"
        var closeDuringCheck = true
        var queries = 0
        let manager = CodexExtensionManager.preview(.init(accounts: [], currentID: nil, desktopRunning: false, credentialWarning: nil))
        let refresh = AccountUsageRefresh(defaults: defaults, codex: manager, claudeAvailable: { true }, activeClaudeKey: { active }) { request in
            if request.action == .desktopStatus {
                if closeDuringCheck { active = nil }
                return .init(desktopStatus: .init(loggedIn: true, credentialID: "same-login"))
            }
            queries += 1
            return .init(desktopUsage: .init(snapshot: .init(session: nil, week: nil, checkedAt: .now), email: "person@example.test", plan: "Pro"))
        }
        do { _ = try await refresh.refreshClaude("default"); XCTFail("Closed desktop must be blocked before querying") } catch {}
        XCTAssertEqual(queries, 0)
        closeDuringCheck = false; active = "default"
        _ = try await refresh.refreshClaude("default")
        XCTAssertEqual(queries, 1)
        XCTAssertTrue(refresh.gates["default"]?.canRefresh == true)
    }

    @MainActor func testRefreshSavedClaudeUsesOnlyLocalChecksUntilDesktopSignsInAndStopsWhenClosed() async throws {
        let name = "AccountUsageRefreshTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let other = UUID()
        try defaults.set(JSONEncoder().encode([ClaudeAccountProfile(id: other, label: "")]), forKey: "claudeDesktop.profiles")
        var active: String?
        var loggedIn = false
        var closeOnUsage = false
        var checked: [String] = []
        var queried: [String] = []
        // Folders as an isolated layout has them (the original login in Claude's place), not as
        // this Mac's own Claude happens to be arranged.
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("claude-layout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let layout = ClaudeDataLayout(support: support)
        let refresh = AccountUsageRefresh(defaults: defaults, claudeAvailable: { true }, activeClaudeKey: { active },
                                          claudeRequest: { request in
            let directory = try XCTUnwrap(request.directory?.lastPathComponent)
            if request.action == .desktopStatus {
                checked.append(directory)
                return .init(desktopStatus: .init(loggedIn: loggedIn, credentialID: loggedIn ? "valid" : nil))
            }
            queried.append(directory)
            if closeOnUsage { active = nil }
            return .init(desktopUsage: .init(snapshot: .init(session: nil, week: nil, checkedAt: .now),
                                             email: "account@example.test", plan: "Pro"))
        }, claudeDirectory: { layout.directory($0) })
        let closed = try await refresh.refreshSavedClaude()
        XCTAssertEqual(closed, .checkedLocally)
        XCTAssertTrue(checked.isEmpty)
        active = "default"
        let signedOut = try await refresh.refreshSavedClaude()
        XCTAssertEqual(signedOut, .checkedLocally)
        XCTAssertEqual(checked, ["Claude"])
        XCTAssertTrue(queried.isEmpty)

        loggedIn = true
        let signedIn = try await refresh.refreshSavedClaude()
        XCTAssertEqual(signedIn, .refreshed)
        XCTAssertEqual(queried, ["Claude", other.uuidString])
        XCTAssertEqual(Set(refresh.usage.keys), ["default", other.uuidString])

        queried = []
        closeOnUsage = true
        do { _ = try await refresh.refreshSavedClaude(); XCTFail("Closing Claude must stop the refresh") } catch {}
        XCTAssertEqual(queried, ["Claude"])
    }
}
