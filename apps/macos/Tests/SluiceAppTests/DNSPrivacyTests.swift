import XCTest
@testable import SluiceApp

/// K2 on the activity page: the core's DNS account decoded and written by `DNSPrivacyReading`
/// only, in neutral words. Answers are injected; nothing reads this Mac's DNS.
final class DNSPrivacyTests: XCTestCase {
    private func decode(_ json: String) throws -> DNSPrivacy { try JSONDecoder().decode(DNSPrivacy.self, from: Data(json.utf8)) }

    private func privacy(_ verdict: String, _ facts: DNSPrivacy.Facts, causes: [DNSPrivacy.Cause] = []) -> DNSPrivacyReading {
        DNSPrivacyReading(privacy: DNSPrivacy(verdict: verdict, facts: facts, localCauses: causes))
    }

    func testDecodesTheCoresAnswer() throws {
        let answer = try decode("""
        {"verdict":"mixed","facts":{"scope":"resolver_lifetime","basis":"observed_paths","coverage":"kernel_dns_only","observed":true,
         "complete":false,"transport_observation_overflows":0,"local_queries":7,"remote_queries":3,"local_target_queries":5,
         "local_bootstrap_queries":2,"fake_ip_answers":40,"proxy_domain_handoffs":2,"system_resolver_calls":1,"causes_truncated":true,
         "omitted_cause_occurrences":4,"outside_core_dns":"unobserved","fake_ip_resolution":"deferred","remote_resolver_visibility":"domain_visible"},
         "local_causes":[{"kind":"rule","name":"DOMAIN-SUFFIX,cn,DIRECT","purpose":"target","queries":5},
                         {"kind":"config","name":"dns-bootstrap-server","purpose":"bootstrap","queries":2}]}
        """)
        XCTAssertEqual(answer.verdict, "mixed")
        XCTAssertEqual(answer.facts.localBootstrapQueries, 2)
        XCTAssertEqual(answer.facts.systemResolverCalls, 1)
        XCTAssertEqual(answer.localCauses.count, 2)
        let reading = DNSPrivacyReading(privacy: answer)
        XCTAssertEqual(reading.queries, "部分直连发出")
        XCTAssertEqual(reading.sentDirectly, "7 次，其中代理与 DNS 服务器名称 2 次")
        XCTAssertEqual(reading.systemResolver, "1 次，无法确认是否发出")
        XCTAssertEqual(reading.fakeAnswers, "应答 40 次")
        XCTAssertTrue(reading.causeHelp(redact: { $0 }).hasSuffix("另有 4 项未记录"), "truncated causes say so")
    }

    /// Nothing observed is “暂无查询”, never proof of no leak; only system calls is “无法确认”.
    func testEachStateHasItsWords() {
        XCTAssertEqual(privacy("proxied", .init(observed: false)).queries, "暂无查询")
        XCTAssertEqual(privacy("proxied", .init(observed: false, complete: false, systemResolverCalls: 3)).queries, "无法确认")
        XCTAssertEqual(privacy("proxied", .init(observed: true, remoteQueries: 4)).queries, "未直连发出")
        XCTAssertEqual(privacy("mixed", .init(observed: true, localQueries: 1, fakeIPAnswers: 2)).queries, "部分直连发出")
        XCTAssertEqual(privacy("local", .init(observed: true, localQueries: 5)).queries, "均直连发出")
        XCTAssertEqual(privacy("brand_new", .init(observed: true, localQueries: 5)).queries, "无法确认", "a newer verdict is not guessed")
        XCTAssertNil(privacy("proxied", .init(observed: true, remoteQueries: 4)).sentDirectly)
        XCTAssertEqual(privacy("local", .init(observed: true, localQueries: 5)).sentDirectly, "5 次")
        XCTAssertNil(privacy("local", .init(observed: true, localQueries: 5)).systemResolver, "only when the system resolver was used")
    }

    /// The first three causes, then how many more; the same name for the domain and for a
    /// server's name is one cause; an unknown kind is written by its name alone.
    func testCausesMergePurposeAndKeepUnknownKinds() {
        let causes: [DNSPrivacy.Cause] = [
            .init(kind: "upstream", name: "223.5.5.5:53", purpose: "target", queries: 3),
            .init(kind: "upstream", name: "223.5.5.5:53", purpose: "bootstrap", queries: 2),
            .init(kind: "rule", name: "GEOIP,CN,DIRECT", purpose: "target", queries: 4),
            .init(kind: "host", name: "*.lan", purpose: "target", queries: 1),
            .init(kind: "brand_new", name: "x", purpose: "target", queries: 1),
        ]
        let reading = privacy("local", .init(observed: true, localQueries: 9), causes: causes)
        let all = reading.causes(redact: { $0 })
        XCTAssertEqual(all.map(\.label), ["上游 223.5.5.5:53", "规则 GEOIP,CN,DIRECT", "主机映射 *.lan", "x"])
        XCTAssertEqual(all.first?.queries, 5, "purpose is not a cause of its own")
        XCTAssertEqual(reading.causeLine(redact: { $0 }), "上游 223.5.5.5:53、规则 GEOIP,CN,DIRECT、主机映射 *.lan 等 1 项")
        XCTAssertEqual(reading.causeHelp(redact: { $0 }).split(separator: "\n").first, "上游 223.5.5.5:53 · 5 次")
    }

