import XCTest
@testable import SluiceApp

final class PolicyFlowLayoutTests: XCTestCase {
    private let template = "@Sluice%20模板/group/"

    private func layout() -> PolicyFlowLayout {
        let nodes = (1...6).map { "@Air/HK%2001-\($0)" }
        let groups: [(name: String, type: String, members: [String])] = [
            (template + "AI", "select", [template + "默认出口", "DIRECT"]),
            (template + "默认出口", "select", [template + "自动选择", template + "全部节点", "DIRECT"]),
            (template + "自动选择", "url-test", nodes),
            (template + "全部节点", "select", nodes.reversed()),
            (template + "广告拦截", "select", ["REJECT", "DIRECT"]),
        ]
        let rules: [(number: Int, type: String, policy: String)] = [
            (1, "GEOSITE", "DIRECT"), (2, "GEOSITE", template + "广告拦截"), (3, "GEOSITE", template + "AI"),
            (4, "GEOIP", template + "AI"), (5, "GEOSITE", "DIRECT"), (6, "FINAL", template + "默认出口"),
        ]
        return PolicyFlowLayout(groups: groups, rules: rules)
    }

    func testNamesAreReadableAndExitsShareTheLastColumn() {
        let flow = layout()
        let boxes = flow.columns.joined()
        XCTAssertFalse(boxes.contains { $0.title.contains("%") || $0.title.hasPrefix("@") })
        XCTAssertEqual(boxes.filter { $0.title == "直连" }.count, 1, "one 直连 box however many groups list DIRECT")
        let last = flow.columns.count - 1
        for box in boxes where [.direct, .reject, .node, .nodes].contains(box.kind) {
            XCTAssertEqual(box.column, flow.columns.firstIndex { $0.contains(box) }, "column index is consistent")
            XCTAssertTrue(flow.columns[last].contains(box), "\(box.title) is an exit")
        }
    }

    func testRuleCountsSitOnTheChosenBoxes() {
        let boxes = Array(layout().columns.joined())
        XCTAssertEqual(boxes.first { $0.id == "exit:DIRECT" }?.rules, 2)
        let ai = boxes.first { $0.id == template + "AI" }
        XCTAssertEqual(ai?.rules, 2)
        XCTAssertEqual(ai?.ruleTypes, ["GEOSITE", "GEOIP"])
        XCTAssertEqual(boxes.first { $0.id == template + "默认出口" }?.final, true)
    }

    func testGroupsWithTheSameNodesShareOneBox() {
        let flow = layout()
        let stacks = flow.columns.joined().filter { $0.kind == .nodes }
        XCTAssertEqual(stacks.count, 1)
        let parents = Set(flow.links.filter { $0.to == stacks[0].id }.map(\.from))
        XCTAssertEqual(parents, [template + "自动选择", template + "全部节点"])
        XCTAssertEqual(stacks[0].detail, "Air · HK 01-1 等")
    }

    func testFocusPathAndSearch() {
        let flow = layout()
        let path = flow.path(through: template + "广告拦截")
        XCTAssertTrue(path.contains("exit:REJECT"))
        XCTAssertFalse(path.contains(template + "AI"))
        XCTAssertEqual(flow.first(matching: "广告"), template + "广告拦截")
        XCTAssertNil(flow.first(matching: "  "))
    }
}

final class SidebarOrderTests: XCTestCase {
    func testTheSidebarHoldsDailyPlacesAndAdvancedPagesHaveAWindow() {
        XCTAssertEqual(Pane.sections.map(\.1), [[.activity, .requests, .logs], [.policy, .nodes, .rule, .egressGuard], [.extensions]])
        XCTAssertEqual(Pane.sections.map(\.0), ["概览", "代理", "扩展"], "each block is named")
        XCTAssertEqual(Pane.advanced, [.ruleSets, .modules, .scripts, .rewrite, .dns, .service])
        let listed = Pane.sections.flatMap(\.1)
        XCTAssertTrue(Set(listed).isDisjoint(with: Pane.advanced), "advanced pages live in their own window")
        XCTAssertFalse(listed.contains(.profile), "the profile switcher is the profile page's entry")
        XCTAssertFalse(listed.contains(.overview), "settings are a window")
        // Every page is reachable: the list, the 高级配置 window, the switcher, the settings row.
        XCTAssertEqual(Set(listed + Pane.advanced + [.profile, .overview, .subscriptions]), Set(Pane.allCases))
        // ⌘K and ⌘-numbers list the daily places first, then the advanced pages.
        XCTAssertEqual(Array(Pane.ordered.prefix(listed.count)), listed)
        XCTAssertEqual(Array(Pane.ordered.suffix(2)), [.profile, .overview])
        XCTAssertEqual(Set(Pane.ordered).count, Pane.ordered.count)
    }
}

final class ClaudeDesktopRestoreTests: XCTestCase {
    func testRestoresOnlyASavedAccountThatStillExists() {
        let saved = UUID()
        XCTAssertEqual(ClaudeDesktopRestore.target(lastOpened: saved.uuidString, profiles: [saved], enabled: true), saved)
        XCTAssertNil(ClaudeDesktopRestore.target(lastOpened: "default", profiles: [saved], enabled: true))
        XCTAssertNil(ClaudeDesktopRestore.target(lastOpened: nil, profiles: [saved], enabled: true))
        XCTAssertNil(ClaudeDesktopRestore.target(lastOpened: UUID().uuidString, profiles: [saved], enabled: true), "removed account")
        XCTAssertNil(ClaudeDesktopRestore.target(lastOpened: saved.uuidString, profiles: [saved], enabled: false))
    }
}

