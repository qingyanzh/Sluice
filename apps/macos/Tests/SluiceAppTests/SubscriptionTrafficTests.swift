import XCTest
@testable import SluiceApp

final class SubscriptionTrafficTests: XCTestCase {
    private func node(_ name: String, _ bytes: UInt64) -> TrafficTotal {
        try! JSONDecoder().decode(TrafficTotal.self, from: Data(#"{"name":"\#(name)","up":\#(bytes),"down":0}"#.utf8))
    }

    func testLargeCountersSaturateAcrossNodesRunsAndRename() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let huge = TrafficTotal(name: "@A/HK", up: .max, down: .max)
        var ledger = SubscriptionTrafficLedger()
        ledger.record(nodes: [huge, node("@A/JP", 100)], run: "one", now: now)
        XCTAssertEqual(ledger.today("A", now: now), .max)
        ledger.record(nodes: [node("@A/HK", 5), node("@B/JP", 10)], run: "two", now: now)
        XCTAssertEqual(ledger.today("A", now: now), .max)
        ledger.rename("A", to: "B")
        XCTAssertEqual(ledger.today("B", now: now), .max)
        ledger = try JSONDecoder().decode(SubscriptionTrafficLedger.self, from: JSONEncoder().encode(ledger))
        ledger.record(nodes: [node("@A/HK", 6), node("@B/JP", 11)], run: "two", now: now)
        XCTAssertEqual(ledger.today("B", now: now), .max)
    }

    func testAddsGrowthPerSourceAndRestartsWithANewCoreRun() {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        var ledger = SubscriptionTrafficLedger()
        ledger.record(nodes: [node("@A/HK", 100), node("@A/JP", 50), node("@B/US", 10), node("Local", 999)], run: "1", now: day)
        XCTAssertEqual(ledger.today("A", now: day), 150)
        XCTAssertEqual(ledger.today("B", now: day), 10)
        ledger.record(nodes: [node("@A/HK", 160), node("@A/JP", 50), node("@B/US", 10)], run: "1", now: day)
        XCTAssertEqual(ledger.today("A", now: day), 210)
        // A new core run starts its counters at zero.
        ledger.record(nodes: [node("@A/HK", 5)], run: "2", now: day)
        XCTAssertEqual(ledger.today("A", now: day), 215)
        XCTAssertEqual(ledger.recent("A", count: 2, now: day), [0, 215])
        XCTAssertEqual(ledger.sources(now: day), ["A", "B"])
    }
    func testRenameCarriesHistoryAndCountsOldLiveConnectionsAndNewNodesOnlyOnce() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var ledger = SubscriptionTrafficLedger()
        ledger.record(nodes: [node("@A/HK", 100)], run: "one", now: now.addingTimeInterval(-86400))
        ledger.record(nodes: [node("@A/HK", 150)], run: "one", now: now)
        ledger.rename("A", to: "B")
        XCTAssertEqual(ledger.recent("B", count: 2, now: now), [100, 50])
        // Old sockets continue accumulating while fresh sockets use @B.
        ledger.record(nodes: [node("@A/HK", 170), node("@B/HK", 30)], run: "one", now: now)
        XCTAssertEqual(ledger.today("B", now: now), 100)
        ledger.record(nodes: [node("@A/HK", 170), node("@B/HK", 30)], run: "one", now: now)
        XCTAssertEqual(ledger.today("B", now: now), 100)
        XCTAssertEqual(ledger.sources(now: now), ["B"])
        // Aliases and raw baselines survive app relaunch.
        ledger = try JSONDecoder().decode(SubscriptionTrafficLedger.self, from: JSONEncoder().encode(ledger))
        ledger.rename("B", to: "C")
        ledger.record(nodes: [node("@A/HK", 175), node("@B/HK", 40), node("@C/HK", 5)], run: "one", now: now)
        XCTAssertEqual(ledger.today("C", now: now), 120)
        ledger.rename("C", to: "A")
        ledger.record(nodes: [node("@A/HK", 180), node("@B/HK", 45), node("@C/HK", 10)], run: "one", now: now)
        XCTAssertEqual(ledger.today("A", now: now), 135)
        XCTAssertEqual(ledger.sources(now: now), ["A"])
        ledger.record(nodes: [node("@A/HK", 20)], run: "two", now: now)
        XCTAssertEqual(ledger.today("A", now: now), 155)
    }

    func testExistingLedgerWithoutAliasesStillDecodes() throws {
        let old = Data(#"{"days":{"2026-11-01":{"A":42}},"lastTotals":{"A":42},"lastRun":"one"}"#.utf8)
        let ledger = try JSONDecoder().decode(SubscriptionTrafficLedger.self, from: old)
        XCTAssertEqual(ledger.canonicalSource("A"), "A")
        XCTAssertEqual(ledger.days["2026-11-01"]?["A"], 42)
    }

    func testResetKeepsLiveCounterBaselinesAndRenamedSourceIdentity() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var ledger = SubscriptionTrafficLedger()
        ledger.record(nodes: [node("@A/HK", 100), node("@B/JP", 50)], run: "one", now: now.addingTimeInterval(-86400))
        ledger.rename("A", to: "Work")
        ledger.reset(nodes: [node("@A/HK", 140), node("@B/JP", 80)], run: "one", now: now)
        XCTAssertTrue(ledger.days.isEmpty)
        XCTAssertEqual(ledger.lastTotals, ["A": 140, "B": 80])
        XCTAssertEqual(ledger.canonicalSource("A"), "Work")
        // Repeating the current snapshot must not restore old traffic.
        ledger.record(nodes: [node("@A/HK", 140), node("@B/JP", 80)], run: "one", now: now)
        XCTAssertEqual(ledger.today("Work", now: now), 0)
        // Existing sockets and new namespaced sockets both count only new bytes.
        ledger.record(nodes: [node("@A/HK", 150), node("@Work/HK", 5), node("@B/JP", 90)], run: "one", now: now)
        XCTAssertEqual(ledger.today("Work", now: now), 15)
        XCTAssertEqual(ledger.today("B", now: now), 10)
        ledger = try JSONDecoder().decode(SubscriptionTrafficLedger.self, from: JSONEncoder().encode(ledger))
        ledger.reset()
        ledger.record(nodes: [node("@A/HK", 153), node("@Work/HK", 7), node("@B/JP", 90)], run: "one", now: now)
        XCTAssertEqual(ledger.today("Work", now: now), 5)
        XCTAssertEqual(ledger.today("B", now: now), 0)
        ledger.record(nodes: [node("@Work/HK", 3)], run: "two", now: now)
        XCTAssertEqual(ledger.today("Work", now: now), 8)
    }

