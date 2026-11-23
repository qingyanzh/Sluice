import XCTest
@testable import SluiceHelper

final class KillSwitchTests: XCTestCase {
    func testRulesLetTheTunnelAndLocalNetworksThroughAndRefuseOtherUserTraffic() {
        let rules = KillSwitch.rules(tunnelSource: "198.18.0.0/15")
        let lines = rules.split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") && !$0.isEmpty }
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines[0].hasPrefix("table <sluice_local> const {"))
        XCTAssertEqual(lines[1], "pass out quick on lo0 proto { tcp, udp } all flags any no state", "local listeners must also send SYN-ACK and established traffic without depending on pf's loopback state lookup")
        XCTAssertEqual(lines[2], "pass out quick proto { tcp, udp } from 198.18.0.0/15 to any")
        XCTAssertEqual(lines[3], "pass out quick proto { tcp, udp } to <sluice_local>")
        XCTAssertEqual(lines[4], "block return out quick proto { tcp, udp } user >= 501", "only user processes; the root core and system daemons pass")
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

extension KillSwitchTests {
    func testSameBootRestartPreservesThePfReferenceAndRebootDiscardsIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var references = Set<String>(), next = 0
        let runner: ([String], String?) -> (Int32, String) = { args, _ in
            if args == ["-E"] { next += 1; references.insert("\(next)"); return (0, "Token : \(next)") }
            if args.first == "-X" { XCTAssertNotNil(references.remove(args[1])) }
            return (0, "")
        }
        try KillSwitch.engage(tunnelSource: "198.18.0.0/15", directory: root.path, boot: "boot-A", run: runner)
        try KillSwitch.engage(tunnelSource: "198.18.0.0/15", directory: root.path, boot: "boot-A", run: runner)
        XCTAssertEqual(next, 1, "a daemon restart must not acquire another pf reference")
        let state = root.appendingPathComponent("kill-switch").path, token = state + ".token"
        try KillSwitch.release(stateFile: state, tokenFile: token) { runner($0, nil) }
        XCTAssertTrue(references.isEmpty)
        try KillSwitch.engage(tunnelSource: "198.18.0.0/15", directory: root.path, boot: "boot-A", run: runner)
        references.removeAll() // reboot resets pf
        try KillSwitch.engage(tunnelSource: "198.18.0.0/15", directory: root.path, boot: "boot-B", run: runner)
        XCTAssertEqual(references, ["3"])
        try KillSwitch.release(stateFile: state, tokenFile: token) { runner($0, nil) }
        XCTAssertTrue(references.isEmpty)
    }
}