    /// Cause names go through `PrivacyDisplay.redact`: an upstream's `host:port` is a server.
    func testCauseNamesAreMaskedWithTheServers() {
        let cause = DNSPrivacy.Cause(kind: "upstream", name: "dns.example.net:853", purpose: "target", queries: 1)
        let masked = DNSPrivacyReading.label(cause) { PrivacyDisplay.redact(text: $0, hidden: [.server], servers: KnownServers.Known()) }
        XCTAssertFalse(masked.contains("dns.example.net"), masked)
        XCTAssertTrue(masked.hasPrefix("上游 "))
    }

    /// The kinds the core names (`dns::privacy::Cause::new` across `src/`) are exactly the words'.
    func testTheKindWordsCoverTheCoresKinds() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("src")
        let pattern = try NSRegularExpression(pattern: #"Cause::new\(\s*"([a-z_]+)""#)
        var kinds: Set<String> = []
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "rs", !url.lastPathComponent.hasSuffix("_tests.rs"), !url.lastPathComponent.hasSuffix("tests.rs"),
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for m in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                kinds.insert(String(text[Range(m.range(at: 1), in: text)!]))
            }
        }
        XCTAssertEqual(kinds.count, 12, "the core names 12 kinds")
        XCTAssertEqual(kinds, Set(DNSPrivacyReading.kindWords.keys))
    }

    /// VM round 21: the core's own names for a purpose or an entry read as words, and every
    /// such name in `src/` has its words.
    func testTheCoresOwnNamesHaveWords() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("src")
        let pattern = try NSRegularExpression(pattern: #"Cause::new\(\s*"(purpose|entry)",\s*"([a-z_]+)""#)
        var found: [String: Set<String>] = [:]
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "rs", !url.lastPathComponent.hasSuffix("tests.rs"), let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for m in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                found[String(text[Range(m.range(at: 1), in: text)!]), default: []].insert(String(text[Range(m.range(at: 2), in: text)!]))
            }
        }
        XCTAssertEqual(found["purpose"], ["network_check", "proxy_endpoint"])
        for (kind, names) in found { XCTAssertEqual(Set(DNSPrivacyReading.nameWords[kind]?.keys.map { $0 } ?? []), names, kind) }
        XCTAssertEqual(DNSPrivacyReading.label(.init(kind: "purpose", name: "network_check", purpose: "target", queries: 1)) { $0 }, "联网检测")
    }

    /// English list items after the first start lower case; acronyms keep theirs.
    func testEnglishListItemsAfterTheFirstAreLowerCase() {
        XCTAssertEqual(DNSPrivacyReading.listed("Upstream 223.5.5.5:53", first: false, english: true), "upstream 223.5.5.5:53")
        XCTAssertEqual(DNSPrivacyReading.listed("Network check", first: true, english: true), "Network check")
        XCTAssertEqual(DNSPrivacyReading.listed("DNS Rules x", first: false, english: true), "DNS Rules x")
        XCTAssertEqual(DNSPrivacyReading.listed("上游 x", first: false, english: false), "上游 x")
    }

    @MainActor func testAnOldCoreIsAskedOnceAndShowsNothing() async {
        let core = Core()
        core.state = .running
        var asked = 0
        core.dnsPrivacyOverride = { asked += 1; return nil }
        await core.refreshDNSPrivacy()
        await core.refreshDNSPrivacy()
        XCTAssertEqual(asked, 1)
        XCTAssertNil(core.currentDNSPrivacy)
        core.dnsPrivacyUnsupported = nil
        core.dnsPrivacyOverride = { DNSPrivacy(verdict: "proxied", facts: .init(observed: false), localCauses: []) }
        await core.refreshDNSPrivacy()
        XCTAssertEqual(core.currentDNSPrivacy?.verdict, "proxied")
        core.state = .stopped
        XCTAssertNil(core.currentDNSPrivacy, "no rows while the core is stopped")
    }
}
