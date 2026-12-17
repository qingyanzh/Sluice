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
        XCTAssertEqual(PolicyGroupFacts.optionLabel("DIRECT", labels: [:]), L("直连"))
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
        XCTAssertEqual(passed.word, passed.short, "the guard page and the activity tag say one word")
        XCTAssertEqual(passed.short, L("已核实"))
        // Checked but due again: “待重新验证”, never “出口不符”.
        let recheck = node("verified").verdict
        XCTAssertEqual(recheck.kind, .recheck)
        XCTAssertEqual(recheck.short, L("待重新验证"))
        XCTAssertEqual(recheck.verdict, .neutral)
        for state in ["mismatch", "unstable", "leak"] { XCTAssertEqual(node(state).verdict.verdict, .problem, state) }
        XCTAssertEqual(node("failed").verdict.verdict, .attention)
        XCTAssertEqual(node(nil).verdict.kind, .unchecked)
        XCTAssertEqual(node("failed", checking: true).verdict.kind, .checking, "a check running again is not 检测失败")

        XCTAssertEqual(ExitFlowCard.exceptions(exit(recheck)).map(\.1), [.neutral], "said, but not as a problem")
        XCTAssertTrue(ExitFlowCard.exceptions(exit(passed)).isEmpty, "verified says nothing on line 3")
        XCTAssertEqual(ExitFlowCard.exceptions(exit(node("mismatch").verdict)).map(\.1), [.problem])
        // The tag: one word per state, the same as the inspector's; neutral unless an exception.
        let tag = ExitFlowCard.tag(exit(passed))
        XCTAssertEqual(tag?.0, String(format: L("守护 · %@"), L("已核实")))
        XCTAssertEqual(tag?.1, DS.ink2, "已核实 is not drawn in the accent colour (7.4)")
        for unknown in [node(nil).verdict, node(nil, checking: true).verdict] {
            XCTAssertEqual(ExitFlowCard.tag(exit(unknown))?.0, String(format: L("守护 · %@"), L("检测中")))
            XCTAssertEqual(ExitFlowCard.tag(exit(unknown))?.1, DS.ink2)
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
        XCTAssertEqual(SubscriptionHealth.expiryNote(late.addingTimeInterval(120), now: late, calendar: calendar), L("1 天后到期"))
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

    // MARK: VM round 13

    private func guardJSON(_ nodes: String, blocked: Int = 0) throws -> GuardStatus.Guard {
        try JSONDecoder().decode(GuardStatus.Guard.self, from: Data(#"{"name":"claude","policy":"AI","expect":["203.0.113.7/32"],"blocked":\#(blocked),"nodes":[\#(nodes)]}"#.utf8))
    }
    private func down(_ c: NetworkVerdictPresentation.Conclusion) -> NetworkVerdictPresentation {
        .init(conclusion: c, origin: .core, evidence: [], exitNode: nil, exitReason: nil)
    }

    /// A guard's word is its exit check, not an event: a failed check with nothing refused read
    /// “请求已拦截” on the guard page while the activity tag said 检测失败.
    func testAGuardsStateIsItsCheckNotAnEvent() throws {
        let failed = try guardJSON(#"{"node":"A","state":"failed","allowed":false,"ips":[],"error":"timed out"}"#)
        let state = EgressGuardPresentation.state(failed, running: true)
        XCTAssertEqual(state.word, L("检测失败"))
        XCTAssertEqual(state.verdict, .attention)
        XCTAssertEqual(state.consequence, node("failed").verdict.consequence)
        // The node the group uses now decides, not any node.
        let two = try guardJSON(#"{"node":"A","state":"failed","allowed":false,"ips":[]},{"node":"B","state":"verified","allowed":true,"ips":[]}"#)
        XCTAssertEqual(EgressGuardPresentation.state(two, running: true, current: "A").word, L("检测失败"))
        XCTAssertEqual(EgressGuardPresentation.state(two, running: true, current: "B").word, L("已核实"))
        XCTAssertEqual(EgressGuardPresentation.state(two, running: true).word, L("已核实"), "no node in use: the best any reached")
        // Layers 1–3 hold it in the verdict's words; a wrong exit still says so.
        XCTAssertEqual(EgressGuardPresentation.state(failed, running: true, network: down(.internetDown)).word, L("外网不可达"))
        let wrong = try guardJSON(#"{"node":"A","state":"mismatch","allowed":false,"ips":[]}"#)
        XCTAssertEqual(EgressGuardPresentation.state(wrong, running: true, network: down(.internetDown)).word, L("出口不符"))
        // The activity card reads the same state for the exit the group uses now.
        var exit = exit(node("verified", allowed: true).verdict)
        exit.guardState = EgressGuardPresentation.state(failed, running: true)
        XCTAssertEqual(ExitFlowCard.tag(exit)?.0, String(format: L("守护 · %@"), L("检测失败")))
        XCTAssertEqual(ExitFlowCard.exceptions(exit).map(\.0), [L("检测失败")])
    }

    func testTemplateGroupsAndNodesAreNotListedAsTheProfiles() {
        let templates: Set<String> = ["Sluice 模板"]
        XCTAssertTrue(Core.isTemplateReference("@Sluice%20模板/group/香港", templates: templates))
        XCTAssertTrue(Core.isTemplateReference("@Sluice 模板/香港 01", templates: templates))
        XCTAssertFalse(Core.isTemplateReference("@Beta/香港 01", templates: templates))
        XCTAssertFalse(Core.isTemplateReference("香港", templates: templates))
        // A template group the profile routes through stays (smart profiles), with every option;
        // one nothing reaches is not listed as the profile's.
        let group = { (name: String, options: [String]) in
            PolicyGroup(group: name, type: "select", selected: options.first ?? "", options: options.map { GroupOption(name: $0, latencyMs: nil) })
        }
        let used = "@Sluice 模板/group/AI", unused = "@Sluice 模板/group/香港"
        let groups = [group("Proxy", [used, "DIRECT"]), group(used, ["@Sluice 模板/美国 01"]), group(unused, ["@Sluice 模板/香港 01"])]
        let listed = Core.reachable(groups, templates: templates)
        XCTAssertEqual(listed.map(\.group), ["Proxy", used])
        XCTAssertEqual(listed[0].options.map(\.name), [used, "DIRECT"])
    }

    func testTheMenuAndTheNodesRowWriteASubscriptionOneWay() {
        let calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .hour, value: 1, to: calendar.startOfDay(for: now.addingTimeInterval(86400)))!
        var beta = SubscriptionStatus(group: "Beta", url: "https://b.test", download: 95, total: 100, lastFetch: 1, nodeCount: 3)
        beta.expire = UInt64(tomorrow.timeIntervalSince1970)
        let health = SubscriptionHealth(beta, now: now)
        XCTAssertEqual(health.kind, .expiring)
        XCTAssertEqual(health.word, L("1 天后到期"), "how soon, not 即将到期")
        XCTAssertEqual(SubscriptionHealth.summary(beta, now: now),
                       [Localization.count("%lld 个节点", 3), String(format: L("已用 %@ / %@"), DisplayFormat.bytes(unsigned: 95), DisplayFormat.bytes(unsigned: 100)),
                        String(format: L("剩余 %@"), "5%")].joined(separator: " · "), "the expiry is the health word already")
        let far = Date(timeIntervalSince1970: 1_810_000_000)
        XCTAssertEqual(SubscriptionHealth.expiryText(far, now: now), String(format: L("%@到期"), DisplayFormat.date(far, now: now)))
        // The most urgent first: Beta ending tomorrow before a larger plan nearly used up.
        let huge = SubscriptionStatus(group: "Huge", url: "https://h.test", download: 99, total: 100, lastFetch: 1, nodeCount: 9)
        let fine = SubscriptionStatus(group: "Fine", url: "https://f.test", lastFetch: 1, nodeCount: 9)
        XCTAssertEqual(SubscriptionHealth.byUrgency([fine, huge, beta], now: now).map(\.group), ["Beta", "Huge", "Fine"])
    }

    func testEveryConclusionMentionsClosedProblemsOnce() {
        var facts = ActivitySummary.Facts(state: .running, takingOver: true)
        facts.hiddenProblems = 2
        let note = String(format: L("另有 %lld 个已隐藏的问题"), 2)
        facts.network = down(.internetDown)
        XCTAssertTrue(ActivitySummary.make(facts).basis.hasSuffix(note), "the network-waiting conclusion")
        facts.network = .allFine
        facts.problems = [(title: "A", error: true), (title: "B", error: false)]
        XCTAssertTrue(ActivitySummary.make(facts).basis.hasSuffix(note), "the problems conclusion")
        facts.problems = []
        let fine = ActivitySummary.make(facts)
        XCTAssertTrue(fine.basis.hasSuffix(note))
        XCTAssertEqual(fine.verdict, .attention, "never 运行正常 in green while problems are hidden")
        XCTAssertEqual(fine.basis.components(separatedBy: note).count, 2, "once")
    }

    func testTheEventListPutsWhatStillHoldsFirst() {
        func event(_ level: AppEventLevel, _ minutes: Double, resolved: Bool = false) -> AppEvent {
            var event = AppEvent(id: UUID(), key: "\(level)\(minutes)", date: now.addingTimeInterval(minutes * 60),
                                 notice: AppNotice(code: .failed, level: level, title: "\(level)"))
            if resolved { event.resolvedAt = now }
            return event
        }
        let items = [event(.info, 5), event(.warning, 1), event(.error, 0), event(.error, 3, resolved: true), event(.critical, -10), event(.warning, 4)]
        XCTAssertEqual(AppEvents.ordered(items).map(\.key), [items[4].key, items[2].key, items[5].key, items[1].key, items[0].key, items[3].key])
    }

    func testTheRuleSetFooterCountsThisProfile() {
        let rows = [RuleSetRowModel(id: "c|a", kind: "RULE-SET", source: "a", origin: "", profiles: ""),
                    RuleSetRowModel(id: "o|RULE-SET|b", kind: "RULE-SET", source: "b", origin: "", profiles: "Work"),
                    RuleSetRowModel(id: "o|RULE-SET|c", kind: "RULE-SET", source: "c", origin: "", profiles: "Work")]
        XCTAssertTrue(rows[1].otherProfiles)
        XCTAssertEqual(RuleSetsView.statusLine(shown: 3, all: rows, searching: false),
                       Localization.count("%lld 个规则集", 1) + " · " + String(format: L("其他配置 %@ 个"), "2"))
    }

    func testAnErrorChainNamesEachAddressOnce() {
        let raw = "Gamma: download https://host-1a2b3c4d.com/[REDACTED]: connect https://host-1a2b3c4d.com/[REDACTED]: host-1a2b3c4d.com refused"
        XCTAssertEqual(AppNotice.collapsed(raw), "Gamma: download https://host-1a2b3c4d.com/[REDACTED]: connect …: … refused")
        XCTAssertEqual(AppNotice.collapsed("a\na\nb"), "a\nb", "a repeated line once")
    }

    /// One quota line, 20% left (user, 2026-12-13): the health word and every quota colour.
    func testOneQuotaLineForTheWordAndTheColour() {
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        let accent = DS.accent.resolve(in: environment)
        let warned = SubscriptionStatus(group: "A", url: "https://a.test", download: 81, total: 100, lastFetch: 1, nodeCount: 1)
        XCTAssertEqual(SubscriptionHealth(warned, now: now).verdict, .attention, "81% used warns")
        XCTAssertTrue(SubscriptionHealth.isLow(remaining: warned.remainingFraction ?? 1))
        XCTAssertNotEqual(DS.quotaTint(remaining: warned.remainingFraction ?? 1).resolve(in: environment), accent, "and is red")
        let fine = SubscriptionStatus(group: "B", url: "https://b.test", download: 79, total: 100, lastFetch: 1, nodeCount: 1)
        XCTAssertEqual(SubscriptionHealth(fine, now: now).kind, .ok, "79% used reads normal")
        XCTAssertFalse(SubscriptionHealth.isLow(remaining: fine.remainingFraction ?? 1))
        XCTAssertEqual(DS.quotaTint(remaining: fine.remainingFraction ?? 1).resolve(in: environment), accent, "and is not red")
    }

    /// An account quota given as percent left and the same share given as a fraction draw one
    /// bar: the same colour and the same spoken value.
    func testAQuotaInPercentAndAsAFractionReadTheSame() {
        var environment = EnvironmentValues()
        environment.colorScheme = .light
        let percent = QuotaBar(remainingPercent: 15), fraction = QuotaBar(remaining: 0.15)
        XCTAssertEqual(percent.tint.resolve(in: environment), fraction.tint.resolve(in: environment))
        XCTAssertNotEqual(percent.tint.resolve(in: environment), DS.accent.resolve(in: environment), "15% left is under the 20% line")
        XCTAssertEqual(percent.spokenValue, fraction.spokenValue)
        XCTAssertEqual(percent.spokenValue, String(format: L("剩余 %@"), DisplayFormat.percent(0.15, rounding: .down)))
    }

    /// The nodes page's source row (VM rounds 13–15): the name never vanishes, then the health
    /// word, then the expiry, then the figures from the first; pieces are dropped whole.
    func testASourceRowKeepsItsPiecesByRank() {
        // icon · name · word · count · usage · left · expiry, as written.
        let ideals: [CGFloat] = [16, 300, 150, 60, 160, 70, 150]
        let ranks = [1_000, 900, 800, 100, 99, 98, 700]
        let shrinks = [false, true, false, false, false, false, false]
        let grows = [0, 500, 0, 0, 0, 0, 0]
        func plan(_ width: CGFloat) -> [CGFloat?] { PriorityRow.plan(ideals: ideals, ranks: ranks, shrinks: shrinks, grows: grows, width: width, spacing: 8) }
        let wide = plan(2000)
        XCTAssertEqual(wide, ideals.map { $0 }, "room for everything: everything whole")
        // Long English at a narrow column: name at its minimum, word and expiry whole, no figures.
        let narrow = plan(16 + 8 + 120 + 8 + 150 + 8 + 150 + 30)
        XCTAssertEqual(narrow[2], 150); XCTAssertEqual(narrow[6], 150)
        XCTAssertNil(narrow[3], "a count is never cut off its unit")
        XCTAssertNil(narrow[4]); XCTAssertNil(narrow[5])
        XCTAssertEqual(narrow[1] ?? 0, 150, accuracy: 0.5, "the name takes what is left")
        // Narrower than everything: the name stays at its minimum, the rest drop in rank order.
        let tight = plan(200)
        XCTAssertGreaterThanOrEqual(tight[1] ?? 0, PriorityRow.nameMinimum)
        XCTAssertNil(tight[2]); XCTAssertNil(tight[6])
        // The name takes its whole width before any figure; a later figure never stands without
        // an earlier one.
        let middle = plan(16 + 8 + 300 + 8 + 150 + 8 + 150 + 8 + 60 + 8 + 70)
        XCTAssertEqual(middle[1], 300, "the whole name before the figures")
        XCTAssertNotNil(middle[3]); XCTAssertNil(middle[4]); XCTAssertNil(middle[5], "left out once usage was")
    }
}
