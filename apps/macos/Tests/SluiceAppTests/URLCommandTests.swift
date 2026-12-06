import XCTest
@testable import SluiceApp

final class URLCommandTests: XCTestCase {
    private func parse(_ text: String) -> URLCommand? { URLCommand.parse(URL(string: text)!) }

    func testLinksMapToCommands() {
        // The panel on one of its six views; without one it keeps the view it shows.
        XCTAssertEqual(parse("sluice://open/requests"), .panel(nil))
        for view in RequestsViewKind.allCases {
            XCTAssertEqual(parse("sluice://open/requests?view=\(view.rawValue)"), .panel(view))
        }
        XCTAssertEqual(parse("sluice://open/requests?view=DNS"), .panel(.dns))
        XCTAssertEqual(parse("sluice://open/logs"), .panel(.logs), "the log was a main-window page")
        XCTAssertEqual(parse("SLUICE://open/EgressGuard"), .open(.egressGuard))
        XCTAssertEqual(parse("sluice://open"), .open(nil))
        XCTAssertEqual(parse("sluice://open/dashboard"), .panel(.recent))
        // Old links keep working (docs/design-system.md 2): the advanced pages are main-window
        // pages now, and the accounts moved to 设置 → 扩展.
        for page: Pane in [.ruleSets, .modules, .scripts, .rewrite, .dns, .service] {
            XCTAssertEqual(parse("sluice://open/\(page.rawValue)"), .open(page))
        }
        XCTAssertEqual(parse("sluice://open/ruleSets"), .open(.ruleSets))
        XCTAssertEqual(parse("sluice://open/extensions"), .settings(.features))
        XCTAssertEqual(parse("sluice://system-proxy/on"), .systemProxy(true))
        XCTAssertEqual(parse("sluice://system-proxy/off"), .systemProxy(false))
        XCTAssertEqual(parse("sluice://system-proxy/toggle"), .systemProxy(nil))
        XCTAssertEqual(parse("sluice://system-proxy"), .systemProxy(nil))
        XCTAssertEqual(parse("sluice://enhanced-mode/on"), .enhancedMode(true))
        XCTAssertEqual(parse("sluice://mode/global"), .mode(.global))
        XCTAssertEqual(parse("sluice://profile?name=%E5%B7%A5%E4%BD%9C"), .profile("工作"))
        XCTAssertEqual(parse("sluice://select?group=Proxy&node=HK%2001"), .select(group: "Proxy", option: "HK 01"))
        XCTAssertEqual(parse("sluice://reload"), .reload)
        XCTAssertEqual(parse("sluice://test"), .testAll)
        XCTAssertEqual(parse("sluice://update-subscriptions"), .updateSubscriptions)
    }

    func testUnknownOrIncompleteLinksAreRefused() {
        for link in ["sluice://open/nowhere", "sluice://system-proxy/maybe", "sluice://mode/fast", "sluice://profile",
                     "sluice://profile?name=", "sluice://select?group=Proxy", "sluice://format-disk", "https://open/requests",
                     "sluice://open/requests?view=nowhere"] {
            XCTAssertNil(parse(link), link)
        }
    }

    func testTurningProtectionOffAlwaysCountsAsRisky() {
        XCTAssertTrue(URLCommand.systemProxy(false).lowersProtection(systemProxyOn: true, enhancedModeOn: false))
        XCTAssertTrue(URLCommand.systemProxy(nil).lowersProtection(systemProxyOn: true, enhancedModeOn: false), "a toggle that turns it off")
        XCTAssertFalse(URLCommand.systemProxy(nil).lowersProtection(systemProxyOn: false, enhancedModeOn: false), "a toggle that turns it on")
        XCTAssertFalse(URLCommand.systemProxy(false).lowersProtection(systemProxyOn: false, enhancedModeOn: false), "already off")
        XCTAssertTrue(URLCommand.enhancedMode(false).lowersProtection(systemProxyOn: true, enhancedModeOn: true))
        XCTAssertFalse(URLCommand.enhancedMode(true).lowersProtection(systemProxyOn: true, enhancedModeOn: false))
        XCTAssertTrue(URLCommand.mode(.direct).lowersProtection(systemProxyOn: true, enhancedModeOn: true))
        for command: URLCommand in [.mode(.rule), .profile("x"), .select(group: "g", option: "o"), .reload, .testAll, .open(.policy)] {
            XCTAssertFalse(command.lowersProtection(systemProxyOn: true, enhancedModeOn: true), "\(command)")
        }
    }

    func testOnlyShowingAPageRunsWithoutAsking() {
        XCTAssertFalse(URLCommand.open(.policy).changesSomething)
        XCTAssertFalse(URLCommand.panel(.dns).changesSomething)
        XCTAssertFalse(URLCommand.settings(.features).changesSomething)
        for command: URLCommand in [.systemProxy(false), .enhancedMode(nil), .mode(.direct), .profile("x"), .select(group: "g", option: "o"), .reload, .testAll, .updateSubscriptions] {
            XCTAssertTrue(command.changesSomething, "\(command)")
        }
    }
}
