import XCTest
@testable import SluiceApp

final class LANDeviceTests: XCTestCase {
    private func recent(_ id: Int, _ src: String?, _ target: String, up: UInt64, down: UInt64, at ms: Int64) -> Connection {
        var c = Connection(id: id, time: "", proto: "TCP", target: target, policy: "P", rule: "FINAL", outbound: "P", process: nil, src: src, startMs: ms)
        c.up = up; c.down = down; c.endMs = ms
        return c
    }
    private func open(_ id: Int, _ src: String, _ target: String, up: UInt64, down: UInt64) throws -> ActiveConnection {
        let json = #"{"id":\#(id),"start_ms":1,"network":"TCP","target":"\#(target)","src":"\#(src)","rule":"FINAL","policy":"P","outbound":"P","up":\#(up),"down":\#(down)}"#
        return try JSONDecoder().decode(ActiveConnection.self, from: Data(json.utf8))
    }
    /// Only 192.168.x addresses count as other devices here.
    private func device(_ src: String?) -> String? {
        guard let src, src.hasPrefix("192.168.") else { return nil }
        return String(src.split(separator: ":")[0])
    }

    func testRequestsAreGroupedByDeviceAndAnOpenConnectionCountsOnce() throws {
        let recents = [
            recent(1, "192.168.1.5:5000", "a.example:443", up: 10, down: 100, at: 1_000),
            recent(2, "192.168.1.5:5001", "a.example:443", up: 5, down: 50, at: 3_000),
            recent(3, "192.168.1.9:6000", "b.example:80", up: 1, down: 2, at: 2_000),
            recent(4, "127.0.0.1:7000", "c.example:443", up: 99, down: 99, at: 9_000),
            recent(5, "192.168.1.5:5002", "z.example:443", up: 1_000, down: 1_000, at: 4_000),
        ]
        // Connection 5 is still open: its live counters replace the recent record's.
        let opens = [try open(5, "192.168.1.5:5002", "z.example:443", up: 7, down: 70)]
        let devices = LANDevice.summarize(recent: recents, open: opens, device: device)
        XCTAssertEqual(devices.map(\.address), ["192.168.1.5", "192.168.1.9"], "most recently seen first; this Mac is not a device")
        let phone = devices[0]
        XCTAssertEqual(phone.requests, 3)
        XCTAssertEqual(phone.open, 1)
        XCTAssertEqual(phone.up, 10 + 5 + 7)
        XCTAssertEqual(phone.down, 100 + 50 + 70)
        XCTAssertEqual(phone.topTargets, ["a.example", "z.example"])
        XCTAssertEqual(devices[1].lastSeenMs, 2_000)
    }

    /// "为这台设备分流" puts a SRC-IP rule for the device's address first; asking again with
    /// another policy changes that rule instead of adding a second.
    func testRoutingADeviceAddsOneSourceRuleAtTheTop() throws {
        let profile = "[Rule]\nDOMAIN-SUFFIX,example.com,Proxy\nFINAL,DIRECT\n"
        let once = try RequestRules.adding(type: "SRC-IP", value: "192.168.1.23", policy: "Proxy", to: profile)
        let rules = once.components(separatedBy: "\n").filter { $0.contains(",") }
        XCTAssertEqual(rules.first, "SRC-IP,192.168.1.23,Proxy")
        let again = try RequestRules.adding(type: "SRC-IP", value: "192.168.1.23", policy: "DIRECT", to: once)
        XCTAssertEqual(again.components(separatedBy: "\n").filter { $0.hasPrefix("SRC-IP,") }, ["SRC-IP,192.168.1.23,DIRECT"])
    }

    func testNeighbourTablesFromArpAndNdp() {
        let arp = """
        ? (192.168.1.1) at 0:11:22:a:bb:cc on en0 ifscope [ethernet]
        ? (192.168.1.7) at (incomplete) on en0 ifscope [ethernet]
        ? (224.0.0.251) at 1:0:5e:0:0:fb on en0 ifscope permanent [ethernet]
        """
        let ndp = """
        Neighbor                        Linklayer Address  Netif Expire    St Flgs Prbs
        fe80::1%en0                     0:11:22:a:bb:cc       en0 23h59m58s S  R
        2001:db8::5                     aa:bb:cc:dd:ee:ff     en0 permanent R
        """
        let table = LANDeviceNames.parseNeighbours(arp + "\n" + ndp)
        XCTAssertEqual(table["192.168.1.1"], "00:11:22:0a:bb:cc")
        XCTAssertNil(table["192.168.1.7"])
        XCTAssertEqual(table["fe80::1"], "00:11:22:0a:bb:cc")
        XCTAssertEqual(table["2001:db8::5"], "aa:bb:cc:dd:ee:ff")
        XCTAssertNil(table["Neighbor"])
    }
}
