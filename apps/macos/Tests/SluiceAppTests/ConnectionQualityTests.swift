import XCTest
@testable import SluiceApp

/// K1 on the activity page (design-notes “活动页接入 K1–K4”): the core's five-minute reading of each
/// outbound's real connections, decoded, written by `ConnectionQualityReading` only, shown on a
/// card only as an exception. Every input is injected; nothing reads this Mac's network.
final class ConnectionQualityTests: XCTestCase {
    private let base = #""up":1,"down":2,"active":0,"policies":[],"nodes":[],"history":[]"#

    func testStatsDecodeQualityAndAnOldCoreHasNone() throws {
        let old = try JSONDecoder().decode(TrafficStats.self, from: Data("{\(base)}".utf8))
        XCTAssertNil(old.quality)
        let stats = try JSONDecoder().decode(TrafficStats.self, from: Data("""
        {\(base),"quality":{
          "HK 01":{"outbound":"HK 01","total":14,"success":9,"node_failures":2,"success_rate":0.818,"connect_ms":620.5,"verdict":"problem"},
          "Proxy":{"outbound":"HK 01","total":14,"success":9,"node_failures":2,"success_rate":0.818,"connect_ms":620.5,"verdict":"problem"},
          "JP":{"outbound":"JP","total":3,"success":0,"node_failures":0,"success_rate":null,"connect_ms":null},
          "US":{"outbound":"US","total":20,"success":20,"node_failures":0,"success_rate":1,"connect_ms":120,"verdict":"brand_new"}}}
        """.utf8))
        let hk = try XCTUnwrap(stats.quality?["HK 01"])
        XCTAssertEqual(hk.targetFailures, 3)
        XCTAssertEqual(stats.quality?["Proxy"]?.outbound, "HK 01", "a group's entry is its node's")
        XCTAssertEqual(ConnectionQualityReading(quality: hk).verdict, .problem)
        XCTAssertNil(ConnectionQualityReading(quality: try XCTUnwrap(stats.quality?["JP"])).coreVerdict, "under ten: no verdict")
        XCTAssertEqual(ConnectionQualityReading(quality: try XCTUnwrap(stats.quality?["US"])).verdict, .neutral, "a newer core's name is neutral")
    }

    private func quality(_ verdict: String?, total: Int = 20, success: Int = 17, node: Int = 2, rate: Double? = 0.82, ms: Double? = 620) -> ConnectionQuality {
        ConnectionQuality(outbound: "HK 01", total: total, success: success, nodeFailures: node, successRate: rate, connectMs: ms, verdict: verdict)
    }

    func testTheReadingWritesBothFiguresAndTheCounts() {
        let reading = ConnectionQualityReading(quality: quality("attention"))
        XCTAssertEqual(reading.text, "成功率 82% · 建立耗时 620 ms")
        XCTAssertEqual(reading.exception(isDirect: false, exitFailed: false)?.0, "近 5 分钟成功率 82% · 建立耗时 620 ms")
        XCTAssertEqual(reading.exception(isDirect: false, exitFailed: false)?.1, .attention)
        XCTAssertEqual(reading.help, "成功 17 次，节点失败 2 次，目标失败 1 次。成功率不计目标失败，少于 10 次连接不作判定")
        XCTAssertEqual(ConnectionQualityReading(quality: quality(nil, total: 0, success: 0, node: 0, rate: nil, ms: nil)).text, "暂无连接")
        XCTAssertEqual(ConnectionQualityReading(quality: quality("ok", ms: nil)).text, "成功率 82%", "VM round 22: no setup time, no “—” in the sentence")
        XCTAssertEqual(ConnectionQualityReading(quality: quality(nil, total: 3, success: 0, node: 0, rate: nil, ms: nil)).text, "目标失败 3 次",
                       "only target failures: no rate to write")
    }

