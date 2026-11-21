import XCTest
@testable import SluiceApp

final class ScriptTests: XCTestCase {
    func testProfileToggleKeepsQuotedArgumentsCommentsAndOtherSections() throws {
        let text = "[General]\nscripting=false\n[Script]\n# keep\nA = type=cron, script-path=a.js, argument=\"key=value,a=b\", cronexp=\"0 * * * *\", debug=true\nB = type=dns, script-path=b.js, enabled=false\n[Host]\ntest=script:B\n"
        let entries = ScriptProfile.entries(in: text)
        XCTAssertEqual(entries.map(\.name), ["A", "B"])
        XCTAssertTrue(entries[0].canRun); XCTAssertFalse(entries[1].enabled)
        XCTAssertEqual(entries[0].condition, "0 * * * *")
        XCTAssertFalse(ScriptProfile.enabled(in: text))
        let changed = try XCTUnwrap(ScriptProfile.setting("A", enabled: false, in: text))
        XCTAssertTrue(changed.contains("argument=\"key=value,a=b\""))
        XCTAssertTrue(changed.contains("# keep\n")); XCTAssertTrue(changed.contains("[Host]\ntest=script:B"))
        XCTAssertFalse(ScriptProfile.entries(in: changed)[0].enabled)
        let restored = try XCTUnwrap(ScriptProfile.setting("A", enabled: true, in: changed))
        XCTAssertTrue(ScriptProfile.entries(in: restored)[0].enabled)
        XCTAssertNil(ScriptProfile.setting("module-only", enabled: true, in: text))
        XCTAssertTrue(ScriptProfile.enabled(in: ""))
    }
    func testCatalogDecodesConditionsErrorsAndLastRun() throws {
        let data = Data(#"{"enabled":true,"scripts":[{"name":"定时","type":"cron","path":"job.js","enabled":true,"cronexp":"0 * * * *","hash":"abc","last":{"name":"定时","type":"cron","time_ms":1000,"ms":12,"outcome":"error","error":"timeout","notes":["message"]}},{"name":"DNS","type":"dns","path":"dns.js","enabled":false}]}"#.utf8)
        let catalog = try JSONDecoder().decode(ScriptCatalog.self, from: data)
        XCTAssertEqual(catalog.scripts[0].lastError, "timeout")
        XCTAssertEqual(catalog.scripts[0].lastDate, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(catalog.scripts[0].last?.notes, ["message"])
        XCTAssertTrue(catalog.scripts[0].canRun); XCTAssertFalse(catalog.scripts[1].canRun)
    }
    func testSSEAndBufferedNotificationsDeduplicateAndOnlyOpenWebLinks() throws {
        let payload = #"{"id":"id1","time_ms":1000,"script":"notify","title":"你好","subtitle":"副标题","body":"正文","options":{"url":"https://example.org","sound":false,"auto-dismiss":true}}"#
        var parser = SSEParser()
        var frame: SSEFrame?
        for byte in "event: notification\ndata: \(payload)\n\n".utf8 { if let value = try parser.append(byte) { frame = value } }
        let notification = try XCTUnwrap(ScriptNotification.decode(XCTUnwrap(frame)))
        XCTAssertEqual(notification.title, "你好"); XCTAssertEqual(notification.safeURL?.scheme, "https")
        var inbox = ScriptNotificationInbox()
        XCTAssertTrue(inbox.accept(notification)); XCTAssertFalse(inbox.accept(notification)); XCTAssertEqual(inbox.seen, ["id1"])
        XCTAssertNil(try ScriptNotification.decode(SSEFrame(event: "log", data: payload)))
        let unsafe = try JSONDecoder().decode(ScriptNotification.self, from: Data(payload.replacingOccurrences(of: "https://example.org", with: "file:///tmp/file").utf8))
        XCTAssertNil(unsafe.safeURL)
    }
    func testPaletteOnlyRunsEnabledCronWhileCoreIsRunning() throws {
        let scripts = ScriptProfile.entries(in: "[Script]\nA=type=cron,script-path=a.js,cronexp=\"0 * * * *\"\nB=type=cron,script-path=b.js,cronexp=\"0 * * * *\",enabled=false\nC=type=dns,script-path=c.js\n")
        var snapshot = CommandPaletteModel.Snapshot(); snapshot.scripts = scripts
        XCTAssertFalse(CommandPaletteModel.commands(snapshot).contains { if case .runScript = $0.action { true } else { false } })
        snapshot.running = true
        let commands = CommandPaletteModel.commands(snapshot).filter { if case .runScript = $0.action { true } else { false } }
        XCTAssertEqual(commands.map(\.action), [.runScript("A")])
        snapshot.scripting = false
        XCTAssertFalse(CommandPaletteModel.commands(snapshot).contains { if case .runScript = $0.action { true } else { false } })
    }
    func testHTTPExchangeDecodesScriptRecordsAndAcceptsOlderCores() throws {
        let old = #"{"method":"GET","url":"https://example.org","request_headers":[],"response_headers":[]}"#
        XCTAssertTrue(try JSONDecoder().decode(HTTPExchange.self, from: Data(old.utf8)).scripts.isEmpty)
        let new = String(old.dropLast()) + #", "scripts":[{"name":"rewrite","type":"http-response","time_ms":1000,"ms":3,"outcome":"done","notes":["ok"]}]}"#
        XCTAssertEqual(try JSONDecoder().decode(HTTPExchange.self, from: Data(new.utf8)).scripts.first?.notes, ["ok"])
    }
}
