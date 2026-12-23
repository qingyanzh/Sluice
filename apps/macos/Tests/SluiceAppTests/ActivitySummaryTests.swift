@testable import SluiceApp
import XCTest

/// The activity page's conclusion reads facts other owners decide, in a fixed order of what the
/// user must know first.
@MainActor final class ActivitySummaryTests: XCTestCase {
    typealias Path = CoreNetworkPath

    /// The core's verdict with one layer decided (`NetworkPathTests.path`).
    private func core(_ layer: Path.Layer?, _ state: Path.State = .failed, code: Path.Code? = nil, node: String? = nil) -> NetworkVerdictPresentation {
        .make(running: true, path: NetworkPathTests.path(verdict: .init(layer: layer, state: state), code: code, node: node), connectivity: nil, link: true)
    }

    private func facts(_ state: Core.State = .running, _ change: (inout ActivitySummary.Facts) -> Void = { _ in }) -> ActivitySummary.Facts {
        var f = ActivitySummary.Facts(state: state, takingOver: true, takeoverTitle: "系统代理", hasNodes: true, network: .allFine,
                                      mode: "规则判定", exit: "HK", profile: "Default", listening: "HTTP 7890")
        change(&f)
        return f
    }

    func testRunningAndTakingOverIsTheOnlyNormalState() {
        let s = ActivitySummary.make(facts())
        XCTAssertEqual(s.verdict, .ok)
        XCTAssertNil(s.action)
        XCTAssertNil(s.next, "a normal page has no next step")
        XCTAssertFalse(s.basis.contains("HK"), "the exit is the route's, not repeated in the conclusion")
    }

    func testSubscriptionsNearTheirEndAreNotedWithoutBreakingNormal() {
        let s = ActivitySummary.make(facts { $0.attention = ["订阅“机场 B”3 天后到期"] })
        // The network is fine, so the conclusion is too: the subscription is a row
        // under it with its button, not a warning over the whole page.
        XCTAssertEqual(s.verdict, .ok)
        XCTAssertNil(s.action)
        XCTAssertNil(s.next, "said once, by its row")
        XCTAssertEqual(s.basis, "已联网")
        // A core problem still comes first; its own row carries its action.
        let withProblem = ActivitySummary.make(facts { $0.attention = ["x"]; $0.problems = [("y", true)] })
        XCTAssertEqual(withProblem.verdict, .problem)
        XCTAssertNil(withProblem.action)
    }

    /// The approved design: targets failing while the rest works are counted with whatever
    /// else needs an eye, and the line says the rest is fine. A broken thing still says so.
    func testThingsToWatchAreCountedTogether() {
        let failing = ActivitySummary.make(facts { $0.failing = 1 })
        XCTAssertEqual(failing.title, "1 件事需要注意")
        XCTAssertEqual(failing.verdict, .attention)
        XCTAssertEqual(failing.basis, "网络正常，以下事项不影响其他流量")
        let three = ActivitySummary.make(facts { $0.failing = 1; $0.attention = ["x"]; $0.problems = [("y", false)] })
        XCTAssertEqual(three.title, "3 件事需要注意")
        XCTAssertFalse(three.problemLed, "every one of the three is a row")
        let broken = ActivitySummary.make(facts { $0.failing = 1; $0.problems = [("y", true)] })
        XCTAssertEqual(broken.title, "2 个问题需要处理")
        XCTAssertEqual(broken.verdict, .problem)
        let offline = ActivitySummary.make(facts { $0.failing = 2; $0.network = self.core(.internet, code: .internetSilent) })
        XCTAssertEqual(offline.title, "外网不可达", "without a network the targets say nothing")
    }

