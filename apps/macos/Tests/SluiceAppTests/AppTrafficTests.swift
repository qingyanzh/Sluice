import XCTest
@testable import SluiceApp

/// The panel's traffic table (`AppTraffic`): sums from fixed requests and totals.
final class AppTrafficTests: XCTestCase {
    private func request(_ id: Int, _ app: String, _ policy: String, _ out: String, down: Int, up: Int = 0, open: Bool = false) -> String {
        let end = open ? "" : #","end_ms":1800000060000"#
        let rate = open ? #","rate_up":5,"rate_down":50"# : ""
        return #"{"id":\#(id),"time_ms":1800000000000\#(end),"network":"tcp","target":"example.com:443","policy":"\#(policy)","rule":"MATCH","outbound":"\#(out)","process":"\#(app)","up":\#(up),"down":\#(down)\#(rate)}"#
    }
    private func requests(_ list: [String]) throws -> [Connection] {
        try JSONDecoder().decode([Connection].self, from: Data(("[" + list.joined(separator: ",") + "]").utf8))
    }

    func testOneRowPerAppAndChildrenPerExit() throws {
        let rows = AppTraffic.make(totals: nil, requests: try requests([
            request(1, "Chrome", "Proxy", "香港 01", down: 1000, up: 10, open: true),
            request(2, "Chrome", "Proxy", "香港 01", down: 500),
            request(3, "Chrome", "AI", "美国 02", down: 300),
            request(4, "WeChat", "DIRECT", "DIRECT", down: 200),
            request(5, "Gemini", "AI", "REJECT", down: 0),
        ]), sources: ["美国 02": "魔戒"])
        XCTAssertEqual(Set(rows.compactMap(\.app)), ["Chrome", "WeChat"], "a refused request moved nothing and is not traffic")
        let chrome = try XCTUnwrap(rows.first { $0.app == "Chrome" })
        XCTAssertNil(chrome.exit, "several exits: a parent row")
        XCTAssertEqual(chrome.exits, 2)
        XCTAssertEqual(chrome.connections, 3)
        XCTAssertEqual(chrome.down, 1800)
        XCTAssertEqual(chrome.rateDown, 50, "only open requests have a rate")
        XCTAssertEqual(chrome.children?.map(\.exit), ["香港 01", "美国 02"], "largest first")
        XCTAssertEqual(chrome.children?.map(\.source), [L("手动添加"), "魔戒"])
        XCTAssertEqual(chrome.children?.first?.down, 1500)
        let wechat = try XCTUnwrap(rows.first { $0.app == "WeChat" })
        XCTAssertEqual(wechat.exit, "DIRECT", "one exit: one row, no children")
        XCTAssertNil(wechat.children)
        XCTAssertEqual(wechat.source, L("直连"))
    }

    /// The table's lines: an app's exits only while it is open or a search looks through them, the
    /// exits in the same order as the apps, rows that tie always in one order.
    @MainActor func testLinesListAnOpenAppsExitsInTheColumnsOrder() throws {
        let rows = AppTraffic.make(totals: nil, requests: try requests([
            request(1, "Chrome", "Proxy", "HK", down: 300), request(2, "Chrome", "AI", "US", down: 1000),
            request(3, "Mail", "Proxy", "HK", down: 5000), request(4, "Notes", "Proxy", "HK", down: 5000),
        ]), sources: [:])
        let chrome = try XCTUnwrap(rows.first { $0.app == "Chrome" })
        func names(_ key: String, opened: Set<String> = [], searching: Bool = false) -> [String] {
            AppTrafficView.lines(rows, by: key, opened: opened, searching: searching).map { ($0.member ? "-" : "") + ($0.member ? $0.row.exit ?? "" : $0.row.app ?? "") }
        }
        XCTAssertEqual(names("down-desc"), ["Mail", "Notes", "Chrome"])
        XCTAssertEqual(names("down-desc", opened: [chrome.id]), ["Mail", "Notes", "Chrome", "-US", "-HK"])
        XCTAssertEqual(names("down", searching: true), ["Chrome", "-HK", "-US", "Mail", "Notes"])
        XCTAssertEqual(names("app"), ["Chrome", "Mail", "Notes"])
        XCTAssertEqual(AppTrafficView.lines(rows, by: "app", opened: [], searching: false).map(\.isOpen), [false, nil, nil])
    }

