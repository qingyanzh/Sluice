import XCTest
@testable import SluiceApp

final class DNSPageConfigTests: XCTestCase {
    func testGeneralOnlyChangesEditedKeysAndRemovesAllOverridingDuplicates() {
        let text = "# profile\r\n[General]\r\ndns-server = 1.1.1.1\r\nunknown = keep\r\n[General]\r\n  dns-server = 8.8.8.8\r\ndns-ipv6 = 0\r\n[Host]\r\nexample.com = 192.0.2.1"
        var settings = DNSGeneralSettings(text)
        XCTAssertEqual(settings["dns-server"], "8.8.8.8")
        XCTAssertEqual(settings.applied(to: text), text)
        settings["dns-server"] = "system, 9.9.9.9"
        let updated = settings.applied(to: text)
        XCTAssertEqual(updated, "# profile\r\n[General]\r\nunknown = keep\r\n[General]\r\n  dns-server = system, 9.9.9.9\r\ndns-ipv6 = 0\r\n[Host]\r\nexample.com = 192.0.2.1")
        XCTAssertEqual(DNSGeneralSettings(updated)["dns-server"], "system, 9.9.9.9")
        settings["dns-server"] = ""
        XCTAssertFalse(settings.applied(to: text).contains("dns-server ="))
    }

    func testAllSevenSupportedGeneralKeysRoundTripWithoutExposingOtherSettings() {
        let original = "[General]\nipv6 = false\nhttp-listen = 127.0.0.1:6252\n"
        var settings = DNSGeneralSettings(original)
        let values = ["1.1.1.1, system", "https://dns.example/query, tls://dns.example", "9.9.9.9", "true", "true", "true", "198.18.0.0/15"]
        for (key, value) in zip(DNSGeneralSettings.keys, values) { settings[key] = value }
        let result = settings.applied(to: original)
        XCTAssertEqual(DNSGeneralSettings(result), settings)
        XCTAssertTrue(result.hasPrefix(original))
        XCTAssertEqual(DNSGeneralSettings.keys.count, 7)
        settings["dns-server"] = "1.1.1.1\n[Rule]"
        XCTAssertNotNil(settings.problem)
    }

    func testPhysicalLineEditsPreserveUnknownLinesCommentsAndMixedEndings() throws {
        let original = "[Host]\r\n# preserve\n example.com = 192.0.2.1\r\nfuture syntax\r\n[Host]\r\nother.test = script:lookup\r\n[DNS Rule]\r\n{\"future\":true}"
        let doc = ProfilePageConfig(text: original)
        let hosts = doc.entries(in: "Host")
        XCTAssertEqual(hosts.map(\.id), [2, 3, 5])
        let changed = doc.setting("example.com = 192.0.2.2", at: hosts[0].id, in: "Host")
        XCTAssertEqual(changed, original.replacingOccurrences(of: "192.0.2.1", with: "192.0.2.2"))
        XCTAssertEqual(doc.setting(nil, at: hosts[2].id, in: "Host"), original.replacingOccurrences(of: "other.test = script:lookup\r\n", with: ""))
        XCTAssertEqual(doc.setting("bad", at: 7, in: "Host"), original, "An ID from another section must not be edited")
        let appended = doc.setting("new.test = 192.0.2.3", at: nil, in: "Host")
        XCTAssertEqual(appended, original.replacingOccurrences(of: "[DNS Rule]", with: "new.test = 192.0.2.3\r\n[DNS Rule]"))
    }

    func testInsertIntoEmptyMissingAndUnterminatedSections() {
        XCTAssertEqual(ProfilePageConfig(text: "").setting("x = 1.1.1.1", at: nil, in: "Host"), "[Host]\nx = 1.1.1.1\n")
        XCTAssertEqual(ProfilePageConfig(text: "[General]\r\nipv6 = true").setting("x = 1.1.1.1", at: nil, in: "Host"), "[General]\r\nipv6 = true\r\n[Host]\r\nx = 1.1.1.1\r\n")
        XCTAssertEqual(ProfilePageConfig(text: "[Host]\r# comment\r\r[Rule]\rFINAL,DIRECT").setting("x = 1.1.1.1", at: nil, in: "Host"), "[Host]\r# comment\rx = 1.1.1.1\r\r[Rule]\rFINAL,DIRECT")
    }

    func testHostsSupportStaticAddressesPerDomainServersAndScripts() throws {
        for line in ["example.com = 192.0.2.1, 2001:db8::1", "*.test = server:https://dns.example/query", "example.net = script:lookup"] {
            let entry = try XCTUnwrap(DNSHostEntry(line: line))
            XCTAssertNil(entry.problem)
            XCTAssertEqual(entry.line, line)
        }
        XCTAssertNil(DNSHostEntry(line: "future syntax"))
        var entry = DNSHostEntry()
        entry.domain = "#ignored"; entry.address = "1.1.1.1"
        XCTAssertNotNil(entry.problem)
        entry.domain = "safe.test"; entry.address = "1.1.1.1\n[Rule]"
        XCTAssertNotNil(entry.problem)
    }

    func testDNSRulesPresentStructuredFieldsAndEmitKernelJSON() throws {
        let raw = #"{"match":"AND,((DOMAIN-SUFFIX,example.com),(NOT,((DOMAIN,skip.example.com))))","servers":["https://dns.example/query?x=1&y=2","tls://8.8.8.8"],"outbound":"代理 1"}"#
        let rule = try XCTUnwrap(DNSRuleEntry(line: raw))
        XCTAssertEqual(rule.kind, "AND")
        XCTAssertEqual(rule.serverList, ["https://dns.example/query?x=1&y=2", "tls://8.8.8.8"])
        XCTAssertEqual(rule.outbound, "代理 1")
        XCTAssertNil(rule.problem)
        XCTAssertEqual(DNSRuleEntry(line: rule.line), rule)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rule.line.utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["match", "servers", "outbound"])
    }

    func testDNSRuleDefaultsUnknownFieldsAndProxyRestrictions() throws {
        var rule = try XCTUnwrap(DNSRuleEntry(line: #"{"match":"FINAL","servers":["1.1.1.1"],"outbound":null}"#))
        XCTAssertFalse(rule.line.contains("outbound"))
        XCTAssertNil(rule.problem)
        rule.outbound = "代理"
        XCTAssertNotNil(rule.problem)
        rule.outbound = "DIRECT"
        XCTAssertNil(rule.problem)
        for raw in [#"{"match":"FINAL","servers":["1.1.1.1"],"future":true}"#, #"{"match":"IP-CIDR,1.1.1.1/32","servers":["1.1.1.1"]}"#, #"{"match":"FINAL","servers":"1.1.1.1"}"#, #"{"match":"FINAL","servers":["https://dns.test/a,b"]}"#] {
            XCTAssertNil(DNSRuleEntry(line: raw), "Keep unrepresentable entries verbatim")
        }
    }
}
