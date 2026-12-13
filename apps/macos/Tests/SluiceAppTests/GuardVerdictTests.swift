import XCTest
@testable import SluiceApp

/// The guard page reads the owner's network verdict (`Core.networkVerdict`): only layers 1–3
/// hold unverified connections and the verdict names which one; a failed exit or a verdict being
/// confirmed leaves the guard's own state (docs/design-system.md 7.4).
@MainActor final class GuardVerdictTests: XCTestCase {
    private func verdict(_ conclusion: NetworkVerdictPresentation.Conclusion) -> NetworkVerdictPresentation {
        .init(conclusion: conclusion, origin: .core, evidence: [], exitNode: conclusion == .exitFailed ? "HK 01" : nil, exitReason: nil)
    }

    /// A service whose exit check failed while the network was down: the refusals were held.
    private func heldService() throws -> GuardStatus.Guard { try JSONDecoder().decode(GuardStatus.Guard.self, from: Data(heldJSON().utf8)) }

    private func heldJSON() -> String {
        let ms = Int64(Date().timeIntervalSince1970 * 1000) - 5_000
        let json = #"{"name":"chatgpt","policy":"","expect":["203.0.113.7/32"],"blocked":1,"nodes":[{"node":"Node","state":"failed","allowed":false,"dual_stack":false,"checking":false,"ips":[],"checked_ms":1,"error":"timed out"}],"recent":[{"time_ms":\#(ms),"target":"chatgpt.com:443","node":"Node","ips":[],"reason":"could not check the exit of Node: timed out"}]}"#
        return json
    }

    func testBadgeNamesTheVerdictOnlyForLayersOneToThree() throws {
        let service = try heldService()
        XCTAssertTrue(service.recent.allSatisfy(\.heldForConnectivity))
        func badge(_ c: NetworkVerdictPresentation.Conclusion) -> String {
            EgressGuardPresentation.badge(service, running: true, network: verdict(c)).0
        }
        XCTAssertEqual(badge(.disconnected), "等待联网")
        XCTAssertEqual(badge(.captive), "需要网页认证")
        XCTAssertEqual(badge(.internetDown), "外网不可达")
        // Not a network problem: the failed exit check is the guard's own result.
        // The guard's own check failed: its state, the activity tag's word (VM round 13).
        XCTAssertEqual(badge(.exitFailed), "检测失败")
        XCTAssertEqual(badge(.confirming(nil)), "检测失败", "a verdict being confirmed is no network conclusion")
        XCTAssertEqual(badge(.normal), "检测失败")
    }

    func testOverallNamesTheVerdictOnlyForLayersOneToThree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("guard.conf")
        try "[Proxy]\nNode = direct\n\n[Egress Guard]\nchatgpt = 203.0.113.7/32\n".write(to: path, atomically: true, encoding: .utf8)
        let suite = "GuardVerdict.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(path.path, forKey: "configPath")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        core.previewState(.running)
        var settings = core.guardSettings
        if settings.entries.isEmpty { settings.entries = [.init(name: "chatgpt", expect: ["203.0.113.7/32"])] }
        let state = EgressGuardState()
        state.status = try JSONDecoder().decode(GuardStatus.self, from: Data(#"{"strict":true,"recheck":60,"real":[],"guards":[\#(heldJSON())]}"#.utf8))
        func overall(_ c: NetworkVerdictPresentation.Conclusion) -> EgressGuardPresentation.Overall {
            EgressGuardPresentation.overall(settings, core: core, state: state, network: verdict(c))
        }
        for (c, title) in [(NetworkVerdictPresentation.Conclusion.disconnected, "等待联网"), (.captive, "需要网页认证"), (.internetDown, "外网不可达")] {
            XCTAssertEqual(overall(c).title, title)
            XCTAssertEqual(overall(c).tone, DS.warn)
            XCTAssertTrue(overall(c).subline.hasPrefix("未验证的连接继续暂停"), overall(c).subline)
        }
        // A failed exit layer is not a wait: the guard's failed check is said in its own word and
        // colour, the same as its row and the activity tag (attention, not a wrong exit).
        XCTAssertEqual(overall(.exitFailed).title, "检测失败")
        XCTAssertEqual(overall(.exitFailed).tone, DS.warn)
        XCTAssertEqual(overall(.confirming(.internet)).title, "检测失败", "no network conclusion while confirming")
        XCTAssertFalse(overall(.confirming(.internet)).subline.contains("未验证的连接继续暂停"))
        // A check in progress: the card's word is the guard's own (VM round 16: 正在检测出口 on
        // the desktop card beside 检测中 on the activity card).
        let checking = heldJSON().replacingOccurrences(of: #""state":"failed","allowed":false,"dual_stack":false,"checking":false"#,
                                                       with: #""allowed":false,"dual_stack":false,"checking":true"#)
        state.status = try JSONDecoder().decode(GuardStatus.self, from: Data(#"{"strict":true,"recheck":60,"real":[],"guards":[\#(checking)]}"#.utf8))
        let word = core.guardState(state.status?.status(of: "chatgpt"), entry: settings.entries[0], guards: state, network: verdict(.normal)).word
        XCTAssertEqual(overall(.normal).title, word)
        XCTAssertEqual(word, "检测中")
    }
}
