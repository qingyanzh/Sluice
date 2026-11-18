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

extension KillSwitchTests {
    func testReleaseRetainsRecoverableStateUntilEachPfOperationSucceeds() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = dir.appendingPathComponent("state").path, token = dir.appendingPathComponent("token").path
        try "198.18.0.0/15".write(toFile: state, atomically: true, encoding: .utf8)
        try "1234\n".write(toFile: token, atomically: true, encoding: .utf8)
        var calls: [[String]] = []
        XCTAssertThrowsError(try KillSwitch.release(stateFile: state, tokenFile: token) { args in
            calls.append(args); return (1, "flush failed")
        })
        XCTAssertEqual(calls, [["-a", KillSwitch.anchor, "-F", "all"]])
        XCTAssertTrue(FileManager.default.fileExists(atPath: state))
        XCTAssertTrue(FileManager.default.fileExists(atPath: token))
        calls = []
        XCTAssertThrowsError(try KillSwitch.release(stateFile: state, tokenFile: token) { args in
            calls.append(args)
            if args.first == "-X" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: state), "the anchor is already empty")
                return (1, "reference failed")
            }
            return (0, "")
        })
        XCTAssertEqual(calls.last, ["-X", "1234"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: state))
        XCTAssertEqual(try String(contentsOfFile: token), "1234\n")
        calls = []
        try KillSwitch.release(stateFile: state, tokenFile: token) { args in calls.append(args); return (0, "") }
        XCTAssertEqual(calls.last, ["-X", "1234"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: token))
    }
}
