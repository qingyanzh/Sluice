import XCTest
@testable import SluiceHelper

final class HelperSystemProxyTests: XCTestCase {
    func testEnableUpdatesAllProtocolsAndPreservesUnrelatedPreferences() {
        let original: [String: Any] = ["ExceptionsList": ["*.local"], "ProxyAutoConfigEnable": 0, "HTTPEnable": 0]
        let config = HelperSystemProxy.configuration(original, enabled: true, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "::1", socksPort: 6253)
        XCTAssertEqual(config["HTTPEnable"] as? Int, 1)
        XCTAssertEqual(config["HTTPSEnable"] as? Int, 1)
        XCTAssertEqual(config["SOCKSEnable"] as? Int, 1)
        XCTAssertEqual(config["HTTPProxy"] as? String, "127.0.0.1")
        XCTAssertEqual(config["HTTPSPort"] as? Int, 6252)
        XCTAssertEqual(config["SOCKSProxy"] as? String, "::1")
        XCTAssertEqual(config["SOCKSPort"] as? Int, 6253)
        XCTAssertEqual(config["ExceptionsList"] as? [String], ["*.local"])
        XCTAssertEqual(original["HTTPEnable"] as? Int, 0)
    }
    func testRejectsRemoteAddressesInvalidPortsAndCommandTextBeforeAccessingPreferences() {
        for (host, port) in [("1.2.3.4", 80), ("127.0.0.1; id", 80), ("127.0.0.1", -1), ("::1", 65536), ("", 80)] {
            XCTAssertThrowsError(try HelperSystemProxy.apply(enabled: true, httpHost: host, httpPort: port, socksHost: "", socksPort: 0))
        }
    }
    func testDisableTurnsOffAllProtocolsAndRetainsEndpointsAndExceptions() {
        let original: [String: Any] = ["HTTPEnable": 1, "HTTPSEnable": 1, "SOCKSEnable": 1,
                                        "HTTPProxy": "127.0.0.1", "HTTPPort": 6252, "ExceptionsList": ["*.local"]]
        let off = HelperSystemProxy.configuration(original, enabled: false, httpHost: "", httpPort: 0, socksHost: "", socksPort: 0)
        for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable"] { XCTAssertEqual(off[key] as? Int, 0) }
        XCTAssertEqual(off["HTTPPort"] as? Int, 6252)
        XCTAssertEqual(off["ExceptionsList"] as? [String], ["*.local"])
        let httpOnly = HelperSystemProxy.configuration(original, enabled: true, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "", socksPort: 0)
        XCTAssertEqual(httpOnly["SOCKSEnable"] as? Int, 0)
    }
}
