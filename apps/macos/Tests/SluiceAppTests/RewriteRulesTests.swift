import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The rewrite page's list, its editor's prefilled entries and the core's test answer.
@MainActor final class RewriteRulesTests: XCTestCase {
    static let profile = """
    # mine
    [URL Rewrite]
    ^https://a\\.test/ https://b.test/ 302
    # a note
    enabled=false ^https://ads\\. _ reject
    ^https://c\\.test/(.*) https://d.test/$1 header
    [Header Rewrite]
    http-response ^https://a\\.test/ header-del Server
    [Map Local]
    ^https://a\\.test/x data-type=text, data="a, b", enabled=false
    [Rule]
    FINAL,DIRECT

    """
    static var exchange: HTTPExchange {
        var exchange = HTTPExchange(method: "GET", url: "https://api.test:8443/v1/items(1)?q=2", requestHeaders: [], status: 201,
                                    responseHeaders: [("Content-Type", "application/json; charset=\"utf-8\"")])
        exchange.responseBody = .init(size: 2, data: Data("{}".utf8))
        return exchange
    }
    static let sample = RewriteSample(url: "https://c.test/x", headerText: "Accept: */*\nCookie: a=1")
    static let result = try! JSONDecoder().decode(RewriteTestResult.self, from: Data(#"""
    {"asked":"https://c.test/x","read":false,"url":"https://d.test/x","answer":null,"response_body":null,
     "steps":[{"section":"URL Rewrite","entry":"^https://c\\.test/(.*) https://d.test/$1 header","used":true,"changed":true},
              {"section":"URL Rewrite","entry":"^https://c _ reject","used":false,"changed":null},
              {"section":"Script","entry":"sign","used":true,"changed":null},
              {"section":"Header Rewrite","entry":"http-request . header-del Cookie","used":true,"changed":true},
              {"section":"Header Rewrite","entry":"http-response . header-del Server","used":true,"changed":null}],
     "request":{"method":"GET","headers":[["accept","*/*"],["x-added","yes"]],"body":""}}
    """#.utf8))

    static func core() throws -> (Core, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), suite = "RewriteRules.\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("base.conf")
        try profile.write(to: config, atomically: true, encoding: .utf8)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(config.path, forKey: "configPath")
        defaults.set(false, forKey: "autoStart")
        return (Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false), {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        })
    }

    func testRowsAreGroupedInTheOrderARequestMeetsThem() {
        let rows = RewriteRules.rows(in: Self.profile)
        XCTAssertEqual(rows.map { $0.isHead ? "\($0.kind.rawValue) \($0.count)" : $0.enabled ? "on" : "off" },
                       ["URL Rewrite 3", "on", "off", "on", "Map Local 1", "off", "Header Rewrite 1", "on"])
        XCTAssertEqual(rows[2].entry?.pattern, "^https://ads\\.")
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
        let twice = RewriteRules.rows(in: "[URL Rewrite]\n. a 302\n. a 302\nnot readable\n")
        XCTAssertEqual(Set(twice.map(\.id)).count, 4)
        XCTAssertNil(twice[3].entry)
    }

    func testASearchCountsWhatItLeaves() {
        let rows = RewriteRules.rows(in: Self.profile)
        XCTAssertEqual(RewriteView.shown(rows, search: "").filter(\.isHead).map(\.count), [3, 1, 1])
        XCTAssertEqual(RewriteView.count(rows, of: rows), "5 条重写 · 2 条已停用")
        let found = RewriteView.shown(rows, search: "ads")
        XCTAssertEqual(found.map { $0.isHead ? "\($0.kind.rawValue) \($0.count)" : "row" }, ["URL Rewrite 1", "row"])
        XCTAssertEqual(RewriteView.count(found, of: rows), "显示 1 / 5 条重写 · 1 条已停用")
        XCTAssertEqual(RewriteView.count(RewriteView.shown(rows, search: "nowhere"), of: rows), "显示 0 / 5 条重写")
    }

    private func scrolls(in view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrolls(in: $0) } }

    private struct Group: View {
        @State var open = false
        var body: some View {
            VStack(alignment: .leading) { DisclosureGroup("请求头与正文", isExpanded: $open) { Color.red.frame(height: 120) }.disclosureGroupStyle(.words); Spacer(minLength: 0) }
        }
    }
    func testAGroupOpensByItsWords() throws {
        let window = FrontWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.front = true
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Group())
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let closed = host.fittingSize.height
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 60, y: host.bounds.height - 8), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertGreaterThan(host.fittingSize.height, closed + 100)
    }

    /// With the request's fields open the answer was under the edge, and the button seemed dead.
    func testTheTestsAnswerComesIntoView() throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        for (more, moves) in [(true, true), (false, false)] {
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 680, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RewriteTestSheet(sample: Self.sample, result: (Self.sample, Self.result), more: more).environment(core))
            window.contentView = host
            window.orderBack(nil)
            defer { window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            let scroll = try XCTUnwrap(scrolls(in: host).max { $0.frame.height < $1.frame.height })
            // Three fields of text stand before it.
            if moves { XCTAssertGreaterThan(scroll.contentView.bounds.minY, 150) } else { XCTAssertLessThan(scroll.contentView.bounds.minY, 10, "nothing is moved that is in view") }
        }
    }

    func testASwitchTouchesOnlyItsLineAndGoesBackToTheSameWords() throws {
        for row in RewriteRules.rows(in: Self.profile) where !row.isHead {
            let other = RewriteRules.setting([row], on: !row.enabled, in: Self.profile)
            let changed = zip(Self.profile.components(separatedBy: "\n"), other.components(separatedBy: "\n")).filter { $0 != $1 }
            XCTAssertEqual(changed.count, 1)
            let now = try XCTUnwrap(RewriteRules.rows(in: other).first { $0.id == row.id }, "a switched row stays itself")
            XCTAssertEqual(now.enabled, !row.enabled)
            if row.enabled { XCTAssertEqual(RewriteRules.setting([now], on: true, in: other), Self.profile) }
        }
        XCTAssertEqual(RewriteRules.switched(". data=\"a,b\", status-code=204", kind: .local, on: false), ". data=\"a,b\", status-code=204, enabled=false")
        XCTAssertEqual(RewriteRules.switched(". data=\"a,b\", status-code=204, enabled=false", kind: .local, on: true), ". data=\"a,b\", status-code=204")
        // A header's value may end in the same words; it is not a switch.
        XCTAssertEqual(RewriteEntry(kind: .header, line: "^a header-add Cookie a=1; enabled=false")?.enabled, true)
        // The editor keeps the switch.
        var entry = try XCTUnwrap(RewriteEntry(kind: .url, line: "enabled=false ^a b 302"))
        entry.replacement = "c"
        XCTAssertEqual(RewriteEntry(kind: .url, line: entry.line), entry)
    }

    func testRowsMoveWithinTheirKindOnly() throws {
        let rows = RewriteRules.rows(in: Self.profile), text = Self.profile
        func order(_ text: String?) -> [String]? { text.map { RewriteRules.rows(in: $0).filter { $0.kind == .url }.dropFirst().map { $0.entry!.action } } }
        XCTAssertEqual(order(RewriteRules.moved([rows[3].id], to: 1, rows: rows, in: text)), ["header", "302", "reject"])
        XCTAssertEqual(order(RewriteRules.moved([rows[1].id], to: 4, rows: rows, in: text)), ["reject", "header", "302"])
        XCTAssertEqual(order(RewriteRules.stepped(rows[1].id, by: 1, rows: rows, in: text)), ["reject", "302", "header"])
        XCTAssertEqual(order(RewriteRules.stepped(rows[3].id, by: -1, rows: rows, in: text)), ["302", "header", "reject"])
        for (ids, gap) in [([rows[1].id], 0), ([rows[1].id], 1), ([rows[1].id], 2), ([rows[1].id], 6), ([rows[0].id], 3), ([rows[1].id, rows[7].id], 3)] as [([String], Int)] {
            XCTAssertNil(RewriteRules.moved(Set(ids), to: gap, rows: rows, in: text), "\(ids) to \(gap)")
        }
        XCTAssertNil(RewriteRules.stepped(rows[1].id, by: -1, rows: rows, in: text))
        XCTAssertNil(RewriteRules.stepped(rows[7].id, by: 1, rows: rows, in: text))
        XCTAssertFalse(RewriteRules.removing([rows[2]], in: text).contains("ads"))
    }

    func testARequestBecomesALocalAnswer() throws {
        let edit = RewriteEdit.mapLocal(Self.exchange, snapshot: "", path: "/p/base.conf")
        XCTAssertNil(edit.problem); XCTAssertNil(edit.notice)
        XCTAssertEqual(edit.entry.pattern, #"^https://api\.test:8443/v1/items\(1\)(\?.*)?$"#)
        let regex = try NSRegularExpression(pattern: edit.entry.pattern)
        for (url, hit) in [(Self.exchange.url, true), ("https://api.test:8443/v1/items(1)", true), ("https://api.test:8443/v1/items(1)/2", false)] {
            XCTAssertEqual(regex.firstMatch(in: url, range: NSRange(location: 0, length: (url as NSString).length)) != nil, hit, url)
        }
        XCTAssertEqual([edit.entry.status, edit.entry.headers, edit.entry.dataType], ["201", "Content-Type:application/json; charset=utf-8", "file"])
        XCTAssertEqual(edit.recorded?.name, "api.test-8443-items-1.json")

        // A body that was not kept whole is never passed off as the response.
        var cut = Self.exchange; cut.responseBody = .init(size: 9, truncated: true, data: Data("{}".utf8))
        var packed = Self.exchange; packed.responseBody = .init(size: 2, encoding: "compress", data: Data("{}".utf8))
        var none = Self.exchange; none.responseBody = nil
        for exchange in [cut, packed, none] {
            let edit = RewriteEdit.mapLocal(exchange, snapshot: "", path: "")
            XCTAssertNil(edit.recorded); XCTAssertNotNil(edit.notice)
        }
    }

    func testARequestBecomesARemoteAddressOnceItIsAnotherOne() {
        var edit = RewriteEdit.mapRemote(Self.exchange, snapshot: "", path: "")
        XCTAssertEqual([edit.entry.action, edit.entry.replacement], ["header", "https://api.test:8443/v1/items(1)$1"])
        XCTAssertNotNil(edit.problem, "the same address is no mapping")
        edit.rescope(.host)
        XCTAssertEqual([edit.entry.pattern, edit.entry.replacement], [#"^https://api\.test:8443/(.*)"#, "https://api.test:8443/$1"])
        XCTAssertNotNil(edit.problem)
        edit.entry.replacement = "http://localhost:3000/$1"
        XCTAssertNil(edit.problem)
        XCTAssertEqual(RewriteAddress("https://a.test")?.path, "/")
        XCTAssertEqual(RewriteAddress("https://a.test/$x")?.replacement(.path), "https://a.test/$$x$1")
        XCTAssertNil(RewriteAddress("a.test/x"))
    }

    func testAFileOfTheSameNameIsNeverReplaced() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("base.conf").path
        let files = try ["one", "two", "three"].map { try RewriteFiles.write(Data($0.utf8), name: "a.json", profile: profile) }
        XCTAssertEqual(files.map(\.lastPathComponent), ["a.json", "a 2.json", "a 3.json"])
        XCTAssertEqual(try files.map { try String(contentsOf: $0, encoding: .utf8) }, ["one", "two", "three"])
        XCTAssertEqual(files[0].deletingLastPathComponent(), root.appendingPathComponent("Map Local"))
    }

    func testAnEditOfAnotherProfileWritesNothing() async throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        let folder = URL(fileURLWithPath: core.configPath).deletingLastPathComponent().appendingPathComponent(RewriteFiles.folder)
        let failure = await core.saveRewrite(.mapLocal(Self.exchange, snapshot: "older", path: core.configPath))
        XCTAssertNotNil(failure)
        XCTAssertEqual(core.readConfig(), Self.profile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testTheCoresAnswerIsWorded() throws {
        let result = Self.result
        XCTAssertEqual(result.steps.map(\.state), [L("已生效"), L("未使用，前面的规则已生效"), L("测试中不运行"), L("已生效"), L("收到响应后处理")])
        XCTAssertEqual(result.steps[0].title, RewriteEntry.Kind.url.title)
        XCTAssertEqual(result.outcome, String(format: L("改为发往 %@"), "https://d.test/x"))
        XCTAssertEqual(Set(result.headerChanges(from: Self.sample.headers)), ["− cookie: a=1", "+ x-added: yes"])
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RewriteSample(url: " a.test/x ", headerText: "A: b:c\nbad"))) as? [String: Any]
        XCTAssertEqual(sent?["url"] as? String, "https://a.test/x")
        XCTAssertEqual(sent?["headers"] as? [[String]], [["A", "b:c"]])
        XCTAssertNil(sent?["response_body"])
    }

    func testAnAnswerGivenHereIsReadFromTheRecord() throws {
        let json = #"{"method":"GET","url":"http://a/","request_headers":[],"status":200,"response_headers":[],"duration_ms":null,"error":null,"rewrites":[{"section":"Map Local","entry":". data=x"}]}"#
        XCTAssertEqual(try JSONDecoder().decode(HTTPExchange.self, from: Data(json.utf8)).rewrites, [.init(section: "Map Local", entry: ". data=x")])
        XCTAssertEqual(Outbound.title(Outbound.localAnswer), L("本地应答"))
        XCTAssertTrue(Outbound.isBuiltIn(Outbound.localAnswer))
    }

    /// The lines of `surge_lines` and `comma_lines_keep_their_meaning` in `src/map_local.rs`, read the same here.
    func testBothSpellingsOfALocalMapAreReadAndWrittenBack() throws {
        for (line, type, data, status) in [
            (#"^x data-type=text data="{}" status-code=500"#, "text", "{}", "500"),
            (#"^x data-type=file data="data/map-local.json" header="a:b|foo:bar""#, "file", "data/map-local.json", "200"),
            (#"^x data="dGVzdA==" data-type=base64"#, "base64", "dGVzdA==", "200"),
            (#"^x data="map.bin" header="Content-Type:text/css""#, "file", "map.bin", "200"),
            (#"^x data-type=text data="{"code": 0, "data": []}" status-code=200"#, "text", #"{"code": 0, "data": []}"#, "200"),
            (#"^x data-type=text data="{\"a\": \"b, c\"}""#, "text", #"{"a": "b, c"}"#, "200"),
            ("^x data-type=tiny-gif status-code=200", "tiny-gif", "", "200"),
            ("^x data-type=tiny-gif", "tiny-gif", "", "200"),
            ("^x data=hello world, status-code=201", "text", "hello world", "201"),
            (#"^x data="map.json""#, "text", "map.json", "200"),
        ] {
            var entry = try XCTUnwrap(RewriteEntry(kind: .local, line: line), line)
            XCTAssertEqual([entry.dataType, entry.data, entry.status], [type, data, status], line)
            XCTAssertNil(entry.problem, line)
            // Editing one field leaves the rest, and the spelling.
            entry.status = "418"
            let again = try XCTUnwrap(RewriteEntry(kind: .local, line: entry.line), entry.line)
            XCTAssertEqual([again.dataType, again.data, again.status, again.headers], [type, data, "418", entry.headers], entry.line)
            XCTAssertEqual(entry.line.contains(", status-code"), !entry.spaced, entry.line)
            for on in [false, true] {
                let switched = RewriteRules.switched(line, kind: .local, on: on)
                let read = try XCTUnwrap(RewriteEntry(kind: .local, line: switched), switched)
                XCTAssertEqual([read.dataType, read.data], [type, data], switched)
                XCTAssertEqual(read.enabled, on, switched)
            }
        }
        XCTAssertEqual(RewriteRules.switched(#"^x data="a" enabled=false"#, kind: .local, on: true), #"^x data="a" enabled=true"#, "one option alone would change its meaning")
        for line in [#"^x data-type=text data="a" other=1"#, #"^x data-type=text data="a"#, "^x data-type=text status-code=200"] {
            XCTAssertNil(RewriteEntry(kind: .local, line: line), line)
        }
        // Quotes can be typed into a new entry; what cannot be read back is refused.
        var typed = RewriteEntry(kind: .local); typed.pattern = "^x"
        for (data, saves) in [(#"{"a":"\"b\""}"#, true), (#"say \"hi\""#, true), (#"a" status-code=9"#, false), ("a\nb", false)] {
            typed.data = data
            XCTAssertEqual(typed.problem == nil, saves, data)
            if saves { XCTAssertEqual(RewriteEntry(kind: .local, line: typed.line)?.data, data) }
        }
    }

    func testSurgesOtherRewritesAreReadAndWrittenBack() throws {
        XCTAssertEqual(RewriteEntry(kind: .url, line: #"^http://a\.cn http://a.com"#)?.action, "header")
        XCTAssertNil(RewriteEntry(kind: .url, line: "^http://a reject"))
        let regex = try XCTUnwrap(RewriteEntry(kind: .header, line: #"^http://e header-replace-regex User-Agent "Safari/(\d+) x" Chrome $1"#))
        XCTAssertEqual([regex.headerName, regex.headerPattern, regex.headerValue], ["User-Agent", #"Safari/(\d+) x"#, "Chrome $1"])
        XCTAssertNil(regex.problem)
        XCTAssertEqual(RewriteEntry(kind: .header, line: regex.line), regex)
        let manual = #"http-response-jq ^http://httpbingo.org/anything '.headers |= with_entries(select(.key | test("^X-") | not))'"#
        for line in [manual, "enabled=false " + manual, #"http-request-jq ^a ".a = \"it's\"""#, "http-request-jq ^a del(.ads) | .n = 1"] {
            let entry = try XCTUnwrap(RewriteEntry(kind: .body, line: line), line)
            XCTAssertEqual(entry.action, "jq")
            XCTAssertNil(entry.problem)
            XCTAssertEqual(RewriteEntry(kind: .body, line: entry.line)?.filter, entry.filter)
            XCTAssertEqual(entry.enabled, !line.hasPrefix("enabled"))
        }
        XCTAssertEqual(RewriteEntry(kind: .body, line: manual)?.filter, #".headers |= with_entries(select(.key | test("^X-") | not))"#)
        XCTAssertEqual(RewriteEntry(kind: .body, line: "http-response ^a b c")?.action, "regex")
    }

    func testAnUnsavedEntryIsTriedInItsPlace() throws {
        let row = try XCTUnwrap(RewriteRules.rows(in: Self.profile).first { $0.raw.contains("ads") })
        var edit = RewriteEdit(line: row.line, entry: try XCTUnwrap(row.entry), snapshot: Self.profile, path: "")
        edit.entry.action = "reject-dict"
        XCTAssertEqual(edit.draft.replaces, row.raw)
        XCTAssertFalse(edit.draft.entry.contains("enabled="), "an entry that is off is tried as though it were on")
        // A recorded body has no file yet: it goes along.
        let local = RewriteEdit.mapLocal(Self.exchange, snapshot: "", path: "")
        XCTAssertEqual(RewriteEntry(kind: .local, line: local.draft.entry)?.data, Data("{}".utf8).base64EncodedString())
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(local.sample.trying(local.draft))) as? [String: Any]
        XCTAssertEqual(sent?["url"] as? String, Self.exchange.url)
        XCTAssertEqual((sent?["draft"] as? [String: Any])?["section"] as? String, "Map Local")
        XCTAssertEqual(sent?["response_body"] as? String, "{}")
    }

    func testAnUntouchedRemoteMapIsNotAnError() {
        var edit = RewriteEdit.mapRemote(Self.exchange, snapshot: "", path: "")
        XCTAssertTrue(edit.awaitsAddress)
        edit.rescope(.host)
        XCTAssertTrue(edit.awaitsAddress)
        edit.entry.replacement = "http://localhost/$1"
        XCTAssertFalse(edit.awaitsAddress)
    }

    func testAnAnsweredRequestNamesItsRewriteNotARule() {
        for kind in [RewriteEntry.Kind.local, .url] {
            let reading = RuleReading(rule: kind.rawValue, position: nil)
            XCTAssertEqual(reading.title, kind.title)
            XCTAssertNil(reading.tag)
            XCTAssertEqual(reading.origin, .answered)
            XCTAssertFalse(reading.inProfileList)
        }
    }

    func testTheSheetsOpenWithTheKeyboardInTheAddress() throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        let remote = RewriteEdit.mapRemote(Self.exchange, snapshot: core.readConfig(), path: core.configPath)
        let local = RewriteEdit(entry: RewriteEntry(kind: .local), snapshot: core.readConfig(), path: core.configPath)
        for (view, text) in [(AnyView(RewriteTestSheet(sample: RewriteSample(url: "https://typed.test/"))), "https://typed.test/"),
                             (AnyView(RewriteEditorSheet(edit: remote)), remote.entry.replacement), (AnyView(RewriteEditorSheet(edit: local)), "")] {
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 680, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: view.environment(core))
            window.contentView = host
            window.orderBack(nil)
            defer { window.contentView = nil; window.orderOut(nil) }
            for _ in 0..<10 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.04)) }
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "\(String(describing: window.firstResponder))")
            XCTAssertEqual(editor.string, text)
        }
    }
}