    /// Only attention and problem are exceptions; never DIRECT, never while the network is not
    /// proven, never on a node whose exit layer already failed.
    func testTheCardsExceptionOnlyWhenTheCoreJudgedAndTheNetworkWorks() {
        XCTAssertNil(ConnectionQualityReading(quality: quality("ok")).exception(isDirect: false, exitFailed: false))
        XCTAssertNil(ConnectionQualityReading(quality: quality(nil)).exception(isDirect: false, exitFailed: false))
        XCTAssertNil(ConnectionQualityReading(quality: quality("problem")).exception(isDirect: true, exitFailed: false))
        XCTAssertNil(ConnectionQualityReading(quality: quality("problem")).exception(isDirect: false, exitFailed: true))
        let confirming = ConnectionQualityReading(quality: quality("problem"), judged: false)
        XCTAssertNil(confirming.exception(isDirect: false, exitFailed: false))
        XCTAssertEqual(confirming.verdict, .neutral, "the inspector's reading is neutral until the network is proven")
    }

    /// Through the tracker, as the page builds the cards: the order is the exit layer's reason,
    /// the refusals, then K1; DIRECT has no K1; an unproven network writes none.
    func testTheExitFlowCarriesK1IntoTheCards() {
        let q: [String: ConnectionQuality] = ["HK": quality("problem"), "JP": quality("attention"), "DIRECT": quality("problem")]
        func cards(judged: Bool, problem: (node: String?, reason: String)? = nil) -> [String: [String]] {
            var t = ExitFlowTracker()
            var m = ExitFlowModel()
            for second in 0..<6 {
                let bytes = UInt64(second + 1) * 300_000
                let conns: [ExitFlowTracker.Connection] = [
                    .init(id: 1, app: "a", policy: "Proxy", chain: ["Proxy"], outbound: "HK", up: 0, down: bytes),
                    .init(id: 2, app: "b", policy: "JP", chain: ["JP"], outbound: "JP", up: 0, down: bytes),
                    .init(id: 3, app: "c", policy: "DIRECT", chain: ["DIRECT"], outbound: "DIRECT", up: 0, down: bytes),
                ]
                m = t.update(.init(now: Date(timeIntervalSince1970: 1_800_000_000 + Double(second)), connections: conns, defaultNode: "HK",
                                   exitProblem: problem, quality: q, networkJudged: judged))
            }
            XCTAssertEqual(Set(m.exits.map(\.id)), ["HK", "JP", "DIRECT"])
            return Dictionary(uniqueKeysWithValues: m.exits.map { ($0.id, ExitFlowCard.exceptions($0).map(\.0)) })
        }
        let shown = cards(judged: true)
        XCTAssertEqual(shown["JP"], ["近 5 分钟成功率 82% · 建立耗时 620 ms"])
        XCTAssertEqual(shown["HK"], ["近 5 分钟成功率 82% · 建立耗时 620 ms"])
        XCTAssertEqual(shown["DIRECT"] ?? [], [])
        XCTAssertEqual(cards(judged: false).values.flatMap { $0 }, [], "confirming or a network failure: no K1")
        XCTAssertEqual(cards(judged: true, problem: (node: nil, reason: "连接超时"))["HK"], ["连接超时"], "the exit layer already says it")
    }

