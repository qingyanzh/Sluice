import XCTest
@testable import SluiceApp

final class SubscriptionRenameTests: XCTestCase {
    func testRenameMovesOnlySourceReferencesAndKeepsOtherContent() throws {
        let text = """
        # @A/HK must remain a comment
        [Subscription]
        A = policy-path="https://example.test/@A/HK", import-groups=false, future="keep,me"
        B = policy-path="file:///tmp/b"
        [Proxy Group]
        Main = select, @A/HK, @A/group/Auto, @B/HK, use=A|B
        Same = select, DIRECT
        [Rule]
        DOMAIN,old.example,@A/HK,no-resolve
        FINAL,Main
        """
        let renamed = try SubscriptionChanges.rename("A", to: "工作 A", in: text)
        let doc = StructuredConfig(renamed)
        XCTAssertEqual(doc.subscriptionNames, ["工作 A", "B"])
        XCTAssertEqual(doc.groups[0].value.sources, ["工作 A", "B"])
        XCTAssertEqual(doc.groups[0].value.members, ["@工作%20A/HK", "@工作%20A/group/Auto", "@B/HK"])
        XCTAssertEqual(doc.rules[0].value.policy, "@工作%20A/HK")
        XCTAssertEqual(doc.rules[0].value.options, "no-resolve")
        XCTAssertTrue(renamed.contains("https://example.test/@A/HK"))
        XCTAssertTrue(renamed.contains("# @A/HK must remain a comment"))
        XCTAssertTrue(renamed.contains("future=\"keep,me\""))
        XCTAssertThrowsError(try SubscriptionChanges.rename("A", to: "Same", in: text))
        for name in ["A|B", "DIRECT", "#hidden", "@reserved", "A,B"] {
            XCTAssertThrowsError(try SubscriptionChanges.rename("A", to: name, in: text))
        }
    }

    func testRenameMovesTheManagedRulePositionWithTheSource() throws {
        let text = "[Subscription]\nAir = policy-path=\"https://a.example/clash.yaml\", import-groups=true, import-rules=true\n[Proxy Group]\n默认出口 = select, use=Air\n[Rule]\nDOMAIN,local.example,DIRECT\nSUBSCRIPTION-RULES,Air\nFINAL,默认出口\n"
        let renamed = try SubscriptionChanges.rename("Air", to: "Work", in: text)
        XCTAssertTrue(renamed.contains("Work = policy-path=\"https://a.example/clash.yaml\", import-groups=true, import-rules=true"))
        XCTAssertTrue(renamed.contains("SUBSCRIPTION-RULES,Work\nFINAL,默认出口"))
        let skipping = try SubscriptionChanges.rename("Air", to: "Work", in: text.replacingOccurrences(of: "SUBSCRIPTION-RULES,Air", with: "SUBSCRIPTION-RULES,Air,skip=ab12|cd34"))
        XCTAssertTrue(skipping.contains("SUBSCRIPTION-RULES,Work,skip=ab12|cd34\n"))
        XCTAssertEqual(StructuredConfig(renamed).unparsedCount(in: "Rule"), 0)
    }

    func testManagedSourceChangesNameGroupsAndRuleCounts() throws {
        let json = #"{"at": 10, "added": ["SG"], "removed": [], "groups_added": ["Video"], "groups_removed": ["AI"], "rules": [118, 120]}"#
        let change = try JSONDecoder().decode(SubscriptionStatus.Change.self, from: Data(json.utf8))
        XCTAssertEqual(SubscriptionNotice(source: "Air", change: change).summary, "新增 1 个节点，新增策略组 Video，移除策略组 AI，规则 118 → 120 条")
        let plain = try JSONDecoder().decode(SubscriptionStatus.Change.self, from: Data(#"{"at": 1, "added": [], "removed": ["HK"]}"#.utf8))
        XCTAssertEqual(SubscriptionNotice(source: "Air", change: plain).summary, "移除 1 个节点")
    }

    @MainActor func testStoppedRenamePreservesSelectionsAndSourceSettings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nodes = root.appendingPathComponent("nodes.txt")
        try "HK = trojan, hk.example, 443, password=fixture\n".write(to: nodes, atomically: true, encoding: .utf8)
        let config = root.appendingPathComponent("base.conf")
        // This integration invokes the strict core catalog. Unknown-field text
        // preservation is covered by the two pure editing tests above.
        let text = "[General]\napi-listen=127.0.0.1:0\n[Subscription]\nA = policy-path=\"\(nodes.absoluteString)\", import-groups=false, update-interval=3600\n[Proxy Group]\nMain = select, DIRECT, @A/HK, use=A\n[Rule]\nFINAL,Main\n"
        try text.write(to: config, atomically: true, encoding: .utf8)
        let suite = "SubscriptionRename.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        var history = SubscriptionTrafficLedger()
        history.days[SubscriptionTrafficLedger.day()] = ["A": 12345]
        defaults.set(try JSONEncoder().encode(history), forKey: "subscriptionTraffic.v1")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let selections = URL(fileURLWithPath: core.configPath).appendingPathExtension("selections.json")
        try JSONEncoder().encode(["Main": "@A/HK"]).write(to: selections)
        let source = try XCTUnwrap(SubscriptionSource.all(in: core.readConfig(), statuses: []).first)
        let error = await core.renameSubscription(source, to: "工作")
        XCTAssertNil(error)
        XCTAssertEqual(core.subscriptionTraffic.today("工作"), 12345)
        XCTAssertEqual(core.subscriptionTraffic.sources(), ["工作"])
        XCTAssertEqual(StructuredConfig(core.readConfig()).groups[0].value.sources, ["工作"])
        XCTAssertTrue(core.readConfig().contains("import-groups=false, update-interval=3600"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: selections)), ["Main": "@工作/HK"])
        // The rename returns before the background catalog refresh, which it leaves running:
        // awaited here, not polled against a clock (todo 20: the 4-second poll failed when
        // other tools held the threads the refresh needed).
        let refresh = try XCTUnwrap(core.subscriptionEditRefresh)
        await refresh.value
        XCTAssertEqual(core.catalogNodes.first?.id, "@工作/HK")
        XCTAssertEqual(core.state, .stopped)
    }

    /// Tools still running (one per processor, as earlier tests or slow downloads leave them)
    /// do not hold the threads another tool needs: the refresh after a rename waited for them
    /// (todo 20), when `runTool` blocked a thread of Swift's cooperative pool for each child.
    func testRunningToolsDoNotHoldBackAnotherTool() async throws {
        actor Order { var finished: [String] = []; func add(_ name: String) { finished.append(name) } }
        let order = Order()
        let waiting = (0...ProcessInfo.processInfo.activeProcessorCount).map { _ in
            Task.detached(priority: .utility) { _ = await runTool("/bin/sleep", ["5"]); await order.add("sleep") }
        }
        defer { waiting.forEach { $0.cancel() } }
        try await Task.sleep(for: .milliseconds(200))
        let quick = await Task.detached(priority: .utility) { await runTool("/bin/echo", ["ok"]) }.value
        await order.add("echo")
        XCTAssertEqual(quick.0, 0)
        XCTAssertEqual(quick.1, "ok\n")
        let finished = await order.finished
        XCTAssertEqual(finished, ["echo"])
    }
}
