import Foundation
import SluiceMenuKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// One fact, one owner (`docs/design-system.md` 6.9 同源): each owner below is the only place its
/// fact is decided; these pin what it says so the pages that read it agree.
@MainActor
final class SameSourceTests: XCTestCase {
    // MARK: Rules

    func testTheInspectorPlacesARuleTheWayTheTableFindsIt() {
        let rules = [RuleRow(id: 0, type: "DOMAIN", value: "a.com", policy: "DIRECT", options: ""),
                     RuleRow(id: 1, type: "RULE-SET", value: "https://x.test/Apple.list", policy: "DIRECT", options: "")]
        // The core writes a rule set with its download route after “|” (src/rule.rs): the
        // inspector found nothing and said “已不在当前配置中” while the rules page selected it.
        XCTAssertEqual(RuleReading.position(of: "RULE-SET,https://x.test/Apple.list|Proxy", in: rules), 2)
        XCTAssertEqual(RuleReading.position(of: "DOMAIN,a.com", in: rules), 1)
        XCTAssertNil(RuleReading.position(of: "DOMAIN,a.com.cn", in: rules), "a rule that only starts the same is another")
        XCTAssertFalse(RuleView.decided(reported: "DOMAIN,a.com.cn", key: "DOMAIN,a.com"))
    }

    func testATableCellReadsARuleAsTheInspectorDoes() {
        let suffix = RuleReading(rule: "DOMAIN-SUFFIX,chatgpt.com", position: nil)
        XCTAssertEqual(suffix.title, "chatgpt.com")
        XCTAssertEqual(suffix.tag, "DOMAIN-SUFFIX", "the rules page's type, not an abbreviation")
        let geo = RuleReading(rule: "GEOIP-DAT,https://x.test/geoip.dat|CN", position: nil)
        XCTAssertEqual(geo.title, "GEOIP CN")
        XCTAssertNil(geo.tag, "the title already says what it is; never the raw URL")
        let set = RuleReading(rule: "RULE-SET,https://x.test/rules/Apple.list|DIRECT", position: nil)
        XCTAssertEqual(set.title, L("规则集") + " Apple.list")
        XCTAssertNil(set.tag)
        let guarded = RuleReading(rule: "GUARD,chatgpt", position: nil, guardTitles: ["chatgpt": "ChatGPT"])
        XCTAssertEqual(guarded.title, String(format: L("出口守护 · %@"), "ChatGPT"))
        XCTAssertNil(guarded.tag)
        XCTAssertNil(RuleReading(rule: "FINAL", position: nil).tag)
    }

    // MARK: Outbounds

    func testOutboundsAreReadOnce() {
        for name in ["REJECT", "REJECT-DROP", "reject-tinygif", "REJECT-NO-DROP"] { XCTAssertTrue(Outbound.isReject(name), name) }
        for name in ["REJECTED 01", "DIRECT", "香港 01"] { XCTAssertFalse(Outbound.isReject(name), name) }
        XCTAssertTrue(Outbound.isDirect("DIRECT"))
        XCTAssertEqual(Outbound.title("DIRECT"), L("直连"))
        XCTAssertEqual(Outbound.title("REJECT-DROP"), L("拒绝"))
        XCTAssertEqual(Outbound.title("@Sub/HK%2001"), "HK 01")
        XCTAssertEqual(PolicyGroupFacts.optionLabel("DIRECT"), L("直连"))
        XCTAssertTrue(PanelView.OutboundKind.reject.admits("REJECT-DROP"))
        XCTAssertFalse(PanelView.OutboundKind.proxy.admits("REJECT-DROP"))
        XCTAssertFalse(PolicyRows.isMeasurable("REJECT"))
    }

    // MARK: Egress guard

    private func guardStatus(blocked: UInt64, held: UInt64) throws -> GuardStatus {
        let json = #"{"strict":false,"recheck":60,"real":[],"guards":[{"name":"g","policy":"P","expect":[],"blocked":\#(blocked),"held":\#(held),"nodes":[]}]}"#
        return try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
    }

    func testARefusalCountsWhetherTheExitWasWrongOrUnverified() throws {
        let status = try guardStatus(blocked: 3, held: 2)
        XCTAssertEqual(status.guards[0].refusals, 5)
        XCTAssertEqual(status.totalRefusals, 5)
        XCTAssertEqual(GuardStatus.heldDetail(status.totalHeld), String(format: L("其中 %@ 次因出口未验证而暂停"), "2"))
        XCTAssertNil(GuardStatus.heldDetail(0))
    }