    /// VM round 21: a node that refuses every connection carries no traffic, yet it is the one
    /// K1 flags. Its attempts (failed ones only here) give it a card at 0 B/s with the K1 line,
    /// which leaves after the usual hold once the attempts stop.
    func testANodeWithOnlyFailedAttemptsGetsACardWithK1() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        var dead = Connection(id: 1, time: "", proto: "TCP", target: "a.test:443", policy: "Dead", rule: "FINAL", outbound: "Dead",
                              process: nil, src: nil, startMs: Int64(t.timeIntervalSince1970 * 1000) - 3000)
        dead.endMs = dead.startMs + 2000
        dead.failure = .init(code: .refused, stage: .node); dead.classifiesFailures = true
        let attempts = ExitFlowTracker.Input.attempts([dead], now: t)
        XCTAssertEqual(attempts["Dead"], Date(timeIntervalSince1970: Double(dead.endMs!) / 1000))
        var tracker = ExitFlowTracker()
        func look(_ second: Double, _ attempts: [String: Date]) -> ExitFlowModel {
            tracker.update(.init(now: t.addingTimeInterval(second), connections: [], defaultNode: "HK",
                                 quality: ["Dead": quality("problem", success: 0, node: 12, rate: 0, ms: nil)], attempts: attempts))
        }
        let card = look(0, attempts).exits.first { $0.id == "Dead" }
        XCTAssertEqual(card?.rate, 0)
        XCTAssertEqual(card.map(ExitFlowCard.exceptions)?.map(\.0), ["近 5 分钟成功率 0%"])
        XCTAssertNotNil(look(30, attempts).exits.first { $0.id == "Dead" }, "held while within the minute")
        XCTAssertNil(look(130, [:]).exits.first { $0.id == "Dead" }, "gone after the hold")
    }

    /// No K1 bound is written in Swift: the verdict is the core's (`stats::quality`).
    func testNoK1ThresholdInSwift() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/SluiceApp")
        let compare = try NSRegularExpression(pattern: #"(successRate|connectMs|nodeFailures|\.success\b)[^\n]*(<|>|<=|>=)\s*[0-9]"#)
        var offenders: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: sources.path) where name.hasSuffix(".swift") {
            let text = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
            guard text.contains("ConnectionQuality") else { continue }
            for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let l = String(line)
                if compare.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)) != nil { offenders.append("\(name):\(i + 1)") }
            }
        }
        XCTAssertEqual(offenders, [])
    }

    /// Both rebuilds of the stats keep `quality`: the stats poll (`sampleStats`) and each rate
    /// tick (`recordRates`, once a second; before the fix it cleared the readings every second).
    @MainActor func testQualitySurvivesTheStatsPollAndEachRateTick() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatsStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let core = Core()
        await core.sampleStats(APIClient(port: 6170, session: session))
        XCTAssertEqual(core.stats?.quality?["HK"]?.verdict, "attention", "read by the stats poll")
        XCTAssertNil(core.stats?.quality?["Broken"], "an entry of a new shape is dropped alone")
        for second in 1...3 {
            core.recordRates(up: 10, down: 20, traffic: Traffic(up: UInt64(second) * 10, down: UInt64(second) * 20, active: 1),
                             at: Date(timeIntervalSince1970: 1_800_000_000 + Double(second)))
        }
        XCTAssertEqual(core.stats?.quality?["HK"]?.success, 9, "kept across rate ticks")
    }

    // MARK: The exit check on page open

    func testTheExitCheckIsAskedOnlyWhileTheExitIsUnknownOverANetworkThatWorks() {
        func shown(_ exit: CoreNetworkPath.State, verdict: CoreNetworkPath.Verdict = .init(layer: nil, state: .ok)) -> NetworkVerdictPresentation {
            let layers = [CoreNetworkPath.Report(layer: .link, state: .ok), .init(layer: .captive, state: .ok),
                          .init(layer: .internet, state: .ok), .init(layer: .exit, state: exit)]
            return .make(running: true, path: .init(generation: 1, verdict: verdict, layers: layers), connectivity: nil, link: true)
        }
        XCTAssertTrue(shown(.unknown).wantsExitCheck)
        XCTAssertFalse(shown(.ok).wantsExitCheck)
        XCTAssertFalse(shown(.unknown, verdict: .init(layer: .internet, state: .unknown)).wantsExitCheck, "not while confirming")
        XCTAssertFalse(NetworkVerdictPresentation.make(running: true, path: nil, connectivity: nil, link: true).wantsExitCheck)
    }

    func testTheDemandIsSpacedPerCoreAndStopsForACoreWithoutIt() {
        var demand = ExitCheckDemand()
        let a = UUID(), b = UUID(), t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(demand.allows(control: a, now: t))
        demand.asked(control: a, now: t)
        XCTAssertFalse(demand.allows(control: a, now: t.addingTimeInterval(119)))
        XCTAssertTrue(demand.allows(control: a, now: t.addingTimeInterval(120)))
        XCTAssertTrue(demand.allows(control: b, now: t.addingTimeInterval(1)), "another core")
        demand.unsupported(control: b)
        XCTAssertFalse(demand.allows(control: b, now: t.addingTimeInterval(9999)), "a 404 is remembered for that core")
    }

    @MainActor func testTheCoreAsksOnceAndAnOldCoreFallsBackSilently() async {
        let core = Core()
        core.state = .running
        let layers = [CoreNetworkPath.Report(layer: .link, state: .ok), .init(layer: .captive, state: .ok),
                      .init(layer: .internet, state: .ok), .init(layer: .exit, state: .unknown)]
        core.corePath = CoreNetworkPath(generation: 1, verdict: .init(layer: nil, state: .ok), layers: layers)
        var asked = 0
        core.exitCheckOverride = { asked += 1; return nil }
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        await core.demandExitCheck(now: t)
        await core.demandExitCheck(now: t.addingTimeInterval(500))
        XCTAssertEqual(asked, 1, "a core without the endpoint (404) is not asked again")
        XCTAssertEqual(core.corePath?.report(.exit)?.state, .unknown, "nothing changed")
    }
}

