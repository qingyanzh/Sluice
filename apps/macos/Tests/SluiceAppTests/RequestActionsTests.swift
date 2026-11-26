import SwiftUI
import XCTest
@testable import SluiceApp

final class RequestActionsTests: XCTestCase {
    private func recent(_ target: String, process: String? = "/Applications/Safari.app/Contents/MacOS/Safari") throws -> RequestFacts {
        let json = """
        {"id":7,"time_ms":1700000000000,"network":"tcp","target":"\(target)","policy":"Proxy","rule":"DOMAIN-SUFFIX,example.com,Proxy","outbound":"HK","process":\(process.map { "\"\($0)\"" } ?? "null"),"src":"127.0.0.1:50000","up":1024,"down":4096}
        """
        return RequestFacts(try JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
    }

    func testTargetsSplitIntoHostAndPortIncludingIPv6() {
        XCTAssertEqual(RequestFacts.split("api.example.com:443").host, "api.example.com")
        XCTAssertEqual(RequestFacts.split("api.example.com:443").port, "443")
        XCTAssertEqual(RequestFacts.split("[2001:db8::1]:8443").host, "2001:db8::1")
        XCTAssertEqual(RequestFacts.split("[2001:db8::1]:8443").port, "8443")
        XCTAssertEqual(RequestFacts.split("2001:db8::1").host, "2001:db8::1")
        XCTAssertNil(RequestFacts.split("2001:db8::1").port)
        XCTAssertNil(RequestFacts.split("localhost").port)
    }

    func testDomainSuffixKeepsCountryCodeSecondLevelsAndSkipsAddresses() throws {
        XCTAssertEqual(try recent("a.b.example.com:443").domainSuffix, "example.com")
        XCTAssertEqual(try recent("shop.example.co.uk:443").domainSuffix, "example.co.uk")
        XCTAssertEqual(try recent("example.com:80").domainSuffix, "example.com")
        XCTAssertNil(try recent("1.2.3.4:443").domainSuffix)
        XCTAssertNil(try recent("[2001:db8::1]:443").domainSuffix)
        XCTAssertNil(try recent("localhost:8080").domainSuffix)
    }

    func testMenuOffersCopyFiltersRulesAndCloseOnlyForOpenConnections() throws {
        let facts = try recent("api.example.com:443")
        let entries = RequestMenu.entries(for: facts, policies: ["Proxy"], canEditRules: true, canClose: true)
        guard case .submenu("复制", let copies) = entries[0] else { return XCTFail("copy submenu first") }
        XCTAssertTrue(copies.contains(.action("主机名", enabled: true, .copy("api.example.com"))))
        XCTAssertTrue(copies.contains(.action("进程路径", enabled: true, .copy("/Applications/Safari.app/Contents/MacOS/Safari"))))
        XCTAssertTrue(entries.contains(.action("只看此主机的请求", enabled: true, .filterHost("api.example.com"))))
        guard let ruleMenu = entries.first(where: { if case .submenu("新建规则", _) = $0 { true } else { false } }),
              case .submenu(_, let children) = ruleMenu else { return XCTFail("one 新建规则 submenu") }
        let rules = children.compactMap { entry -> (String, [RequestMenuEntry])? in
            if case .submenu(let title, let items) = entry { return (title, items) }
            return nil
        }
        XCTAssertEqual(rules.map(\.0), ["域名 example.com 及子域名", "仅主机 api.example.com", "包含关键词 example", "应用 Safari", "仅 Safari 访问 api.example.com"])
        XCTAssertTrue(rules[0].1.contains(.action("直接连接", enabled: true, .addRule(type: "DOMAIN-SUFFIX", value: "example.com", policy: "DIRECT"))))
        XCTAssertTrue(rules[3].1.contains(.action("拒绝", enabled: true, .addRule(type: "PROCESS-NAME", value: "Safari", policy: "REJECT"))))
        XCTAssertTrue(rules[4].1.contains(.action("直接连接", enabled: true, .addRule(type: "AND", value: "((PROCESS-NAME,Safari),(DOMAIN,api.example.com))", policy: "DIRECT"))))
        XCTAssertFalse(entries.contains { if case .action("断开连接", _, _) = $0 { true } else { false } }, "a finished request cannot be closed")

        var open = facts; open.activeID = 42
        XCTAssertEqual(RequestMenu.entries(for: open, policies: [], canEditRules: false, canClose: false).last, .action("断开连接", enabled: false, .close(42)))
        // An address: the address, its /24, and an uncommon port.
        let address = try recent("206.187.208.55:22", process: nil)
        let byAddress = RequestMenu.ruleEntries(for: address, policies: ["Proxy"], enabled: true).compactMap { entry -> String? in
            if case .submenu(let title, _) = entry { return title } else { return nil }
        }
        XCTAssertEqual(byAddress, ["IP 206.187.208.55", "IP 段 206.187.208.0/24", "端口 22"])
        XCTAssertEqual(RequestMenu.network24("10.1.2.3"), "10.1.2.0/24")
    }

    func testAddressPortAndCombinedRulesAreWritten() throws {
        let config = "[Proxy Group]\nProxy = select, DIRECT\n[Rule]\nFINAL,DIRECT\n"
        let ip = try RequestRules.adding(type: "IP-CIDR", value: "206.187.208.55/32", policy: "Proxy", to: config)
        XCTAssertEqual(StructuredConfig(ip).rules.first?.value.serialised, "IP-CIDR,206.187.208.55/32,Proxy,no-resolve")
        let port = try RequestRules.adding(type: "DEST-PORT", value: "22", policy: "DIRECT", to: config)
        XCTAssertEqual(StructuredConfig(port).rules.first?.value.serialised, "DEST-PORT,22,DIRECT")
        let both = try RequestRules.adding(type: "AND", value: "((PROCESS-NAME,ssh),(IP-CIDR,206.187.208.55/32))", policy: "Proxy", to: config)
        XCTAssertEqual(StructuredConfig(both).rules.first?.value.serialised, "AND,((PROCESS-NAME,ssh),(IP-CIDR,206.187.208.55/32)),Proxy")
        XCTAssertThrowsError(try RequestRules.adding(type: "DOMAIN", value: "a,b", policy: "Proxy", to: config), "commas only inside an AND")
    }

    func testNewRuleGoesFirstAndAnExistingConditionIsRetargetedInsteadOfDuplicated() throws {
        let config = "[Proxy Group]\nProxy = select, DIRECT\n[Rule]\nDOMAIN-SUFFIX,old.example,Proxy\nFINAL,DIRECT\n"
        let added = try RequestRules.adding(type: "DOMAIN-SUFFIX", value: "example.com", policy: "Proxy", to: config)
        let rules = StructuredConfig(added).rules.map(\.value.serialised)
        XCTAssertEqual(rules.first, "DOMAIN-SUFFIX,example.com,Proxy")
        XCTAssertEqual(rules.count, 3)
        let retargeted = try RequestRules.adding(type: "DOMAIN-SUFFIX", value: "OLD.example", policy: "REJECT", to: config)
        XCTAssertEqual(StructuredConfig(retargeted).rules.map(\.value.serialised), ["DOMAIN-SUFFIX,old.example,REJECT", "FINAL,DIRECT"])
        // The same condition and policy again is not a failure: the rule is already there.
        XCTAssertThrowsError(try RequestRules.adding(type: "DOMAIN-SUFFIX", value: "old.example", policy: "Proxy", to: config)) { error in
            XCTAssertEqual(error as? RuleAlreadyExists, RuleAlreadyExists(rule: "DOMAIN-SUFFIX,old.example", policy: "Proxy"))
        }
        XCTAssertThrowsError(try RequestRules.adding(type: "GEOIP", value: "CN", policy: "Proxy", to: config), "not a condition a request offers")
        XCTAssertThrowsError(try RequestRules.adding(type: "DOMAIN", value: "a,b", policy: "Proxy", to: config))
    }

    /// SLUICE_PAGE_SNAPSHOTS also writes what the inspector looks like.
    @MainActor func testDashboardDetailPanelRendersForARecentAndAnOpenRequest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "DashboardDetailPanel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        var open = try recent("api.example.com:443"); open.activeID = 9
        for (name, facts, rates) in [("recent", try recent("shop.example.co.uk:443"), nil as (String, String)?), ("open", open, ("12 KB/s", "340 KB/s"))] {
            let connection = try JSONDecoder().decode(Connection.self, from: JSONSerialization.data(withJSONObject: ["id": 7, "time_ms": 1700000000000, "network": facts.network, "target": facts.target, "policy": facts.policyChain, "rule": facts.rule, "outbound": facts.outbound]))
            let view = DashboardDetailPanel(row: DashboardRequest(connection), active: rates != nil, filter: { _ in })
                .environmentObject(core).foregroundStyle(DS.ink).frame(width: 340, height: 620).background(DS.surface)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 340, height: 620)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 200, name)
            if let folder = ProcessInfo.processInfo.environment["SLUICE_PAGE_SNAPSHOTS"] {
                let window = NSWindow(contentRect: NSRect(x: -3000, y: -3000, width: 340, height: 620), styleMask: [.borderless], backing: .buffered, defer: false)
                window.contentView = host; window.orderBack(nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep); window.orderOut(nil)
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("inspector-\(name).png"))
            }
        }
    }
}

