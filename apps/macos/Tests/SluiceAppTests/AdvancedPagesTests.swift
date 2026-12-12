@testable import SluiceApp
import XCTest

/// The rules, rule sets and scripts pages' own decisions (12-12 rework).
final class AdvancedPagesTests: XCTestCase {
    /// “查看命中的请求” finds the requests of rules the core reports with more after their text:
    /// a rule set's download route, an IP rule's no-resolve, the final rule.
    func testARuleFindsTheRequestsItDecided() {
        XCTAssertTrue(RuleView.decided(reported: "GEOIP,CN", key: "GEOIP,CN"))
        XCTAssertTrue(RuleView.decided(reported: "GEOIP,CN,no-resolve", key: "GEOIP,CN"))
        XCTAssertTrue(RuleView.decided(reported: "RULE-SET,https://x/a.list|DIRECT", key: "RULE-SET,https://x/a.list"))
        XCTAssertTrue(RuleView.decided(reported: "FINAL", key: "FINAL"))
        XCTAssertTrue(RuleView.decided(reported: "DOMAIN-SUFFIX, apple.com", key: "DOMAIN-SUFFIX,apple.com"))
        // Another rule that only starts the same is not this one.
        XCTAssertFalse(RuleView.decided(reported: "DOMAIN-SUFFIX,apple.com.cn", key: "DOMAIN-SUFFIX,apple.com"))
        XCTAssertFalse(RuleView.decided(reported: "GEOIP,CNX", key: "GEOIP,CN"))
    }

    func testTheRuleSetStatusLineCountsAllAndTheUnfinished() {
        let rows = [
            RuleSetRowModel(id: "a", kind: "RULE-SET", source: "a", origin: "", failure: "timeout", profiles: ""),
            RuleSetRowModel(id: "b", kind: "RULE-SET", source: "b", origin: "", profiles: "", shown: false),
            RuleSetRowModel(id: "c", kind: "RULE-SET", source: "c", origin: "", profiles: ""),
        ]
        XCTAssertEqual(RuleSetsView.statusLine(shown: 3, all: rows, searching: false), "3 个规则集 · 1 个更新未完成")
        XCTAssertEqual(RuleSetsView.statusLine(shown: 2, all: rows, searching: true), "显示 2 / 3 个规则集 · 1 个更新未完成")
    }

    /// A script file is read next to the profile; a remote script has no file to show.
    func testAScriptFileIsFoundBesideTheProfile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = folder.appendingPathComponent("a.conf").path
        try Data().write(to: folder.appendingPathComponent("s.js"))
        XCTAssertEqual(ScriptsView.fileURL("s.js", profile: profile)?.lastPathComponent, "s.js")
        XCTAssertNil(ScriptsView.fileURL("missing.js", profile: profile))
        XCTAssertNil(ScriptsView.fileURL("https://example.com/s.js", profile: profile))
    }

    /// The config status line says the core's reason, and a check says nothing of saving.
    func testTheConfigStatusLineCarriesTheCoresReason() {
        let message = "配置检查未通过，未保存\nrule FINAL refers to unknown policy \"Proxyx\""
        XCTAssertEqual(ConfigView.statusSummary(message, saved: false), "配置检查未通过：rule FINAL refers to unknown policy \"Proxyx\"")
        XCTAssertEqual(ConfigView.statusSummary(message, saved: true), "配置检查未通过，未保存：rule FINAL refers to unknown policy \"Proxyx\"")
    }

    /// A rule neither a source's nor written in the profile is a module's, not 本地.
    func testARuleFromAModuleIsNotLocal() {
        let rule = RuleRow(id: 1, type: "DOMAIN", value: "ads2.test", policy: "REJECT", options: "")
        XCTAssertEqual(RuleOrigin(rule: rule, local: true).short, "本地")
        XCTAssertEqual(RuleOrigin(rule: rule, local: false).short, "来自模块")
        XCTAssertTrue(RuleOrigin(rule: rule, local: false).isModule)
    }

    /// The core's “line N:” is not repeated after “第 N 行”; an unknown raw error reads as its
    /// own first line without markup, not the bare “操作未完成”.
    func testFailuresReadAsOneShortSentence() {
        XCTAssertEqual(ConfigView.statusSummary("第 36 行有错误，配置未保存\nline 36: line 36: rule needs TYPE,VALUE,POLICY", saved: false),
                       "第 36 行有错误：rule needs TYPE,VALUE,POLICY")
        XCTAssertEqual(NoticeCatalog.shortReason("<html><body><h1>404 Not Found</h1></body></html>"), "地址不存在（HTTP 404）")
        XCTAssertEqual(NoticeCatalog.shortReason("could not be read: download http://127.0.0.1:8098/m.sgmodule: connect download failed: Connection refused"),
                       "服务器拒绝连接")
        // Nothing known: the first readable line without markup.
        XCTAssertEqual(NoticeCatalog.shortReason("<p>Something odd</p>"), "Something odd")
    }

    /// The window keeps an inspector only on its own page: moving to a page without one (DNS)
    /// takes the last page's away; staying on the owner's page keeps it.
    @MainActor func testTheInspectorLeavesWithItsPage() {
        let inspector = WindowInspector()
        inspector.attach("nodes", shown: true, help: "") { _ in }
        inspector.keep(only: MainView.inspectorOwner(.nodes))
        XCTAssertEqual(inspector.owner, "nodes")
        inspector.keep(only: MainView.inspectorOwner(.dns))
        XCTAssertNil(inspector.owner)
    }
}
