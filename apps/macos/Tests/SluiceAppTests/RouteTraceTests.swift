import XCTest
@testable import SluiceApp

final class RouteTraceTests: XCTestCase {
    func testTheQueryKeepsPlusSignsAndOptionalParts() {
        let query = RouteTraceQuery(target: "a+b.example:443", url: "https://a+b.example/x?y=1&z=2", process: "Google Chrome", source: "192.168.1.5:5000")
        XCTAssertTrue(query.path.hasPrefix("/v1/trace?target=a%2Bb.example:443"), query.path)
        let items = URLComponents(string: "http://x" + query.path)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "url" }?.value, "https://a+b.example/x?y=1&z=2")
        XCTAssertEqual(items.first { $0.name == "process" }?.value, "Google Chrome")
        XCTAssertEqual(RouteTraceQuery(target: "h:80").path, "/v1/trace?target=h:80")
    }

    func testTheTraceDecodesAndReadsInOrder() throws {
        let json = #"{"target":"www.example.com:443","sniffed":null,"mode":"rule","decided_by":"rule","rule":{"text":"DOMAIN-SUFFIX,example.com","index":2,"of":3,"list_picks":"DOMAIN-SUFFIX,example.com","list_policy":"Proxy"},"guard":null,"policy":"Proxy","path":["Proxy","HK"],"outbound":"HK","server":"hk.example:8388","process":null,"decrypt":false,"http":{"url":"https://example.com/ads","url_rewrite":{"kind":"reject","answer":"Dict"},"map_local":false,"request_script":null,"response_script":"fix"}}"#
        let trace = try JSONDecoder().decode(RouteTrace.self, from: Data(json.utf8))
        let titles = trace.steps(PrivacyDisplay()).map(\.0)
        XCTAssertEqual(titles.first, L("出站模式"))
        XCTAssertTrue(titles.contains(L("策略链")) && titles.contains(L("脚本")))
        XCTAssertEqual(trace.steps(PrivacyDisplay()).first { $0.0 == L("策略链") }?.1, "Proxy → HK")
        XCTAssertEqual(trace.steps(PrivacyDisplay()).first { $0.0 == L("规则") }?.2, String(format: L("第 %lld 条，共 %lld 条"), 2, 3))
    }
}
