import XCTest
@testable import SluiceApp

/// One policy group's facts (`PolicyGroupFacts`, design-system.md 6.9 同源): every place reads them
/// and none works them out itself. A group row's exceptions keep one colour per meaning (6.4):
/// "失败" is an error whether some or all members timed out; only a note on the group is for
/// attention.
final class PolicyGroupCellTests: XCTestCase {
    private func group(_ name: String, _ type: String = "select", selected: String, _ options: [(String, Int?)], note: String? = nil) -> PolicyGroup {
        PolicyGroup(group: name, type: type, selected: selected, options: options.map { GroupOption(name: $0.0, latencyMs: $0.1) }, note: note)
    }

    func testTimeoutsAreAlwaysAnError() {
        for failed in [1, 3, 4] {
            let options = (0..<4).map { ("N\($0)", $0 < failed ? -1 : 50) as (String, Int?) }
            let g = group("G", selected: "N0", options)
            let facts = PolicyGroupContext(lookup: PolicyLatencyLookup(groups: [g], measurements: [:])).facts(g)
            XCTAssertEqual(facts.exceptions.map(\.verdict), [.problem], "\(failed) timed out")
            XCTAssertEqual(facts.members.failed, failed)
        }
    }

    func testTheGroupsOwnProblemKeepsItsVerdict() {
        let noted = group("AI", selected: "HK", [("HK", -1), ("SG", -1)], note: "regions-unavailable")
        let lookup = PolicyLatencyLookup(groups: [noted], measurements: [:])
        XCTAssertEqual(PolicyGroupContext(lookup: lookup).facts(noted).exceptions.map(\.verdict), [.problem, .attention])
        // A group that was to take a subscription's nodes and was left with REJECT alone: one red
        // problem, its lone REJECT not counted.
        let definitions = Dictionary(StructuredConfig("[Proxy Group]\n法国 = select, use=Alpha, node-filter=\"法国\"\n").groups.map { ($0.value.name, $0.value) },
                                     uniquingKeysWith: { a, _ in a })
        let empty = PolicyGroupContext(lookup: lookup, definitions: definitions).facts(group("法国", selected: "REJECT", [("REJECT", nil)]))
        XCTAssertEqual(empty.exceptions.map(\.verdict), [.problem])
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(PolicyGroupContext(lookup: lookup).facts(group("G", selected: "A", [("A", 30)])).exceptions.count, 0)
    }

    /// One group, with a nested group and a member whose app test differs from the core's own
    /// reading: the table's row and its status line, its 当前 column, the group inspector, the
    /// status menu, ⌘K and the activity page all read one set of facts (6.9 同源).
    func testOneGroupReadsTheSameEverywhere() throws {
        let auto = group("自动", "url-test", selected: "HK", [("HK", 40), ("JP", 90)])
        // The core still has JP at 120 ms; the app's own test since timed out: JP is 失败 now,
        // everywhere (the row counted the core's reading and said nothing while the inspector
        // said 1 个失败).
        let manual = group("手选", selected: "自动", [("自动", nil), ("JP", 120), ("SG", nil), ("REJECT", nil)])
        let groups = [auto, manual]
        let lookup = PolicyLatencyLookup(groups: groups, measurements: ["JP": -1])
        let organization = PolicyOrganization(document: StructuredConfig("[Proxy Group]\n手选 = select, 自动, JP, SG, REJECT\n自动 = url-test, HK, JP\n[Rule]\nFINAL,手选\n"),
                                              groups: groups)
        let context = PolicyGroupContext(lookup: lookup, organization: organization, testingGroups: ["手选"])
        let facts = context.facts(manual)

        // The facts themselves.
        XCTAssertEqual(facts.current, "自动")
        XCTAssertEqual(facts.latency, 40, "by the node its choice leads to")
        XCTAssertEqual(facts.total, 4)
        XCTAssertEqual(facts.members, NodeVerdicts([40, -1, nil]), "自动 by its node, JP by the app's test, REJECT not counted")
        XCTAssertEqual(facts.exceptions.map(\.text), [L("1 个失败")])
        XCTAssertTrue(facts.testing, "the group is being tested")
        XCTAssertEqual(facts.usage?.isDefault, true)

        // The policy table: the group's row carries these facts; its reading and testing are theirs;
        // the nested member's 当前 is the nested group's own facts.
        let rows = PolicyRows.make(groups, query: "", sort: [], context: context)
        let row = try XCTUnwrap(rows.first { $0.group.group == "手选" })
        XCTAssertEqual(row.facts, facts)
        XCTAssertEqual(row.latency, facts.latency)
        XCTAssertEqual(row.testing, facts.testing)
        XCTAssertEqual(row.members.first { $0.option?.name == "自动" }?.nestedFacts, context.facts(auto))
        // The group inspector and the activity page's exit inspector are built from the same
        // context by `Core.groupContext`; the status menu's submenu value and ⌘K's subtitle are
        // `current`, the title `title`.
        var palette = CommandPaletteModel.Snapshot()
        palette.running = true; palette.canChangeRouting = true
        palette.groups = groups.map(context.facts)
        let commands = CommandPaletteModel.commands(palette).filter { $0.section == .node }
        XCTAssertEqual(Set(commands.map(\.subtitle)), ["\(facts.title) · 当前 \(facts.current)"])
        // The same inputs give the same facts wherever they are built.
        XCTAssertEqual(PolicyGroupContext(lookup: PolicyLatencyLookup(groups: groups, measurements: ["JP": -1]), organization: organization,
                                          testingGroups: ["手选"]).facts(manual), facts)
    }

