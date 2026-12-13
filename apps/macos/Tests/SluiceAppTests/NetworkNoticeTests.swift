import XCTest
@testable import SluiceApp

/// Without a core the app has no network verdict of its own (design decision 3): the
/// conclusion is the system's link report and nothing else. The core's verdict is tested in
/// `NetworkPathTests`.
final class NetworkNoticeTests: XCTestCase {
    @MainActor func testWithoutACoreTheConclusionIsTheLinkAlone() async throws {
        try await withCore { core in
            XCTAssertEqual(core.networkVerdict.conclusion, .linkUnknown)
            core.physicalNetworkAvailabilityChanged(true)
            XCTAssertEqual(core.networkVerdict.conclusion, .linkConnected)
            XCTAssertFalse(core.networkVerdict.networkDown)
            core.physicalNetworkAvailabilityChanged(false)
            XCTAssertEqual(core.networkVerdict.conclusion, .disconnected)
            core.physicalNetworkAvailabilityChanged(true)
            XCTAssertEqual(core.networkVerdict.conclusion, .linkConnected, "nothing waits for a check the app no longer makes")
        }
    }

    func testUnusedInterfaceCannotDeclareWorkingNetworkDisconnected() {
        var availability = PhysicalNetworkAvailability()
        XCTAssertNil(availability.update("ethernet", connected: false))
        XCTAssertEqual(availability.update("wifi", connected: true), true)
        XCTAssertEqual(availability.update("ethernet", connected: false), true)
        XCTAssertEqual(availability.update("ethernet", connected: true), true)
        XCTAssertEqual(availability.update("wifi", connected: false), true)
        XCTAssertEqual(availability.update("ethernet", connected: false), false)
    }

    @MainActor private func withCore(_ body: (Core) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("test.conf")
        try "[General]\nhttp-listen = 127.0.0.1:6152\n[Rule]\nFINAL,REJECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "NetworkNotice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        try await body(core)
    }

    @MainActor func testALinkOutageIsAnnouncedOnceAndItsReturnReplacesTheNotice() async throws {
        try await withCore { core in
            core.networkNoticeGraceOverride = 0
            core.physicalNetworkAvailabilityChanged(true)
            for _ in 0..<3 { core.physicalNetworkAvailabilityChanged(false) }
            await core.networkNoticeTask?.value
            let notices = core.events.items.filter { $0.notice.subject == "connectivity" }
            XCTAssertEqual(notices.count, 1)
            XCTAssertEqual(notices.first?.count, 1, "repeats do not update the notification or its count")
            XCTAssertEqual(notices.first?.title, L("网络已断开"))
            core.physicalNetworkAvailabilityChanged(true)
            let recovery = core.events.items.filter { $0.notice.subject == "connectivity" }
            XCTAssertEqual(recovery.count, 1)
            XCTAssertEqual(recovery.first?.title, L("网络已恢复"))
        }
    }

    @MainActor func testAnOutageThatEndsWithinItsGraceIsNeverAnnounced() async throws {
        try await withCore { core in
            core.networkNoticeGraceOverride = 0.3
            core.physicalNetworkAvailabilityChanged(true)
            core.physicalNetworkAvailabilityChanged(false)
            XCTAssertTrue(core.networkVerdict.networkDown)
            core.physicalNetworkAvailabilityChanged(true)
            XCTAssertTrue(core.networkVerdict.networkWorks)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertFalse(core.networkNoticeOut)
            XCTAssertTrue(core.events.items.filter { $0.notice.subject == "connectivity" }.isEmpty,
                          "a network back within the grace period (waking up) says nothing, neither lost nor restored")
        }
    }

    func testNoticesWaitLongerRightAfterAWake() {
        XCTAssertEqual(NetworkNoticeGrace.seconds(sinceWake: nil), 10)
        XCTAssertEqual(NetworkNoticeGrace.seconds(sinceWake: 2), 28, "about 30 s after waking")
        XCTAssertEqual(NetworkNoticeGrace.seconds(sinceWake: 25), 10)
        XCTAssertEqual(NetworkNoticeGrace.seconds(sinceWake: 600), 10)
        XCTAssertFalse(NetworkNoticeGrace.backgroundMayRun(sinceWake: 3, physicalConnected: true))
        XCTAssertTrue(NetworkNoticeGrace.backgroundMayRun(sinceWake: 30, physicalConnected: nil))
        XCTAssertFalse(NetworkNoticeGrace.backgroundMayRun(sinceWake: nil, physicalConnected: false))
    }

