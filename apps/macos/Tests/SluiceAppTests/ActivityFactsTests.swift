import XCTest
@testable import SluiceApp

/// The activity page's two derived readings (`docs/design-system.md` 7.4): the targets that keep
/// failing, and where each busy app's traffic goes.
final class ActivityFactsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func connection(_ id: Int, _ target: String, outbound: String = "HK 01", secondsAgo: Double, notes: [String] = []) -> Connection {
        var c = Connection(id: id, time: "", proto: "TCP", target: target, policy: "Proxy", rule: "FINAL", outbound: outbound,
                           process: nil, src: nil, startMs: Int64((now.timeIntervalSince1970 - secondsAgo) * 1000))
        c.notes = notes.map { ConnectionNote(kind: $0, node: "HK 01", ms: 3000, detail: nil) }
        return c
    }

    func testAHostThatFailedTwiceInTenMinutesIsFailing() {
        let targets = ActivityFacts.failingTargets([
            connection(1, "api.example.com:443", secondsAgo: 30, notes: ["timeout"]),
            connection(2, "api.example.com:443", secondsAgo: 90, notes: ["failed"]),
            connection(3, "once.example.com:443", secondsAgo: 60, notes: ["failed"]),
            connection(4, "fine.example.com:443", secondsAgo: 60, notes: ["connected"]),
        ], now: now)
        XCTAssertEqual(targets, [.init(host: "api.example.com", count: 2, timedOut: false, outbound: "HK 01")],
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
        XCTAssertEqual(targets.first?.timedOut, true)
        XCTAssertEqual(targets.first?.outbound, "Dead SG")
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
