import XCTest
@testable import SluiceApp

final class DNSTests: XCTestCase {
    func testCacheRowsSortByAColumnAndTiesByName() {
        let rows = [("b.com", "A", 5), ("a.com", "AAAA", 5), ("c.com", "A", 1)].map { DNSCacheEntry(name: $0.0, type: $0.1, ttl: $0.2, answers: []) }
        func names(_ key: String) -> [String] { DNSCacheView.sorted(rows, by: key).map(\.name) }
        XCTAssertEqual(names("domain"), ["a.com", "b.com", "c.com"])
        XCTAssertEqual(names("domain-desc"), ["c.com", "b.com", "a.com"])
        XCTAssertEqual(names("ttl"), ["c.com", "a.com", "b.com"])
        XCTAssertEqual(names("ttl-desc"), ["a.com", "b.com", "c.com"])
        XCTAssertEqual(names("type"), ["b.com", "c.com", "a.com"])
    }

    func testDecodesRealCacheResponse() throws {
        let json = """
            {"entries":[
                {"name":"example.com","type":"A","ttl":59,"answers":["93.184.215.14","93.184.215.15"]},
                {"name":"example.com","type":"AAAA","ttl":0,"answers":["2001:db8::1"]},
                {"name":"empty.example","type":"A","ttl":12,"answers":[]}
            ]}
            """
        let cache = try JSONDecoder().decode(DNSCache.self, from: Data(json.utf8))
        XCTAssertEqual(cache.entries.count, 3)
        let entry = cache.entries[0]
        XCTAssertEqual(entry.name, "example.com")
        XCTAssertEqual(entry.type, "A")
        XCTAssertEqual(entry.ttl, 59)
        XCTAssertEqual(entry.answers, ["93.184.215.14", "93.184.215.15"])
        XCTAssertEqual(cache.entries[1].ttl, 0)
        XCTAssertEqual(cache.entries[1].answers, ["2001:db8::1"])
        XCTAssertTrue(cache.entries[2].answers.isEmpty)
        XCTAssertNotEqual(entry.id, cache.entries[1].id)
        for query in ["", "EXAMPLE.COM", "a", "215.15"] {
            XCTAssertTrue(entry.matches(query), query)
        }
        XCTAssertFalse(entry.matches("other.example"))
    }

    func testDecodesEmptyCacheAndFlushResult() throws {
        let cache = try JSONDecoder().decode(DNSCache.self, from: Data(#"{"entries":[]}"#.utf8))
        XCTAssertTrue(cache.entries.isEmpty)
        let result = try JSONDecoder().decode(DNSFlushResult.self, from: Data(#"{"flushed":3}"#.utf8))
        XCTAssertEqual(result.flushed, 3)
    }
}
