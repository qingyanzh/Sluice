import XCTest
@testable import SluiceApp

final class AppRulesTests: XCTestCase {
    func testRequestsOfAnAppMakeABundleRule() throws {
        let json = #"{"id":1,"time_ms":1763000000000,"network":"https","target":"imap.example:443","policy":"Proxy","rule":"FINAL","outbound":"HK","process":"Mail","process_path":"/System/Applications/Mail.app/Contents/MacOS/Mail","src":"127.0.0.1:5","up":1,"down":2}"#
        let facts = RequestFacts(try JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
        let entries = RequestMenu.ruleEntries(for: facts, policies: ["Proxy"], enabled: true)
        guard let app = entries.first(where: { if case .submenu(let title, _) = $0 { title.hasPrefix("应用") } else { false } }),
              case .submenu(_, let items) = app else { return XCTFail("no app rule") }
        XCTAssertTrue(items.contains(.action("直接连接", enabled: true, .addRule(type: "PROCESS-BUNDLE", value: "com.apple.mail", policy: "DIRECT"))),
                      "the whole app, helpers included, by its bundle")
    }

    func testABundleRuleGoesFirstAndTheOldPageMarkersGo() throws {
        let text = "[Rule]\n" + RequestRules.legacyMarkers[0] + "\nPROCESS-BUNDLE,com.tencent.qq,DIRECT\n" + RequestRules.legacyMarkers[1] + "\nFINAL,DIRECT"
        let updated = try RequestRules.adding(type: "PROCESS-BUNDLE", value: "com.tencent.meeting", policy: "DIRECT", to: text)
        XCTAssertFalse(updated.contains("Sluice 应用分流"))
        XCTAssertTrue(updated.contains("PROCESS-BUNDLE,com.tencent.meeting,DIRECT"))
        XCTAssertTrue(updated.contains("PROCESS-BUNDLE,com.tencent.qq,DIRECT"), "the old page's rules stay, as ordinary rules")
    }
}
