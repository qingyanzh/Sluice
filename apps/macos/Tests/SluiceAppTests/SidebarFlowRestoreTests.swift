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
    /// docs/design-system.md 3.1: activity alone and untitled, then 代理 and 高级 (last); ⌘1–⌘5 for
    /// the pages above 高级. Requests and the log are the panel window's, not pages here.
    func testTheSidebarHoldsActivityThenTwoGroupsWithAdvancedLast() {
        XCTAssertEqual(Pane.sections.map(\.1), [[.activity], [.policy, .nodes, .rule, .egressGuard], [.tokenUsage, .accounts],
                                                [.ruleSets, .modules, .scripts, .rewrite, .dns, .service]])
        XCTAssertEqual(Pane.sections.map(\.0), ["", "代理", "扩展", "高级"], "activity has no group title")
        // The extensions have no ⌘ number and are listed only while turned on.
        XCTAssertEqual(Pane.extensions.compactMap(\.feature), [.tokenUsage, .accounts])
        XCTAssertEqual(Pane.sections.last?.1, Pane.advanced)
        XCTAssertEqual(Pane.numbered, [.activity, .policy, .nodes, .rule, .egressGuard])
        let listed = Pane.sections.flatMap(\.1)
        XCTAssertFalse(listed.contains(.profile), "the profile switcher is the profile page's entry")
        XCTAssertFalse(listed.contains(.overview), "settings are a window")
        // Every page is reachable: the list, the switcher, the settings row.
        XCTAssertEqual(Set(listed + [.profile, .overview, .subscriptions]), Set(Pane.allCases))
        // ⌘K lists the sidebar's pages in its order, then the profile page and settings.
        XCTAssertEqual(Array(Pane.ordered.prefix(listed.count)), listed)
        XCTAssertEqual(Array(Pane.ordered.suffix(2)), [.profile, .overview])
        XCTAssertEqual(Set(Pane.ordered).count, Pane.ordered.count)
    }

    /// An extension's page is there only while the extension is on (设置 → 扩展).
    func testAnExtensionsPageIsThereOnlyWhileItIsOn() throws {
        let suite = "ExtensionPanes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(Pane.tokenUsage.isAvailable(defaults) && Pane.accounts.isAvailable(defaults), "on by default")
        defaults.set(false, forKey: OptionalFeature.accounts.key)
        XCTAssertFalse(Pane.accounts.isAvailable(defaults))
        XCTAssertTrue(Pane.tokenUsage.isAvailable(defaults), "each extension on its own")
        XCTAssertTrue(Pane.policy.isAvailable(defaults), "the proxy's pages are always there")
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

