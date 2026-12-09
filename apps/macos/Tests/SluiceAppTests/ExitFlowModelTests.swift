import XCTest
@testable import SluiceApp

/// The activity page's exit flow (docs/design-system.md 7.4): which apps are drawn, which exits,
/// and the lines between them, from fixed connections and guard state.
final class ExitFlowModelTests: XCTestCase {
    typealias M = ExitFlowModel
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func c(_ app: String?, _ policy: String, _ outbound: String, _ down: UInt64, _ up: UInt64 = 0) -> M.Connection {
        M.Connection(app: app, policy: policy, chain: [policy], outbound: outbound, rateDown: down, rateUp: up)
    }
    var ai: M.Guard {
        M.Guard(name: "chatgpt", policy: "AI", currentNode: "美国 02", exitIPs: ["美国 02": ["198.51.100.24"]], verified: ["美国 02": true])
    }
    /// Chrome splits (most to Hong Kong, some through the guarded AI group); ChatGPT and Claude
    /// are guarded; YouTube, WeChat, Slack, Mail and Music are ordinary traffic.
    var connections: [M.Connection] {
        [c("Chrome", "Proxy", "香港 01", 2_900_000), c("Chrome", "AI", "美国 02", 200_000),
         c("ChatGPT", "AI", "美国 02", 860_000), c("Claude", "AI", "美国 02", 310_000),
         c("YouTube", "媒体", "日本 03", 820_000), c("WeChat", "DIRECT", "DIRECT", 240_000),
         c("Slack", "Proxy", "香港 01", 90_000), c("Mail", "Proxy", "香港 01", 40_000), c("Music", "DIRECT", "DIRECT", 10_000),
         c("Ads", "Reject", "REJECT", 5_000)]
    }

    func testGuardedTrafficLeadsAndTheBusiestOthersFollow() {
        let m = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", defaultIP: "103.152.24.8", now: now)
        XCTAssertEqual(m.exits.map(\.id), ["美国 02", "香港 01", "日本 03", "DIRECT"], "guarded, default, the rest by traffic, direct last")
        XCTAssertEqual(m.exits[0].kind, .guarded(name: "chatgpt", verified: true))
        XCTAssertEqual(m.exits[0].ip, "198.51.100.24")
        XCTAssertEqual(m.exits[1].kind, .default)
        XCTAssertEqual(m.exits[1].ip, "103.152.24.8")
        // Guarded apps (Chrome reached the guarded exit too), then the three busiest others, then the fold.
        XCTAssertEqual(Set(m.apps.filter(\.guarded).map(\.id)), ["Chrome", "ChatGPT", "Claude"])
        XCTAssertEqual(Set(m.apps.filter { !$0.guarded && $0.folded == 0 }.map(\.id)), ["YouTube", "WeChat", "Slack"])
        XCTAssertEqual(m.apps.last?.id, M.foldedAppsID)
        XCTAssertEqual(m.apps.last?.folded, 2, "Mail and Music fold into 其他 2 个")
        XCTAssertFalse(m.apps.contains { $0.id == "Ads" }, "REJECT is a policy action, not an exit")
        XCTAssertFalse(m.exits.contains { $0.id == "REJECT" })
    }

    func testASplitAppHasALineToEachExit() {
        let m = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", now: now)
        let chrome = m.flows.filter { $0.app == "Chrome" }
        XCTAssertEqual(Set(chrome.map(\.exit)), ["香港 01", "美国 02"])
        XCTAssertEqual(chrome.first { $0.exit == "香港 01" }?.rateDown, 2_900_000)
        XCTAssertEqual(m.exits.first { $0.id == "香港 01" }?.rateDown, 2_900_000 + 90_000 + 40_000, "an exit's rate is every flow into it, folded apps included")
    }

    func testAppsFollowTheOrderOfTheirMainExit() {
        let m = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", now: now)
        let ids = m.apps.map(\.id)
        // ChatGPT and Claude go mostly to the guarded exit (first); Chrome mostly to Hong Kong.
        XCTAssertLessThan(ids.firstIndex(of: "ChatGPT")!, ids.firstIndex(of: "Chrome")!)
        XCTAssertLessThan(ids.firstIndex(of: "Chrome")!, ids.firstIndex(of: "YouTube")!)
        XCTAssertLessThan(ids.firstIndex(of: "YouTube")!, ids.firstIndex(of: "WeChat")!)
    }

    func testRefusalsInTheWindowAreBrokenLines() {
        var g = ai
        g.recent = [M.Guard.Block(app: "Gemini", node: "美国 02", time: now.addingTimeInterval(-60), reason: "exit not checked"),
                    M.Guard.Block(app: "Old", node: "美国 02", time: now.addingTimeInterval(-3_600), reason: "exit not checked")]
        let m = M.make(connections: connections, guards: [g], defaultNode: "香港 01", now: now)
        XCTAssertEqual(m.flows.filter(\.blocked).map(\.app), ["Gemini"], "a refusal older than ten minutes is no longer drawn")
        XCTAssertTrue(m.apps.contains { $0.id == "Gemini" && $0.guarded }, "a refused app is drawn with the guarded ones")
        XCTAssertEqual(m.exits.first { $0.id == "美国 02" }?.blocked, 1)
    }

