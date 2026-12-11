import XCTest
@testable import SluiceApp

final class CommandPaletteTests: XCTestCase {
    private func group(_ name: String, type: String = "select", selected: String, _ options: [String]) throws -> PolicyGroupFacts {
        let json = """
        {"group":"\(name)","type":"\(type)","selected":"\(selected)","options":[\(options.map { "{\"name\":\"\($0)\"}" }.joined(separator: ","))]}
        """
        let group = try JSONDecoder().decode(PolicyGroup.self, from: Data(json.utf8))
        return PolicyGroupContext(lookup: PolicyLatencyLookup(groups: [group], measurements: [:])).facts(group)
    }

    func testStoppedCoreOffersPagesAndProfilesButNoRoutingChanges() {
        var state = CommandPaletteModel.Snapshot()
        state.canTakeOver = true
        state.profiles = ["Default", "Work"]; state.activeProfile = "Default"
        let commands = CommandPaletteModel.commands(state)
        XCTAssertEqual(commands.first?.action, .systemProxy(true))
        XCTAssertTrue(commands.contains { $0.action == .panel(.logs) })
        XCTAssertTrue(commands.contains { $0.action == .profile("Work") })
        XCTAssertFalse(commands.contains { $0.action == .profile("Default") }, "the active profile is not a destination")
        XCTAssertFalse(commands.contains { $0.section == .mode || $0.section == .node || $0.action == .reload })
    }

    /// The panel and each of its views are destinations; the old words find it too.
    func testPanelAndItsViewsAreDestinations() {
        let commands = CommandPaletteModel.commands(CommandPaletteModel.Snapshot())
        XCTAssertTrue(commands.contains { $0.action == .panel(nil) && $0.title == AppCommand.openPanel.title })
        XCTAssertEqual(commands.filter { if case .panel(.some) = $0.action { true } else { false } }.count, 6)
        XCTAssertEqual(CommandPaletteModel.filter(commands, query: "日志").first?.action, .panel(.logs))
        XCTAssertEqual(CommandPaletteModel.filter(commands, query: "dashboard").first?.action, .panel(nil))
    }

    func testProfilesCanBeCreatedAndImportedAndSubscriptionsFoundByName() {
        var state = CommandPaletteModel.Snapshot()
        XCTAssertTrue(CommandPaletteModel.commands(state).contains { $0.action == .newProfile })
        XCTAssertTrue(CommandPaletteModel.commands(state).contains { $0.action == .page(.addSubscription) })
        XCTAssertTrue(CommandPaletteModel.commands(state).contains { $0.action == .pane(.subscriptions) })
        XCTAssertEqual(CommandPaletteModel.filter(CommandPaletteModel.commands(state), query: "新建").first?.action, .newProfile)
        state.busy = true
        XCTAssertFalse(CommandPaletteModel.commands(state).contains { $0.action == .newProfile || $0.action == .page(.addNode) })
    }

    func testRunningCoreOffersOtherModesAndOnlyUnselectedOptionsOfSelectableGroups() throws {
        var state = CommandPaletteModel.Snapshot()
        state.running = true; state.canChangeRouting = true; state.mode = "rule"
        state.groups = [try group("Proxy", selected: "HK", ["HK", "JP"]), try group("Auto", type: "url-test", selected: "HK", ["HK", "US"])]
        let commands = CommandPaletteModel.commands(state)
        XCTAssertEqual(commands.filter { $0.section == .mode }.map(\.action), [.mode("direct"), .mode("global")])
        XCTAssertEqual(commands.filter { $0.section == .node }.map(\.action), [.select(group: "Proxy", option: "JP")])
        state.busy = true
        XCTAssertFalse(CommandPaletteModel.commands(state).contains { $0.section == .node || $0.action == .reload })
    }

    func testFilterNeedsEveryWordRanksTitlePrefixFirstAndHidesNodesUntilSearched() throws {
        var state = CommandPaletteModel.Snapshot()
        state.running = true; state.canChangeRouting = true
        state.groups = [try group("Proxy", selected: "HK", ["HK", "JP 东京", "日志节点"])]
        let commands = CommandPaletteModel.commands(state)
        XCTAssertFalse(CommandPaletteModel.filter(commands, query: "").contains { $0.section == .node })
        XCTAssertEqual(CommandPaletteModel.filter(commands, query: "jp proxy").map(\.action), [.select(group: "Proxy", option: "JP 东京")])
        XCTAssertEqual(CommandPaletteModel.filter(commands, query: "日志").first?.action, .panel(.logs), "a title prefix outranks a later substring match")
        XCTAssertEqual(CommandPaletteModel.filter(commands, query: "LOGS").first?.action, .panel(.logs), "English keywords match without regard to case")
        XCTAssertTrue(CommandPaletteModel.filter(commands, query: "nothing-like-this").isEmpty)
    }
}