/// Answers `/v1/stats` with a quality map that has one entry of an unknown shape.
private final class StatsStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let body = #"{"up":1,"down":2,"active":0,"policies":[],"nodes":[],"history":[],"quality":{"HK":{"outbound":"HK","total":12,"success":9,"node_failures":1,"success_rate":0.9,"connect_ms":350,"verdict":"attention"},"Broken":{"outbound":7}}}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Review #8 and #13 with a core that has no API (a config without `api-listen`): a missing API
/// is no answer about the core, so nothing is marked unsupported; a hidden window asks nothing.
@MainActor final class CoreWithoutAPITests: XCTestCase {
    private func core() throws -> (Core, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("base.conf")
        try "[General]\n[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "CoreWithoutAPITests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defaults.set(false, forKey: "autoStart")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        core.state = .running
        let layers = [CoreNetworkPath.Report(layer: .link, state: .ok), .init(layer: .captive, state: .ok),
                      .init(layer: .internet, state: .ok), .init(layer: .exit, state: .unknown)]
        core.corePath = CoreNetworkPath(generation: 1, verdict: .init(layer: nil, state: .ok), layers: layers)
        return (core, { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) })
    }

    func testAMissingAPIMarksNothingUnsupported() async throws {
        let (core, cleanup) = try core(); defer { cleanup() }
        XCTAssertNil(core.api)
        await core.demandExitCheck()
        XCTAssertTrue(core.exitCheckDemand.allows(control: core.controlGeneration, now: Date().addingTimeInterval(ExitCheckDemand.spacing)),
                      "not remembered as a core without the exit check")
        await core.refreshDNSPrivacy()
        XCTAssertNil(core.dnsPrivacyUnsupported)
        core.observeActiveConnections(true, source: "activity")
        await core.checkServices(.manual)
        XCTAssertNil(core.serviceChecks.unsupported)
    }

    func testAHiddenWindowAsksForNoExitCheck() async throws {
        let (core, cleanup) = try core(); defer { cleanup() }
        var asked = 0
        core.exitCheckOverride = { asked += 1; return nil }
        core.setWindowVisible(false)
        await core.demandExitCheck()
        XCTAssertEqual(asked, 0)
        core.setWindowVisible(true)
        await core.demandExitCheck()
        XCTAssertEqual(asked, 1)
    }
}
