import XCTest
@testable import SluiceApp

final class ExternalNodeTests: XCTestCase {
    func testTheLineRoundTripsAndQuotesOnlyWhatNeedsIt() throws {
        let node = ExternalNode(name: "我的工具", exec: "/opt/tool/bin/tool", args: #"-c "/a b/c,d.json" --x='y z'"#, port: 7890, udp: false)
        XCTAssertEqual(node.line, #"我的工具 = external, exec=/opt/tool/bin/tool, args="-c \"/a b/c,d.json\" --x='y z'", socks-port=7890, udp=false"#)
        XCTAssertEqual(ExternalNode(line: node.line), node)
        let plain = ExternalNode(name: "T", exec: "/bin/t", args: "", port: 1080)
        XCTAssertEqual(plain.line, "T = external, exec=/bin/t, socks-port=1080")
        XCTAssertEqual(ExternalNode(line: plain.line), plain)
        XCTAssertNil(ExternalNode(line: "HK = ss, hk.example, 8388, encrypt-method=aes-128-gcm, password=p"))
    }

    func testProblemsAreFoundBeforeSaving() {
        XCTAssertNil(ExternalNode(name: "T", exec: "/bin/sh", port: 1080).problem())
        XCTAssertNotNil(ExternalNode(name: "", exec: "/bin/sh", port: 1080).problem())
        XCTAssertNotNil(ExternalNode(name: "T", exec: "sh", port: 1080).problem(), "a full path")
        XCTAssertNotNil(ExternalNode(name: "T", exec: "/no/such/program", port: 1080).problem())
        XCTAssertNotNil(ExternalNode(name: "T", exec: "/bin", port: 1080).problem(), "a folder is no program")
        XCTAssertNotNil(ExternalNode(name: "T", exec: "/etc/hosts", port: 1080).problem(), "not executable")
        XCTAssertNotNil(ExternalNode(name: "T", exec: "/bin/sh", args: "-c 'open", port: 1080).problem())
        XCTAssertNotNil(ExternalNode(name: "T", exec: "/bin/sh", port: 0).problem())
        XCTAssertNotNil(ExternalNode(name: "T", exec: "/bin/sh", port: 70000).problem())
    }

    func testTheNodesPageShowsTheProgramNotAServer() {
        let record = NodeRecord(line: "Tool = external, exec=/opt/tool/bin/tool, socks-port=7890", id: "Library:Tool", section: "Proxy")
        XCTAssertEqual(record.name, "Tool")
        XCTAssertEqual(record.endpoint, "tool · 127.0.0.1:7890")
        XCTAssertNotNil(record.external)
        XCTAssertNil(record.copyableEndpoint)
    }

    func testPastingOnePointsToItsForm() {
        XCTAssertEqual(SkippedNode.explain(SkippedNode.externalKey), "外部程序节点仅能在“添加节点 → 外部程序”中添加")
    }
}
