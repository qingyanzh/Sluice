import XCTest
@testable import SluiceApp

/// While a search is on, every number beside a list counts what the search leaves, as the request
/// views' sidebar and every status line do.
@MainActor final class SearchCountTests: XCTestCase {
    func testASourcesHeadCountsTheNodesShown() throws {
        let status = try JSONDecoder().decode(SubscriptionStatus.self, from: Data(#"{"group":"A","url":"x","node_count":28}"#.utf8))
        XCTAssertEqual(NodeTableSection(id: "a", title: "A", status: status, rows: []).count, 28)
        XCTAssertEqual(NodeTableSection(id: "a", title: "A", status: status, rows: [], filtered: true).count, 0)
    }

    func testThePanelsClientsFollowTheSearch() throws {
        let rows = try JSONDecoder().decode([ActiveConnection].self, from: Data(#"""
            [{"id":1,"start_ms":0,"network":"tcp","src":"127.0.0.1:5000","target":"a:1","rule":"","policy":"DIRECT","chain":[],"outbound":"DIRECT","up":0,"down":0},
             {"id":2,"start_ms":0,"network":"tcp","src":"192.168.1.9:5000","target":"a:1","rule":"","policy":"DIRECT","chain":[],"outbound":"DIRECT","up":0,"down":0}]
            """#.utf8))
        func counts(_ search: String) -> [Int] { let state = RequestsClientsView.places(rows, search: search, selected: nil); return [state.total] + state.entries.map(\.count) }
        XCTAssertEqual(counts(""), [2, 1, 1])
        XCTAssertEqual(counts("192."), [1, 0, 1])
        XCTAssertEqual(counts("x"), [0, 0, 0])
    }

    func testTheTrafficStatusSaysHowManyOfAll() {
        XCTAssertEqual(AppTrafficView.count(3, of: 3), "3 个应用")
        XCTAssertEqual(AppTrafficView.count(1, of: 3), "显示 1 / 3 个应用")
    }

    /// The logs' and the DNS view's sidebars are given the lines the search leaves.
    func testTheSidebarsAreGivenWhatTheSearchLeaves() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/SluiceApp")
        for (file, wanted) in [("Panel/LogsView.swift", "state: Self.kinds(found,"), ("Settings/DNSView.swift", "state: Self.types(found,"), ("Panel/AppTraffic.swift", "state: Self.sources(found,")] {
            XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8).contains(wanted), file)
        }
    }
}