    /// One problem is the conclusion itself, its reason the basis; several are counted with the
    /// worst first; no line says it will check again by itself.
    func testOneProblemIsTheConclusionAndSeveralAreCounted() {
        let one = ActivitySummary.make(facts { $0.problems = [("规则集下载失败", true)]; $0.problemReason = "无法连接 example.com" })
        XCTAssertEqual(one.title, "规则集下载失败")
        XCTAssertEqual(one.basis, "无法连接 example.com")
        XCTAssertTrue(one.problemLed)
        let two = ActivitySummary.make(facts { $0.problems = [("规则集下载失败", true), ("订阅更新未完成", false)] })
        XCTAssertEqual(two.title, "2 个问题需要处理")
        XCTAssertEqual(two.basis, "规则集下载失败")
        XCTAssertFalse(two.problemLed)
        XCTAssertFalse([one.basis, two.basis].contains("处理后自动重新检查"))
    }

    func testEveryActionComesWithANextStepThatDoesNotRepeatItsButton() {
        let cases = [facts(.failed("x")), facts(.stopped) { $0.proxyWithoutCore = true },
                     facts(.stopped) { $0.hasNodes = false }, facts(.stopped) { $0.heldOffline = true }, facts { $0.takingOver = false }]
        let buttons = ["启动 Sluice", "关闭系统代理", "添加订阅", "添加节点", "查看订阅", "解除断网保护", "开启增强模式"]
        for f in cases {
            let s = ActivitySummary.make(f)
            XCTAssertNotNil(s.action)
            let next = try! XCTUnwrap(s.next)
            for button in buttons { XCTAssertFalse(next.contains(button), "\(next) repeats \(button)") }
        }
    }

    func testAFailedCoreComesBeforeEverythingElse() {
        let s = ActivitySummary.make(facts(.failed("端口 7890 已被占用")) { $0.network = self.core(.internet); $0.problems = [("x", false)] })
        XCTAssertEqual(s.verdict, .problem)
        XCTAssertEqual(s.basis, "端口 7890 已被占用")
        XCTAssertEqual(s.action, .startCore)
    }

    /// The page said "not taking over" while the kill switch kept the whole Mac offline.
    func testAHeldKillSwitchSaysWhyNothingConnects() {
        for f in [facts(.stopped) { $0.heldOffline = true }, facts(.failed("x")) { $0.heldOffline = true }] {
            let s = ActivitySummary.make(f)
            XCTAssertEqual(s.title, "断网保护已阻止联网")
            XCTAssertEqual(s.verdict, .problem)
            XCTAssertEqual(s.action, .endHold)
        }
    }

    func testAProxyPointingAtNothingAsksToStartTheCore() {
        let s = ActivitySummary.make(facts(.stopped) { $0.proxyWithoutCore = true })
        XCTAssertEqual(s.verdict, .problem)
        XCTAssertEqual(s.action, .startCore)
    }

    func testNoNetworkOutranksTheCoreProblems() {
        let s = ActivitySummary.make(facts { $0.network = self.core(.link, code: .noRouter); $0.problems = [("规则集下载失败", true)] })
        XCTAssertEqual(s.title, "等待联网")
        XCTAssertEqual(s.verdict, .attention, "layers 1–3 wait (design decision 4)")
        XCTAssertNil(s.action)
    }

    /// Design decision 4: layers 1–3 read 等待联网 / 需要网页认证 / 外网不通 with the deciding
    /// layer's evidence; a broken exit is red 出口异常 with its node and reason, never an outage.
    func testTheConclusionIsTheVerdictsLowestFailedLayer() {
        let rows: [(NetworkVerdictPresentation, String, Verdict, String)] = [
            (core(.link, code: .noRouter), "等待联网", .attention, "未连接到路由器（无默认网关）"),
            (core(.captive, code: .captiveRedirect), "需要网页认证", .attention, "联网检测被重定向至登录页"),
            (core(.internet, code: .internetSilent), "外网不可达", .attention, "公网探测无响应"),
            (core(.exit, code: .timeout, node: "HK 01"), "出口异常", .problem, "节点 HK 01 连接超时"),
        ]
        for (network, title, verdict, basis) in rows {
            XCTAssertEqual(ActivitySummary.make(facts { $0.network = network }).help, network.basisHelp, title)
            XCTAssertNotNil(network.basisHelp, "the layer and the check go to the help")
            let s = ActivitySummary.make(facts { $0.network = network })
            XCTAssertEqual(s.title, title)
            XCTAssertEqual(s.verdict, verdict, title)
            XCTAssertEqual(s.basis, basis, title)
            XCTAssertNil(s.action, title)
        }
    }

