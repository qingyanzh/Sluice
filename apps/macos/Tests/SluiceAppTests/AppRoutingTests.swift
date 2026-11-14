import XCTest
@testable import SluiceApp

final class AppRoutingTests: XCTestCase {
    private let config = """
    [General]
    http-listen = 127.0.0.1:6152
    [Rule]
    # my own rules
    DOMAIN-SUFFIX,example.com,Proxy
    FINAL,DIRECT
    """

    func testTheBlockGoesFirstInRulesAndLeavesTheRestAlone() {
        var settings = AppRoutingSettings(config)
        XCTAssertTrue(settings.entries.isEmpty)
        settings.entries = [.init(bundleID: "com.tencent.meeting", policy: "DIRECT"), .init(bundleID: "com.example.chat", policy: "Proxy")]
        let text = settings.applied(to: config)
        let lines = text.components(separatedBy: "\n")
        let rule = lines.firstIndex(of: "[Rule]")!
        XCTAssertEqual(lines[rule + 1], AppRoutingSettings.begin)
        XCTAssertEqual(lines[rule + 2], "PROCESS-BUNDLE,com.tencent.meeting,DIRECT")
        XCTAssertEqual(lines[rule + 3], "PROCESS-BUNDLE,com.example.chat,Proxy")
        XCTAssertEqual(lines[rule + 4], AppRoutingSettings.end)
        XCTAssertTrue(text.contains("# my own rules\nDOMAIN-SUFFIX,example.com,Proxy\nFINAL,DIRECT"), "hand-written rules stay as they were")
        XCTAssertEqual(AppRoutingSettings(text), settings, "round trip")
        // Applying again replaces the block instead of adding a second one.
        settings.entries.removeFirst()
        let again = settings.applied(to: text)
        XCTAssertEqual(again.components(separatedBy: AppRoutingSettings.begin).count, 2)
        XCTAssertEqual(AppRoutingSettings(again).entries.map(\.bundleID), ["com.example.chat"])
        // Empty: the block goes away entirely.
        XCTAssertEqual(AppRoutingSettings().applied(to: again), config)
    }

    func testAConfigWithoutRulesGetsASection() {
        let text = AppRoutingSettings(entries: [.init(bundleID: "com.tencent.qq", policy: "DIRECT")]).applied(to: "[General]\nloglevel = info")
        XCTAssertTrue(text.contains("[Rule]\n\(AppRoutingSettings.begin)\nPROCESS-BUNDLE,com.tencent.qq,DIRECT\n\(AppRoutingSettings.end)\nFINAL,DIRECT"))
    }

    func testRequestsOfAnAppOfferAppRouting() {
        let json = #"{"id":1,"time_ms":1763000000000,"network":"https","target":"meeting.example:443","policy":"DIRECT","rule":"FINAL","outbound":"DIRECT","process":"TencentMeeting","process_path":"/Applications/TencentMeeting.app/Contents/MacOS/TencentMeeting","src":"127.0.0.1:5","up":1,"down":2}"#
        let facts = RequestFacts(try! JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
        let entries = RequestMenu.ruleEntries(for: facts, policies: ["Proxy"], enabled: true)
        guard case .submenu(let title, let items)? = entries.last else { return XCTFail("no app routing entry") }
        XCTAssertTrue(title.hasPrefix("应用分流"))
        XCTAssertTrue(items.contains(.action("直连", enabled: true, .routeApp("/Applications/TencentMeeting.app/Contents/MacOS/TencentMeeting", policy: "DIRECT"))))
    }
}
