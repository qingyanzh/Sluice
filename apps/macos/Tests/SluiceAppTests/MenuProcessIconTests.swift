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
}
