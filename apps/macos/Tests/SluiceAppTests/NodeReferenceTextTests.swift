import XCTest
@testable import SluiceApp

final class NodeReferenceTextTests: XCTestCase {
    func testCoreMessagesShowNodesWithoutPercentEncoding() {
        XCTAssertEqual(readableNodeReferences(in: "health check @resip.net/美国%20Verizon%2063.67.160.164%20·%20主线%20AnyTLS: AnyTLS TLS connect timeout"),
                       "health check resip.net / 美国 Verizon 63.67.160.164 · 主线 AnyTLS: AnyTLS TLS connect timeout")
        XCTAssertEqual(readableNodeReferences(in: "egress guard claude: could not check @resip.net/香港%2001."),
                       "egress guard claude: could not check resip.net / 香港 01.")
        XCTAssertEqual(readableNodeReferences(in: "via @Airport/group/Auto%20HK and @Airport/日本"),
                       "via Airport / Auto HK · 策略组 and Airport / 日本")
        // Nothing to change: addresses, emails and paths stay as they are.
        for text in ["user@example.com wrote", "GET /v1/status", "proxy listening on 127.0.0.1:6252", "no references here"] {
            XCTAssertEqual(readableNodeReferences(in: text), text)
        }
        XCTAssertEqual(subscriptionNodeLabel("@resip.net/美国%20Verizon"), "resip.net / 美国 Verizon")
    }
}