    func testThePersonChoosesWhatIsDrawn() {
        let pinned = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", pinned: ["Music"], hidden: ["YouTube"], now: now)
        XCTAssertTrue(pinned.apps.contains { $0.id == "Music" }, "a pinned app is always drawn")
        XCTAssertFalse(pinned.apps.contains { $0.id == "YouTube" }, "a hidden app is not")
        let guardedOnly = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", mode: .guardedOnly, now: now)
        XCTAssertEqual(Set(guardedOnly.apps.filter { $0.folded == 0 }.map(\.id)), ["Chrome", "ChatGPT", "Claude"])
        let all = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", mode: .all, now: now)
        XCTAssertFalse(all.apps.contains { $0.id == M.foldedAppsID }, "every app drawn: nothing to fold")
        let hiddenGuard = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", hidden: ["ChatGPT"], now: now)
        XCTAssertTrue(hiddenGuard.apps.contains { $0.id == "ChatGPT" }, "a guarded app stays: the guard is the point")
    }

    func testAKeptAppDoesNotJumpOutOfTheList() {
        let m = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", keep: ["Mail"], now: now)
        XCTAssertTrue(m.apps.contains { $0.id == "Mail" }, "drawn a moment ago and still sending: kept")
        XCTAssertEqual(m.apps.filter { !$0.guarded && $0.folded == 0 }.count, M.automaticOthers,
                       "a kept app takes one of the busiest places: the list does not grow")
        XCTAssertFalse(m.ranked.contains("Mail"), "kept, not ranked: its hold runs out unless it earns its place again")
        XCTAssertTrue(m.ranked.contains("YouTube"))
    }

    func testADefaultExitThatIsGuardedKeepsBoth() {
        let m = M.make(connections: connections, guards: [ai], defaultNode: "美国 02", now: now)
        let us = m.exits.first { $0.id == "美国 02" }
        XCTAssertEqual(us?.kind, .guarded(name: "chatgpt", verified: true))
        XCTAssertEqual(us?.isDefault, true, "the guard's mark does not hide that the default route leaves here too")
        XCTAssertEqual(m.exits.filter(\.isDefault).count, 1)
    }

    func testAtMostFiveExitsTheSmallestFolded() {
        var many = connections
        for (i, node) in ["新加坡 01", "台湾 02", "韩国 03"].enumerated() { many.append(c("App\(i)", "Other\(i)", node, UInt64(1_000 * (i + 1)))) }
        let m = M.make(connections: many, guards: [ai], defaultNode: "香港 01", mode: .all, now: now)
        XCTAssertEqual(m.exits.count, M.maxExits)
        XCTAssertEqual(m.exits.last?.kind, .direct, "direct stays last")
        let folded = m.exits.first { $0.id == M.foldedExitsID }
        XCTAssertEqual(folded?.kind, .folded(3))
        XCTAssertTrue(m.flows.contains { $0.exit == M.foldedExitsID }, "their lines go to the folded card")
    }

    func testWithNoTrafficTheSettingsAreStillDrawn() {
        let m = M.make(connections: [], guards: [ai], defaultNode: "香港 01", now: now)
        XCTAssertEqual(m.exits.map(\.id), ["美国 02", "香港 01"], "the guard's exit and the default exit are settings, not readings")
        XCTAssertTrue(m.apps.isEmpty)
        XCTAssertTrue(m.flows.isEmpty)
    }

    func testWithoutAGuardTheBusiestAppsAreDrawn() {
        let m = M.make(connections: connections, guards: [], defaultNode: "香港 01", now: now)
        XCTAssertFalse(m.apps.contains(where: \.guarded))
        XCTAssertEqual(m.exits.first?.kind, .default)
    }

    func testAnAppIsGuardedOnlyThroughTheGuardsGroup() {
        // Slack reaches the US node through Proxy, not through the guarded AI group.
        var list = connections
        list.append(c("Slack", "Proxy", "美国 02", 50_000))
        let m = M.make(connections: list, guards: [ai], defaultNode: "香港 01", now: now)
        XCTAssertFalse(m.apps.first { $0.id == "Slack" }?.guarded ?? true, "the same node through another group is not the guard's traffic")
        let slackToUS = m.flows.first { $0.app == "Slack" && $0.exit == "美国 02" }
        XCTAssertEqual(slackToUS?.guarded, false)
        XCTAssertEqual(m.flows.first { $0.app == "ChatGPT" }?.guarded, true)
    }

