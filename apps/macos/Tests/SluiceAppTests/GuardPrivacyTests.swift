import XCTest
@testable import SluiceApp

final class GuardPrivacyTests: XCTestCase {
    func testOldProfilesStayClosedAndNewProtocolOptionsRoundTrip() {
        let old = EgressGuardSettings("[Egress Guard]\nservice = domains=service.example, policy=P, expect-ip=203.0.113.9\n")
        XCTAssertFalse(old.ech)
        XCTAssertEqual(old.entries[0].udpMode, .block)
        for mode in GuardUDPMode.allCases {
            var next = old
            next.ech = true
            next.entries[0].udpMode = mode
            let reloaded = EgressGuardSettings(next.applied(to: "[General]\n"))
            XCTAssertEqual(reloaded, next)
            XCTAssertTrue(reloaded.entries[0].domains.contains("service.example"))
            XCTAssertEqual(reloaded.entries[0].policy, "P")
            XCTAssertEqual(reloaded.entries[0].expect, ["203.0.113.9"])
        }
    }

    func testTransportSupportNeverImpliesVerifiedUDPExit() throws {
        func node(_ details: String) throws -> GuardStatus.Node {
            try JSONDecoder().decode(GuardStatus.Node.self, from: Data(("{\"node\":\"P\",\"allowed\":true,\"ips\":[\"203.0.113.9\"]" + details + "}").utf8))
        }
        let legacy = try node("")
        XCTAssertEqual(legacy.udpText, L("内核未提供 UDP 能力"))
        let supported = try node(",\"udp_capability\":\"supported\"")
        XCTAssertEqual(supported.udpText, L("支持 UDP，出口尚未验证"))
        let verified = try node(",\"udp_capability\":\"supported\",\"udp_exit\":{\"state\":\"verified\",\"ips\":[\"203.0.113.9\"]}")
        XCTAssertEqual(verified.udpText, L("UDP 出口已验证，与 TCP 一致"))
        for (state, text) in [("mismatch", "UDP 出口不匹配，已拦截"), ("failed", "UDP 出口检测失败，使用 TCP"), ("expired", "UDP 出口验证已过期")] {
            let value = try node(",\"udp_capability\":\"supported\",\"udp_exit\":{\"state\":\"" + state + "\"}")
            XCTAssertEqual(value.udpText, L(text))
        }
        let unsupported = try node(",\"udp_capability\":\"unsupported\",\"udp_exit\":{\"state\":\"verified\"}")
        XCTAssertEqual(unsupported.udpText, L("节点不支持 UDP"))
    }
    func testRouteTraceUsesTheSameTransportExplanationsAndHandlesOldCores() throws {
        let transport = """
        {"udp_capability":"supported","udp_mode":"quic","udp_exit":{"state":"failed"},"tcp_fingerprint":"outbound_managed","ech":"proxy_https"}
        """
        let value = try JSONDecoder().decode(GuardTransportStatus.self, from: Data(transport.utf8))
        XCTAssertEqual(value.udpText, GuardPrivacyText.udp(capability: "supported", exit: GuardUDPExit(state: "failed")))
        XCTAssertEqual(GuardPrivacyText.ech("mitm"), L("此主机启用 HTTPS 解密，未获取 ECH 配置"))
        XCTAssertEqual(GuardPrivacyText.udp(capability: "future-protocol", exit: nil), L("内核未提供 UDP 能力"))
    }

}