    private func node(_ state: String?, allowed: Bool = false, checking: Bool = false) -> GuardStatus.Node {
        var node = GuardStatus.Node(node: "N", state: state, allowed: allowed, ips: [], checkedMs: nil, error: nil)
        node.checking = checking
        return node
    }
    private func exit(_ verdict: GuardNodeVerdict?) -> ExitFlowModel.Exit {
        ExitFlowModel.Exit(id: "N", node: "N", group: "P", kind: .guarded(name: "g", verdict: verdict), ip: nil)
    }

    func testAGuardedNodeReadsTheSameOnEveryPage() {
        let passed = node("verified", allowed: true).verdict
        XCTAssertEqual(passed.kind, .passed)
        XCTAssertEqual(passed.word, L("出口已验证"))
        // Checked but due again: “待重新验证”, never “出口不符”.
        let recheck = node("verified").verdict
        XCTAssertEqual(recheck.kind, .recheck)
        XCTAssertEqual(recheck.short, L("待重新验证"))
        XCTAssertEqual(recheck.verdict, .neutral)
        for state in ["mismatch", "unstable", "leak"] { XCTAssertEqual(node(state).verdict.verdict, .problem, state) }
        XCTAssertEqual(node("failed").verdict.verdict, .attention)
        XCTAssertEqual(node(nil).verdict.kind, .unchecked)
        XCTAssertEqual(node("failed", checking: true).verdict.kind, .checking, "a check running again is not 检测失败")

        XCTAssertTrue(ExitFlowCard.exceptions(exit(recheck)).isEmpty, "not an exception on the activity page either")
        XCTAssertEqual(ExitFlowCard.exceptions(exit(node("mismatch").verdict)).map(\.1), [.problem])
        // The tag: one word per state, the same as the inspector's; neutral unless an exception.
        let tag = ExitFlowCard.tag(exit(passed))
        XCTAssertEqual(tag?.0, String(format: L("守护 · %@"), L("已核实")))
        XCTAssertEqual(tag?.1, DS.ink3, "已核实 is not drawn in the accent colour (7.4)")
        for unknown in [node(nil).verdict, node(nil, checking: true).verdict] {
            XCTAssertEqual(ExitFlowCard.tag(exit(unknown))?.0, String(format: L("守护 · %@"), L("检测中")))
            XCTAssertEqual(ExitFlowCard.tag(exit(unknown))?.1, DS.ink3)
        }
        XCTAssertEqual(ExitFlowCard.tag(exit(nil))?.0, String(format: L("守护 · %@"), L("检测中")))
        XCTAssertEqual(ExitFlowCard.tag(exit(node("mismatch").verdict))?.1, Verdict.problem.color)
        XCTAssertTrue(exit(node("failed").verdict).checkFailed)
        XCTAssertFalse(exit(node("failed", checking: true).verdict).checkFailed)
    }

    func testAnExitIsDrawnForTheGuardThatCheckedIt() {
        typealias G = ExitFlowModel.Guard
        // The core lists every node of a guard's group, checked or not.
        let lister = G(name: "a", policy: "A", currentNode: "X", verdicts: ["N": node(nil).verdict])
        let checker = G(name: "b", policy: "B", currentNode: "Y", verdicts: ["N": node("mismatch").verdict])
        XCTAssertEqual(G.owner(of: "N", in: [lister, checker])?.name, "b")
        XCTAssertEqual(G.owner(of: "X", in: [lister, checker])?.name, "a", "the group that uses it now first")
        XCTAssertEqual(G.owner(of: "N", in: [lister])?.name, "a", "a listing guard is still better than none")
        XCTAssertNil(G.owner(of: "Z", in: [lister, checker]))
    }

    func testTheExitInspectorSaysWhichCheckEachAddressCameFrom() {
        let at = Date(timeIntervalSince1970: 1_800_000_000), guardAt = Date(timeIntervalSince1970: 1_799_990_000)
        let guardCheck = L("出口守护的检测")
        let both = PublicExitSection.provenance(looked: (true, true), fell: (false, false), fallbackSource: guardCheck, at: at, fallbackAt: guardAt)
        XCTAssertEqual(both.source, L("出口检测"))
        XCTAssertEqual(both.checked, DisplayFormat.moment(at))
        let guarded = PublicExitSection.provenance(looked: (false, false), fell: (true, false), fallbackSource: guardCheck, at: nil, fallbackAt: guardAt)
        XCTAssertEqual(guarded.source, guardCheck)
        XCTAssertEqual(guarded.checked, DisplayFormat.moment(guardAt), "the guard's own check time")
        let mixed = PublicExitSection.provenance(looked: (true, false), fell: (false, true), fallbackSource: guardCheck, at: at, fallbackAt: guardAt)
        XCTAssertEqual(mixed.source, "IPv4 \(L("出口检测")) · IPv6 \(guardCheck)")
        XCTAssertEqual(mixed.checked, "IPv4 \(DisplayFormat.moment(at)) · IPv6 \(DisplayFormat.moment(guardAt))")
        XCTAssertNil(PublicExitSection.provenance(looked: (false, false), fell: (true, true), fallbackSource: nil, at: nil, fallbackAt: nil).source)
    }

