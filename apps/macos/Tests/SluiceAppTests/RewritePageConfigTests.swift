import XCTest
@testable import SluiceApp

final class RewritePageConfigTests: XCTestCase {
    func testTokenizerFollowsKernelQuoteAndBackslashRules() {
        XCTAssertEqual(RewriteTokens.parse(#"a "b c" "d\"e" f"#), ["a", "b c", "d\"e", "f"])
        XCTAssertNil(RewriteTokens.parse("\"unterminated"))
        for value in ["", "a b", #"\w+"#, #"a\"b"#, "中文", "trailing\\"] {
            XCTAssertTrue(RewriteTokens.representable(value))
            XCTAssertEqual(RewriteTokens.parse(RewriteTokens.render(value)), [value])
        }
        XCTAssertFalse(RewriteTokens.representable("has spaces \\"))
    }

    func testURLActionsAndCaptureGroupsRoundTrip() throws {
        for action in ["302", "307", "reject", "header"] {
            let raw = #"^https?://old\.example/(.*) https://new.example/$1 "# + action
            let entry = try XCTUnwrap(RewriteEntry(kind: .url, line: raw))
            XCTAssertEqual(entry.action, action)
            XCTAssertEqual(entry.replacement, "https://new.example/$1")
            XCTAssertNil(entry.problem)
            XCTAssertEqual(RewriteEntry(kind: .url, line: entry.line)?.line, entry.line)
        }
        XCTAssertNil(RewriteEntry(kind: .url, line: ".* x 301"))
        var entry = RewriteEntry(kind: .url); entry.pattern = ".*"; entry.action = "reject"
        XCTAssertEqual(RewriteTokens.parse(entry.line), [".*", "_", "reject"])
    }

    func testHeaderDirectionsAndUnquotedMultiwordValues() throws {
        let raw = #"http-response ^https://example\.com/ header-replace User-Agent Sluice Test"#
        let entry = try XCTUnwrap(RewriteEntry(kind: .header, line: raw))
        XCTAssertTrue(entry.response)
        XCTAssertEqual(entry.headerValue, "Sluice Test")
        XCTAssertNil(entry.problem)
        XCTAssertEqual(RewriteEntry(kind: .header, line: entry.line)?.headerValue, "Sluice Test")
        let deletion = try XCTUnwrap(RewriteEntry(kind: .header, line: ".* header-del Cookie"))
        XCTAssertFalse(deletion.response)
        XCTAssertEqual(RewriteTokens.parse(deletion.line), ["http-request", ".*", "header-del", "Cookie"])
        var invalid = entry; invalid.headerName = "Bad:Name"
        XCTAssertNotNil(invalid.problem)
        invalid = entry; invalid.headerValue = "safe\r\nInjected: yes"
        XCTAssertNotNil(invalid.problem)
    }

    func testBodyPreservesAllOrderedPairsIncludingEmptyReplacements() throws {
        let entry = try XCTUnwrap(RewriteEntry(kind: .body, line: #"http-response ^https://example\.com/ "Example (\w+)" "Sluice $1" foo """#))
        XCTAssertTrue(entry.response)
        XCTAssertEqual(entry.pairs.map(\.pattern), [#"Example (\w+)"#, "foo"])
        XCTAssertEqual(entry.pairs.map(\.replacement), ["Sluice $1", ""])
        XCTAssertNil(entry.problem)
        let result = try XCTUnwrap(RewriteEntry(kind: .body, line: entry.line))
        XCTAssertEqual(result.pairs.map(\.pattern), entry.pairs.map(\.pattern))
        XCTAssertEqual(result.pairs.map(\.replacement), entry.pairs.map(\.replacement))
        XCTAssertNil(RewriteEntry(kind: .body, line: ".* only-pattern"))
    }

    func testMapLocalQuotesCommasAndAllSupportedDataTypes() throws {
        for (type, data) in [("text", "hello, world"), ("file", "responses/my file,one.txt"), ("base64", "aGVsbG8=")] {
            let raw = ".* data-type=\(type), data=\"\(data)\", status-code=201, header=\"Content-Type:text/plain|X-Test:yes\""
            let entry = try XCTUnwrap(RewriteEntry(kind: .local, line: raw))
            XCTAssertEqual(entry.data, data)
            XCTAssertEqual(entry.status, "201")
            XCTAssertEqual(entry.headers, "Content-Type:text/plain|X-Test:yes")
            XCTAssertNil(entry.problem)
            XCTAssertEqual(RewriteEntry(kind: .local, line: entry.line), entry)
        }
        let defaults = try XCTUnwrap(RewriteEntry(kind: .local, line: ".* data=hi"))
        XCTAssertEqual(defaults.dataType, "text"); XCTAssertEqual(defaults.status, "200")
        for raw in [".* data=hi, future=true", ".* data=one,data=two", ".* data=\"unterminated"] { XCTAssertNil(RewriteEntry(kind: .local, line: raw)) }
        // A quote is written in Surge's spelling, which can hold one.
        var quoted = defaults; quoted.data = "a\"b"
        XCTAssertNil(quoted.problem)
        XCTAssertEqual(RewriteEntry(kind: .local, line: quoted.line)?.data, "a\"b")
        var invalid = defaults; invalid.status = "100"
        XCTAssertNotNil(invalid.problem)
    }

    func testMITMPagePreservesCustomCAUnknownKeysAndCRLF() {
        let original = "[MITM]\r\nca-cert = /custom/ca.crt\r\nca-key = /custom/ca.key\r\nfuture-option = keep\r\nhostname = old.test\r\n[MITM]\r\n  hostname = final.test\r\nhttp-capture = true\r\n[Rule]\r\nFINAL,DIRECT"
        var settings = RewriteMitmConfig.settings(in: original)
        XCTAssertTrue(settings.customCA)
        XCTAssertEqual(settings.hostnames, ["final.test"])
        XCTAssertEqual(RewriteMitmConfig.applying(settings, to: original), original)
        settings.hostnames = ["*.example.com", "-skip.example.com:8443"]
        settings.enabled = false
        let result = RewriteMitmConfig.applying(settings, to: original)
        XCTAssertTrue(result.contains("ca-cert = /custom/ca.crt\r\nca-key = /custom/ca.key\r\nfuture-option = keep\r\n"))
        XCTAssertFalse(result.contains("old.test"))
        XCTAssertTrue(result.contains("  hostname = *.example.com, -skip.example.com:8443\r\n"))
        XCTAssertTrue(result.hasSuffix("http-capture = true\r\nenable = false\r\n[Rule]\r\nFINAL,DIRECT"))
        XCTAssertEqual(RewriteMitmConfig.settings(in: result), settings)
        settings.hostnames = []
        XCTAssertFalse(RewriteMitmConfig.applying(settings, to: original).contains("hostname ="))
    }

    func testEditsLeaveUnknownRewritesAndOtherSectionsUntouched() throws {
        let original = "# intro\r\n[URL Rewrite]\r\n.* x 302\r\nfuture syntax untouched\r\n[Body Rewrite]\r\n.* a b c d\r\n[Map Local]\r\n.* data=hi,future=true\r\n[MITM]\r\nca-p12 = private-value"
        let doc = ProfilePageConfig(text: original)
        let entry = try XCTUnwrap(doc.entries(in: "URL Rewrite").first)
        var rewrite = try XCTUnwrap(RewriteEntry(kind: .url, line: entry.value))
        rewrite.action = "307"
        let result = doc.setting(rewrite.line, at: entry.id, in: "URL Rewrite")
        XCTAssertEqual(result, original.replacingOccurrences(of: ".* x 302", with: rewrite.line))
        XCTAssertTrue(result.contains("future syntax untouched\r\n"))
        XCTAssertTrue(result.hasSuffix("ca-p12 = private-value"))
        XCTAssertNil(RewriteEntry(kind: .local, line: ".* data=hi,future=true"))
    }
}