final class HTTPExchangeTests: XCTestCase {
    func testCurlQuotesCustomMethodsAsOneShellArgument() {
        let request = HTTPExchange(method: "CUSTOM|echo'$(id)`id`", url: "https://example.test/", requestHeaders: [])
        XCTAssertTrue(request.curlCommand.contains("-X " + shellQuote(request.method.uppercased())))
    }
    func testDecodesHeaderPairsInOrderAndOptionalResponse() throws {
        let json = #"{"method":"GET","url":"https://api.example.com/v1?x=1","request_headers":[["accept","*/*"],["cookie","a=b"]],"status":null,"response_headers":[],"duration_ms":null,"error":"TLS failed"}"#
        let exchange = try JSONDecoder().decode(HTTPExchange.self, from: Data(json.utf8))
        XCTAssertEqual(exchange.requestHeaders.map(\.name), ["accept", "cookie"])
        XCTAssertNil(exchange.status)
        XCTAssertEqual(exchange.statusText, "失败")
        XCTAssertEqual(exchange.error, "TLS failed")
    }

    func testCurlQuotesValuesDropsClientManagedHeadersAndMarksMissingBodies() {
        let get = HTTPExchange(method: "GET", url: "https://example.com/a?q=it's",
                               requestHeaders: [(":authority", "example.com"), ("host", "example.com"), ("accept-encoding", "gzip"),
                                                ("user-agent", "App/1.0"), ("cookie", "k=v; n='x'")], status: 200)
        XCTAssertEqual(get.curlCommand, """
        curl \\
          'https://example.com/a?q=it'\\''s' \\
          -H 'user-agent: App/1.0' \\
          -H 'cookie: k=v; n='\\''x'\\''' \\
          --compressed
        """)
        XCTAssertTrue(get.canReplay)
        let post = HTTPExchange(method: "post", url: "https://example.com/", requestHeaders: [("content-length", "12"), ("content-type", "application/json")])
        XCTAssertFalse(post.canReplay, "a core that kept no body cannot send a POST again faithfully")
        XCTAssertNotNil(post.replayObstacle)
        XCTAssertTrue(post.curlCommand.hasPrefix("curl \\\n  -X 'POST' \\\n  'https://example.com/' \\\n  -H 'content-type: application/json'"))
        XCTAssertTrue(post.curlCommand.contains("--data-binary @-"))
        XCTAssertEqual(HTTPExchange(method: "HEAD", url: "http://e.test/", requestHeaders: []).curlCommand, "curl \\\n  --head \\\n  'http://e.test/'")
        XCTAssertEqual(post.statusText, "等待响应")
    }

