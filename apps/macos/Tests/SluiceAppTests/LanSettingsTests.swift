import XCTest
@testable import SluiceApp

final class LanSettingsTests: XCTestCase {
    func testSettingsAreReadAndWrittenAsGeneralKeys() {
        let text = "[General]\nhttp-listen = 127.0.0.1:6252\nallow-lan = true\nlan-auth = me:se:cret\n\n[Rule]\nFINAL,DIRECT\n"
        var settings = LanSettings(text: text)
        XCTAssertTrue(settings.allowLan)
        XCTAssertEqual(settings.user, "me")
        XCTAssertEqual(settings.password, "se:cret", "only the first colon separates the user")
        XCTAssertFalse(settings.gatewayMode)
        settings.gatewayMode = true
        settings.allowedIPs = "192.168.8.0/24"
        let written = settings.writing(into: text)
        XCTAssertEqual(LanSettings(text: written), settings)
        XCTAssertTrue(written.contains("http-listen = 127.0.0.1:6252"))
        XCTAssertTrue(written.contains("[Rule]\nFINAL,DIRECT"))
        var off = settings
        off.allowLan = false; off.user = ""; off.password = ""; off.allowedIPs = ""; off.gatewayMode = false
        let cleared = off.writing(into: written)
        XCTAssertFalse(cleared.contains("allow-lan") || cleared.contains("lan-auth") || cleared.contains("lan-allowed-ips") || cleared.contains("gateway-mode"), cleared)
        var half = LanSettings()
        half.user = "me"
        XCTAssertNotNil(half.problem, "a user without a password is refused")
        XCTAssertTrue(ConfigSummary(text: written).allowLan)
        XCTAssertTrue(ConfigSummary(text: written).requiresRestart(comparedTo: ConfigSummary(text: cleared)), "listeners move, so the core restarts")
    }
}
