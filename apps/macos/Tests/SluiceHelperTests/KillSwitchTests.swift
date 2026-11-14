import XCTest
@testable import SluiceHelper

final class KillSwitchTests: XCTestCase {
    func testRulesLetTheTunnelAndLocalNetworksThroughAndRefuseOtherUserTraffic() {
        let rules = KillSwitch.rules(tunnelSource: "198.18.0.0/15")
        let lines = rules.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") && !$0.isEmpty }
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].hasPrefix("table <sluice_local> const {"))
        XCTAssertEqual(lines[1], "pass out quick proto { tcp, udp } from 198.18.0.0/15 to any")
        XCTAssertEqual(lines[2], "pass out quick proto { tcp, udp } to <sluice_local>")
        XCTAssertEqual(lines[3], "block return out quick proto { tcp, udp } user >= 501", "only user processes; the root core and system daemons pass")
        for net in ["127.0.0.0/8", "192.168.0.0/16", "fe80::/10"] { XCTAssertTrue(lines[0].contains(net), net) }
    }

    func testOnlyAPlainIPv4RangeIsAcceptedAsTheTunnelSource() {
        for good in ["198.18.0.0/15", "10.0.0.1/32", "100.64.0.0/10"] { XCTAssertTrue(KillSwitch.valid(good), good) }
        for bad in ["198.18.0.0", "198.18.0.0/7", "0.0.0.0/0", "fe80::/10", "198.18.0.0/15 to any", "198.018.0.0/15", "1.2.3/24", "a.b.c.d/16"] {
            XCTAssertFalse(KillSwitch.valid(bad), bad)
        }
    }
}
