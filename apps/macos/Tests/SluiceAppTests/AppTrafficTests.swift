import XCTest
@testable import SluiceApp

/// The panel's traffic table (`AppTraffic`) and the activity page's traffic card
/// (`TrafficSourceShare`): sums from fixed requests and totals.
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

    func testTrafficBySourceSumsNodesAndTheDirectCounter() throws {
        let stats = try JSONDecoder().decode(TrafficStats.self, from: Data(#"""
        {"up":100,"down":10000,"active":1,"policies":[],"history":[],
         "nodes":[{"name":"美国 02","up":20,"down":4000},{"name":"日本 01","up":10,"down":1000},
                  {"name":"自建","up":0,"down":500},{"name":"DIRECT","up":70,"down":4500},{"name":"REJECT","up":0,"down":0}]}
        """#.utf8))
        let shares = TrafficSourceShare.make(stats, sources: ["美国 02": "魔戒", "日本 01": "魔戒"])
        // A hand-added node is its own row, by name, said to be hand-added (user 12-19: one
        // 手动添加 row for many nodes did not say which).
        XCTAssertEqual(shares.map(\.name), ["魔戒", L("直连"), "自建"])
        XCTAssertEqual(shares.map(\.detail), [nil, nil, L("手动添加")])
        XCTAssertEqual(shares.map(\.bytes), [5030, 4570, 500], "direct is the core's DIRECT counter, read with the nodes'")
        XCTAssertEqual(shares.map(\.kind), [.subscription, .direct, .manual])
    }
}
