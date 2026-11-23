import AppKit
import SwiftUI
import SluiceMenuKit
import XCTest
@testable import SluiceApp

@MainActor
final class AppBatchRegressionTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testManagedDefaultSkipsOnlyTheCatalogFinalID() throws {
        let text = "[Subscription]\nSluice 模板 = policy-path=\"sluice:template/smart-cn\", template=true, import-groups=true, import-rules=true\n[Proxy Group]\nOld = select, DIRECT\nNew = select, REJECT\n[Rule]\nSUBSCRIPTION-RULES,Sluice 模板,skip=existing\nFINAL,Old\n"
        let rows = [RuleRow(id: 1, type: "DOMAIN", value: "example.com", policy: "Old", options: "", source: "Sluice 模板", sourceID: "domain-id"),
                    RuleRow(id: 2, type: "FINAL", value: "", policy: "Old", options: "", source: "Sluice 模板", sourceID: "final-id")]
        let changed = try PolicyChanges.overridingManagedFinal(in: PolicyChanges.setDefault("New", in: text), rules: rows)
        XCTAssertEqual(ManagedRules.skipped(source: "Sluice 模板", in: changed), ["existing", "final-id"])
        XCTAssertEqual(StructuredConfig(changed).rules.last?.value.policy, "New")
        XCTAssertTrue(changed.contains("template=true"))
        var missingID = rows[1]; missingID.sourceID = nil
        XCTAssertThrowsError(try PolicyChanges.overridingManagedFinal(in: text, rules: [missingID]))
    }

    func testLogicalOptionsSurviveAPolicyEdit() throws {
        let value = "((IP-CIDR,10.0.0.0/8,no-resolve))"
        let conditions = try XCTUnwrap(RuleKind.conditions(value))
        XCTAssertEqual(conditions.first?.value, "10.0.0.0/8")
        XCTAssertEqual(conditions.first?.options, ["no-resolve"])
        XCTAssertNil(RuleKind.kind("AND")?.problem(with: value))
        var rule = try XCTUnwrap(StructuredConfig.Rule(line: "AND,\(value),DIRECT"))
        rule.policy = "REJECT"
        rule.value = RuleKind.serialise(conditions)
        XCTAssertEqual(rule.serialised, "AND,\(value),REJECT")
        XCTAssertNotNil(RuleKind.kind("AND")?.problem(with: "((DOMAIN,a.example,no-resolve))"))
    }

    func testModuleRulesAreLoadedForACustomProfile() async throws {
        let root = try temporaryDirectory()
        try "[Rule]\nDOMAIN,ads.example,REJECT\n".write(to: root.appendingPathComponent("ads.sgmodule"), atomically: true, encoding: .utf8)
        let text = "[General]\napi-listen=127.0.0.1:0\n[Module]\nAds = ads.sgmodule\n[Rule]\nFINAL,DIRECT\n"
        let file = root.appendingPathComponent("Default.conf")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let suite = "AppBatch.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        guard let binary = core.coreBinary, FileManager.default.isExecutableFile(atPath: binary.path) else { throw XCTSkip("Build the core first") }
        let rows = try await core.browserRules(path: file.path, text: text)
        XCTAssertEqual(rows.map(\.type), ["DOMAIN", "FINAL"])
        XCTAssertEqual(RuleMatcher.match("ads.example", in: rows)?.policy, "REJECT")
    }

    func testRequestPathsAndAppRulesSurviveExecutableNameCollisions() throws {
        let root = try temporaryDirectory()
        func request(_ name: String, id: Int) throws -> DashboardRequest {
            let app = root.appendingPathComponent("\(name).app/Contents")
            try FileManager.default.createDirectory(at: app.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            let info: [String: String] = ["CFBundleIdentifier": "test.\(name)", "CFBundleName": name, "CFBundleExecutable": "Electron"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Info.plist"))
            let json: [String: Any] = ["id": id, "time_ms": 1000, "network": "tcp", "target": "a.example:443", "policy": "DIRECT", "outbound": "DIRECT", "rule": "FINAL", "process": "Electron", "process_path": app.appendingPathComponent("MacOS/Electron").path]
            return DashboardRequest(try JSONDecoder().decode(Connection.self, from: JSONSerialization.data(withJSONObject: json)))
        }
        let first = try request("First", id: 1), second = try request("Second", id: 2)
        XCTAssertNotEqual(first.processPath, second.processPath)
        let facts = RequestFacts(dashboard: first)
        XCTAssertEqual(facts.processPath, first.processPath)
        XCTAssertEqual(facts.applicationName, "First")
        XCTAssertEqual(AppNames.display(second.clientIdentity), "Second")
        func intents(_ entries: [RequestMenuEntry]) -> [RequestIntent] {
            entries.flatMap { entry -> [RequestIntent] in
                switch entry {
                case .action(_, _, let intent): return [intent]
                case .submenu(_, let children): return intents(children)
                case .separator: return []
                }
            }
        }
        let actions = intents(RequestMenu.entries(for: facts, policies: [], canEditRules: true, canClose: false, guards: [.init(name: "G", title: "G")]))
        XCTAssertTrue(actions.contains(.addRule(type: "PROCESS-BUNDLE", value: "test.first", policy: "DIRECT")))
        XCTAssertTrue(actions.contains(.guardApp(first.processPath!, guard: "G")))
        XCTAssertTrue(actions.contains(.copy(first.processPath!)))
    }

    func testRowFiltersSurviveGroupingAndExternalFocusClearsOutboundRestrictions() {
        var filters = DashboardRequestFilters()
        filters.apply(.filterHost("one.example"))
        XCTAssertEqual(filters.grouping, .host)
        XCTAssertEqual(filters.selectedGroup, "one.example")
        filters.apply(.filterApplication("First"))
        XCTAssertEqual(filters.grouping, .application)
        XCTAssertEqual(filters.selectedGroup, "First")
        filters.kind = .direct; filters.query = "old"
        filters.reveal()
        XCTAssertTrue(filters.kind.admits("REJECT"))
        XCTAssertNil(filters.selectedGroup)
        XCTAssertEqual(filters.query, "")
    }

    func testPendingHTTPUpdatesWithoutReselectionAndCompletionFetchesAgain() async {
        var calls = 0, statuses: [Int?] = []
        let fetch = { () async throws -> HTTPExchange in
            calls += 1
            return HTTPExchange(method: "GET", url: "https://a.example", requestHeaders: [], status: calls == 1 ? nil : 200)
        }
        await HTTPExchangeRefresh.run(fetch: fetch, keepRefreshing: { calls < 2 }, receive: { statuses.append($0.status) }, failed: { _ in XCTFail() }, pause: {})
        XCTAssertEqual(statuses, [nil, 200])
        await HTTPExchangeRefresh.run(fetch: fetch, keepRefreshing: { false }, receive: { statuses.append($0.status) }, failed: { _ in XCTFail() })
        XCTAssertEqual(calls, 3, "completion causes a final fetch")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await HTTPExchangeRefresh.run(fetch: fetch, keepRefreshing: { true }, receive: { _ in XCTFail("stale selection") }, failed: { _ in XCTFail() })
        }
        await task.value
        XCTAssertEqual(calls, 3)
    }

    func testProductionTimingPanelRendersScriptFailureAndNotes() throws {
        let root = try temporaryDirectory()
        let suite = "ScriptPanel.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        let data = Data(#"{"id":1,"time_ms":1000,"end_ms":2000,"network":"tcp","target":"a.example:80","policy":"DIRECT","outbound":"DIRECT","rule":"FINAL"}"#.utf8)
        let row = DashboardRequest(try JSONDecoder().decode(Connection.self, from: data))
        var exchange = HTTPExchange(method: "GET", url: "http://a.example", requestHeaders: [])
        let run = ScriptRunStatus(name: "rewrite", type: "http-response", time_ms: 1000, ms: 3, outcome: "error", error: "timed out", notes: ["debug note"])
        exchange.scripts = [run]
        for detail in ["rewrite", "执行出错", "timed out", "debug note"] { XCTAssertTrue(run.accessibilityDetails.contains(detail)) }
        let panel = DashboardDetailPanel(row: row, active: false, initialTab: .timing, initialExchange: exchange)
            .environmentObject(core).environment(\.pageActive, false).frame(width: 800, height: 600)
        let host = NSHostingView(rootView: panel)
        host.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 100)
        let renderer = ImageRenderer(content: ScriptExecutionDetails(runs: [run]).padding(16))
        XCTAssertNotNil(renderer.cgImage)
    }

    func testDifferentMenuDocumentsCannotDispatchTheSameRowID() {
        let menu = NSMenu()
        var firstCalls = 0, secondCalls = 0
        let first = MenuBarAction(title: "A", key: "") { firstCalls += 1 }
        menu.addItem(first)
        var serializer = MenuSerializer()
        let old = serializer.document(menu)
        menu.removeAllItems()
        let second = MenuBarAction(title: "B", key: "") { secondCalls += 1 }
        menu.addItem(second)
        let new = serializer.document(menu)
        XCTAssertEqual(old.rows.first?.id, new.rows.first?.id)
        XCTAssertNotEqual(old.generation, new.generation)
        serializer.perform(old.rows[0].id, generation: old.generation)
        XCTAssertEqual(secondCalls, 0)
        serializer.perform(new.rows[0].id, generation: new.generation)
        XCTAssertEqual(secondCalls, 1)
        XCTAssertEqual(firstCalls, 0)
        XCTAssertEqual(serializer.document(menu).generation, new.generation)
    }

    func testMenuHelperControlsUseTheDocumentTranslations() {
        let previous = MenuKitText.translate
        defer { MenuKitText.translate = previous }
        let english = ["测试延迟": "Test Latency", "测试中… 请稍候": "Testing… Please Wait", "测试失败 · 点击重试": "Failed · Retry", "测试完成 · 重新测试": "Complete · Retest", "未测试": "Untested", "失败": "Failed"]
        MenuKitText.configure(translations: english)
        var testing = false, failed = false
        let control = MenuLatencyTestView(isTesting: { testing }, failure: { failed }, action: {})
        XCTAssertEqual(control.button.accessibilityLabel(), "Test Latency")
        testing = true; control.refresh()
        XCTAssertEqual(control.button.accessibilityLabel(), "Testing… Please Wait")
        testing = false; failed = true; control.refresh()
        XCTAssertEqual(control.button.accessibilityLabel(), "Failed · Retry")
        failed = false; control.refresh()
        XCTAssertEqual(control.button.accessibilityLabel(), "Complete · Retest")
        XCTAssertNotNil(MenuLatencyBadge("Untested"))
        XCTAssertNotNil(MenuLatencyBadge("Failed"))
    }

    func testCardsAvoidEachOtherInBothEnablingOrders() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        for sizes in [[CGSize(width: 300, height: 200), CGSize(width: 300, height: 350)], [CGSize(width: 300, height: 350), CGSize(width: 300, height: 200)]] {
            let first = DesktopCards.initialFrame(size: sizes[0], occupied: [], in: screen)
            let second = DesktopCards.initialFrame(size: sizes[1], occupied: [first], in: screen)
            XCTAssertFalse(first.intersects(second))
            XCTAssertTrue(screen.contains(second))
        }
    }

    func testCancelledUpdateTerminationCanBeRetried() {
        let driver = SluiceUpdateDriver(events: AppEvents())
        var retries = 0
        driver.showInstallingUpdate(withApplicationTerminated: false) { retries += 1 }
        XCTAssertNotNil(driver.retryTermination)
        driver.install()
        XCTAssertEqual(retries, 1)
        driver.showInstallingUpdate(withApplicationTerminated: true) { XCTFail() }
        XCTAssertNil(driver.retryTermination)
    }
}