    // MARK: Subscriptions

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testNoNodesIsAFiltersDoingOnlyWhenThereIsAFilter() {
        var empty = SubscriptionStatus(group: "A", url: "https://a.test", lastFetch: 1_799_000_000, nodeCount: 0)
        XCTAssertEqual(SubscriptionHealth(empty, now: now).kind, .noUsableNodes)
        XCTAssertEqual(SubscriptionHealth(empty, now: now).word, L("无可用节点"))
        XCTAssertEqual(SubscriptionHealth.attentionLine(empty, now: now), String(format: L("订阅“%@”无可用节点"), "A"))
        empty.skippedEntries = [SkippedNode(name: "x", key: "uuid", reason: "bad uuid"), SkippedNode(name: "y", key: "key", reason: "bad key")]
        XCTAssertEqual(SubscriptionHealth.attentionLine(empty, now: now), String(format: L("订阅“%@”无可用节点，%@ 个节点不受支持"), "A", "2"))
        empty.filtered = true
        XCTAssertEqual(SubscriptionHealth(empty, now: now).kind, .filteredEmpty)
        XCTAssertEqual(SubscriptionHealth.attentionLine(empty, now: now), String(format: L("订阅“%@”筛选后无节点"), "A"))
        XCTAssertEqual(SubscriptionHealth(SubscriptionStatus(group: "A", url: "x", lastError: "timeout", nodeCount: 0), now: now).kind, .noNodes)
        XCTAssertEqual(SubscriptionHealth(SubscriptionStatus(group: "A", url: "x", lastFetch: 1, lastError: "timeout", nodeCount: 3), now: now).kind, .updateIncomplete)
        XCTAssertEqual(SubscriptionSource.filtered(library: "[Subscription]\nL = policy-path=\"https://l.test\", policy-regex-exclude=\"官网\"\n",
                                                   profile: "[Subscription]\nP = policy-path=https://p.test, policy-regex-filter=HK\nQ = policy-path=https://q.test\n"),
                       ["L", "P"])
    }