    func testCardsStayBoundedWithManyGuards() {
        var guards: [M.Guard] = []
        var list: [M.Connection] = []
        for i in 0..<5 {
            guards.append(M.Guard(name: "g\(i)", policy: "G\(i)", currentNode: "N\(i)"))
            list.append(c("App\(i)", "G\(i)", "N\(i)", 10_000))
        }
        list.append(c("Other", "Proxy", "香港 01", 1_000)); list.append(c("Other2", "Proxy", "日本 03", 1_000))
        let m = M.make(connections: list, guards: guards, defaultNode: "DIRECT", now: now)
        XCTAssertLessThanOrEqual(m.exits.count, M.maxExits + 2, "guards, the default, and one card for the rest")
        XCTAssertTrue(m.flows.allSatisfy { f in m.exits.contains { $0.id == f.exit } }, "every line ends on a card")
    }

    func testOneLeftoverAppIsDrawnNotFolded() {
        let few = Array(connections.prefix(8))   // Music is gone: only Mail would fold
        let m = M.make(connections: few, guards: [ai], defaultNode: "香港 01", now: now)
        XCTAssertFalse(m.apps.contains { $0.id == M.foldedAppsID }, "no 其他 1 个")
        XCTAssertTrue(m.apps.contains { $0.id == "Mail" })
    }

    func testDirectAsTheDefaultExit() {
        let m = M.make(connections: connections, guards: [ai], defaultNode: "DIRECT", defaultIP: "58.33.12.4", now: now)
        let direct = m.exits.first { $0.id == M.directID }
        XCTAssertEqual(direct?.isDefault, true)
        XCTAssertEqual(direct?.ip, "58.33.12.4")
    }

    func testAMismatchedGuardIsMarked() {
        var g = ai
        g.verified = ["美国 02": false]
        let m = M.make(connections: connections, guards: [g], defaultNode: "香港 01", now: now)
        XCTAssertEqual(m.exits.first?.kind, .guarded(name: "chatgpt", verified: false))
    }

    func testTheRefusalWindowEdge() {
        var g = ai
        g.recent = [M.Guard.Block(app: "Edge", node: "美国 02", time: now.addingTimeInterval(-M.blockWindow), reason: "r"),
                    M.Guard.Block(app: "Past", node: "美国 02", time: now.addingTimeInterval(-M.blockWindow - 1), reason: "r")]
        let m = M.make(connections: connections, guards: [g], defaultNode: "香港 01", now: now)
        XCTAssertEqual(m.flows.filter(\.blocked).map(\.app), ["Edge"], "ten minutes ago exactly still counts, a second more does not")
    }

    func testPinnedAndHiddenTogetherShows() {
        let m = M.make(connections: connections, guards: [ai], defaultNode: "香港 01", pinned: ["Music"], hidden: ["Music"], now: now)
        XCTAssertFalse(m.apps.contains { $0.id == "Music" }, "hiding wins over pinning: the later, stronger choice")
    }

    func testAnUnknownAppIsNeverRankedButCounted() {
        var list = connections
        list.append(M.Connection(app: nil, policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", rateDown: 9_000_000, rateUp: 0))
        let m = M.make(connections: list, guards: [ai], defaultNode: "香港 01", now: now)
        XCTAssertFalse(m.ranked.contains(M.unknownApp), "an unnamed app does not take a busiest place")
        XCTAssertTrue(m.flows.contains { $0.app == M.unknownApp || $0.app == M.foldedAppsID })
    }

    func testWithoutAGuardFiveAppsAreDrawn() {
        let m = M.make(connections: connections, guards: [], defaultNode: "香港 01", now: now)
        XCTAssertEqual(m.apps.filter { $0.folded == 0 }.count, M.unguardedOthers, "without a guard, the five busiest")
        XCTAssertEqual(m.apps.last?.folded, 3)
    }

    @MainActor func testInspectorDropsTheNodesLeadingFlag() {
        XCTAssertEqual(ExitInspector.withoutFlag("🇺🇸 美国 02"), "美国 02")
        XCTAssertEqual(ExitInspector.withoutFlag("香港 01"), "香港 01")
    }

    @MainActor func testInspectorRulesAndSharesAreBusiestFirst() throws {
        func conn(_ id: Int, _ rule: String, _ out: String, _ down: Int) throws -> ActiveConnection {
            try JSONDecoder().decode(ActiveConnection.self, from: Data(#"{"id":\#(id),"start_ms":0,"network":"tcp","target":"a.com:443","rule":"\#(rule)","policy":"P","chain":["P"],"outbound":"\#(out)","process":"X","up":0,"down":0,"rate_up":0,"rate_down":\#(down)}"#.utf8))
        }
        let list = [try conn(1, "MATCH", "HK", 10), try conn(2, "MATCH", "US", 300), try conn(3, "RULE-SET,ai", "US", 5)]
        XCTAssertEqual(ActivityInspectorContent.byExit(list).map(\.exit), ["US", "HK"])
        XCTAssertEqual(ActivityInspectorContent.rules(list).map(\.rule), ["MATCH", "RULE-SET,ai"])
        XCTAssertEqual(ActivityInspectorContent.rules(list).first?.count, 2)
    }
}
