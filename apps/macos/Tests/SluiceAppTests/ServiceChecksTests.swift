import XCTest
@testable import SluiceApp
import SluiceMenuKit

/// K3 on the activity page: the list, the triggers, the merging of answers and their words. The
/// core is a fake that records requests; the clock, the page's state and the preferences are
/// injected.
@MainActor final class ServiceChecksTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let control = UUID()
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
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

    /// One run with the page's state from `look` (read again before every batch) and `guards`.
    private func run(_ checks: ServiceChecks, _ trigger: ServiceChecks.Trigger = .appeared, guards: [String] = ["chatgpt"],
                     look: @escaping () -> ServiceChecks.Look, ask: ServiceChecks.Ask) async {
        await checks.run(trigger, context: { (checks.services(guards: guards), look()) }, ask: ask)
    }

    private func contract() throws -> [String: Any] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/service-checks-contract.json")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    // MARK: The contract with the core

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

    /// Review #2: `validURL` accepts what `services::parse_request` accepts, case for case, on the
    /// table the core's own test (`k3_contract_file_matches_the_core`) checks; and the limits.
    func testValidURLMirrorsTheCoresRules() throws {
        let file = try contract()
        let limits = try XCTUnwrap(file["limits"] as? [String: Int])
        XCTAssertEqual(limits["batch"], ServiceChecks.maxBatch)
        XCTAssertEqual(limits["target_bytes"], ServiceChecks.maxTarget)
        for case let item as [String: Any] in try XCTUnwrap(file["targets"] as? [Any]) {
            let target = try XCTUnwrap(item["target"] as? String)
            XCTAssertEqual(ServiceChecks.validURL(target) != nil, item["accepted"] as? Bool, target)
        }
        let long = { (n: Int) in "https://example.com/" + String(repeating: "a", count: n - "https://example.com/".count) }
        XCTAssertNotNil(ServiceChecks.validURL(long(ServiceChecks.maxTarget)))
        XCTAssertNil(ServiceChecks.validURL(long(ServiceChecks.maxTarget + 1)))
        XCTAssertEqual(ServiceChecks.validURL(" example.com "), "https://example.com", "the address the core would build")
        XCTAssertEqual(ServiceChecks.validURL("ChatGPT"), "chatgpt", "a preset's name is the preset")
    }

    /// The fixture is the core's own serialisation of a `CheckResult` (the Rust test above builds
    /// it and compares); the app decodes it.
    func testTheCoresAnswerDecodes() throws {
        let file = try contract()
        let data = try JSONSerialization.data(withJSONObject: ["results": [try XCTUnwrap(file["result"])]])
        struct Answer: Decodable { let results: [ServiceCheckResult] }
        let r = try XCTUnwrap(try JSONDecoder().decode(Answer.self, from: data).results.first)
        XCTAssertEqual(r.status, .regionRestricted)
        XCTAssertEqual(r.route?.outbound, "US 02")
        XCTAssertTrue(r.cached)
        XCTAssertEqual(r.checkedDate, t0)
        XCTAssertEqual(r.failure, .init(code: .tls, stage: .target))
        XCTAssertEqual(r.evidence.httpStatus, 403)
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
        reopened.add("claude")
        XCTAssertTrue(reopened.services(guards: ["claude"]).contains { $0.id == "claude" }, "added again")
    }

    /// Review #2: an address goes without a name (the core names it by its host; a long name of
    /// ours broke the whole batch).
    func testAnAddressIsSentWithoutAName() {
        let checks = ServiceChecks(defaults: defaults)
        checks.add("https://" + String(repeating: "a", count: 200) + ".example/")
        XCTAssertEqual(checks.services(guards: ["chatgpt"]).map(\.request.name), [nil, nil])
    }

    /// Review #2: one entry the core refuses (400) never stops the others: the batch is asked
    /// again one by one, the bad entry is marked with the core's words and not sent again.
    func testOneBadEntryIsMarkedAndTheRestAreChecked() async {
        let checks = ServiceChecks(defaults: defaults)
        checks.add("https://bad.example/")
        var sent: [[String]] = []
        await run(checks, guards: ["chatgpt"], look: { self.look() }) { requests in
            sent.append(requests.map(\.target))
            if requests.contains(where: { $0.target == "https://bad.example/" }) { throw APIError(message: "invalid target", status: 400) }
            return requests.map { _ in self.result("ChatGPT", .available) }
        }
        XCTAssertEqual(sent, [["chatgpt", "https://bad.example/"], ["chatgpt"], ["https://bad.example/"]])
        XCTAssertEqual(checks.results["chatgpt"]?.status, .available)
        XCTAssertEqual(checks.rejected["https://bad.example/"], "invalid target")
        let reading = ServiceCheckReading(result: nil, rejected: checks.rejected["https://bad.example/"])
        XCTAssertEqual([reading.word, reading.reason], ["未检测", "网址无效"])
        XCTAssertEqual(checks.due(checks.services(guards: ["chatgpt"]), look: look(t0.addingTimeInterval(3600)), trigger: .manual).map(\.id),
                       ["chatgpt"], "the refused entry is not sent again")
    }

    // MARK: Triggers

    func testNothingIsAskedWhileHiddenStoppedOrTheNetworkIsNotWorking() {
        let checks = ServiceChecks(defaults: defaults)
        let services = checks.services(guards: ["chatgpt"])
        XCTAssertEqual(checks.due(services, look: look(), trigger: .look).map(\.id), ["chatgpt"], "no result yet: due at any look")
        XCTAssertEqual(checks.due(services, look: look(works: false), trigger: .appeared), [], "confirming or layers 1–3")
        XCTAssertEqual(checks.due(services, look: look(visible: false), trigger: .manual), [], "page hidden")
        XCTAssertEqual(checks.due(services, look: look(running: false), trigger: .manual), [], "core stopped")
    }

    func testAppearingRechecksOldResultsOrAnotherNetworksAndALookRechecksAMovedRoute() async {
        let checks = ServiceChecks(defaults: defaults)
        await run(checks, look: { self.look() }) { _ in [self.result("ChatGPT", .available)] }
        let services = checks.services(guards: ["chatgpt"])
        XCTAssertEqual(checks.due(services, look: look(t0.addingTimeInterval(120)), trigger: .look), [], "a fresh answer: no timer")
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

    /// Review #3: a load-balance group (“*”), a relay, a group that chose nothing and a policy the
    /// lookup does not know have no one node to compare with: never a route-change trigger.
    func testOnlyARealNodeIsComparedWithTheRoute() {
        func group(_ name: String, _ type: String, _ selected: String, _ options: [String]) -> PolicyGroup {
            PolicyGroup(group: name, type: type, selected: selected, options: options.map { GroupOption(name: $0, latencyMs: nil) })
        }
        let lookup = PolicyLatencyLookup(groups: [
            group("AI", "select", "US 02", ["US 02", "JP 01"]), group("Balance", "load-balance", "*", ["US 02", "JP 01"]),
            group("Chain", "relay", "", ["US 02", "JP 01"]), group("Empty", "select", "", []), group("Outer", "select", "Balance", ["Balance"]),
        ], measurements: [:])
        XCTAssertEqual(ServiceChecks.currentNode(of: "AI", in: lookup), "US 02")
        for policy in ["Balance", "Chain", "Empty", "Outer", "Unknown", "US 02"] {
            XCTAssertNil(ServiceChecks.currentNode(of: policy, in: lookup), policy)
        }
        // Through the due rule: a result routed by load-balance is not asked again at each look.
        let checks = ServiceChecks(defaults: defaults)
        let services = checks.services(guards: ["chatgpt"])
        checks.merge(ServiceCheckResult(name: "ChatGPT", url: "https://chatgpt.com/", status: .available,
                                        route: .init(rule: "FINAL", policy: "Balance", outbound: "JP 01"), checkedAt: Int64(t0.timeIntervalSince1970 * 1000),
                                        networkGeneration: 7), for: services[0])
        let real = ServiceChecks.Look(control: control, running: true, networkWorks: true, visible: true, now: t0.addingTimeInterval(300),
                                      generation: 7, leaf: { ServiceChecks.currentNode(of: $0, in: lookup) }, failedExit: nil)
        XCTAssertEqual(checks.due(services, look: real, trigger: .look), [])
    }

    /// Review #4: stopped then added again, or added while the network is confirming: checked at
    /// the next look the gates pass, not only when the page appears again.
    func testARestoredOrNewServiceIsCheckedAtTheNextLook() async {
        let checks = ServiceChecks(defaults: defaults)
        var sent: [[String]] = []
        let ask: ServiceChecks.Ask = { requests in sent.append(requests.map(\.target)); return requests.map { _ in self.result("ChatGPT", .available) } }
        await run(checks, look: { self.look() }, ask: ask)
        checks.stop("chatgpt")
        checks.add("chatgpt")
        await run(checks, .look, look: { self.look(self.t0.addingTimeInterval(5)) }, ask: ask)
        XCTAssertEqual(sent, [["chatgpt"], ["chatgpt"]], "re-added: checked at once, not held by the earlier minute")
        checks.add("claude")
        await run(checks, .look, look: { self.look(self.t0.addingTimeInterval(10), works: false) }, ask: ask)
        XCTAssertEqual(sent.count, 2, "confirming: nothing sent")
        await run(checks, .look, look: { self.look(self.t0.addingTimeInterval(20)) }, ask: ask)
        XCTAssertEqual(sent.last, ["claude"], "the network works again: the next look checks it")
    }

    /// VM round 21 #4: services added in an earlier session have no result after a relaunch; the
    /// page appearing while the network is still confirming sends nothing, and the next look
    /// once it works checks them.
    func testServicesFromAnEarlierSessionAreCheckedAfterARelaunch() async {
        ServiceChecks(defaults: defaults).add("claude")
        let relaunched = ServiceChecks(defaults: defaults)
        var sent: [[String]] = []
        let ask: ServiceChecks.Ask = { requests in sent.append(requests.map(\.target)); return requests.map { _ in self.result("Claude", .available, url: "https://claude.ai/") } }
        await run(relaunched, .appeared, guards: [], look: { self.look(works: false) }, ask: ask)
        XCTAssertEqual(sent, [])
        await run(relaunched, .look, guards: [], look: { self.look() }, ask: ask)
        XCTAssertEqual(sent, [["claude"]])
    }

    /// VM round 21 #1 and #2: the core skips a check the guard refuses (with its reason) or whose
    /// decided node is the failed exit. Both are answers about now: they replace an older result,
    /// read the guard's words or “节点不可达，未检测”, show the route by its words, never count
    /// as a service problem.
    func testGuardRefusalsAndFailedExitsReadAsTheCoreSkippedThem() async {
        let checks = ServiceChecks(defaults: defaults)
        await run(checks, look: { self.look() }) { _ in [self.result("ChatGPT", .available)] }
        let refused = ServiceCheckResult(name: "ChatGPT", url: "https://chatgpt.com/", status: .unavailable,
                                         route: .init(rule: "GUARD,chatgpt", policy: "AI", outbound: "REJECT"),
                                         evidence: .init(guardReason: "the exit of HK 01 is not checked yet"), networkGeneration: 7, skipped: "guard_refused")
        checks.merge(refused, for: checks.services(guards: ["chatgpt"])[0])
        let reading = ServiceCheckReading(result: checks.results["chatgpt"])
        XCTAssertEqual([reading.word, reading.reason], ["未检测", "出口守护拦截：HK 01 的出口未检测"])
        XCTAssertNil(reading.verdict)
        XCTAssertNil(ServiceRow.detail(reading), "VM round 22: a skip routed nothing, no route line")
        XCTAssertEqual(checks.problems(checks.services(guards: ["chatgpt"])), [:])
        XCTAssertEqual(checks.due(checks.services(guards: ["chatgpt"]), look: look(t0.addingTimeInterval(300)), trigger: .look), [],
                       "an answer about now: not asked again at every look")
        XCTAssertEqual(checks.due(checks.services(guards: ["chatgpt"]), look: look(t0.addingTimeInterval(300)), trigger: .appeared).count, 1)
        var dead = refused; dead.skipped = "exit_failed"; dead.route = .init(rule: "GUARD,chatgpt", policy: "AI", outbound: "HK 01")
        checks.merge(dead, for: checks.services(guards: ["chatgpt"])[0])
        XCTAssertEqual(ServiceCheckReading(result: checks.results["chatgpt"]).word, "节点不可达，未检测")
        XCTAssertNil(ServiceRow.detail(ServiceCheckReading(result: checks.results["chatgpt"])))
    }

    /// VM round 22: a skip the core answered (a guard's refusal, the failed exit) is asked again
    /// at the next look once the verdict, the exit or the guard's node states change, not only
    /// when the route moves or the page appears.
    func testASkipIsAskedAgainWhenTheExitStateChanges() async {
        let checks = ServiceChecks(defaults: defaults)
        func at(_ s: Double, _ state: String) -> ServiceChecks.Look { var l = look(t0.addingTimeInterval(s)); l.exitState = state; return l }
        var sent = 0
        await run(checks, look: { at(0, "normal|ok/HK 01") }) { requests in
            sent += 1
            return requests.map { _ in ServiceCheckResult(name: "ChatGPT", url: "https://chatgpt.com/", status: .unavailable,
                                                         route: .init(rule: "GUARD,chatgpt", policy: "AI", outbound: "REJECT"),
                                                         evidence: .init(guardReason: "Proxy sends it directly (rule FINAL)"), networkGeneration: 7, skipped: "guard_refused") }
        }
        let services = checks.services(guards: ["chatgpt"])
        XCTAssertEqual(checks.due(services, look: at(120, "normal|ok/HK 01"), trigger: .look), [], "nothing changed")
        XCTAssertEqual(checks.due(services, look: at(120, "exitFailed|failed/HK 01"), trigger: .look).count, 1, "the exit failed since")
    }

    /// VM round 22: the sheet says why the core would refuse an address, one reason each.
    func testEachRefusedAddressSaysWhy() {
        typealias P = ServiceChecks.URLProblem
        let cases: [(String, P)] = [
            ("https://a.test:0", .portZero), ("http://a.test", .notHTTPS), ("ftp://a.test", .notHTTPS),
            ("https://u:p@a.test", .credentials), ("https://u@a.test", .credentials), ("https://.../", .noHost), ("https://", .noHost),
            ("https://a b.test", .spaces), ("https://" + String(repeating: "a", count: 2050), .tooLong),
        ]
        for (text, problem) in cases { XCTAssertEqual(ServiceChecks.checkURL(text), .failure(problem), text) }
        XCTAssertEqual(Set(cases.map(\.1)), Set(P.allCases), "every reason has a case")
        XCTAssertEqual(P.portZero.text, "端口不能为 0")
        XCTAssertEqual(ServiceChecks.checkURL("a.test"), .success("https://a.test"))
    }

    /// VM round 22: a result from the day before is written with its day, so one left on screen
    /// overnight reads as old (no timer: no new check).
    func testAnOldResultIsWrittenWithItsDay() {
        let morning = Calendar.current.startOfDay(for: t0).addingTimeInterval(9 * 3600)
        let reading = ServiceCheckReading(result: result("ChatGPT", .available, at: morning))
        let today = ServiceRow.detail(reading, now: morning.addingTimeInterval(3600)) ?? ""
        let tomorrow = ServiceRow.detail(reading, now: morning.addingTimeInterval(86_400)) ?? ""
        XCTAssertEqual(today, "经 US 02 · 检测于 " + DisplayFormat.moment(morning, now: morning.addingTimeInterval(3600)))
        XCTAssertNotEqual(today, tomorrow)
        XCTAssertTrue(tomorrow.hasSuffix(DisplayFormat.moment(morning, now: morning.addingTimeInterval(86_400))))
        XCTAssertGreaterThan(tomorrow.count, today.count, "the day is added")
    }

    /// Offline and confirming (not reproducible in the VM lab): results read faded; a failed exit
    /// alone does not fade them.
    func testResultsFadeWhileTheNetworkIsDownOrConfirming() {
        func verdict(_ layer: CoreNetworkPath.Layer?, _ state: CoreNetworkPath.State) -> NetworkVerdictPresentation {
            let layers = CoreNetworkPath.Layer.allCases.map { CoreNetworkPath.Report(layer: $0, state: $0 == layer ? state : .ok) }
            return .make(running: true, path: .init(generation: 1, verdict: .init(layer: layer, state: state), layers: layers), connectivity: nil, link: true)
        }
        XCTAssertTrue(ServiceChecks.faded(running: true, verdict: verdict(.link, .failed)), "offline")
        XCTAssertTrue(ServiceChecks.faded(running: true, verdict: verdict(.internet, .unknown)), "confirming")
        XCTAssertTrue(ServiceChecks.faded(running: true, verdict: verdict(.captive, .failed)), "login page")
        XCTAssertFalse(ServiceChecks.faded(running: true, verdict: verdict(.exit, .failed)), "a failed exit")
        XCTAssertFalse(ServiceChecks.faded(running: true, verdict: verdict(nil, .ok)))
        XCTAssertTrue(ServiceChecks.faded(running: false, verdict: verdict(nil, .ok)), "core stopped")
    }

    func testRecheckWaitsAMinuteAfterTheNewestResult() async {
        let checks = ServiceChecks(defaults: defaults)
        XCTAssertNil(checks.nextCheck(after: t0))
        await run(checks, look: { self.look() }) { _ in [self.result("ChatGPT", .available, at: self.t0)] }
        XCTAssertEqual(checks.nextCheck(after: t0.addingTimeInterval(20)), t0.addingTimeInterval(60))
        XCTAssertNil(checks.nextCheck(after: t0.addingTimeInterval(60)))
    }

    // MARK: Answers

    /// A check that did not run never replaces a real answer; without one it is shown with its reason.
    func testSkippedAnswersKeepTheLastResult() async {
        let checks = ServiceChecks(defaults: defaults)
        await run(checks, guards: ["chatgpt", "claude"], look: { self.look() }) { _ in
            [self.result("ChatGPT", .regionRestricted), self.result("Claude", .unavailable, url: "https://claude.ai/", skipped: "capacity")]
        }
        await run(checks, .manual, guards: ["chatgpt", "claude"], look: { self.look() }) { _ in
            [self.result("ChatGPT", .unavailable, skipped: "network_not_ready"), self.result("Claude", .unavailable, url: "https://claude.ai/", skipped: "queue_timeout")]
        }
        XCTAssertEqual(checks.results["chatgpt"]?.status, .regionRestricted)
        XCTAssertEqual(ServiceCheckReading(result: checks.results["claude"]).word, "未检测")
        XCTAssertEqual(ServiceCheckReading(result: checks.results["claude"]).reason, "检测排队超时")
    }

    /// A core that answers 404 is not asked again; one whose catalog lacks a preset (it took the
    /// id for a host name) drops that service, not by `region_features`. A missing API (the ask
    /// throws) is no answer about the core: it does not mark it unsupported.
    func testAnOldCoreFallsBackSilentlyButAMissingAPIIsNoAnswer() async {
        let checks = ServiceChecks(defaults: defaults)
        await run(checks, look: { self.look() }) { _ in throw CancellationError() }
        XCTAssertNil(checks.unsupported, "no API: nothing learnt about the core")
        var asked = 0
        await run(checks, .manual, look: { self.look() }) { _ in asked += 1; return nil }
        XCTAssertEqual(checks.unsupported, control)
        await run(checks, .manual, look: { self.look() }) { _ in asked += 1; return nil }
        XCTAssertEqual(asked, 1)
        checks.coreChanged(control: UUID())
        XCTAssertNil(checks.unsupported, "another core is asked again")

        let other = ServiceChecks(defaults: defaults)
        await run(other, guards: ["gemini"], look: { self.look() }) { _ in [self.result("gemini", .unavailable, url: "https://gemini/")] }
        XCTAssertEqual(other.services(guards: ["gemini"]), [], "an id the core did not know is no row")
    }

    /// While one batch is out, new ones join the next; nothing is sent twice at once.
    func testOneBatchAtATime() async {
        let checks = ServiceChecks(defaults: defaults)
        var batches: [[String]] = []
        await run(checks, look: { self.look() }) { requests in
            batches.append(requests.map(\.target))
            if batches.count == 1 {
                checks.add("claude")
                // A trigger while this batch is out: it joins the next one, nothing is sent now.
                await self.run(checks, .look, look: { self.look() }) { _ in XCTFail("sent at once"); return [] }
            }
            return requests.map { _ in self.result("ChatGPT", .available) }
        }
        XCTAssertEqual(batches, [["chatgpt"], ["claude"]])
        XCTAssertTrue(checks.checking.isEmpty)
    }

    /// Review #8: the page hides (or the network fails) while a batch is out: what came due
    /// meanwhile is not sent; the gates are read again before every batch.
    func testTheGatesAreReadAgainBeforeEachBatch() async {
        let checks = ServiceChecks(defaults: defaults)
        var visible = true
        var batches: [[String]] = []
        await run(checks, look: { self.look(visible: visible) }) { requests in
            batches.append(requests.map(\.target))
            if batches.count == 1 {
                checks.add("claude")
                await self.run(checks, .look, look: { self.look() }) { _ in XCTFail("sent at once"); return [] }
                visible = false
            }
            return requests.map { _ in self.result("ChatGPT", .available) }
        }
        XCTAssertEqual(batches, [["chatgpt"]], "hidden before the next batch: not sent")
        XCTAssertNil(checks.results["claude"])
    }

    /// Review #12: what belongs to services no longer listed is forgotten.
    func testStateIsPrunedToTheList() async {
        let checks = ServiceChecks(defaults: defaults)
        await run(checks, guards: ["chatgpt", "claude"], look: { self.look() }) { requests in
            requests.map { self.result($0.target, .available, url: "https://\($0.target).example/") }
        }
        XCTAssertEqual(Set(checks.results.keys), ["chatgpt", "claude"])
        await run(checks, .look, guards: ["chatgpt"], look: { self.look() }) { _ in [] }
        XCTAssertEqual(Set(checks.results.keys), ["chatgpt"], "claude's guard is gone")
        XCTAssertEqual(Set(checks.lastAsked.keys), ["chatgpt"])
    }

    // MARK: Words

    func testEachResultHasItsWordsAndColour() {
        typealias R = ServiceCheckReading
        XCTAssertEqual(R(result: result("ChatGPT", .available)).word, "可访问")
        XCTAssertNil(R(result: result("ChatGPT", .available)).verdict, "a fine result is not coloured")
        XCTAssertEqual(R(result: result("ChatGPT", .available)).help(redact: { $0 }), "该网址有响应，不代表可以登录或播放")
        let restricted = R(result: result("ChatGPT", .regionRestricted, evidence: .init(httpStatus: 403, feature: "chatgpt.unsupported_country")))
        XCTAssertEqual(restricted.word, "地区受限"); XCTAssertEqual(restricted.verdict, .problem)
        XCTAssertEqual(restricted.help(redact: { $0 }), "", "review #10: the core's feature id is no words for people")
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
        await run(checks, guards: ["chatgpt", "claude"], look: { self.look() }) { _ in
            [self.result("ChatGPT", .regionRestricted), self.result("Claude", .timeout, url: "https://claude.ai/")]
        }
        let problems = checks.problems(checks.services(guards: ["chatgpt", "claude"]))["US 02"] ?? []
        XCTAssertEqual(ServiceCheckReading.exception(problems)?.text, "2 个服务异常")
        XCTAssertEqual(ServiceCheckReading.exception(problems)?.help, "ChatGPT 地区受限\nClaude 无法访问")
        XCTAssertEqual(ServiceCheckReading.exception(Array(problems.prefix(1)))?.text, "ChatGPT 地区受限")
    }
}
