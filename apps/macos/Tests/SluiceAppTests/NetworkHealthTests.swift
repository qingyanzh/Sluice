import XCTest
@testable import SluiceApp

final class NetworkHealthTests: XCTestCase {
    func testConnectedPathStillNeedsInternetAndTwoFailedRounds() {
        var health = NetworkHealth()
        health.physicalPath(true)
        XCTAssertFalse(health.needsAttention)
        health.receive(success: true)
        health.receive(success: false)
        XCTAssertFalse(health.needsAttention, "a transient failure must not declare an outage")
        health.receive(success: false)
        XCTAssertEqual(health.phase, .unavailable)
        XCTAssertTrue(health.needsAttention)
        XCTAssertTrue(health.receive(success: true))
        XCTAssertEqual(health.phase, .available)
        XCTAssertEqual(health.failures, 0)
        XCTAssertFalse(health.receive(success: true), "only the transition is a recovery")
    }

    func testLinkRestorationWaitsForAnActualProbe() {
        var health = NetworkHealth()
        health.physicalPath(false)
        XCTAssertEqual(health.phase, .disconnected)
        XCTAssertFalse(health.receive(success: true), "an old probe cannot override a disconnected path")
        health.physicalPath(true)
        XCTAssertEqual(health.phase, .recovering)
        XCTAssertTrue(health.needsAttention)
        XCTAssertTrue(health.receive(success: true))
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

    func testCaptivePortalAndErrorPagesAreNotConnectivity() {
        let empty = NetworkHealthProbe.endpoints[0], apple = NetworkHealthProbe.endpoints[2]
        XCTAssertTrue(NetworkHealthProbe.accepts(empty, status: 204, body: Data()))
        for status in [200, 302, 403, 503] {
            XCTAssertFalse(NetworkHealthProbe.accepts(empty, status: status, body: Data("login".utf8)))
        }
        let success = Data("<HTML><TITLE>Success</TITLE><BODY>Success</BODY></HTML>".utf8)
        XCTAssertTrue(NetworkHealthProbe.accepts(apple, status: 200, body: success))
        XCTAssertFalse(NetworkHealthProbe.accepts(apple, status: 302, body: success))
        XCTAssertFalse(NetworkHealthProbe.accepts(apple, status: 200, body: Data("<title>Login</title>".utf8)))
        XCTAssertFalse(NetworkHealthProbe.accepts(apple, status: 200, body: success + Data(repeating: 32, count: 4096)))
    }

    func testProbeUsesSluiceListenerAndNeverCreatesADirectBypass() {
        let proxy = NetworkHealthProbe.configuration(proxy: "0.0.0.0:6152")
        let settings = proxy.connectionProxyDictionary
        XCTAssertEqual(settings?["HTTPSProxy"] as? String, "127.0.0.1")
        XCTAssertEqual(settings?["HTTPSPort"] as? Int, 6152)
        XCTAssertEqual(settings?["HTTPSEnable"] as? Int, 1)
        XCTAssertEqual(settings?["ProxyAutoConfigEnable"] as? Int, 0)
        XCTAssertNil(settings?["ExceptionsList"])
        XCTAssertNil(NetworkHealthProbe.configuration(proxy: nil).connectionProxyDictionary,
                     "when stopped, retain system routing rather than installing a bypass")
        XCTAssertLessThanOrEqual(proxy.timeoutIntervalForResource, 5)
        XCTAssertNil(proxy.httpCookieStorage)
        XCTAssertNil(proxy.urlCredentialStorage)
    }

    @MainActor private func withCore(_ body: (Core) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("test.conf")
        try "[General]\nhttp-listen = 127.0.0.1:6152\n[Rule]\nFINAL,REJECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "NetworkHealth.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        try await body(core)
    }

    @MainActor func testRepeatedFailuresPostOnceAndRecoveryReplacesNotice() async throws {
        try await withCore { core in
            core.networkNoticeGraceOverride = 0
            core.physicalNetworkAvailabilityChanged(true)
            let original = core.readConfig()
            for _ in 0..<6 { await core.checkNetworkHealth { _ in false } }
            await core.networkNoticeTask?.value
            let notices = core.events.items.filter { $0.notice.subject == "connectivity" }
            XCTAssertEqual(notices.count, 1)
            XCTAssertEqual(notices.first?.count, 1, "retries do not update the notification or its count")
            XCTAssertEqual(notices.first?.title, L("已连接网络，但暂时无法联网"))
            await core.checkNetworkHealth { _ in true }
            await core.checkNetworkHealth { _ in true }
            let recovery = core.events.items.filter { $0.notice.subject == "connectivity" }
            XCTAssertEqual(recovery.count, 1)
            XCTAssertEqual(recovery.first?.count, 1)
            XCTAssertEqual(recovery.first?.title, L("网络已恢复"))
            XCTAssertEqual(core.readConfig(), original, "connectivity detection cannot change guard or routing configuration")
            XCTAssertNil(core.networkHealthTask, "isolated cores do not start internet requests")
        }
    }

    @MainActor func testAnOutageThatEndsWithinItsGraceIsNeverAnnounced() async throws {
        try await withCore { core in
            core.networkNoticeGraceOverride = 0.3
            core.physicalNetworkAvailabilityChanged(true)
            await core.checkNetworkHealth { _ in true }
            core.physicalNetworkAvailabilityChanged(false)
            XCTAssertTrue(core.networkHealth.needsAttention)
            core.physicalNetworkAvailabilityChanged(true)
            await core.checkNetworkHealth { _ in true }
            XCTAssertEqual(core.networkHealth.phase, .available)
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertFalse(core.networkHealthAnnounced)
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

    @MainActor func testStaleAndConcurrentResultsCannotOverwriteNewPath() async throws {
        try await withCore { core in
            core.physicalNetworkAvailabilityChanged(true)
            await core.checkNetworkHealth { _ in
                var duplicateRan = false
                await core.checkNetworkHealth { _ in duplicateRan = true; return false }
                XCTAssertFalse(duplicateRan)
                core.physicalNetworkAvailabilityChanged(false)
                core.physicalNetworkAvailabilityChanged(true)
                return true
            }
            XCTAssertEqual(core.networkHealth.phase, .recovering, "the success belongs to the old link")
            XCTAssertFalse(core.networkHealthChecking)
            await core.checkNetworkHealth { _ in true }
            XCTAssertEqual(core.networkHealth.phase, .available)
        }
    }

    @MainActor func testSleepingDoesNotReportDisconnectedOrAcceptLateChecks() async throws {
        try await withCore { core in
            core.physicalNetworkAvailabilityChanged(true)
            await core.checkNetworkHealth { _ in
                core.systemWillSleep()
                core.physicalNetworkAvailabilityChanged(false)
                return false
            }
            XCTAssertEqual(core.networkHealth.failures, 0)
            XCTAssertFalse(core.networkHealth.needsAttention)
            XCTAssertTrue(core.events.items.filter { $0.key == "network.connectivity" }.isEmpty)
            await core.checkNetworkHealth { _ in XCTFail("no checks during sleep"); return false }
        }
    }

    @MainActor func testSameInterfaceNetworkChangeDiscardsOldEvidence() async throws {
        try await withCore { core in
            core.physicalNetworkAvailabilityChanged(true)
            await core.checkNetworkHealth { _ in false }
            XCTAssertEqual(core.networkHealth.failures, 1)
            await core.checkNetworkHealth { _ in
                core.invalidateNetworkHealth()
                return false
            }
            XCTAssertEqual(core.networkHealth.failures, 0)
            await core.checkNetworkHealth { _ in false }
            XCTAssertFalse(core.networkHealth.needsAttention, "failures on different networks cannot be combined")
            await core.checkNetworkHealth { _ in false }
            XCTAssertEqual(core.networkHealth.phase, .unavailable)
        }
    }

    @MainActor func testChangedRoutingAndCancelledChecksDoNotPublishResults() async throws {
        try await withCore { core in
            await core.checkNetworkHealth { _ in
                core.setMode("direct")
                return false
            }
            XCTAssertEqual(core.mode, "direct")
            XCTAssertEqual(core.networkHealth.failures, 0, "the measurement used the previous routing mode")
            let task = Task {
                await core.checkNetworkHealth { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                    return false
                }
            }
            await task.value
            XCTAssertEqual(core.networkHealth.failures, 0)
            XCTAssertTrue(core.events.items.filter { $0.key == "network.connectivity" }.isEmpty)
            XCTAssertFalse(core.networkHealthChecking)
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
        XCTAssertEqual(EgressGuardPresentation.badge(offline, running: true, now: now, networkUnavailable: true).0, "等待联网")
        for reason in ["exit 198.51.100.1 of Node is outside 203.0.113.1/32",
                       "Node rotates its exit (198.51.100.1)", "Node exits from this machine's own address",
                       "DIRECT sends it directly (rule FINAL)", "guarded UDP is not supported"] {
            let status = try guardStatus(waits + [reason])
            XCTAssertFalse(try XCTUnwrap(status.recent.last).heldForConnectivity)
            XCTAssertEqual(EgressGuardPresentation.badge(status, running: true, now: now, networkUnavailable: true).0, "正在拦截", reason)
        }
        let mismatch = try guardStatus([], state: "mismatch")
        XCTAssertEqual(EgressGuardPresentation.badge(mismatch, running: true, networkUnavailable: true).0, "请求已拦截")
    }
}
