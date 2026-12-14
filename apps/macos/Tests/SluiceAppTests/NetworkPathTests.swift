import XCTest
@testable import SluiceApp

/// Stage 2a of “网络结论的归属” (docs/design-notes.md): the app decodes the core's network
/// path, words it in one model, and lets only the core's verdict drive the phase, the
/// notices and recovery. Every input is injected; nothing here touches the network.
final class NetworkPathTests: XCTestCase {
    typealias Path = CoreNetworkPath

    // MARK: Contract with the core

    /// `resources/network-path.txt`, which the core's own test checks against its tables.
    private func contract() throws -> [String: [String]] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("resources/network-path.txt")
        var sections: [String: [String]] = [:], current = ""
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("#") { continue }
            if text.hasPrefix("[") { current = String(text.dropFirst().dropLast()); sections[current] = []; continue }
            sections[current, default: []].append(text)
        }
        return sections
    }

    /// The same check as K1's 300/500 ms: the app's tables are the file's, name for name and
    /// in order. Removing or adding a line on either side fails here.
    func testThePathTablesMatchTheCoreContract() throws {
        let listed = try contract()
        XCTAssertEqual(Set(listed.keys), ["layer", "state", "source", "code"])
        XCTAssertEqual(Path.Layer.allCases.map(\.rawValue), listed["layer"])
        XCTAssertEqual(Path.State.allCases.map(\.rawValue), listed["state"])
        XCTAssertEqual(Path.Source.allCases.map(\.rawValue), listed["source"])
        XCTAssertEqual(Path.Code.allCases.map(\.rawValue), listed["code"])
        // Every name has its words (the switches are exhaustive; none may fall back to the raw name).
        for code in Path.Code.allCases { XCTAssertFalse(NetworkVerdictPresentation.reasonText(code).contains("."), code.rawValue) }
        for source in Path.Source.allCases { XCTAssertFalse(NetworkVerdictPresentation.sourceName(source).contains("_"), source.rawValue) }
    }

    func testStatusEventAndCheckAnswerDecode() throws {
        let path = """
        {"generation":12,"verdict":{"layer":"exit","state":"failed"},"layers":[
         {"layer":"link","state":"ok","since_ms":1,"source":"dynamic_store"},
         {"layer":"captive","state":"ok","since_ms":1,"source":"direct_http"},
         {"layer":"internet","state":"ok","since_ms":1,"source":"own_connection"},
         {"layer":"exit","state":"failed","since_ms":2,"source":"quality","code":"connection.timeout","stage":"node","node":"HK 01"}]}
        """
        let status = try JSONDecoder().decode(CoreStatus.self, from: Data("""
        {"pid":1,"uid":0,"enhanced_mode":false,"config":"/x","ready":true,
         "connectivity":{"state":"online","generation":12,"settled":true,"dark_wake":false,"ready":false},"path":\(path)}
        """.utf8))
        XCTAssertEqual(status.connectivity?.ready, false)
        let decoded = try XCTUnwrap(status.path)
        XCTAssertEqual(decoded.generation, 12)
        XCTAssertEqual(decoded.verdict, .init(layer: .exit, state: .failed))
        XCTAssertEqual(decoded.report(.exit), .init(layer: .exit, state: .failed, source: .quality, code: .timeout, node: "HK 01", sinceMs: 2))
        let event = try JSONDecoder().decode(CoreConnectivityEvent.self, from: Data(#"{"state":"online","generation":12,"path":\#(path)}"#.utf8))
        XCTAssertEqual(event.path, decoded)
        // An old core: no path, no ready; the gate falls back to settled.
        let old = try JSONDecoder().decode(CoreStatus.self, from: Data("""
        {"pid":1,"uid":0,"enhanced_mode":false,"config":"/x","connectivity":{"state":"connected","generation":3,"settled":true}}
        """.utf8))
        XCTAssertNil(old.path)
        XCTAssertTrue(Core.coreAllowsBackground(try XCTUnwrap(old.connectivity)))
        XCTAssertFalse(Core.coreAllowsBackground(try XCTUnwrap(status.connectivity)), "ready closes the gate though settled holds")
        XCTAssertFalse(Core.coreAllowsBackground(.init(state: "online", generation: 1, settled: true, darkWake: true, ready: true)))
    }

    /// A newer core may add names; they read as unknown, never as a failure or a decoding error.
    func testUnknownNamesFromANewerCoreAreUnknownNotFailures() throws {
        let path = try JSONDecoder().decode(Path.self, from: Data("""
        {"generation":1,"verdict":{"layer":"satellite","state":"failed"},"layers":[
         {"layer":"link","state":"wobbly","since_ms":0,"source":"carrier_pigeon","code":"network.new_thing"},
         {"layer":"satellite","state":"failed","since_ms":0,"source":"x"}]}
        """.utf8))
        XCTAssertEqual(path.verdict, .init(layer: nil, state: .unknown))
        XCTAssertEqual(path.layers, [.init(layer: .link, state: .unknown, source: nil, code: nil, node: nil, sinceMs: 0)])
        XCTAssertEqual(NetworkVerdictPresentation.make(running: true, path: path, connectivity: nil, link: true).conclusion, .confirming(nil))
    }

    // MARK: The presentation model

    static func path(_ generation: UInt64 = 1, verdict: Path.Verdict, _ states: [Path.Layer: Path.State] = [:],
                     code: Path.Code? = nil, node: String? = nil) -> Path {
        let sources: [Path.Layer: Path.Source] = [.link: .dynamicStore, .captive: .directHTTP, .internet: .ownConnection, .exit: .quality]
        return Path(generation: generation, verdict: verdict, layers: Path.Layer.allCases.map { layer in
            let state = states[layer] ?? (verdict.layer == layer ? verdict.state : .ok)
            return .init(layer: layer, state: state, source: sources[layer], code: state == .failed ? code : nil,
                         node: layer == .exit ? node : nil, sinceMs: 0)
        })
    }

    func testEachVerdictHasOneConclusionAndOnlyLayersOneToThreeAreTheNetwork() {
        func show(_ verdict: Path.Verdict, code: Path.Code? = nil, node: String? = nil) -> NetworkVerdictPresentation {
            .make(running: true, path: Self.path(verdict: verdict, code: code, node: node), connectivity: nil, link: true)
        }
        let rows: [(Path.Verdict, String, NetworkVerdictPresentation.Severity, Bool, String?)] = [
            (.init(layer: nil, state: .ok), "网络正常", .normal, false, nil),
            (.init(layer: .link, state: .failed), "网络已断开", .waiting, true, "等待联网"),
            (.init(layer: .captive, state: .failed), "需要网页认证", .waiting, true, "需要网页认证"),
            (.init(layer: .internet, state: .failed), "外网不可达", .waiting, true, "外网不可达"),
            (.init(layer: .exit, state: .failed), "出口异常", .exitProblem, false, nil),
            (.init(layer: .internet, state: .unknown), "正在确认联网", .confirming, false, nil),
        ]
        for (verdict, title, severity, down, waiting) in rows {
            let shown = show(verdict)
            XCTAssertEqual(shown.title, title, "\(verdict)")
            XCTAssertEqual(shown.severity, severity, title)
            XCTAssertEqual(shown.networkDown, down, title)
            XCTAssertEqual(shown.waitingTitle, waiting, title)
            XCTAssertEqual(shown.origin, .core)
            XCTAssertEqual(shown.evidence.count, 4, "every layer is shown as evidence")
        }
        XCTAssertEqual(show(.init(layer: nil, state: .ok)).basis, "已联网，无待处理的问题")
        let exit = show(.init(layer: .exit, state: .failed), code: .timeout, node: "HK 01")
        XCTAssertEqual(exit.basis, "节点 HK 01 连接超时")
        XCTAssertEqual(exit.basisHelp, "出口层 · 经出口的连接")
        let internet = show(.init(layer: .internet, state: .failed), code: .internetSilent)
        XCTAssertEqual(internet.basis, "公网探测无响应")
        XCTAssertEqual(internet.basisHelp, "外网层 · Sluice 的连接")
        XCTAssertNotEqual(internet.basis, "已联网，无待处理的问题", "“已联网” only when every layer is fine")
    }

    /// 9.4 “依据用语”: every code the core sends (resources/network-path.txt) has its sentence for
    /// the layer that sends it; none falls through to the layer's catch-all or shows a code.
    func testEveryFailureCodeHasItsSentence() {
        typealias P = NetworkVerdictPresentation
        XCTAssertEqual(P.failureText(layer: .link, code: .noRouter, node: nil), "未连接到路由器（无默认网关）")
        XCTAssertEqual(P.failureText(layer: .captive, code: .captiveRedirect, node: nil), "联网检测被重定向至登录页")
        XCTAssertEqual(P.failureText(layer: .captive, code: .captiveRewrite, node: nil), "联网检测页面被替换")
        XCTAssertEqual(P.failureText(layer: .internet, code: .internetSilent, node: nil), "公网探测无响应")
        let exits: [Path.Code] = [.failed, .connect, .handshake, .authentication, .denied, .refused, .unreachable, .timeout, .dns, .tls]
        XCTAssertEqual(Set(exits).union([.noRouter, .captiveRedirect, .captiveRewrite, .internetSilent]), Set(Path.Code.allCases),
                       "a new code needs its sentence here and in 9.4")
        for code in exits {
            let named = P.failureText(layer: .exit, code: code, node: "HK 01")
            XCTAssertTrue(named.contains("HK 01"), named)
            XCTAssertNotEqual(named, "节点 HK 01 不可用", "\(code) falls through")
            XCTAssertFalse(P.failureText(layer: .exit, code: code, node: nil).contains("%@"))
            XCTAssertFalse(named.hasSuffix("。"), named)
        }
        XCTAssertEqual(P.failureText(layer: .exit, code: .timeout, node: nil), "出口节点连接超时")
        XCTAssertEqual(P.failureText(layer: .exit, code: .connect, node: nil), "无法连接出口节点")
    }

    // MARK: K4 connection failures

    /// `resources/connection-failure-codes.txt` names the codes a connection's `failure` carries;
    /// the app decodes them through `CoreNetworkPath.Code`. Every listed name must decode to its
    /// own code, and every connection code the app knows must be listed: deleting a line fails.
    func testConnectionFailureCodesMatchTheCoreList() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("resources/connection-failure-codes.txt")
        let listed = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let known = Path.Code.allCases.map(\.rawValue).filter { $0.hasPrefix("connection.") }
        XCTAssertEqual(listed, known, "the app's connection codes are the core's list, in order")
        for name in listed {
            XCTAssertEqual(ConnectionFailure(code: name, stage: "node")?.code.rawValue, name, name)
        }
    }

    /// Each code at each stage has its words: the node's name the node, the target's do not.
    func testConnectionFailureWordsByStage() {
        typealias P = NetworkVerdictPresentation
        let node: [Path.Code: String] = [.timeout: "节点连接超时", .refused: "节点拒绝连接", .unreachable: "节点地址不可达",
                                         .dns: "节点域名解析失败", .tls: "节点 TLS 握手失败", .failed: "节点连接失败",
                                         .connect: "无法连接节点", .handshake: "代理握手失败", .authentication: "节点认证失败", .denied: "节点拒绝转发"]
        let direct: [Path.Code: String] = [.timeout: "连接超时", .refused: "连接被拒绝", .unreachable: "地址不可达", .dns: "域名解析失败",
                                           .tls: "TLS 握手失败", .failed: "连接失败", .connect: "无法连接目标", .handshake: "目标握手失败",
                                           .authentication: "认证失败", .denied: "目标拒绝访问"]
        let codes = Path.Code.allCases.filter { $0.rawValue.hasPrefix("connection.") }
        XCTAssertEqual(Set(node.keys), Set(codes)); XCTAssertEqual(Set(direct.keys), Set(codes))
        for code in codes {
            XCTAssertEqual(P.connectionFailureText(.init(code: code, stage: .node), viaNode: true), node[code], code.rawValue)
            XCTAssertEqual(P.connectionFailureText(.init(code: code, stage: .target), viaNode: false), direct[code], code.rawValue)
            XCTAssertFalse(P.connectionFailureText(.init(code: code, stage: .target), viaNode: true).contains("节点"), code.rawValue)
        }
        XCTAssertEqual(P.connectionFailureText(.init(code: .refused, stage: .target), viaNode: true), "目标拒绝连接")
        XCTAssertEqual(P.connectionFailureText(.init(code: .unreachable, stage: .target), viaNode: true), "目标地址不可达")
    }

    /// The pair decodes from a connection; a newer code or stage is a plain failure at the target,
    /// and a core older than K4 (no fields) gives none.
    func testConnectionFailureDecodesAndUnknownNamesReadAsAPlainFailure() throws {
        func decode(_ extra: String) throws -> Connection {
            try JSONDecoder().decode(Connection.self, from: Data(#"{"id":1,"time_ms":1,"network":"tcp","target":"a.test:443","policy":"P","rule":"FINAL","outbound":"HK"\#(extra)}"#.utf8))
        }
        XCTAssertEqual(try decode(#","failure":"connection.timeout","failure_stage":"node""#).failure, .init(code: .timeout, stage: .node))
        XCTAssertEqual(try decode(#","failure":"connection.brand_new","failure_stage":"elsewhere""#).failure, .init(code: .failed, stage: .target))
        XCTAssertEqual(try decode(#","failure":"network.no_router","failure_stage":"node""#).failure, .init(code: .failed, stage: .node))
        XCTAssertNil(try decode("").failure)
    }

    /// Row “网络未证实时节点失败”: the core's verdict is confirming; the node's failure is evidence only.
    func testANodeFailureWhileTheNetworkIsUnprovenIsNotAnExitProblem() {
        let path = Self.path(verdict: .init(layer: .internet, state: .unknown), [.internet: .unknown, .exit: .failed],
                             code: .timeout, node: "HK 01")
        let shown = NetworkVerdictPresentation.make(running: true, path: path, connectivity: nil, link: true)
        XCTAssertEqual(shown.conclusion, .confirming(.internet))
        XCTAssertEqual(shown.basis, "正在检测链路、网页认证与外网")
        XCTAssertFalse(shown.networkDown)
        XCTAssertEqual(shown.evidence.last?.state, .failed)
    }

    /// Rows “内核停止” and “旧内核”: only the link, and the source says where it comes from.
    func testWithoutTheCoreOrWithAnOldCoreOnlyTheLinkIsShownWithItsSource() {
        let stopped = NetworkVerdictPresentation.make(running: false, path: Self.path(verdict: .init(layer: .exit, state: .failed)),
                                                      connectivity: nil, link: true)
        XCTAssertEqual(stopped.conclusion, .linkConnected, "a stale core path is not shown once the core stopped")
        XCTAssertEqual(stopped.originText, "系统报告，Sluice 未运行")
        XCTAssertEqual(stopped.basis, "系统报告，Sluice 未运行")
        XCTAssertTrue(stopped.evidence.isEmpty)
        let offline = NetworkVerdictPresentation.make(running: false, path: nil, connectivity: nil, link: false)
        XCTAssertEqual(offline.title, "网络已断开")
        XCTAssertEqual(offline.basis, "系统报告无可用网络，Sluice 未运行")
        XCTAssertEqual(offline.basisHelp, "链路层 · 系统报告，Sluice 未运行")
        XCTAssertEqual(NetworkVerdictPresentation.make(running: false, path: nil, connectivity: nil, link: nil).conclusion, .linkUnknown)

        let legacy = NetworkVerdictPresentation.make(running: true, path: nil,
                                                     connectivity: .init(state: "online", generation: 2, settled: true), link: false)
        XCTAssertEqual(legacy.conclusion, .linkConnected, "an old core's online is the link only, never “网络正常”")
        XCTAssertEqual(legacy.origin, .legacyCore)
        XCTAssertEqual(legacy.basis, "内核版本较旧，仅报告链路层")
        XCTAssertEqual(NetworkVerdictPresentation.make(running: true, path: nil, connectivity: .init(state: "offline", generation: 2, settled: false),
                                                       link: true).conclusion, .disconnected)
        let silent = NetworkVerdictPresentation.make(running: true, path: nil, connectivity: nil, link: true)
        XCTAssertEqual(silent.origin, .systemCoreSilent)
    }

    // MARK: The phase, notices and recovery (Core)

    @MainActor private func withCore(_ body: (Core, () -> [Core.NetworkReaction]) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("test.conf")
        try "[General]\nhttp-listen = 127.0.0.1:6152\n[Rule]\nFINAL,REJECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "NetworkPath.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        core.networkNoticeGraceOverride = 0
        var reactions: [Core.NetworkReaction] = []
        core.networkReactionOverride = { reactions.append($0) }
        try await body(core, { reactions })
    }

    @MainActor private func notices(_ core: Core) async -> [String] {
        await core.networkNoticeTask?.value
        return core.events.items.filter { $0.notice.subject == "connectivity" }.map(\.title)
    }

    /// Row “单个节点坏，直连正常”: the exit's problem, never a network notice.
    @MainActor func testAFailedNodeSendsNoNetworkNotice() async throws {
        try await withCore { core, reactions in
            core.previewState(.running)
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(verdict: .init(layer: .exit, state: .failed), code: .refused, node: "HK 01"))
            XCTAssertEqual(core.networkVerdict.conclusion, .exitFailed)
            XCTAssertFalse(core.networkVerdict.networkDown)
            XCTAssertFalse(core.networkWasDown, "a failed exit is no outage of the network")
            let shown = await notices(core)
            XCTAssertEqual(shown, [])
            XCTAssertEqual(reactions(), [])
        }
    }

    /// The notice and the notification list's current item say the verdict in its words
    /// (`NetworkVerdictPresentation`): each state of the table that is the network's own
    /// announces once with the conclusion as title and the basis as reason; “正在确认联网” and a
    /// failed exit announce nothing; the network working again posts “网络已恢复”.
    @MainActor func testEachNetworkStateIsAnnouncedInTheVerdictsWords() async throws {
        let down: [(Path.Verdict, Path.Code?, String, String)] = [
            (.init(layer: .link, state: .failed), .noRouter, "网络已断开", "未连接到路由器（无默认网关）"),
            (.init(layer: .captive, state: .failed), .captiveRedirect, "需要网页认证", "联网检测被重定向至登录页"),
            (.init(layer: .internet, state: .failed), .internetSilent, "外网不可达", "公网探测无响应"),
        ]
        for (verdict, code, title, basis) in down {
            try await withCore { core, _ in
                core.previewState(.running)
                core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: nil, state: .ok)))
                core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: verdict, code: code))
                await core.networkNoticeTask?.value
                let shown = core.events.items.filter { $0.notice.subject == "connectivity" }
                XCTAssertEqual(shown.map(\.title), [L(title)])
                XCTAssertEqual(shown.first?.notice.reason, L(basis))
                let current = NoticeStrip.standingItems(core: core).first { $0.id == "network-health" }
                XCTAssertEqual(current?.title, L(title))
                XCTAssertEqual(current?.hint, L(basis))
                XCTAssertEqual(current?.action == nil, verdict.layer == .link, "“重新检测” asks the core unless there is no link")
                // Still confirming after the outage: no “已恢复” yet, the notice stays.
                core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: .internet, state: .unknown), [.internet: .unknown]))
                XCTAssertEqual(core.events.items.filter { $0.notice.subject == "connectivity" }.map(\.title), [L(title)])
                XCTAssertNil(NoticeStrip.standingItems(core: core).first { $0.id == "network-health" }, "confirming is not the network down")
                core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: nil, state: .ok)))
                XCTAssertEqual(core.events.items.filter { $0.notice.subject == "connectivity" }.map(\.title), [L("网络已恢复")])
                XCTAssertEqual(core.events.items.first { $0.notice.subject == "connectivity" }?.notice.reason, L("正在重新验证守护出口"))
            }
        }
        // “出口异常” and “正在确认联网”: no network notice at all.
        for verdict in [Path.Verdict(layer: .exit, state: .failed), Path.Verdict(layer: .internet, state: .unknown)] {
            try await withCore { core, _ in
                core.previewState(.running)
                core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: nil, state: .ok)))
                core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: verdict, verdict.state == .unknown ? [verdict.layer!: .unknown] : [:], code: .timeout, node: "HK 01"))
                await core.networkNoticeTask?.value
                XCTAssertTrue(core.events.items.filter { $0.notice.subject == "connectivity" }.isEmpty)
                XCTAssertNil(NoticeStrip.standingItems(core: core).first { $0.id == "network-health" })
            }
        }
    }

    /// Rows “已联网 → 上游断” and “外网不通 → 恢复”: one notice, “已恢复” after; the guard
    /// rechecks, takeover recovery does not run.
    @MainActor func testAnInternetOutageIsAnnouncedOnceAndItsRecoveryNeverStartsTakeoverRecovery() async throws {
        try await withCore { core, reactions in
            core.previewState(.running)
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: nil, state: .ok)))
            for _ in 0..<3 {
                core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: .internet, state: .failed), code: .internetSilent))
            }
            XCTAssertEqual(core.networkVerdict.conclusion, .internetDown)
            let lost = await notices(core)
            XCTAssertEqual(lost, [L("外网不可达")])
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: nil, state: .ok)))
            let back = await notices(core)
            XCTAssertEqual(back, [L("网络已恢复")])
            XCTAssertEqual(reactions(), [.recovered], "the guard rechecks; no new generation, so no takeover recovery")
        }
    }

    /// Rule 6: takeover recovery follows the generation, once per new generation, and an older
    /// generation's late reading is dropped.
    @MainActor func testOnlyANewGenerationStartsTakeoverRecovery() async throws {
        try await withCore { core, reactions in
            core.previewState(.running)
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(7, verdict: .init(layer: .internet, state: .unknown), [.internet: .unknown]))
            XCTAssertEqual(reactions(), [], "the first reading is the baseline")
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(7, verdict: .init(layer: nil, state: .ok)))
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(8, verdict: .init(layer: .link, state: .failed), code: .noRouter))
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(8, verdict: .init(layer: .link, state: .failed), code: .noRouter))
            XCTAssertEqual(reactions(), [.newGeneration(announce: true)])
            XCTAssertEqual(core.linkUp, false, "the core's link layer is the link")
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(7, verdict: .init(layer: nil, state: .ok)))
            XCTAssertEqual(core.networkVerdict.conclusion, .disconnected, "a late reading of the old generation is dropped")
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(9, verdict: .init(layer: .captive, state: .unknown), [.captive: .unknown, .internet: .unknown]))
            XCTAssertEqual(core.networkVerdict.conclusion, .confirming(.captive))
            XCTAssertTrue(core.networkWasDown, "after an outage, confirming keeps it until the network works")
            XCTAssertEqual(reactions(), [.newGeneration(announce: true), .newGeneration(announce: true)], "no notice was out yet")
        }
    }

    /// A new network after an announced outage: one notice says the guard is checked again
    /// (“网络已恢复，正在重新验证守护出口”), not that and “网络已变化，正在复查守护出口” as well
    /// (seen in the test VM, link down and up again).
    @MainActor func testANewNetworkAfterAnAnnouncedOutageLeavesTheRecheckToTheRecoveryNotice() async throws {
        try await withCore { core, reactions in
            core.previewState(.running)
            core.networkNoticeGraceOverride = 0
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(4, verdict: .init(layer: nil, state: .ok)))
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(4, verdict: .init(layer: .link, state: .failed), code: .noRouter))
            let lost = await notices(core)
            XCTAssertEqual(lost, [L("网络已断开")])
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: .captive, state: .unknown), [.captive: .unknown, .internet: .unknown]))
            XCTAssertEqual(reactions(), [.newGeneration(announce: false)])
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(5, verdict: .init(layer: nil, state: .ok)))
            let back = await notices(core)
            XCTAssertEqual(back, [L("网络已恢复")])
            XCTAssertEqual(core.events.items.first { $0.notice.subject == "connectivity" }?.notice.reason, L("正在重新验证守护出口"))
        }
    }

    /// Design problem 4: no check result starts takeover recovery. “重新检测” asks the core;
    /// its answer is applied, never as a new network.
    @MainActor func testNoCheckResultStartsTakeoverRecovery() async throws {
        try await withCore { core, reactions in
            core.previewState(.running)
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(3, verdict: .init(layer: .internet, state: .failed)))
            XCTAssertEqual(core.networkVerdict.conclusion, .internetDown)
            await core.requestNetworkCheck { Self.path(3, verdict: .init(layer: nil, state: .ok)) }
            XCTAssertEqual(core.networkVerdict.conclusion, .normal)
            XCTAssertFalse(reactions().contains { if case .newGeneration = $0 { true } else { false } })
            XCTAssertEqual(core.lastNetworkChangeAt, .distantPast)
        }
    }

    /// Row “内核停止（用户操作）” and decision 3: a core that leaves `.running` takes its verdict
    /// with it; only the system's link is left, marked as the system's report. A notice about
    /// the core's verdict is withdrawn, not answered with “网络已恢复”. Without a core
    /// “重新检测” has nothing to ask and checks nothing itself.
    @MainActor func testAStoppedCoreLeavesOnlyTheSystemsLink() async throws {
        try await withCore { core, reactions in
            core.physicalNetworkAvailabilityChanged(true)
            core.previewState(.running)
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(2, verdict: .init(layer: .internet, state: .failed), code: .internetSilent))
            let lost = await notices(core)
            XCTAssertEqual(lost, [L("外网不可达")])
            core.previewState(.stopped)
            core.coreLeftRunning()
            XCTAssertNil(core.corePath)
            XCTAssertNil(core.coreConnectivity)
            XCTAssertFalse(core.coreOwnsTheNetwork)
            XCTAssertEqual(core.networkVerdict.conclusion, .linkConnected, "the link is up; Sluice no longer judges beyond it")
            // The core's last link layer is not the link for good: the system's report, kept
            // while the core ran, takes over when it stops.
            core.previewState(.running)
            core.receiveCoreNetwork(connectivity: nil, path: Self.path(3, verdict: .init(layer: nil, state: .ok)))
            core.systemLink = false
            core.previewState(.stopped)
            core.coreLeftRunning()
            XCTAssertEqual(core.networkVerdict.conclusion, .disconnected, "the link went while the core ran")
            core.systemLink = true
            core.physicalNetworkAvailabilityChanged(true)
            XCTAssertFalse(core.networkWasDown)
            XCTAssertEqual(core.networkVerdict.originText, "系统报告，Sluice 未运行")
            let after = await notices(core)
            XCTAssertEqual(after, [], "withdrawn, not “网络已恢复”")
            await core.recheckNetwork()
            XCTAssertFalse(core.networkChecking)
            XCTAssertEqual(core.networkVerdict.conclusion, .linkConnected)
            core.physicalNetworkAvailabilityChanged(false)
            XCTAssertEqual(core.networkVerdict.conclusion, .disconnected)
            XCTAssertEqual(reactions(), [])
        }
    }

    /// Old cores: one that sends no reading leaves the link to the system's report; one older
    /// than the path states the link in `connectivity`, and nothing waits for a check that no
    /// longer runs.
    @MainActor func testOldCoresGiveTheLinkAlone() async throws {
        try await withCore { core, _ in
            core.previewState(.running)
            core.physicalNetworkAvailabilityChanged(true)
            core.receiveCoreNetwork(connectivity: nil, path: nil)
            XCTAssertEqual(core.networkVerdict.conclusion, .linkConnected)
            XCTAssertEqual(core.networkVerdict.origin, .systemCoreSilent)
            core.physicalNetworkAvailabilityChanged(false)
            XCTAssertEqual(core.networkVerdict.conclusion, .disconnected)
            core.physicalNetworkAvailabilityChanged(true)
            XCTAssertEqual(core.networkVerdict.conclusion, .linkConnected, "no app check runs while a core runs, so the link alone decides")
            core.receiveCoreNetwork(connectivity: .init(state: "offline", generation: 1, settled: false), path: nil)
            XCTAssertEqual(core.networkVerdict.conclusion, .disconnected)
            XCTAssertEqual(core.linkUp, false)
            core.physicalNetworkAvailabilityChanged(true)
            XCTAssertEqual(core.linkUp, false, "the system's report does not speak over the core's")
            core.receiveCoreNetwork(connectivity: .init(state: "online", generation: 1, settled: true), path: nil)
            XCTAssertEqual(core.networkVerdict.conclusion, .linkConnected)
            XCTAssertEqual(core.networkVerdict.origin, .legacyCore)
        }
    }

    /// The app's code reaches takeover recovery from the network monitor in one place only.
    func testTakeoverRecoveryFollowsTheGenerationInOnePlace() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/SluiceApp/NetworkReading.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let calls = source.components(separatedBy: "networkEnvironmentChanged()").count - 1
        XCTAssertEqual(calls, 1, "NetworkReading.swift calls networkEnvironmentChanged only in networkGenerationChanged")
        let owner = try XCTUnwrap(source.range(of: "func networkGenerationChanged()"))
        let call = try XCTUnwrap(source.range(of: "networkEnvironmentChanged()"))
        XCTAssertLessThan(source.distance(from: owner.upperBound, to: call.lowerBound), 200)
        XCTAssertGreaterThan(source.distance(from: owner.upperBound, to: call.lowerBound), 0)
    }
}
