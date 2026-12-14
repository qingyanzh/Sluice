import XCTest
@testable import SluiceApp

/// K3 on the activity page: the list, the triggers, the merging of answers and their words. The
/// core is a fake that records requests; the clock and the preferences are injected.
@MainActor final class ServiceChecksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let control = UUID()
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: "ServiceChecksTests-\(UUID().uuidString)")
    }

    private func look(_ now: Date? = nil, works: Bool = true, visible: Bool = true, running: Bool = true, generation: UInt64? = 7,
                      leaf: [String: String] = ["AI": "US 02"], failedExit: String? = nil) -> ServiceChecks.Look {
        .init(control: control, running: running, networkWorks: works, visible: visible, now: now ?? t0, generation: generation,
              leaf: { leaf[$0] }, failedExit: failedExit)
    }

    private func result(_ name: String, _ status: ServiceCheckResult.Status, url: String = "https://chatgpt.com/", at: Date? = nil,
                        node: String = "US 02", generation: UInt64 = 7, skipped: String? = nil,
                        evidence: ServiceCheckResult.Evidence = .init()) -> ServiceCheckResult {
        ServiceCheckResult(name: name, url: url, status: status, route: .init(rule: "GUARD,chatgpt", policy: "AI", outbound: node),
                           evidence: evidence, checkedAt: skipped == nil ? Int64((at ?? t0).timeIntervalSince1970 * 1000) : nil,
                           networkGeneration: generation, skipped: skipped)
    }

    // MARK: The catalog

    /// The Swift preset list is `resources/service-checks.json`, id for id and name for name.
    func testTheCatalogMatchesTheCoresFile() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("resources/service-checks.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let presets = try XCTUnwrap(json?["presets"] as? [String: [String: Any]])
        XCTAssertEqual(Set(presets.keys), Set(ServiceCheckCatalog.presets.map(\.id)))
        for preset in ServiceCheckCatalog.presets { XCTAssertEqual(presets[preset.id]?["name"] as? String, preset.name, preset.id) }
    }

    // MARK: The list

    func testGuardedServicesWithDataComeFirstThenTheAddedOnesAndStopSticks() {
        let checks = ServiceChecks(defaults: defaults)
        XCTAssertEqual(checks.services(guards: ["chatgpt", "office", "claude"]).map(\.id), ["chatgpt", "claude"],
                       "a guard without check data is not listed")
        checks.add("netflix"); checks.add("https://example.com/status")
        checks.stop("claude")
        let reopened = ServiceChecks(defaults: defaults)
        XCTAssertEqual(reopened.services(guards: ["chatgpt", "claude"]).map(\.id), ["chatgpt", "netflix", "https://example.com/status"])
        XCTAssertEqual(reopened.services(guards: []).last?.name, "example.com")
        XCTAssertEqual(reopened.services(guards: []).last?.request, .init(name: "example.com", target: "https://example.com/status"))
        XCTAssertEqual(reopened.services(guards: ["chatgpt"]).first?.request, .init(name: nil, target: "chatgpt"))
        reopened.add("claude")
        XCTAssertTrue(reopened.services(guards: ["claude"]).contains { $0.id == "claude" }, "added again")
    }

    func testOnlyHTTPSAddressesAreAccepted() {
        XCTAssertEqual(ServiceChecks.validURL(" https://example.com/x "), "https://example.com/x")
        XCTAssertNil(ServiceChecks.validURL("http://example.com/"))
        XCTAssertNil(ServiceChecks.validURL("https://user:pw@example.com/"))
        XCTAssertNil(ServiceChecks.validURL("example.com"))
    }

    // MARK: Triggers

    func testNothingIsAskedWhileHiddenStoppedOrTheNetworkIsNotWorking() {
        let checks = ServiceChecks(defaults: defaults)
        let services = checks.services(guards: ["chatgpt"])
        XCTAssertEqual(checks.due(services, look: look(), trigger: .appeared).map(\.id), ["chatgpt"], "no result yet")
        XCTAssertEqual(checks.due(services, look: look(works: false), trigger: .appeared), [], "confirming or layers 1–3")
        XCTAssertEqual(checks.due(services, look: look(visible: false), trigger: .manual), [], "page hidden")
        XCTAssertEqual(checks.due(services, look: look(running: false), trigger: .manual), [], "core stopped")
        XCTAssertEqual(checks.due(services, look: look(), trigger: .look), [], "no timer: a look alone asks nothing")
    }

    func testAppearingRechecksOldResultsOrAnotherNetworksAndALookRechecksAMovedRoute() async {
        let checks = ServiceChecks(defaults: defaults)
        let services = checks.services(guards: ["chatgpt"])
        await checks.check(services, control: control, now: t0) { _ in [self.result("ChatGPT", .available)] }
        XCTAssertEqual(checks.due(services, look: look(t0.addingTimeInterval(120)), trigger: .appeared), [], "fresh")
        XCTAssertEqual(checks.due(services, look: look(t0.addingTimeInterval(600)), trigger: .appeared).count, 1, "ten minutes old")
        XCTAssertEqual(checks.due(services, look: look(t0.addingTimeInterval(120), generation: 8), trigger: .appeared).count, 1, "another network")
        XCTAssertEqual(checks.due(services, look: look(t0.addingTimeInterval(120), leaf: ["AI": "JP 01"]), trigger: .look).count, 1,
                       "the group now leads to another node")
        XCTAssertEqual(checks.due(services, look: look(t0.addingTimeInterval(30), leaf: ["AI": "JP 01"]), trigger: .look), [],
                       "not again within the core's minute (a cached answer keeps its old route)")
        XCTAssertEqual(checks.due(services, look: look(t0.addingTimeInterval(120), failedExit: "US 02"), trigger: .manual), [],
                       "through the failed exit: not checked")
    }

    func testANewServiceIsCheckedAtTheNextLook() {
        let checks = ServiceChecks(defaults: defaults)
        checks.noteListed(checks.services(guards: ["chatgpt"]))
        checks.add("claude")
        XCTAssertEqual(checks.due(checks.services(guards: ["chatgpt"]), look: look(), trigger: .look).map(\.id), ["claude"])
    }

    func testRecheckWaitsAMinuteAfterTheNewestResult() async {
        let checks = ServiceChecks(defaults: defaults)
        XCTAssertNil(checks.nextCheck(after: t0))
        await checks.check(checks.services(guards: ["chatgpt"]), control: control, now: t0) { _ in [self.result("ChatGPT", .available, at: self.t0)] }
        XCTAssertEqual(checks.nextCheck(after: t0.addingTimeInterval(20)), t0.addingTimeInterval(60))
        XCTAssertNil(checks.nextCheck(after: t0.addingTimeInterval(60)))
    }

    // MARK: Answers

    /// A check that did not run never replaces a real answer; without one it is shown with its reason.
    func testSkippedAnswersKeepTheLastResult() async {
        let checks = ServiceChecks(defaults: defaults)
        let services = checks.services(guards: ["chatgpt", "claude"])
        await checks.check(services, control: control, now: t0) { _ in
            [self.result("ChatGPT", .regionRestricted), self.result("Claude", .unavailable, url: "https://claude.ai/", skipped: "capacity")]
        }
        await checks.check(services, control: control, now: t0) { _ in
            [self.result("ChatGPT", .unavailable, skipped: "network_not_ready"), self.result("Claude", .unavailable, url: "https://claude.ai/", skipped: "queue_timeout")]
        }
        XCTAssertEqual(checks.results["chatgpt"]?.status, .regionRestricted)
        XCTAssertEqual(ServiceCheckReading(result: checks.results["claude"]).word, "未检测")
        XCTAssertEqual(ServiceCheckReading(result: checks.results["claude"]).reason, "检测排队超时")
    }

    /// A core that answers 404 is not asked again; one whose catalog lacks a preset (it took the
    /// id for a host name) drops that service, not by `region_features`.
    func testAnOldCoreFallsBackSilently() async {
        let checks = ServiceChecks(defaults: defaults)
        var asked = 0
        await checks.check(checks.services(guards: ["chatgpt"]), control: control, now: t0) { _ in asked += 1; return nil }
        XCTAssertEqual(checks.unsupported, control)
        XCTAssertEqual(checks.due(checks.services(guards: ["chatgpt"]), look: look(), trigger: .manual), [])
        await checks.check(checks.services(guards: ["chatgpt"]), control: control, now: t0) { _ in asked += 1; return nil }
        XCTAssertEqual(asked, 1)
        checks.coreChanged(control: UUID())
        XCTAssertNil(checks.unsupported, "another core is asked again")

        let other = ServiceChecks(defaults: defaults)
        await other.check(other.services(guards: ["gemini"]), control: control, now: t0) { _ in
            [self.result("gemini", .unavailable, url: "https://gemini/")]
        }
        XCTAssertEqual(other.services(guards: ["gemini"]), [], "an id the core did not know is no row")
    }

    /// While one batch is out, new ones join the next; nothing is sent twice at once.
    func testOneBatchAtATime() async {
        let checks = ServiceChecks(defaults: defaults)
        var batches: [[String]] = []
        checks.add("claude")
        let claude = checks.services(guards: []).filter { $0.id == "claude" }
        await checks.check(checks.services(guards: ["chatgpt"]).filter { $0.id == "chatgpt" }, control: control, now: t0) { requests in
            batches.append(requests.map(\.target))
            if batches.count == 1 {
                // A trigger while this batch is out: it joins the next one, nothing is sent now.
                await checks.check(claude, control: self.control, now: self.t0) { _ in XCTFail("sent at once"); return [] }
            }
            return requests.map { _ in self.result("ChatGPT", .available) }
        }
        XCTAssertEqual(batches, [["chatgpt"], ["claude"]])
        XCTAssertTrue(checks.checking.isEmpty)
    }

    // MARK: Words

    func testEachResultHasItsWordsAndColour() {
        typealias R = ServiceCheckReading
        XCTAssertEqual(R(result: result("ChatGPT", .available)).word, "可访问")
        XCTAssertNil(R(result: result("ChatGPT", .available)).verdict, "a fine result is not coloured")
        XCTAssertEqual(R(result: result("ChatGPT", .available)).help(redact: { $0 }), "该网址有响应，不代表可以登录或播放")
        let restricted = R(result: result("ChatGPT", .regionRestricted, evidence: .init(httpStatus: 403, feature: "chatgpt.unsupported_country")))
        XCTAssertEqual(restricted.word, "地区受限"); XCTAssertEqual(restricted.verdict, .problem)
        XCTAssertEqual(restricted.help(redact: { $0 }), "chatgpt.unsupported_country")
        let tls = R(result: result("Claude", .unavailable, evidence: .init(failureCode: "connection.tls", failureStage: "target")))
        XCTAssertEqual(tls.word, "无法访问"); XCTAssertEqual(tls.reason, "TLS 握手失败")
        XCTAssertEqual(R(result: result("Claude", .unavailable, evidence: .init(httpStatus: 403))).reason, "HTTP 403", "403 is not region restricted")
        XCTAssertEqual(R(result: result("Claude", .timeout)).reason, "连接超时")
        XCTAssertEqual(R(result: result("Claude", .timeout)).verdict, .problem)
        XCTAssertEqual(R(result: nil).word, "未检测")
        XCTAssertEqual(R(result: nil, checking: true).word, "正在检测…")
        XCTAssertEqual(R(result: result("ChatGPT", .available), exitUnreachable: true).word, "节点不可达，未检测")
        XCTAssertEqual(R(result: ServiceCheckResult(name: "x", url: "https://x/", status: .unknown, checkedAt: 1)).word, "未检测",
                       "a status a newer core adds")
    }

    func testTheCardCountsTwoOrMore() async {
        let checks = ServiceChecks(defaults: defaults)
        let services = checks.services(guards: ["chatgpt", "claude"])
        await checks.check(services, control: control, now: t0) { _ in
            [self.result("ChatGPT", .regionRestricted), self.result("Claude", .timeout, url: "https://claude.ai/")]
        }
        let problems = checks.problems(services)["US 02"] ?? []
        XCTAssertEqual(ServiceCheckReading.exception(problems)?.text, "2 个服务异常")
        XCTAssertEqual(ServiceCheckReading.exception(problems)?.help, "ChatGPT 地区受限\nClaude 无法访问")
        XCTAssertEqual(ServiceCheckReading.exception(Array(problems.prefix(1)))?.text, "ChatGPT 地区受限")
    }

    func testTheCoresAnswerDecodes() throws {
        let json = """
        {"results":[{"name":"ChatGPT","target":"chatgpt.com:443","url":"https://chatgpt.com/","status":"region_restricted",
          "route":{"rule":"GUARD,chatgpt","policy":"AI","outbound":"US 02","path":["AI","US 02"]},
          "evidence":{"http_status":403,"redirect_target":null,"feature":"chatgpt.unsupported_country","feature_sources":[],
                      "failure_code":null,"failure_stage":null,"phase":null,"body_truncated":false},
          "checked_at":1800000000000,"network_generation":3,"cached":true,"retry_after_ms":60000,"skipped":null,
          "feature_version":1,"region_features":1}]}
        """
        struct Answer: Decodable { let results: [ServiceCheckResult] }
        let r = try XCTUnwrap(try JSONDecoder().decode(Answer.self, from: Data(json.utf8)).results.first)
        XCTAssertEqual(r.status, .regionRestricted)
        XCTAssertEqual(r.route?.outbound, "US 02")
        XCTAssertTrue(r.cached)
        XCTAssertEqual(r.checkedDate, t0)
    }
}
