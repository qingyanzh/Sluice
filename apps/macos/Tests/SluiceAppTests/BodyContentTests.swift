import XCTest
@testable import SluiceApp

final class BodyContentTests: XCTestCase {
    private func read(_ text: String, _ type: String, truncated: Bool = false) -> BodyContent {
        read(Data(text.utf8), type, truncated: truncated)
    }
    private func read(_ data: Data, _ type: String, truncated: Bool = false, encoding: String? = nil) -> BodyContent {
        BodyContent.read(.init(size: data.count, truncated: truncated, encoding: encoding, data: data), headers: [.init(id: 0, name: "Content-Type", value: type)])
    }

    func testJSONKeepsItsOrderAndItsDigits() throws {
        let node = try XCTUnwrap(JSONNode.parse(#" {"z":1,"a":[true,null,"\u4e0a\n\ud83d\ude00"],"id":1234567890123456789,"e":{}} "#))
        XCTAssertEqual(node.children.map(\.label), ["z", "a", "id", "e"])
        XCTAssertEqual(node.children[2].value, .number("1234567890123456789"))
        XCTAssertEqual(node.children[1].value.children[2].value, .string("上\n😀"))
        XCTAssertEqual(JSONNode.parse(node.pretty()), node, "written out and read again it is the same")
    }

    func testWhatIsNotJSONIsRefused() {
        for text in ["", "{", "[1,]", "{\"a\" 1}", "{} {}", "nul", "\"open", "01x", "{'a':1}"] { XCTAssertNil(JSONNode.parse(text), text) }
        XCTAssertNil(JSONNode.parse(String(repeating: "[", count: 100_000)), "a depth without end is refused, not followed")
    }

    func testABodyIsReadAsWhatItIs() {
        XCTAssertEqual(read(#"{"a":1}"#, "text/plain"), .json(.object([("a", .number("1"))])))
        XCTAssertEqual(read("name=walk&city=%E4%B8%8A+x&empty", "application/x-www-form-urlencoded; charset=utf-8"),
                       .form([.init(id: 0, name: "name", value: "walk"), .init(id: 1, name: "city", value: "上 x"), .init(id: 2, name: "empty", value: "")]))
        guard case .graphQL(let request, _) = read(#"{"operationName":"Walk","query":"query Walk { a }","variables":{"id":"1"}}"#, "application/json") else { return XCTFail("GraphQL") }
        XCTAssertEqual(request.operation, "Walk")
        XCTAssertEqual(request.variables, .object([("id", .string("1"))]))
        guard case .json = read(#"{"query":"shoes"}"#, "application/json") else { return XCTFail("a search is not GraphQL") }
        XCTAssertEqual(read(#"{"a":1"#, "application/json", truncated: true), .text(#"{"a":1"#), "a cut body stays text")
        XCTAssertEqual(read(Data([0x89, 0x50, 0x4E, 0x47, 0, 1]), "text/html"), .image(Data([0x89, 0x50, 0x4E, 0x47, 0, 1])), "by its bytes, not its label")
        XCTAssertEqual(read(Data([0, 1, 2, 255]), "application/octet-stream"), .binary(Data([0, 1, 2, 255])))
        XCTAssertEqual(read(Data([1]), "x", encoding: "compress"), .opaque("compress"))
        XCTAssertEqual(BodyContent.read(nil, headers: []), .none)
        XCTAssertEqual(BodyContent.read(.init(size: 9, truncated: true, dropped: true, data: Data()), headers: []), .dropped)
    }

    func testHexAndQuery() {
        XCTAssertEqual(BodyContent.hex(Data("Hi\n".utf8)), "00000000  48 69 0a" + String(repeating: " ", count: 39) + "  Hi.")
        XCTAssertEqual(FormField.query(of: "https://a.b/c?x=1&y=%20z#f").map(\.value), ["1", " z"])
        XCTAssertEqual(FormField.query(of: "https://a.b/c"), [])
    }
}