    /// The background gate without a core: the link and a pause after waking, nothing else.
    @MainActor func testWithoutACoreTheBackgroundGateIsTheLinkAndTheWakeDelay() async throws {
        try await withCore { core in
            core.physicalNetworkAvailabilityChanged(true)
            let ready = await core.networkReadyForBackground()
            XCTAssertTrue(ready)
            core.lastWakeAt = Date()
            let justWoke = await core.networkReadyForBackground()
            XCTAssertFalse(justWoke)
            core.lastWakeAt = nil
            core.physicalNetworkAvailabilityChanged(false)
            let offline = await core.networkReadyForBackground()
            XCTAssertFalse(offline)
        }
    }

    @MainActor func testSleepingDoesNotReportDisconnected() async throws {
        try await withCore { core in
            core.networkNoticeGraceOverride = 0
            core.physicalNetworkAvailabilityChanged(true)
            core.systemWillSleep()
            core.physicalNetworkAvailabilityChanged(false)
            XCTAssertFalse(core.networkVerdict.networkDown)
            let sleeping = await core.networkReadyForBackground()
            XCTAssertFalse(sleeping)
            XCTAssertTrue(core.events.items.filter { $0.key == "network.connectivity" }.isEmpty)
        }
    }

    @MainActor func testOfflinePresentationKeepsActualViolationsVisible() throws {
        let now = Date()
        func guardStatus(_ reasons: [String], state: String = "failed") throws -> GuardStatus.Guard {
            let blocks = reasons.enumerated().map { i, reason in
                ["time_ms": Int64(now.timeIntervalSince1970 * 1000) - Int64(i * 1000),
                 "target": "example.test:443", "node": "Node", "ips": [], "reason": reason] as [String: Any]
            }
            let object: [String: Any] = ["name": "test", "policy": "", "expect": [], "blocked": blocks.count,
                "nodes": [["node": "Node", "state": state, "allowed": false, "ips": []]], "recent": blocks]
            return try JSONDecoder().decode(GuardStatus.Guard.self, from: JSONSerialization.data(withJSONObject: object))
        }
        let waits = ["the exit of Node is not checked yet", "could not check the exit of Node: timed out", "the check of Node expired"]
        let offline = try guardStatus(waits)
        XCTAssertTrue(offline.recent.allSatisfy(\.heldForConnectivity))
        XCTAssertEqual(EgressGuardPresentation.badge(offline, running: true, now: now, network: .init(conclusion: .disconnected, origin: .core, evidence: [], exitNode: nil, exitReason: nil)).0, "等待联网")
        for reason in ["exit 198.51.100.1 of Node is outside 203.0.113.1/32",
                       "Node rotates its exit (198.51.100.1)", "Node exits from this machine's own address",
                       "DIRECT sends it directly (rule FINAL)", "guarded UDP is not supported"] {
            let status = try guardStatus(waits + [reason])
            XCTAssertFalse(try XCTUnwrap(status.recent.last).heldForConnectivity)
            // The state word is the exit check's (VM round 13: no event words); the violation stays
            // visible as a refusal in the list, which does not fold it while offline.
            XCTAssertEqual(EgressGuardPresentation.badge(status, running: true, now: now, network: .init(conclusion: .disconnected, origin: .core, evidence: [], exitNode: nil, exitReason: nil)).0, "等待联网", reason)
        }
        let mismatch = try guardStatus([], state: "mismatch")
        XCTAssertEqual(EgressGuardPresentation.badge(mismatch, running: true, network: .init(conclusion: .disconnected, origin: .core, evidence: [], exitNode: nil, exitReason: nil)).0, "出口不符", "a wrong exit is said even while offline")
    }
}