    func testBodiesDecodeShowAsTextAndDecideWhatCanBeReplayed() throws {
        let payload = Data(#"{"b":[1,2],"a":"你好"}"#.utf8)
        let json = """
        {"method":"POST","url":"https://api.example.com/items","request_headers":[["content-type","application/json"]],"status":200,"response_headers":[["content-encoding","br"]],"duration_ms":12,"error":null,
         "request_body":{"size":\(payload.count),"truncated":false,"encoding":null,"decoded":false,"base64":"\(payload.base64EncodedString())"},
         "response_body":{"size":900,"truncated":false,"encoding":"br","decoded":false,"base64":"GwIA"}}
        """
        let exchange = try JSONDecoder().decode(HTTPExchange.self, from: Data(json.utf8))
        let request = try XCTUnwrap(exchange.requestBody)
        XCTAssertEqual(request.displayText, "{\n  \"a\" : \"你好\",\n  \"b\" : [\n    1,\n    2\n  ]\n}", "complete JSON is indented")
        XCTAssertTrue(exchange.canReplay, "the whole body was kept, so the POST can be sent again")
        XCTAssertEqual(exchange.replayData, payload)
        XCTAssertTrue(exchange.curlCommand.contains(#"--data-raw '{"b":[1,2],"a":"你好"}'"#), exchange.curlCommand)
        let response = try XCTUnwrap(exchange.responseBody)
        XCTAssertTrue(response.isOpaque)
        XCTAssertNil(response.text, "a body the core could not decompress is not shown as text")

        // A preview cut inside a multi-byte character still reads; binary never does.
        let cut = HTTPExchange.Body(size: 40_000, truncated: true, data: Data("好的".utf8).dropLast(1))
        XCTAssertEqual(cut.text, "好")
        XCTAssertEqual(cut.displayText, "好")
        XCTAssertNil(cut.wireData)
        XCTAssertNil(HTTPExchange.Body(size: 4, data: Data([0, 1, 2, 255])).text)

        var long = HTTPExchange(method: "PUT", url: "https://e.test/", requestHeaders: [], status: 200)
        long.requestBody = cut
        XCTAssertFalse(long.canReplay)
        XCTAssertEqual(long.replayObstacle, "请求正文超过 32 KB，只记录了开头，无法原样重放")
        XCTAssertTrue(long.curlCommand.contains("只记录了开头"))
        var empty = HTTPExchange(method: "DELETE", url: "https://e.test/1", requestHeaders: [], status: 204)
        empty.requestBody = HTTPExchange.Body(size: 0, data: Data())
        XCTAssertTrue(empty.canReplay, "a request the core saw to have no body can be replayed whatever its method")
        XCTAssertNil(empty.replayData)
        // Still uploading (no response yet): what was captured so far is not the whole body.
        var pending = HTTPExchange(method: "POST", url: "https://e.test/up", requestHeaders: [])
        pending.requestBody = HTTPExchange.Body(size: 0, data: Data())
        XCTAssertFalse(pending.canReplay)
        XCTAssertEqual(pending.replayObstacle, "请求还没有完成，正文可能尚未全部上传")
    }

    func testRecentRequestsCarryTheirURLAndWhetherHTTPDetailsExist() throws {
        let json = #"{"id":9,"time_ms":1700000000000,"network":"https","target":"api.example.com:443","policy":"Proxy","rule":"FINAL","outbound":"HK","process":null,"src":null,"url":"https://api.example.com/v1","mitm":true,"http":true,"up":1,"down":2}"#
        let facts = RequestFacts(try JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
        XCTAssertEqual(facts.url, "https://api.example.com/v1")
        XCTAssertEqual(facts.httpID, 9)
        XCTAssertTrue(RequestMenu.copyEntries(for: facts).contains(.action("URL", enabled: true, .copy("https://api.example.com/v1"))))
        let older = #"{"id":3,"time_ms":1700000000000,"network":"tcp","target":"a.test:443","policy":"P","rule":"FINAL","outbound":"HK","process":null,"src":null}"#
        let plain = RequestFacts(try JSONDecoder().decode(Connection.self, from: Data(older.utf8)))
        XCTAssertNil(plain.url)
        XCTAssertNil(plain.httpID, "an older core without the field simply has no HTTP section")
    }
}
