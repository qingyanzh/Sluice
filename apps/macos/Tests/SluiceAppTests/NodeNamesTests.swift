import XCTest
@testable import SluiceApp

final class NodeNamesTests: XCTestCase {
    func testSharedPrefixIsShortenedAndTheDistinguishingPartKept() {
        let main = "美国 Verizon 63.67.160.164 · 主线 AnyTLS", backup = "美国 Verizon 63.67.160.164 · 备用 AnyTLS"
        let names = ["自动", main, backup]
        XCTAssertEqual(NodeNames.compact(main, among: names), "美国 Verizon… · 主线 AnyTLS")
        XCTAssertEqual(NodeNames.compact(backup, among: names), "美国 Verizon… · 备用 AnyTLS")
        XCTAssertEqual(NodeNames.compact("自动", among: names), "自动", "a name with nothing in common stays as it is")
        XCTAssertEqual(NodeNames.compact("香港 01", among: ["香港 01", "香港 02"]), "香港 01", "no segments to share")
        XCTAssertEqual(NodeNames.compact("日本 · 东京", among: ["日本 · 东京", "美国 · 东京"]), "日本 · 东京")
        XCTAssertEqual(NodeNames.distinct(main, among: names), "主线 AnyTLS")
        XCTAssertEqual(NodeNames.distinct("DIRECT", among: ["DIRECT", "出口"]), "DIRECT")
    }
}