    /// While Sluice is stopped the system's report leads with that, and the basis says where the
    /// conclusion comes from.
    func testStoppedAndOfflineLeadsWithTheStoppedState() {
        let offline = NetworkVerdictPresentation.make(running: false, path: nil, connectivity: nil, link: false)
        let s = ActivitySummary.make(facts(.stopped) { $0.takingOver = false; $0.network = offline })
        XCTAssertEqual(s.title, "已停止 · 等待联网")
        XCTAssertEqual(s.basis, "系统报告无可用网络，Sluice 未运行")
        XCTAssertEqual(s.verdict, .attention)
    }

    /// “已联网” only when every layer is fine: a verdict still being confirmed is no conclusion,
    /// but the basis says so; a link-only report names its source.
    func testAlreadyOnlineOnlyWhenEveryLayerIsFine() {
        XCTAssertEqual(ActivitySummary.make(facts()).basis, "已联网，无待处理的问题")
        XCTAssertEqual(ActivitySummary.make(facts { $0.network = self.core(nil, .ok) }).basis, "已联网，无待处理的问题")
        // Confirming states no conclusion of its own, so the page says it is confirming, in grey.
        let confirming = ActivitySummary.make(facts { $0.network = self.core(.internet, .unknown) })
        XCTAssertEqual(confirming.title, "正在确认联网")
        XCTAssertEqual(confirming.basis, "正在检测链路、网页认证与外网")
        XCTAssertEqual(confirming.verdict, .checking)
        let legacy = NetworkVerdictPresentation.make(running: true, path: nil, connectivity: .init(state: "online", generation: 1, settled: true), link: true)
        XCTAssertEqual(ActivitySummary.make(facts { $0.network = legacy }).basis, "内核版本较旧，仅报告链路层")
    }

    /// Several problems are counted, each its own row with its own action; one problem is the conclusion itself and keeps only its own button.
    func testProblemsAreCountedAndListedBelowNotInTheConclusion() {
        let warnings = ActivitySummary.make(facts { $0.problems = [("订阅即将到期", false)] })
        XCTAssertEqual(warnings.verdict, .attention)
        XCTAssertEqual(warnings.title, "订阅即将到期")
        XCTAssertTrue(warnings.problemLed)
        XCTAssertNil(warnings.action)
        XCTAssertNil(warnings.next)
        XCTAssertEqual(ActivitySummary.make(facts { $0.problems = [("a", true), ("b", false)] }).verdict, .problem)
    }

    func testStoppedOrNotTakingOverOffersTheProxyAndIsNotAnError() {
        let stopped = ActivitySummary.make(facts(.stopped) { $0.takingOver = false })
        XCTAssertEqual(stopped.verdict, .neutral)
        XCTAssertEqual(stopped.action, .turnOnProxy)
        let idle = ActivitySummary.make(facts { $0.takingOver = false })
        XCTAssertEqual(idle.action, .turnOnProxy)
        // The ports are the 本机网络 card's alone.
        XCTAssertFalse(idle.basis.contains("HTTP 7890"), "the ports are said once, in the 本机网络 card")
        XCTAssertTrue(idle.basis.contains("手动设置代理"))
    }

    func testNoNodesSaysTrafficGoesDirect() {
        let s = ActivitySummary.make(facts(.stopped) { $0.hasNodes = false; $0.takingOver = false })
        XCTAssertEqual(s.action, .addSubscription)
        XCTAssertEqual(s.verdict, .attention)
    }
}