    @MainActor func testStoppedResetPersistsZeroHistoryWithoutLosingBaselines() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "TrafficReset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        var ledger = SubscriptionTrafficLedger()
        ledger.record(nodes: [node("@A/HK", 120)], run: "one")
        defaults.set(try JSONEncoder().encode(ledger), forKey: "subscriptionTraffic.v1")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let error = await core.resetSubscriptionTraffic()
        XCTAssertNil(error)
        XCTAssertEqual(core.subscriptionTraffic.today("A"), 0)
        XCTAssertEqual(core.subscriptionTraffic.lastTotals, ["A": 120])
        XCTAssertFalse(core.resettingSubscriptionTraffic)
        let saved = try JSONDecoder().decode(SubscriptionTrafficLedger.self, from: XCTUnwrap(defaults.data(forKey: "subscriptionTraffic.v1")))
        XCTAssertTrue(saved.days.isEmpty)
        XCTAssertEqual(saved.lastTotals, ["A": 120])
        XCTAssertEqual(core.state, .stopped)
    }

}

final class SubscriptionTrafficOrderTests: XCTestCase {
    func testProfileSwitchShowsOnlyActiveSubscriptionsAndKeepsPersistedHistory() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let yesterday = now.addingTimeInterval(-86400)
        var ledger = SubscriptionTrafficLedger()
        ledger.days = [SubscriptionTrafficLedger.day(now): ["A": 50, "B": 10],
                       SubscriptionTrafficLedger.day(yesterday): ["A": 100, "Old": 99]]
        let firstProfile = [SubscriptionStatus(group: "A", url: "https://a.test/sub")]
        let secondProfile = ["Empty", "B", "Another"].map { SubscriptionStatus(group: $0, url: "https://b.test/sub") }
        XCTAssertEqual(ledger.sources(for: firstProfile, now: now), ["A"])
        // Historical sources must not leave empty rings in the new profile.
        // Active sources with no traffic still appear, after the busiest source.
        XCTAssertEqual(ledger.sources(for: secondProfile, now: now), ["B", "Another", "Empty"])
        XCTAssertTrue(ledger.sources(for: [], now: now).isEmpty)

        ledger = try JSONDecoder().decode(SubscriptionTrafficLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertEqual(ledger.sources(for: firstProfile, now: now), ["A"])
        XCTAssertEqual(ledger.recent("A", count: 2, now: now), [100, 50])
    }

    func testRenameAliasesDoNotReplaceActiveProfileSubscriptionNames() {
        var ledger = SubscriptionTrafficLedger()
        ledger.days[SubscriptionTrafficLedger.day()] = ["A": 42]
        ledger.rename("A", to: "Work")
        XCTAssertEqual(ledger.sources(for: [SubscriptionStatus(group: "Work", url: "")]), ["Work"])
        // A different profile can still have a subscription named A.
        XCTAssertEqual(ledger.sources(for: [SubscriptionStatus(group: "A", url: "")]), ["A"])
    }

    func testSourcesAreBusiestTodayFirstThenByName() {
        var ledger = SubscriptionTrafficLedger()
        let today = SubscriptionTrafficLedger.day()
        let yesterday = SubscriptionTrafficLedger.day(Date().addingTimeInterval(-86400))
        ledger.days = [today: ["B": 10, "A": 10, "C": 50], yesterday: ["D": 99]]
        XCTAssertEqual(ledger.sources(), ["C", "A", "B", "D"], "busiest today first; ties by name; seen this week but not today last")
        XCTAssertEqual(ledger.today("C"), 50)
        XCTAssertEqual(ledger.recent("D", count: 2), [99, 0])
    }

    func testTheHomeCardListsEverySubscriptionUrgentOnesFirst() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let decode = { (json: String) in try JSONDecoder().decode(SubscriptionStatus.self, from: Data(json.utf8)) }
        let busy = try decode(#"{"group":"Busy","url":"https://a","node_count":1,"notices":[],"change":null}"#)
        let expired = try decode(#"{"group":"Expired","url":"https://b","node_count":1,"notices":[],"change":null,"expire":1700000000}"#)
        let soon = try decode(#"{"group":"Soon","url":"https://c","node_count":1,"notices":[],"change":null,"expire":1800100000}"#)
        let template = try decode(#"{"group":"Sluice 模板","url":"sluice:template/smart-cn","node_count":0,"notices":[],"change":null}"#)
        var ledger = SubscriptionTrafficLedger()
        ledger.days[SubscriptionTrafficLedger.day(now)] = ["Busy": 500, "Soon": 1]
        XCTAssertEqual(ledger.sources(for: [busy, soon, template, expired], now: now), ["Expired", "Soon", "Busy"])
    }
}
