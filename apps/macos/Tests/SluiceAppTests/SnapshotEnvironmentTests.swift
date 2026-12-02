import AppKit
import XCTest
@testable import SluiceApp

final class SnapshotEnvironmentTests: XCTestCase {
    @MainActor func testAnEarlierLegacyScrollViewDoesNotChangeTheFixtureLayout() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .legacy
        scroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        let previous = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        let restore = SnapshotBaseline.prepare()
        SnapshotBaseline.settle(scroll)
        XCTAssertEqual(scroll.scrollerStyle, .overlay)
        XCTAssertEqual(scroll.contentSize.width, 300, "a legacy scrollbar must not take 17 pt from the rule editor")
        restore()
        XCTAssertEqual(UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain) as NSDictionary, previous as NSDictionary)
    }
}