    /// The choice in words is one function: a load-balance group spreads, a relay is its chain,
    /// a group with nothing chosen is "—", a route that can only go direct says so.
    func testTheChoiceInWords() {
        let lb = group("均衡", "load-balance", selected: "*", [("A", 10), ("B", 20)])
        let relay = group("链", "relay", selected: "A", [("A", 10), ("B", 20)])
        let none = group("空", selected: "", [("A", nil)])
        let direct = group("直", selected: "DIRECT", [("DIRECT", nil)])
        let reject = group("拒", selected: "REJECT", [("REJECT", nil), ("A", nil)])
        let lookup = PolicyLatencyLookup(groups: [lb, relay, none, direct, reject], measurements: [:])
        let context = PolicyGroupContext(lookup: lookup)
        XCTAssertEqual(context.facts(lb).current, L("按连接分配"))
        XCTAssertTrue(context.facts(lb).spreads)
        XCTAssertNil(context.facts(lb).latency)
        XCTAssertEqual(context.facts(relay).current, "A → B")
        XCTAssertEqual(context.facts(none).current, "—")
        XCTAssertEqual(context.facts(direct).current, L("仅直连"))
        XCTAssertEqual(context.facts(reject).current, Outbound.title("REJECT"), "the one word for REJECT (VM round 13)")
        let lbTimedOut = PolicyGroupContext(lookup: PolicyLatencyLookup(groups: [lb], measurements: ["A": -1, "B": -1])).facts(lb)
        XCTAssertFalse(lbTimedOut.timesOut, "a group that spreads has no one node to time out")
    }

    /// No page works a group's facts out itself: counting members by their readings, wording the
    /// choice, judging the group or reading its note go through `PolicyGroupFacts` (as
    /// `NodesPageTests.testNoPageReadsLatenciesAroundTheLookup` does for readings).
    func testNoPageWorksOutAGroupAroundTheModel() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/SluiceApp").standardized
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".swift") }
        // What only the model does.
        let patterns = [
            "latencyMs ?? -1) >= 0", "latencyMs ?? 0) < 0", "$0.latencyMs != nil }",   // counting members by the core's readings
            "group.options.filter { PolicyRows.isMeasurable",                            // counting members
            ".problem(definition:", ".noteText != nil",                                  // judging the group
            "\"按连接分配\"", "\"仅直连\"", "\"拒绝连接\"",                                  // the choice in words
            "ShortLabel(group.selected)", "ShortLabel(g.selected)", "ShortLabel(nested.selected)",
            "type == \"load-balance\" &&", "type != \"load-balance\" &&",
        ]
        // Owners: the model; the reference chain (what the references sheet walks, by the
        // profile's own text); the core, which records test results.
        let owners: Set<String> = ["PolicyGroupFacts.swift", "PolicyOrganization.swift", "Core+Latency.swift", "Core.swift"]
        var offenders: [String] = []
        for name in files where !owners.contains(name) {
            let lines = try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where patterns.contains(where: line.contains) {
                offenders.append("\(name):\(i + 1)")
            }
        }
        XCTAssertEqual(offenders, [], "a group's fact worked out beside `PolicyGroupFacts`")
    }

    /// Two groups that would read the same say where the imported one comes from (VM round 17:
    /// 所属策略组 listed “AI” twice), in the one owner every page reads.
    func testCollidingGroupNamesSayTheirSource() {
        let labels = PolicyGroupContext.labels(["AI", "@Sluice%20Smart/group/AI", "@Air/group/HK", "Proxy"], templates: ["Sluice Smart"])
        XCTAssertEqual(labels["AI"], "AI")
        XCTAssertEqual(labels["@Sluice%20Smart/group/AI"], "AI · " + L("Sluice 模板"))
        XCTAssertEqual(labels["@Air/group/HK"], "HK", "a name no other group has keeps its short form")
        XCTAssertEqual(labels["Proxy"], "Proxy")
        let other = PolicyGroupContext.labels(["HK", "@Air/group/HK"], templates: [])
        XCTAssertEqual(other["@Air/group/HK"], "HK · Air")
    }

    /// A group listed as a choice reads its title too (VM round 18: ⌘K read “AI · Proxy” without
    /// “· Sluice 模板”): the menus, pickers and ⌘K all go through `optionLabel`.
    func testAGroupAsAChoiceReadsItsTitle() {
        let labels = PolicyGroupContext.labels(["AI", "@Sluice%20Smart/group/AI"], templates: ["Sluice Smart"])
        XCTAssertEqual(PolicyGroupFacts.optionLabel("@Sluice%20Smart/group/AI", labels: labels), "AI · " + L("Sluice 模板"))
        XCTAssertEqual(PolicyGroupFacts.optionLabel("AI", labels: labels), "AI")
        XCTAssertEqual(PolicyGroupFacts.optionLabel("DIRECT", labels: labels), L("直连"))
        XCTAssertEqual(PolicyGroupFacts.optionLabel("香港 01", labels: labels), "香港 01", "a node keeps its name")
        let group = PolicyGroup(group: "Proxy", type: "select", selected: "@Sluice%20Smart/group/AI",
                                options: ["AI", "@Sluice%20Smart/group/AI"].map { GroupOption(name: $0, latencyMs: nil) })
        XCTAssertEqual(PolicyGroupContext.current(group, lookup: PolicyLatencyLookup(groups: [group], measurements: [:]), labels: labels), "AI · " + L("Sluice 模板"))
    }
}
