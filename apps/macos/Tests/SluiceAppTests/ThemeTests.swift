import AppKit
import XCTest
@testable import SluiceApp

final class ThemeTests: XCTestCase {
    /// Light is Clear and dark is Dark Cards: the look follows the appearance, nothing else.
    @MainActor func testTheLookFollowsTheAppearance() {
        let saved = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = saved }
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        XCTAssertEqual(InterfaceTheme.current, .minimal)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        XCTAssertEqual(InterfaceTheme.current, .vivid)
    }
}
