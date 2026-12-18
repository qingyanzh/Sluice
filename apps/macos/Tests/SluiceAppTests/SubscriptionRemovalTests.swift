import XCTest
@testable import SluiceApp

/// Deleting a subscription leaves nothing of it behind (user 12-17: “节点订阅右键删除不彻底”).
final class SubscriptionRemovalTests: XCTestCase {
    /// Fails on the old code: a `use=*` group was not counted, so the sheet said 未被任何配置使用
    /// while the group went on to reject everything.
    func testAGroupTakingEveryNodeIsNamedAndEmptiedWhenItLosesTheLastOne() {
        let library = "[Subscription]\n机场 Alpha = policy-path=http://127.0.0.1:8099/alpha.txt\n"
        let profile = "[Proxy Group]\nProxy = select, use=*\n[Rule]\nFINAL,Proxy\n"
        let impact = NodeLibrary.impact(ofRemoving: .subscription("机场 Alpha"), in: [("library", profile)], library: library)
        XCTAssertEqual(impact.first?.groups, ["Proxy"])
        XCTAssertEqual(impact.first?.emptied, ["Proxy"])
        // Another source left: the group still has nodes, it is only named.
        let two = library + "机场 Beta = policy-path=http://127.0.0.1:8099/beta.txt\n"
        let kept = NodeLibrary.impact(ofRemoving: .subscription("机场 Alpha"), in: [("library", profile)], library: two)
        XCTAssertEqual(kept.first?.groups, ["Proxy"])
        XCTAssertEqual(kept.first?.emptied, [])
    }

    func testADeletedSubscriptionsTrafficGoesWithIt() {
        var ledger = SubscriptionTrafficLedger()
        ledger.days = ["2026-12-16": ["机场 Alpha": 10, "机场 Beta": 5], "2026-12-17": ["机场 Alpha": 7]]
        ledger.remove("机场 Alpha")
        XCTAssertEqual(ledger.days, ["2026-12-16": ["机场 Beta": 5]])
    }

    /// Fails on the old code: the status stayed until the core had reloaded and was asked again,
    /// and a report from before the reload brought the row back.
    @MainActor func testTheRowLeavesAtOnceAndAReportFromBeforeTheReloadDoesNotBringItBack() throws {
        let suite = "SubscriptionRemoval.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        let alpha = SubscriptionStatus(group: "机场 Alpha", url: "http://127.0.0.1:8099/alpha.txt")
        let beta = SubscriptionStatus(group: "机场 Beta", url: "http://127.0.0.1:8099/beta.txt")
        core.receiveSubscriptions([alpha, beta])
        core.forgetSubscription("机场 Alpha")
        XCTAssertEqual(core.subscriptions.map(\.group), ["机场 Beta"])
        core.receiveSubscriptions([alpha, beta])   // the core has not reloaded yet
        XCTAssertEqual(core.subscriptions.map(\.group), ["机场 Beta"])
        core.receiveSubscriptions([beta])          // reloaded: it no longer names it
        core.rememberSubscription("机场 Alpha")
        core.receiveSubscriptions([alpha, beta])   // added again later: shown again
        XCTAssertEqual(core.subscriptions.map(\.group), ["机场 Alpha", "机场 Beta"])
    }
}
