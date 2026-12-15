import XCTest
@testable import SluiceApp

/// The activity page's two derived readings (`docs/design-system.md` 7.4): the targets that keep
/// failing, and where each busy app's traffic goes.
final class ActivityFactsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// `k4`: from a core that classifies failures (it sent the `failure` key); `failure` implies it.
    /// `endedAgo`: when it ended (failures end where they start unless given); nil while open.
    private func connection(_ id: Int, _ target: String, outbound: String = "HK 01", secondsAgo: Double, notes: [String] = [],
                            failure: ConnectionFailure? = nil, k4: Bool = false, connectMs: Int? = nil, endedAgo: Double?? = .none,
                            proto: String = "TCP") -> Connection {
        func ms(_ ago: Double) -> Int64 { Int64((now.timeIntervalSince1970 - ago) * 1000) }
        var c = Connection(id: id, time: "", proto: proto, target: target, policy: "Proxy", rule: "FINAL", outbound: outbound,
                           process: nil, src: nil, startMs: ms(secondsAgo))
        c.notes = notes.map { ConnectionNote(kind: $0, node: "HK 01", ms: 3000, detail: nil) }
        c.failure = failure
        c.classifiesFailures = k4 || failure != nil
        c.connectMs = connectMs
        switch endedAgo {
        case .none: c.endMs = failure != nil ? ms(secondsAgo) : nil
        case .some(let ago): c.endMs = ago.map(ms)
        }
        return c
    }
    /// An established K4 success: set up in 40 ms, ended `endedAgo` (nil: still open).
    private func success(_ id: Int, _ target: String, secondsAgo: Double, endedAgo: Double?, outbound: String = "HK 01", proto: String = "TCP") -> Connection {
        connection(id, target, outbound: outbound, secondsAgo: secondsAgo, k4: true, connectMs: 40, endedAgo: .some(endedAgo), proto: proto)
    }

    func testAHostThatFailedTwiceInTenMinutesIsFailing() {
        let targets = ActivityFacts.failingTargets([
            connection(1, "api.example.com:443", secondsAgo: 30, notes: ["timeout"]),
            connection(2, "api.example.com:443", secondsAgo: 90, notes: ["failed"]),
            connection(3, "once.example.com:443", secondsAgo: 60, notes: ["failed"]),
            connection(4, "fine.example.com:443", secondsAgo: 60, notes: ["connected"]),
        ], now: now)
        XCTAssertEqual(targets, [.init(host: "api.example.com", count: 2, reason: .failed, outbound: "HK 01")],
                       "one timeout of two is not mostly timeouts; the exit they took is named")
    }

    func testFailuresOlderThanTenMinutesDoNotCount() {
        let targets = ActivityFacts.failingTargets([
            connection(1, "old.example.com:443", secondsAgo: 30, notes: ["timeout"]),
            connection(2, "old.example.com:443", secondsAgo: 700, notes: ["timeout"]),
        ], now: now)
        XCTAssertEqual(targets, [])
    }

    /// Ad and tracker blocking is the user's intent: a REJECT by rule is no failure.
    func testRejectedByRuleIsNotAFailure() {
        let targets = ActivityFacts.failingTargets([
            connection(1, "ads.example.com:443", outbound: "REJECT", secondsAgo: 10, notes: ["rejected"]),
            connection(2, "ads.example.com:443", outbound: "REJECT-DROP", secondsAgo: 20, notes: ["rejected"]),
            connection(3, "ads.example.com:443", outbound: "REJECT", secondsAgo: 30),
        ], now: now)
        XCTAssertEqual(targets, [])
    }

    func testAtMostThreeTargetsMostFailuresFirst() {
        var all: [Connection] = []
        var id = 0
        for (host, count) in [("a.example", 2), ("b.example", 5), ("c.example", 3), ("d.example", 4)] {
            for _ in 0..<count { id += 1; all.append(connection(id, "\(host):443", secondsAgo: Double(id), notes: ["failed"])) }
        }
        XCTAssertEqual(ActivityFacts.failingTargets(all, now: now).map(\.host), ["b.example", "d.example", "c.example"])
    }

    func testAppsAreTheThreeBusiestWithWhereTheirTrafficGoes() {
        let apps = ActivityFacts.busiestApps([
            .init(app: "Safari", outbound: "HK 01", rate: 3_000_000),
            .init(app: "Safari", outbound: "DIRECT", rate: 100_000),
            .init(app: "微信", outbound: "DIRECT", rate: 400_000),
            .init(app: "curl", outbound: "HK 01", rate: 1_600_000),
            .init(app: "Mail", outbound: "DIRECT", rate: 2_000),
            .init(app: "Ads", outbound: "REJECT", rate: 0),
        ])
        XCTAssertEqual(apps, [
            .init(app: "Safari", rate: 3_100_000, route: .mixed),
            .init(app: "curl", rate: 1_600_000, route: .proxy),
            .init(app: "微信", rate: 400_000, route: .direct),
        ])
    }

    /// Rejected connections carry no traffic and say nothing of where the app's traffic goes.
    func testRejectedFlowsDoNotMakeAnAppMixed() {
        let apps = ActivityFacts.busiestApps([
            .init(app: "Safari", outbound: "HK 01", rate: 1_000),
            .init(app: "Safari", outbound: "REJECT", rate: 0),
        ])
        XCTAssertEqual(apps.first?.route, .proxy)
    }

    func testTheFailingTargetSaysWhyAndWhere() {
        let targets = ActivityFacts.failingTargets([
            connection(1, "imap.dead.test:993", outbound: "Dead SG", secondsAgo: 30, notes: ["timeout"]),
            connection(2, "imap.dead.test:993", outbound: "Dead SG", secondsAgo: 60, notes: ["timeout"]),
            connection(3, "imap.dead.test:993", outbound: "DIRECT", secondsAgo: 90, notes: ["failed"]),
        ], now: now)
        XCTAssertEqual(targets.first?.reason, .timedOut)
        XCTAssertEqual(targets.first?.outbound, "Dead SG")
    }

    // MARK: Live, recovered, quiet (VM round 20)

    /// A host that answered after its last failure is recovered: not listed, though its failures
    /// are still in the ten-minute window; one that is still failing stays.
    func testARecoveredHostIsNotFailing() {
        let failure = ConnectionFailure(code: .timeout, stage: .node)
        let targets = ActivityFacts.failingTargets([
            connection(1, "10.77.0.2:80", secondsAgo: 50, failure: failure),
            connection(2, "10.77.0.2:80", secondsAgo: 40, failure: failure),
            success(3, "10.77.0.2:80", secondsAgo: 30, endedAgo: 29),
            connection(4, "10.77.0.9:80", secondsAgo: 50, failure: failure),
            connection(5, "10.77.0.9:80", secondsAgo: 20, failure: failure),
            // A success that ended before the last failure does not recover it.
            success(6, "10.77.0.9:80", secondsAgo: 45, endedAgo: 44),
        ], now: now)
        XCTAssertEqual(targets.map(\.host), ["10.77.0.9"])
    }

    /// A host that has not failed for a minute has gone quiet: not listed, though its count in
    /// the window is unchanged. An old core's connected note is a success too.
    func testAQuietHostIsNotFailingAndAnOldCoresConnectedNoteIsASuccess() {
        XCTAssertEqual(ActivityFacts.failingTargets([
            connection(1, "10.77.0.3:80", secondsAgo: 240, notes: ["timeout"]),
            connection(2, "10.77.0.3:80", secondsAgo: 230, notes: ["timeout"]),
        ], now: now), [], "gone quiet")
        XCTAssertEqual(ActivityFacts.failingTargets([
            connection(1, "old.test:80", secondsAgo: 30, notes: ["failed"]),
            connection(2, "old.test:80", secondsAgo: 20, notes: ["failed"]),
            connection(3, "old.test:80", secondsAgo: 10, notes: ["connected"]),
        ], now: now), [], "recovered by an old core's note")
    }

    /// The band: a recovering host's row turns grey at once and leaves after the hold.
    func testARecoveringHostsRowTurnsGreyThenLeaves() {
        let failure = ConnectionFailure(code: .refused, stage: .target)
        var list = [connection(1, "10.77.0.2:80", secondsAgo: 20, failure: failure),
                    connection(2, "10.77.0.2:80", secondsAgo: 10, failure: failure)]
        var hold = ActivityFacts.FailingHold()
        XCTAssertEqual(hold.update(ActivityFacts.failingTargets(list, now: now), uptime: 0).rows.map(\.live), [true])
        list.append(success(3, "10.77.0.2:80", secondsAgo: 5, endedAgo: 4))
        XCTAssertEqual(hold.update(ActivityFacts.failingTargets(list, now: now), uptime: 1).rows.map(\.live), [false], "grey now")
        XCTAssertEqual(hold.update(ActivityFacts.failingTargets(list, now: now.addingTimeInterval(60)), uptime: 61).rows, [], "gone after the hold")
    }

    // MARK: K4: the core's failure code and stage

    /// The reason is the host's most common code and stage; every failure counts, and a retried
    /// success (a failed note, no failure) does not once the core classifies failures.
    func testK4TheReasonIsTheMostCommonCodeAndStage() {
        let nodeTimeout = ConnectionFailure(code: .timeout, stage: .node)
        let targets = ActivityFacts.failingTargets([
            connection(1, "imap.dead.test:993", outbound: "Dead SG", secondsAgo: 30, failure: nodeTimeout),
            connection(2, "imap.dead.test:993", outbound: "Dead SG", secondsAgo: 40, failure: nodeTimeout),
            connection(3, "imap.dead.test:993", outbound: "DIRECT", secondsAgo: 50, failure: .init(code: .refused, stage: .target)),
            connection(4, "retried.test:443", secondsAgo: 20, notes: ["failed", "retry", "connected"], k4: true, connectMs: 80),
            connection(5, "retried.test:443", secondsAgo: 25, notes: ["failed", "retry", "connected"], k4: true, connectMs: 80),
        ], now: now)
        XCTAssertEqual(targets, [.init(host: "imap.dead.test", count: 3, reason: .code(nodeTimeout), outbound: "Dead SG")])
        XCTAssertEqual(ActivityConclusion.failingDetail(targets[0]), "3 次失败 · 节点连接超时 · 经 Dead SG")
    }

    /// Review 457a90df #1: the core lists a connection when it decides the route, before it
    /// connects. A retrying host whose attempts keep timing out, with the next one in flight,
    /// stays live every second and does not flap.
    func testARetryingHostWithAnAttemptInFlightStaysLive() {
        let failure = ConnectionFailure(code: .timeout, stage: .node)
        var hold = ActivityFacts.FailingHold()
        for second in 0..<30 {
            let at = now.addingTimeInterval(Double(second))
            var list: [Connection] = []
            // An attempt every 10 s that times out after 8 s; the newest one still connecting.
            for (i, start) in stride(from: -60.0, through: Double(second), by: 10).enumerated() {
                let ago = Double(second) - start
                var c = connection(i, "retry.test:443", secondsAgo: ago - Double(second), k4: true, endedAgo: .some(nil))
                if ago >= 8 { c.failure = failure; c.endMs = c.startMs + 8000 }
                list.append(c)
            }
            let rows = hold.update(ActivityFacts.failingTargets(list, now: at), uptime: Double(second)).rows
            XCTAssertEqual(rows.map(\.live), [true], "second \(second)")
        }
    }

    /// Review #5: an established connection is timed at when it was last alive. A long-lived (or
    /// HTTP/2) one that opened before the failures and is still open clears them; one that ended
    /// before them does not; a UDP flow that never connected is no success.
    func testALongLivedSuccessClearsAndAnUnconnectedUDPFlowDoesNot() {
        let failure = ConnectionFailure(code: .refused, stage: .target)
        let failures = [connection(1, "h2.test:443", secondsAgo: 20, failure: failure), connection(2, "h2.test:443", secondsAgo: 10, failure: failure)]
        XCTAssertEqual(ActivityFacts.failingTargets(failures + [success(3, "h2.test:443", secondsAgo: 300, endedAgo: nil)], now: now), [],
                       "open since before the failures, still alive")
        XCTAssertEqual(ActivityFacts.failingTargets(failures + [success(3, "h2.test:443", secondsAgo: 300, endedAgo: 200)], now: now).count, 1)
        let udp = connection(3, "h2.test:443", secondsAgo: 5, k4: true, endedAgo: .some(nil), proto: "UDP")
        XCTAssertEqual(ActivityFacts.failingTargets(failures + [udp], now: now).count, 1, "a flow that never connected")
        let connectedUDP = connection(3, "h2.test:443", secondsAgo: 5, notes: ["connected"], k4: true, endedAgo: .some(nil), proto: "UDP")
        XCTAssertEqual(ActivityFacts.failingTargets(failures + [connectedUDP], now: now), [])
    }

    /// Review #6: a K4 core that reports no failure at all still classifies: its retried
    /// successes (failed notes, `failure` null) are no failures. The key, not a value, decides.
    func testAK4CoreWithoutFailuresIsNotReadByItsNotes() throws {
        let json = #"[{"id":1,"time_ms":1799999990000,"network":"tcp","target":"retried.test:443","policy":"P","rule":"FINAL","outbound":"HK","connect_ms":90,"failure":null,"failure_stage":null,"notes":[{"kind":"failed","node":"HK"},{"kind":"retry","node":"JP"},{"kind":"connected","node":"JP"}]},{"id":2,"time_ms":1799999995000,"network":"tcp","target":"retried.test:443","policy":"P","rule":"FINAL","outbound":"HK","connect_ms":90,"failure":null,"failure_stage":null,"notes":[{"kind":"timeout","node":"HK"},{"kind":"connected","node":"JP"}]}]"#
        let list = try JSONDecoder().decode([Connection].self, from: Data(json.utf8))
        XCTAssertTrue(list.allSatisfy(\.classifiesFailures))
        XCTAssertEqual(ActivityFacts.failingTargets(list, now: now), [])
        // The same from a core older than K4 (no key): its notes count.
        let old = try JSONDecoder().decode([Connection].self, from: Data(json.replacingOccurrences(of: #","failure":null,"failure_stage":null"#, with: "").utf8))
        XCTAssertFalse(old.contains(where: \.classifiesFailures))
        XCTAssertEqual(ActivityFacts.failingTargets(old.map { var c = $0; c.connectMs = nil; c.notes.removeAll { $0.kind == "connected" }; return c }, now: now).count, 1)
    }

    /// Review #7: the request inspector, the panel's 仅显示失败 and the status band share one
    /// rule. On a K4 core a retried success (a `failed` note, `failure` null) is no failure; a
    /// core older than K4 is read by its notes.
    func testTheRequestVerdictTakesTheCoresClassification() {
        let retried = connection(1, "retried.test:443", secondsAgo: 5, notes: ["failed", "retry", "connected"], k4: true, connectMs: 80, endedAgo: .some(4))
        XCTAssertEqual(RequestDecision.verdict(DashboardRequest(retried), httpStatus: nil, httpFailed: false), .done)
        XCTAssertFalse(DashboardRequestsView.isRefusedOrFailed(DashboardRequest(retried)))
        var old = retried; old.classifiesFailures = false
        XCTAssertEqual(RequestDecision.verdict(DashboardRequest(old), httpStatus: nil, httpFailed: false), .failed)
        let failed = connection(2, "dead.test:443", secondsAgo: 5, failure: .init(code: .timeout, stage: .node))
        XCTAssertEqual(RequestDecision.verdict(DashboardRequest(failed), httpStatus: nil, httpFailed: false), .failed)
        XCTAssertTrue(DashboardRequestsView.isRefusedOrFailed(DashboardRequest(failed)))
    }

    /// Offline and confirming (not reproducible in the VM lab): no target joins the band, the
    /// rows shown fade by the hold rule; a stopped core clears them at once.
    func testNoNewFailingRowWhileTheNetworkIsDownOrConfirming() {
        let failure = ConnectionFailure(code: .timeout, stage: .node)
        let list = [connection(1, "a.test:443", secondsAgo: 20, failure: failure), connection(2, "a.test:443", secondsAgo: 10, failure: failure)]
        XCTAssertEqual(ActivityFacts.failingNow(list, running: true, networkWorks: true, now: now)?.count, 1)
        XCTAssertEqual(ActivityFacts.failingNow(list, running: true, networkWorks: false, now: now), [])
        XCTAssertNil(ActivityFacts.failingNow(list, running: false, networkWorks: true, now: now))
        var hold = ActivityFacts.FailingHold()
        _ = hold.update(ActivityFacts.failingNow(list, running: true, networkWorks: true, now: now), uptime: 0)
        XCTAssertEqual(hold.update(ActivityFacts.failingNow(list, running: true, networkWorks: false, now: now), uptime: 1).rows.map(\.live), [false])
        XCTAssertEqual(hold.update(ActivityFacts.failingNow(list, running: true, networkWorks: false, now: now), uptime: 61).rows, [])
    }

    /// REJECT by rule and the egress guard's holds are intent, not failures, with K4 too.
    func testK4RejectAndGuardHoldsAreNoFailures() {
        let failure = ConnectionFailure(code: .failed, stage: .target)
        var guarded = connection(3, "chatgpt.com:443", secondsAgo: 10, failure: failure)
        guarded.notes = [ConnectionNote(kind: "guard", node: nil, ms: nil, detail: "the exit of HK 01 is not checked yet")]
        var guarded2 = guarded; guarded2.id = 4
        let targets = ActivityFacts.failingTargets([
            connection(1, "ads.example.com:443", outbound: "REJECT", secondsAgo: 10, failure: failure),
            connection(2, "ads.example.com:443", outbound: "REJECT", secondsAgo: 20, failure: failure),
            guarded, guarded2,
        ], now: now)
        XCTAssertEqual(targets, [])
    }

    /// Target-stage words have no subject when direct; through a node they name the target.
    func testK4TheDetailNamesTheNodeOnlyAtTheNode() {
        let direct = ActivityFacts.FailingTarget(host: "a.test", count: 5, reason: .code(.init(code: .refused, stage: .target)), outbound: "DIRECT")
        XCTAssertEqual(ActivityConclusion.failingDetail(direct), "5 次失败 · 连接被拒绝 · 直连")
        let proxied = ActivityFacts.FailingTarget(host: "a.test", count: 5, reason: .code(.init(code: .refused, stage: .target)), outbound: "HK 01")
        XCTAssertEqual(ActivityConclusion.failingDetail(proxied), "5 次失败 · 目标拒绝连接 · 经 HK 01")
        let old = ActivityFacts.FailingTarget(host: "a.test", count: 2, reason: .failed, outbound: "HK 01")
        XCTAssertEqual(ActivityConclusion.failingDetail(old), "2 次失败 · 连接失败 · 经 HK 01", "an old core: only timeout or failure")
    }

    func testThePrimaryAddressComesFirst() {
        let list = [LocalIPAddress(interface: "en0", address: "1.1.1.1"), LocalIPAddress(interface: "en0", address: "192.168.64.3"),
                    LocalIPAddress(interface: "en1", address: "10.0.0.2")]
        let ordered = LocalIPAddress.ordered(list, primary: (interface: "en0", addresses: ["192.168.64.3"]))
        XCTAssertEqual(ordered.map(\.address), ["192.168.64.3", "1.1.1.1", "10.0.0.2"], "an alias is not the Mac's address")
    }

    func testAnOutputFileIsNotTheScript() {
        XCTAssertNil(AppNames.script(in: ["node", "-s", "-o", "/dev/null", "http://127.0.0.1:8080/x"]))
        XCTAssertEqual(AppNames.script(in: ["node", "/usr/local/lib/node_modules/@google/gemini-cli/bin.js"]), "@google/gemini-cli")
    }

    func testCoreErrorsReadAsAReason() {
        XCTAssertEqual(CoreErrorSummary.text("probe HTTPS handshake: received corrupt message of type InvalidContentType"), "TLS 握手失败")
        XCTAssertEqual(CoreErrorSummary.text("connect to 203.0.113.9:1080: operation timed out"), "连接超时")
        XCTAssertEqual(CoreErrorSummary.text("something new"), "连接失败")
    }
}