    func testFilterKeepsMatchingChildrenUnderTheirApp() throws {
        let rows = AppTraffic.make(totals: nil, requests: try requests([
            request(1, "Chrome", "Proxy", "香港 01", down: 1000),
            request(2, "Chrome", "AI", "美国 02", down: 300),
            request(3, "Mail", "Proxy", "香港 01", down: 30),
        ]), sources: ["美国 02": "魔戒"])
        let kept = AppTraffic.filter(rows, "魔戒")
        XCTAssertEqual(kept.map(\.app), ["Chrome"])
        XCTAssertEqual(kept.first?.children?.map(\.exit), ["美国 02"])
        XCTAssertEqual(AppTraffic.filter(rows, "mail").map(\.app), ["Mail"])
        XCTAssertEqual(AppTraffic.filter(rows, "").count, 2)
    }

    /// An answer given on this Mac came from no node: nothing says it was added by hand.
    func testAnAnswerGivenHereHasNoSource() throws {
        let rows = AppTraffic.make(totals: nil, requests: try requests([request(1, "curl", "LOCAL-ANSWER", "LOCAL-ANSWER", down: 10)]), sources: [:])
        XCTAssertEqual(rows.map(\.source), [L("本地应答")])
        XCTAssertEqual(AppTraffic.source(exit: "DIRECT", sources: [:], chains: []), L("直连"))
        XCTAssertEqual(AppTraffic.source(exit: "拒绝 01", sources: [:], chains: []), L("手动添加"), "a node's name")
    }

    /// Bytes and connections of a client without a process are one row: a replayed request's bytes
    /// stood under an unknown app beside “Sluice 内部” with one connection and none.
    func testBytesWithoutAProcessJoinTheirRequests() throws {
        let totals = try JSONDecoder().decode([AppTrafficTotal].self, from: Data(#"""
        [{"process":null,"internal":true,"hidden_owner":false,"src":null,"outbound":"DIRECT","policy":"DIRECT","up":154,"down":179},
         {"process":null,"internal":false,"hidden_owner":true,"src":null,"outbound":"DIRECT","policy":"DIRECT","up":1,"down":2},
         {"process":null,"internal":false,"hidden_owner":false,"src":"203.0.113.9","outbound":"DIRECT","policy":"DIRECT","up":3,"down":4},
         {"process":null,"outbound":"DIRECT","policy":"DIRECT","up":5,"down":6}]
        """#.utf8))
        let made = try JSONDecoder().decode([Connection].self, from: Data(#"""
        [{"id":1,"time_ms":1,"end_ms":2,"network":"http","target":"a.test:80","policy":"DIRECT","rule":"FINAL","outbound":"DIRECT","internal":true}]
        """#.utf8))
        let rows = AppTraffic.make(totals: totals, requests: made, sources: [:])
        let own = try XCTUnwrap(rows.first { $0.app == AppNames.internalClient })
        XCTAssertEqual([own.connections, Int(own.up), Int(own.down)], [1, 154, 179])
        XCTAssertEqual(rows.first { $0.app == AppNames.systemClient }?.down, 2)
        XCTAssertEqual(rows.first { $0.app == AppNames.devicePrefix + "203.0.113.9" }?.down, 4)
        XCTAssertEqual(rows.first { $0.app == nil }?.down, 6, "an older core says no more")
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(Set(RunTraffic.apps(totals).map(\.process)), Set(rows.map(\.app)), "the activity page the same")
        XCTAssertEqual(Set(MenuClients(active: [], totals: totals).rows.map(\.app)), Set(rows.map(\.app)), "and the menu")
    }

    func testCoreTotalsCountSinceStartAndRequestsGiveConnections() throws {
        let totals = [AppTrafficTotal(process: "Chrome", outbound: "香港 01", policy: "Proxy", up: 900, down: 9_000),
                      AppTrafficTotal(process: "Chrome", outbound: "家里出口", policy: "Proxy", up: 10, down: 100),
                      AppTrafficTotal(process: nil, outbound: "DIRECT", policy: "DIRECT", up: 1, down: 5),
                      AppTrafficTotal(process: "Gemini", outbound: "REJECT", policy: "AI", up: 0, down: 0)]
        let rows = AppTraffic.make(totals: totals, requests: try requests([request(1, "Chrome", "Proxy", "香港 01", down: 20, open: true)]),
                                   sources: [:], chains: ["家里出口"])
        let chrome = try XCTUnwrap(rows.first { $0.app == "Chrome" })
        XCTAssertEqual(chrome.down, 9_100, "bytes since the core started, not the kept request's 20")
        XCTAssertEqual(chrome.connections, 1)
        XCTAssertEqual(chrome.rateDown, 50)
        XCTAssertEqual(chrome.children?.map(\.source), [L("手动添加"), L("链路")])
        XCTAssertEqual(rows.first { $0.app == nil }?.down, 5, "traffic of no known process still counts")
        XCTAssertNil(rows.first { $0.app == "Gemini" }, "a refused app moved nothing")
    }
}
