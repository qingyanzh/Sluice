import XCTest
@testable import SluiceApp

final class ExchangeDiffTests: XCTestCase {
    private func exchange(_ body: String, status: Int = 200, headers: [(String, String)] = [("A", "1")]) -> HTTPExchange {
        var out = HTTPExchange(method: "GET", url: "https://a.test/", requestHeaders: headers, status: status, responseHeaders: [("Content-Type", "application/json")])
        out.responseBody = .init(size: body.utf8.count, data: Data(body.utf8)); return out
    }

    func testEqualRequestsDoNotDiffer() {
        XCTAssertFalse(ExchangeDiff(exchange("{}"), exchange("{}")).differs)
        XCTAssertFalse(ExchangeDiff(exchange("{}", headers: [("A", "1"), ("B", "2")]), exchange("{}", headers: [("b", "2"), ("a", "1")])).differs, "the order and case of headers mean nothing")
    }

    func testChangedLinesAreMarkedInPlace() throws {
        let diff = ExchangeDiff(exchange(#"{"a":1,"b":2}"#), exchange(#"{ "a": 1, "b": 3 }"#, status: 404))
        XCTAssertEqual(diff.sections.filter(\.differs).map(\.title), ["状态", "响应正文"], "how JSON is spaced is no difference")
        XCTAssertEqual(try XCTUnwrap(diff.sections.last).lines.map { "\($0.change) \($0.text)" },
                       ["same {", "same   \"a\": 1,", "removed   \"b\": 2", "added   \"b\": 3", "same }"])
    }

    /// A body without line breaks is one line: laid out whole, a million characters held the window for
    /// more than a second.
    func testALongLineIsCutWhereItDiffers() throws {
        let long = String(repeating: "abcdefghij", count: 50_000)
        for section in [ExchangeDiff.section("x", [long], [long]), ExchangeDiff.section("x", [long + "1", "same"], ["same"])] {
            let line = try XCTUnwrap(section.lines.first)
            XCTAssertLessThanOrEqual(line.text.count, ExchangeDiff.width + 2)
            XCTAssertGreaterThanOrEqual(line.whole ?? 0, long.count)
            XCTAssertTrue(line.text.hasPrefix("abc") && line.text.hasSuffix("…"))
        }
        // The two differ far behind what is shown of the beginning.
        let section = ExchangeDiff.section("x", ["{", long + "ONE" + long, "}"], ["{", long + "TWO" + long, "}"])
        XCTAssertEqual(section.lines.map(\.change), [.same, .removed, .added, .same])
        XCTAssertTrue(section.lines[1].text.contains("ONE") && section.lines[2].text.contains("TWO"))
        XCTAssertTrue(section.lines[1].text.hasPrefix("…"))
        XCTAssertEqual(section.lines.map(\.whole), [nil, long.count * 2 + 3, long.count * 2 + 3, nil])
        XCTAssertNil(ExchangeDiff.section("x", ["short"], []).lines[0].whole)
    }

    func testVeryLongBodiesAreNotComparedLineByLine() {
        let long = Array(repeating: "x", count: ExchangeDiff.limit + 1)
        XCTAssertTrue(ExchangeDiff.section("x", long, long + ["y"]).tooLong)
        XCTAssertFalse(ExchangeDiff.section("x", long, long).tooLong)
    }
}

final class ProtobufTests: XCTestCase {
    /// 1: 150, 2: "testing", 3: { 1: 1.5 (double) }, 4: bytes ff 00
    private let bytes: [UInt8] = [0x08, 0x96, 0x01, 0x12, 0x07] + Array("testing".utf8) + [0x1A, 0x09, 0x09, 0, 0, 0, 0, 0, 0, 0xF8, 0x3F, 0x22, 0x02, 0xFF, 0x00]

    func testAMessageIsReadByItsWireFormat() {
        XCTAssertEqual(Protobuf.read(Data(bytes)), .object([("1", .number("150")), ("2", .string("testing")), ("3", .object([("1", .number("1.5"))])), ("4", .string("ff 00"))]))
    }

    func testGRPCFramesAreTakenApart() {
        let frame = [0, 0, 0, 0, UInt8(bytes.count)] + bytes
        XCTAssertEqual(Protobuf.readGRPC(Data(frame)), Protobuf.read(Data(bytes)))
        XCTAssertEqual(Protobuf.readGRPC(Data(frame + frame))?.children.count, 2)
        XCTAssertNil(Protobuf.readGRPC(Data([1] + frame.dropFirst())), "compressed")
        XCTAssertNil(Protobuf.readGRPC(Data(frame.dropLast())))
    }

    func testOtherBytesAreRefused() {
        for bytes in [[0x07], [0x08], [0x12, 0x05, 0x01], [0x00, 0x01], Array(repeating: 0xFF, count: 40)] as [[UInt8]] { XCTAssertNil(Protobuf.read(Data(bytes)), "\(bytes)") }
    }

    /// With only the differences shown, equal lines are counted, not left out without a word, and a
    /// section with nothing in it says so.
    func testEqualLinesFoldIntoTheirNumber() {
        let section = ExchangeDiff.section("x", ["a", "b", "c", "d", "e"], ["a", "b", "C", "d", "e"])
        let shown = section.rows(onlyChanges: true)
        XCTAssertEqual(shown.count, 4)
        XCTAssertEqual(shown.first, .same(2))
        XCTAssertEqual(shown.last, .same(2))
        XCTAssertEqual(section.rows(onlyChanges: false).count, 6)
        XCTAssertEqual(ExchangeDiff.section("x", ["a", "b"], ["a", "b"]).rows(onlyChanges: true), [.same(2)])
        XCTAssertEqual(ExchangeDiff.section("x", [], []).rows(onlyChanges: true), [.empty])
        let long = Array(repeating: "a", count: ExchangeDiff.limit + 7)
        XCTAssertEqual(ExchangeDiff.section("x", long, long).rows(onlyChanges: true), [.same(long.count)])
        XCTAssertEqual(ExchangeDiff.section("x", long, long).rows(onlyChanges: false).last, .same(7))
        XCTAssertEqual(ExchangeDiff.section("x", long, long + ["b"]).rows(onlyChanges: true), [.tooLong])
    }
}
