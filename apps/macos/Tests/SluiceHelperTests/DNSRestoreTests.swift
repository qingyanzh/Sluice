import XCTest
@testable import SluiceHelper

final class DNSRestoreTests: XCTestCase {
    func testParsesServiceAndServerPairs() {
        let text = "Wi-Fi\t192.0.2.53\t192.0.2.54\nEthernet\t\n"
        let parsed = parseDNSBackup(text)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].service, "Wi-Fi")
        XCTAssertEqual(parsed[0].servers, ["192.0.2.53", "192.0.2.54"])
        XCTAssertEqual(parsed[1].service, "Ethernet")
        XCTAssertTrue(parsed[1].servers.isEmpty, "An empty DNS list means back-to-automatic")
    }

    func testIgnoresEmptyServiceNames() {
        let parsed = parseDNSBackup("\t192.0.2.53\n")
        XCTAssertTrue(parsed.isEmpty)
    }

    func testEmptyBackupParsesToNothing() {
        XCTAssertTrue(parseDNSBackup("").isEmpty)
    }
}
