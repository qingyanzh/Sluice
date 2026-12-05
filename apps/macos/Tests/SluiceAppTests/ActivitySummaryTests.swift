@testable import SluiceApp
import XCTest

/// The activity page's conclusion reads facts other owners decide, in a fixed order of what the
/// user must know first (`docs/design-system.md` 4.1, 4.7).
final class ActivitySummaryTests: XCTestCase {
    private func facts(_ state: Core.State = .running, _ change: (inout ActivitySummary.Facts) -> Void = { _ in }) -> ActivitySummary.Facts {
        var f = ActivitySummary.Facts(state: state, takingOver: true, takeoverTitle: "系统代理", hasNodes: true, network: .available,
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
        XCTAssertEqual(s.verdict, .attention)
        XCTAssertEqual(s.action, .showSubscriptions)
        XCTAssertEqual(s.next, "订阅“机场 B”3 天后到期")
        XCTAssertTrue(s.title.contains("1"))
        // A core problem still comes first; its own row carries its action.
        let withProblem = ActivitySummary.make(facts { $0.attention = ["x"]; $0.problems = [("y", true)] })
        XCTAssertEqual(withProblem.verdict, .problem)
        XCTAssertNil(withProblem.action)
    }

    func testEveryActionComesWithANextStepThatDoesNotRepeatItsButton() {
        let cases = [facts(.failed("x")), facts(.stopped) { $0.proxyWithoutCore = true },
                     facts(.stopped) { $0.hasNodes = false }, facts { $0.takingOver = false }, facts { $0.attention = ["订阅“A”已用 95%"] }]
        let buttons = ["启动内核", "关闭系统代理", "添加订阅", "添加节点", "查看订阅"]
        for f in cases {
            let s = ActivitySummary.make(f)
            XCTAssertNotNil(s.action)
            let next = try! XCTUnwrap(s.next)
            for button in buttons { XCTAssertFalse(next.contains(button), "\(next) repeats \(button)") }
        }
    }

    func testAFailedCoreComesBeforeEverythingElse() {
        let s = ActivitySummary.make(facts(.failed("端口 7890 已被占用")) { $0.network = .unavailable; $0.problems = [("x", false)] })
        XCTAssertEqual(s.verdict, .problem)
        XCTAssertEqual(s.basis, "端口 7890 已被占用")
        XCTAssertEqual(s.action, .startCore)
    }

    func testAProxyPointingAtNothingAsksToStartTheCore() {
        let s = ActivitySummary.make(facts(.stopped) { $0.proxyWithoutCore = true })
        XCTAssertEqual(s.verdict, .problem)
        XCTAssertEqual(s.action, .startCore)
    }

    func testNoNetworkOutranksTheCoreProblems() {
        let s = ActivitySummary.make(facts { $0.network = .disconnected; $0.problems = [("规则集下载失败", true)] })
        XCTAssertEqual(s.verdict, .problem)
        XCTAssertNil(s.action)
    }

    /// Each problem is its own row with its own action (`design-system.md` 9.4): the conclusion
    /// counts them, names none and offers no button of its own.
    func testProblemsAreCountedAndListedBelowNotInTheConclusion() {
        let warnings = ActivitySummary.make(facts { $0.problems = [("订阅即将到期", false)] })
        XCTAssertEqual(warnings.verdict, .attention)
        XCTAssertTrue(warnings.title.contains("1"))
        XCTAssertFalse(warnings.basis.contains("订阅即将到期"))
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
        XCTAssertTrue(idle.basis.contains("HTTP 7890"), "a running core says where apps can point by hand")
    }

    func testNoNodesSaysTrafficGoesDirect() {
        let s = ActivitySummary.make(facts(.stopped) { $0.hasNodes = false; $0.takingOver = false })
        XCTAssertEqual(s.action, .addSubscription)
        XCTAssertEqual(s.verdict, .attention)
    }

    func testTheNetworkSignalNeverClaimsACheckThatIsNotRunning() {
        XCTAssertEqual(NetworkHealth.Phase.unknown.signal.1, .checking)
        XCTAssertEqual(NetworkHealth.Phase.unavailable.signal.1, .problem)
    }
}
