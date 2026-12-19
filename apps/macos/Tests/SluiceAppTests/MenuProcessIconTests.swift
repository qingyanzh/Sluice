import AppKit
import XCTest
@testable import SluiceApp

@MainActor
final class MenuProcessIconTests: XCTestCase {
    /// The menu shows the same icon as the request lists, resolved from the executable path,
    /// including helpers and tools that are not running apps of their own.
    func testMenuUsesTheRequestListIconForTheSameClient() throws {
        let finder = "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"
        let process = try XCTUnwrap(AppNames.client(name: "Finder", path: finder, ownRequest: false))
        let listed = AppNames.icon(process)
        let menu = MenuBarStatusItem.menuIcon(process)
        XCTAssertEqual(menu.size, NSSize(width: 16, height: 16))
        XCTAssertNotNil(menu.tiffRepresentation, "the icon draws")
        XCTAssertFalse(menu === listed, "the menu resizes a copy")
        XCTAssertNotEqual(listed.size, NSSize(width: 16, height: 16), "the shared cached icon keeps its own size")
        XCTAssertEqual(AppNames.icon(process).size, listed.size)
    }

    func testAnUnidentifiedClientLooksLikeItDoesInTheRequestList() {
        let menu = MenuBarStatusItem.menuIcon(nil)
        XCTAssertEqual(menu.size, NSSize(width: 16, height: 16))
        XCTAssertEqual(AppNames.display(nil), L("未识别的应用"))
    }

    /// Apps that are connected but still at this instant stay in the list, after those moving.
    func testTheMenuListsEveryAppMovingOnesFirst() throws {
        func open(_ id: Int, _ app: String, down: Int, outbound: String = "HK") throws -> ActiveConnection {
            try JSONDecoder().decode(ActiveConnection.self, from: Data(#"{"id":\#(id),"start_ms":1793286962123,"network":"tcp","target":"a.example:443","rule":"FINAL","policy":"Proxy","chain":[],"outbound":"\#(outbound)","process":"\#(app)","up":0,"down":500,"rate_up":0,"rate_down":\#(down)}"#.utf8))
        }
        let totals = try JSONDecoder().decode([AppTrafficTotal].self, from: Data(#"[{"process":"Mail","outbound":"HK","policy":"P","up":10,"down":90000},{"process":"Music","outbound":"HK","policy":"P","up":0,"down":4000},{"process":"Blocked","outbound":"REJECT","policy":"REJECT","up":9,"down":9}]"#.utf8))
        let active = [try open(1, "Safari", down: 0), try open(2, "Music", down: 2048), try open(3, "Ads", down: 0, outbound: "REJECT")]
        let menu = MenuClients(active: active, totals: totals)
        XCTAssertEqual(menu.rows.map(\.app), ["Music", "Mail", "Safari"])
        XCTAssertEqual(menu.rows.map(\.moving), [true, false, false])
        XCTAssertEqual(menu.rows.last?.total, 500, "open now and not in the totals yet")
        let many = try (1...12).map { try open($0, "App\($0)", down: $0) }
        XCTAssertEqual(MenuClients(active: many, totals: []).rows.count, MenuClients.limit)
        XCTAssertEqual(MenuClients(active: many, totals: []).count, 12)
    }
}
