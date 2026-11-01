import XCTest
@testable import SluiceApp

final class PolicyGroupCollapseTests: XCTestCase {
    func testCollapseSurvivesReloadAndIsIndependentForEachProfileAndGroup() {
        var state = PolicyGroupCollapseState(data: Data())
        state.setCollapsed(true, group: "Proxy", profile: "/a.conf")
        state.setCollapsed(true, group: "Media", profile: "/a.conf")
        state.setCollapsed(true, group: "Proxy", profile: "/b.conf")
        state = PolicyGroupCollapseState(data: state.data)
        state.setCollapsed(false, group: "Proxy", profile: "/a.conf")
        XCTAssertFalse(state.isCollapsed("Proxy", profile: "/a.conf"))
        XCTAssertTrue(state.isCollapsed("Media", profile: "/a.conf"))
        XCTAssertTrue(state.isCollapsed("Proxy", profile: "/b.conf"))
        XCTAssertFalse(state.isCollapsed("New", profile: "/a.conf"))
        XCTAssertFalse(PolicyGroupCollapseState(data: Data("invalid".utf8)).isCollapsed("Proxy", profile: "/a.conf"))
    }
}
