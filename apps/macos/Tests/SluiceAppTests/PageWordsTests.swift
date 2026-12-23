import SwiftUI
import XCTest
@testable import SluiceApp

/// What pages say about a figure, a switch or a refusal: readings beside each other agree, and what
/// cannot be done says why.
@MainActor final class PageWordsTests: XCTestCase {
    private func makeCore() throws -> Core {
        let suite = "PageWords.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set("/tmp/sluice-page-words-unused.conf", forKey: "configPath")
        return Core(defaults: defaults, profilesDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite), discoverExisting: false)
    }

    /// A rate and a total beside “暂无流量”: the apps wait for the five-second poll, so the first
    /// traffic asks for it at once, and only the first.
    func testTheFirstTrafficIsReadWithItsApps() throws {
        let core = try makeCore()
        func tick(_ down: UInt64) { core.recordRates(up: 0, down: Double(down), traffic: Traffic(up: 0, down: down, active: 0), at: Date()) }
        tick(0)
        XCTAssertFalse(core.statsDue, "nothing moved: the usual interval")
        tick(900)
        XCTAssertTrue(core.statsDue)
        core.statsDue = false
        tick(1800)
        XCTAssertFalse(core.statsDue)
    }

    func testTheExitsCountTheAppsTheirRowsShow() {
        var model = ExitFlowModel()
        model.apps = [.init(id: "a", rateDown: 0, rateUp: 0, guarded: false, idle: true),
                      .init(id: "b", rateDown: 0, rateUp: 0, guarded: true, idle: false),
                      .init(id: ExitFlowModel.foldedAppsID, rateDown: 9, rateUp: 0, guarded: false, idle: false, folded: 3)]
        model.flows = [.init(app: "a", exit: "x", rateDown: 0, rateUp: 0), .init(app: "a", exit: "y", rateDown: 0, rateUp: 0),
                       .init(app: "b", exit: "x", rateDown: 0, rateUp: 0, blocked: true),
                       .init(app: ExitFlowModel.foldedAppsID, exit: "x", rateDown: 9, rateUp: 0)]
        XCTAssertEqual(model.leavingApps, 4, "each app once, the folded ones too, a refused one not")
    }

    func testATakeoverThatCannotStartSaysWhy() throws {
        let core = try makeCore()
        XCTAssertEqual(core.takeoverObstacle == nil, core.canRequestTakeover)
        core.reloading = true
        XCTAssertFalse(core.canRequestTakeover)
        let why = try XCTUnwrap(core.takeoverObstacle)
        var facts = ActivitySummary.Facts(state: .running, listening: "HTTP 1")
        XCTAssertEqual(ActivitySummary.make(facts).next, "开启后，流量经 Sluice 分流", "the button is beside it: no other place to go")
        facts.obstacle = why
        XCTAssertEqual(ActivitySummary.make(facts).next, why)
    }

    func testARefusedDNSSettingIsFoundByNameOrValue() {
        var settings = DNSGeneralSettings("")
        settings["dns-server"] = "1.1.1.1, 1.1.1.x"
        settings["encrypted-dns-server"] = "https://a.example/q"
        XCTAssertEqual(settings.field(refusedBy: #"error: bad DNS server "1.1.1.x": DNS server "1.1.1.x" must be an IP address"#), "dns-server")
        XCTAssertEqual(settings.field(refusedBy: #"bad address "https://a.example/q""#), "encrypted-dns-server")
        XCTAssertEqual(settings.field(refusedBy: "encrypted-dns-server foo is not"), "encrypted-dns-server")
        XCTAssertEqual(settings.field(refusedBy: "invalid fake-ip-range: invalid IP address syntax"), "fake-ip-range")
        XCTAssertNil(settings.field(refusedBy: #"bad DNS server "1.1.1": invalid"#), "part of a value is not the value")
        XCTAssertNil(settings.field(refusedBy: "line 9: unknown rule type"))
        XCTAssertEqual(CoreReason.words("invalid fake-ip-range: invalid IP address syntax"), "Fake IP 地址段格式不正确，例如 198.18.0.0/15")
    }

    /// The core's own refusals name what `field` looks for.
    func testTheCoreNamesTheSettingItRefuses() async throws {
        let binary = try XCTUnwrap(Core.developmentCore ?? { throw XCTSkip("needs a built core (cargo build, or SLUICE_CORE)") }())
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).conf")
        defer { try? FileManager.default.removeItem(at: file) }
        for (key, value) in [("dns-server", "1.1.1.x"), ("encrypted-dns-server", "foo.example"), ("dns-bootstrap-server", "abc"), ("fake-ip-range", "1.2.3")] {
            var settings = DNSGeneralSettings("")
            settings[key] = value
            try settings.applied(to: "[Rule]\nFINAL,DIRECT\n").write(to: file, atomically: true, encoding: .utf8)
            let (status, out) = await runTool(binary.path, ["check", file.path], timeout: 20)
            XCTAssertNotEqual(status, 0, key)
            XCTAssertEqual(settings.field(refusedBy: out), key, out)
        }
    }

    func testAHelperThatDoesNotWorkSaysWhyAndWhatItCosts() {
        let failed = HelperStatus.failed("辅助程序已注册，但无法连接或启动\nXPC 4099").explanation
        XCTAssertTrue(failed.hasPrefix("辅助程序已注册，但无法连接或启动"), failed)
        XCTAssertTrue(failed.contains("无法开启系统代理和增强模式") && !failed.contains("4099"), failed)
        XCTAssertEqual(HelperStatus.ready.explanation, "为系统代理和增强模式提供权限")
    }

    /// A node whose name points nowhere is counted too: the regions add up to the nodes.
    func testTheRegionsAddUpToTheNodes() {
        let rows = [("香港 01", "HK", 30), ("香港 02", "HK", 20), ("拒绝 01", "", 10), ("日本 01", "JP", 40)].map { name, code, latency in
            NodeRow(record: NodeRecord(line: "\(name) = trojan, h, 443, password=x", id: name, section: "Proxy"), latency: latency, testing: false, region: "", regionCode: code)
        }
        let overview = NodesOverview(rows: rows, sources: 1)
        XCTAssertEqual(overview.regions.map(\.code), ["HK", "JP", ""], "last, whatever its latency")
        XCTAssertEqual(overview.regions.reduce(0) { $0 + $1.count }, overview.total)
        XCTAssertEqual(overview.regions.last?.name, "未识别地区")
    }

    func testNothingGuardedHasNoCheckMark() throws {
        let overall = EgressGuardPresentation.overall(EgressGuardSettings(""), core: try makeCore(), state: EgressGuardState.shared)
        XCTAssertFalse(overall.icon.contains("checkmark"))
    }

    func testAnEmptyPeriodIsNamed() {
        let day = Date(timeIntervalSince1970: 1_798_000_000)
        let words = TokenUsageSection.emptyWords(day, scale: .day, others: true)
        XCTAssertTrue(words.hasPrefix(TokenReport.title(day, scale: .day)) && words.contains("柱子"), words)
        XCTAssertFalse(TokenUsageSection.emptyWords(day, scale: .day, others: false).contains("柱子"), "no bar to click")
    }

    /// Two sentences in English have a space between them.
    func testSentencesAreSpacedInEnglish() throws {
        let day = Date(timeIntervalSince1970: 1_798_000_000)
        try EnglishFixture.run {
            let words = TokenUsageSection.emptyWords(day, scale: .day, others: true)
            XCTAssertTrue(words.contains(". Click"), words)
        }
    }

    /// Opened on the latest period with usage; on the latest when there is none at all.
    func testTokenUsageOpensWhereThereIsUsage() {
        func bucket(_ day: Double, _ tokens: Int) -> TokenReport.Bucket {
            .init(start: Date(timeIntervalSince1970: day * 86_400), breakdown: .init(total: .init(input: tokens)))
        }
        let used = [bucket(1, 5), bucket(2, 7), bucket(3, 0)]
        XCTAssertEqual(TokenUsageSection.opening(used), used[1])
        XCTAssertEqual(TokenUsageSection.opening([bucket(1, 5), bucket(2, 7)])?.start, bucket(2, 7).start)
        XCTAssertEqual(TokenUsageSection.opening([bucket(1, 0), bucket(2, 0)])?.start, bucket(2, 0).start)
        XCTAssertNil(TokenUsageSection.opening([]))
    }

    func testARuleSetWithoutFiguresSaysWhy() {
        let elsewhere = RuleSetRowModel(id: "o|RULE-SET|a", kind: "RULE-SET", source: "a", origin: "", profiles: "工作")
        let stopped = RuleSetRowModel(id: "s|RULE-SET|a", kind: "RULE-SET", source: "a", origin: "", profiles: "当前配置")
        XCTAssertEqual([elsewhere.absence.word, stopped.absence.word], ["未使用", "未运行"])
    }

    func testTheEarlierRunsLeaveOutTheLast() {
        func run(_ id: UInt64) -> ScriptRunStatus { ScriptRunStatus(id: id, name: "a", type: "rule", time_ms: id, ms: 1, outcome: "done") }
        var script = ScriptStatus(name: "a", type: "rule", path: "a.js", enabled: true, last: run(3), history: [run(3), run(2), run(1)])
        XCTAssertEqual(script.earlierRuns.map(\.key), [2, 1])
        // A run recorded between the two readings.
        script.last = run(2)
        XCTAssertEqual(script.earlierRuns.map(\.key), [3, 1])
        script.history = nil
        XCTAssertEqual(script.earlierRuns, [])
    }

    /// Why an undo failed is about the page it was asked on.
    func testAFailedUndoLeavesWithItsPage() throws {
        let core = try makeCore()
        core.undoFailure = UndoFailure(title: "无法撤销“删除规则”", reason: "x")
        let host = NSHostingView(rootView: AnyView(UndoToast(page: .rule).environment(core)))
        let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 500, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertNotNil(core.undoFailure)
        host.rootView = AnyView(UndoToast(page: .dns).environment(core))
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(core.undoFailure)
    }
}