    func testDaysAreCalendarDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let late = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 3, day: 1, hour: 23, minute: 59)))
        XCTAssertEqual(SubscriptionHealth.daysLeft(late.addingTimeInterval(120), now: late, calendar: calendar), 1, "two minutes later is tomorrow")
        XCTAssertEqual(SubscriptionHealth.daysLeft(late.addingTimeInterval(-3600), now: late, calendar: calendar), 0, "earlier today")
        XCTAssertEqual(SubscriptionHealth.daysLeft(late.addingTimeInterval(86400 + 60), now: late, calendar: calendar), 2)
        XCTAssertEqual(SubscriptionHealth.daysLeft(late.addingTimeInterval(-86400), now: late, calendar: calendar), -1)
        XCTAssertEqual(SubscriptionHealth.expiryNote(late.addingTimeInterval(120), now: late, calendar: calendar), L("剩余 1 天"))
        XCTAssertEqual(SubscriptionHealth.expiryNote(late.addingTimeInterval(-3 * 86400), now: late, calendar: calendar), String(format: L("已过期 %@ 天"), "3"))
        XCTAssertEqual(SubscriptionHealth.expiryNote(late.addingTimeInterval(-3600), now: late, calendar: calendar), L("今天到期"))
    }

    func testTheActivityLinesAndPercentages() {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .hour, value: 1, to: calendar.startOfDay(for: now.addingTimeInterval(86400)))!
        var soon = SubscriptionStatus(group: "S", url: "https://s.test", lastFetch: 1, nodeCount: 2)
        soon.expire = UInt64(tomorrow.timeIntervalSince1970)
        XCTAssertEqual(SubscriptionHealth(soon, now: now).kind, .expiring)
        XCTAssertEqual(SubscriptionHealth.attentionLine(soon, now: now), String(format: L("订阅“%@”1 天后到期"), "S"))
        // 92.1% used reads 93% (used rounds up), what is left 7% (rounds down).
        let used = SubscriptionStatus(group: "U", url: "https://u.test", download: 921, total: 1000, lastFetch: 1, nodeCount: 2)
        XCTAssertEqual(used.usedPercent, "93%")
        XCTAssertEqual(used.remainingPercent, "7%")
        XCTAssertEqual(SubscriptionHealth(used, now: now).kind, .nearlyDepleted)
        XCTAssertEqual(SubscriptionHealth.attentionLine(used, now: now), String(format: L("订阅“%@”已用 %@"), "U", "93%"))
    }

    func testATemplateIsNoSubscriptionOnTheNodesPage() {
        let statuses = [SubscriptionStatus(group: "T", url: "sluice:template/smart-cn"), SubscriptionStatus(group: "Own", url: "https://o.test"),
                        SubscriptionStatus(group: "Lib", url: "https://l.test")]
        XCTAssertEqual(NodesView.subscriptionOrder(library: ["Lib"], statuses: statuses), ["Lib", "Own"])
    }

    func testTheCoresSubscriptionNoticesUseTheHealthWords() {
        let depleted = SubscriptionHealth(SubscriptionStatus(group: "A", url: "x", download: 10, total: 10, lastFetch: 1, nodeCount: 1), now: now)
        let expired = SubscriptionHealth(SubscriptionStatus(group: "A", url: "x", expire: 1_700_000_000, lastFetch: 1, nodeCount: 1), now: now)
        XCTAssertEqual(depleted.word, L("流量已用完"))
        XCTAssertEqual(expired.word, L("已过期"))
        let subject = CoreProblem.Subject(kind: "subscription", name: "A")
        XCTAssertEqual(NoticeCatalog.notice(for: CoreProblem(code: "subscription.depleted", subject: subject)).title, L("订阅「A」流量已用完"))
        XCTAssertEqual(NoticeCatalog.notice(for: CoreProblem(code: "subscription.expired", subject: subject)).title, L("订阅「A」已过期"))
    }

    /// The reason a failed subscription gives, read through the core: its cause without its name,
    /// so a line that names the subscription does not name it twice.
    func testASubscriptionsFailureReasonDoesNotRepeatItsName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("p.conf")
        try "[Proxy]\nNode = direct\n".write(to: path, atomically: true, encoding: .utf8)
        let suite = "SameSource.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(path.path, forKey: "configPath")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        core.subscriptions = [SubscriptionStatus(group: "Dead", url: "https://d.test", lastError: "Dead: request timed out", nodeCount: 0),
                              SubscriptionStatus(group: "Odd", url: "https://o.test", lastError: "something odd", nodeCount: 0)]
        core.coreProblems = [CoreProblem(code: "fetch.timeout", subject: .init(kind: "subscription", name: "Dead"))]
        XCTAssertEqual(core.subscriptionFailureReason("Dead"), L("连接超时"))
        XCTAssertEqual(core.subscriptionFailure("Dead")?.code, .fetchTimeout)
        XCTAssertEqual(core.subscriptionFailureReason("Odd"), NoticeCatalog.shortReason("something odd"))
        XCTAssertNil(core.subscriptionFailureReason("Missing"))

        let group = PolicyGroup(group: "G", type: "select", selected: "REJECT", options: [GroupOption(name: "REJECT", latencyMs: nil)])
        let definition = StructuredConfig("[Proxy Group]\nG = select, use=Dead\n").groups.first?.value
        let problem = PolicyGroupContext.problem(group, definition: definition, subscriptions: core.subscriptions, failure: core.subscriptionFailureReason)
        XCTAssertEqual(problem?.detail, String(format: L("订阅“%@”更新失败：%@，本组无可用节点，请求将被拒绝"), "Dead", L("连接超时")))
    }

    // MARK: Downloads

    func testADownloadThatNeverArrivedIsNotCountedAsIncomplete() {
        let kept = FetchHealth(failure: "timed out", hasContent: true)
        let none = FetchHealth(failure: "timed out", hasContent: false)
        XCTAssertEqual(kept.word, L("更新未完成")); XCTAssertEqual(kept.verdict, .attention)
        XCTAssertEqual(none.word, L("尚无可用内容")); XCTAssertEqual(none.verdict, .problem)
        XCTAssertNil(FetchHealth(failure: nil, hasContent: false).word)
        XCTAssertEqual(FetchHealth.counts([kept, none, FetchHealth(failure: nil, hasContent: true)]),
                       [String(format: L("%@ 个更新未完成"), "1"), String(format: L("%@ 个尚无可用内容"), "1")].joined(separator: " · "))
        XCTAssertNil(FetchHealth.counts([FetchHealth(failure: nil, hasContent: true)]))
    }

    // MARK: Search

    func testSearchFindsWhatTheTablesShow() {
        let request = Connection(id: 1, time: "12:00:00", proto: "TCP", target: "a.test:443", policy: "DIRECT",
                                 rule: "GEOIP-DAT,https://x.test/geoip.dat|CN", outbound: "DIRECT", process: "App", src: "127.0.0.1:50000", startMs: 0)
        let row = DashboardRequest(request)
        XCTAssertTrue(row.matches(L("直连")))
        XCTAssertTrue(row.matches("GEOIP CN"))
        XCTAssertFalse(row.matches(L("拒绝")))
    }
}
