import XCTest
@testable import SluiceHelper

final class HelperSystemProxyTests: XCTestCase {
    func testEnableUsesSeparateArgumentsAndDisablesAbsentListeners() throws {
        var commands: [[String]] = []
        try HelperSystemProxy.apply(enabled: true, httpHost: "127.0.0.1", httpPort: 6252, socksHost: "", socksPort: 0) { args in
            commands.append(args)
            return args == ["-listallnetworkservices"] ? "Header\nWi-Fi\nUSB LAN & adapter\n*Disabled\n" : ""
        }
        XCTAssertTrue(commands.contains(["-setwebproxy", "USB LAN & adapter", "127.0.0.1", "6252"]))
        XCTAssertTrue(commands.contains(["-setsocksfirewallproxystate", "Wi-Fi", "off"]))
        XCTAssertFalse(commands.contains { $0.contains("*Disabled") })
        XCTAssertEqual(commands.count, 11)
    }
    func testRejectsRemoteAddressesInvalidPortsAndCommandTextBeforeRunningAnyTool() {
        for (host, port) in [("1.2.3.4", 80), ("127.0.0.1; id", 80), ("127.0.0.1", -1), ("::1", 65536), ("", 80)] {
            XCTAssertThrowsError(try HelperSystemProxy.apply(enabled: true, httpHost: host, httpPort: port, socksHost: "", socksPort: 0) { _ in
                XCTFail("Invalid requests must not execute a tool"); return ""
            })
        }
    }
    func testDisableTurnsOffAllProtocolsAndPropagatesFailures() throws {
        let off = try HelperSystemProxy.commands(enabled: false, httpHost: "", httpPort: 0, socksHost: "", socksPort: 0, services: ["Wi-Fi"])
        XCTAssertEqual(off.count, 3)
        XCTAssertTrue(off.allSatisfy { $0.last == "off" })
        XCTAssertThrowsError(try HelperSystemProxy.apply(enabled: false, httpHost: "", httpPort: 0, socksHost: "", socksPort: 0) { _ in
            throw NSError(domain: "fixture", code: 1)
        })
    }
}
