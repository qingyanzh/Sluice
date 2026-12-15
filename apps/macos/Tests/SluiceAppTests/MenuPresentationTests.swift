import XCTest
@testable import SluiceApp

final class MenuPresentationTests: XCTestCase {
    private func group(_ name: String, selected: String, options: [String], url: String? = nil) -> PolicyGroup {
        PolicyGroup(group: name, type: "select", selected: selected,
                    options: options.map { GroupOption(name: $0, latencyMs: nil) }, url: url)
    }

    func testNestedGroupsShowTheSelectedLeafLatencyAndDetectCycles() {
        let groups = [group("Proxy", selected: "Auto", options: ["Auto", "DIRECT"]),
                      group("Auto", selected: "HK", options: ["HK", "JP"])]
        let lookup = PolicyLatencyLookup(groups: groups, measurements: ["HK": 123, "JP": 456])
        XCTAssertEqual(lookup.latency("Proxy"), 123)
        XCTAssertEqual(lookup.latency("Auto"), 123)
        XCTAssertEqual(lookup.latency("JP"), 456)
        XCTAssertNil(lookup.latency("Unknown"))
        let cycle = PolicyLatencyLookup(groups: [group("A", selected: "B", options: ["B"]), group("B", selected: "A", options: ["A"])], measurements: [:])
        XCTAssertNil(cycle.leaf("A"))
        XCTAssertNil(cycle.latency("A"))
    }

    func testAutomaticTestsPrioritizeCurrentLeafAndHonorProbeURL() {
        let node = SubscriptionNode(id: "@Airport/HK", name: "HK", source: "Airport")
        let groups = [group("Proxy", selected: "@Airport/HK", options: ["@Airport/HK", "DIRECT", "REJECT"], url: "http://127.0.0.1/check")]
        XCTAssertEqual(MenuPolicyPresentation.testCandidates(groups: groups, nodes: [node], preferred: ["Proxy"]), ["@Airport/HK"],
                       "DIRECT is no node: not tested as one option among others")
        let urls = MenuPolicyPresentation.probeURLs(groups: groups)
        XCTAssertEqual(urls[node.id], "http://127.0.0.1/check")
        XCTAssertEqual(MenuPolicyPresentation.testCandidates(groups: [], nodes: [], preferred: ["DIRECT"]), ["DIRECT"], "the current route is measured")
        XCTAssertEqual(urls["DIRECT"], MenuPolicyPresentation.directProbeURL, "through a site reachable without a proxy")
    }

    func testExplicitNestedGroupResultReplacesItsCachedLeafLatency() {
        let groups = [group("Proxy", selected: "Region", options: ["Region"]),
                      group("Region", selected: "HK", options: ["HK"])]
        let fresh = PolicyLatencyLookup(groups: groups, measurements: ["HK": 25, "Region": 340])
        XCTAssertEqual(fresh.latency("Region"), 340)
        XCTAssertEqual(fresh.latency("Proxy"), 340)
        XCTAssertEqual(fresh.latency("HK"), 25)
        let failed = PolicyLatencyLookup(groups: groups, measurements: ["HK": 25, "Region": -1])
        XCTAssertEqual(failed.latency("Region"), -1, "A failed new test must not display an old successful leaf value")
        let snapshot = PolicyLatencyLookup(groups: groups, measurements: ["HK": 120, "Region": 25], explicitTests: ["HK"])
        XCTAssertEqual(snapshot.latency("Region"), 120, "A generic group snapshot must not mask an updated leaf probe")
    }

    func testLargeUntestedCatalogAndOptionMeasurementFallback() {
        var groups = (0..<200).map { index in
            group("Group\(index)", selected: "Node\(index * 100)", options: (0..<100).map { "Node\(index * 100 + $0)" })
        }
        groups[199].options[99] = GroupOption(name: "Node19999", latencyMs: 321)
        let start = ContinuousClock.now
        let lookup = PolicyLatencyLookup(groups: groups, measurements: [:])
        for index in 0..<19999 { XCTAssertNil(lookup.latency("Node\(index)")) }
        XCTAssertEqual(lookup.latency("Node19999"), 321)
        let elapsed = start.duration(to: .now)
        XCTAssertLessThan(elapsed, .seconds(2), "An untested catalog must not rescan every option for each lookup")
        print("MENU_LATENCY_INDEX: 200 groups / 20,000 lookups: \(elapsed)")
    }

    func testMenuModesAndInactiveIconDoNotDependOnSavedEnhancedConfiguration() {
        XCTAssertTrue(MenuPolicyPresentation.showsGroups(mode: .rule))
        XCTAssertFalse(MenuPolicyPresentation.showsGroups(mode: .global))
        XCTAssertFalse(MenuPolicyPresentation.showsGroups(mode: .direct))
        XCTAssertTrue(MenuPolicyPresentation.dimsIcon(enabled: true, systemProxy: false, enhanced: false))
        XCTAssertFalse(MenuPolicyPresentation.dimsIcon(enabled: true, systemProxy: true, enhanced: false))
        XCTAssertFalse(MenuPolicyPresentation.dimsIcon(enabled: true, systemProxy: true, enhanced: true))
        XCTAssertFalse(MenuPolicyPresentation.dimsIcon(enabled: false, systemProxy: false, enhanced: false))
    }

    func testDirectOnlyPolicyIsNotPresentedAsARegionalProxyNode() {
        let region = group("Vietnam", selected: "DIRECT", options: ["DIRECT"])
        let service = group("Apple", selected: "DIRECT", options: ["DIRECT", "HK"])
        let nested = group("Nested", selected: "Vietnam", options: ["Vietnam", "REJECT"])
        let lookup = PolicyLatencyLookup(groups: [region, service, nested], measurements: [:])
        XCTAssertTrue(lookup.onlyDirect("Vietnam"))
        XCTAssertTrue(lookup.onlyDirect("Nested"))
        XCTAssertFalse(lookup.onlyDirect("Apple"))
        XCTAssertFalse(lookup.onlyDirect("REJECT"))
        XCTAssertEqual(PolicyGroupContext.current(region, lookup: lookup, labels: [:]), "仅直连")
        XCTAssertEqual(PolicyGroupContext.current(service, lookup: lookup, labels: [:]), "直连")
        XCTAssertTrue(PolicyGroupFacts.optionLabel("DIRECT", labels: [:]).contains("直连"))
    }

    func testProbeResponseRetainsActualOutboundTargetAndHTTPStatus() throws {
        let json = #"{"node":"Proxy","outbound":"@Source/HK","ok":true,"connect_ms":123,"latency_ms":305,"status":204,"error":null,"test_url":"https://www.gstatic.com/generate_204"}"#
        let result = try JSONDecoder().decode(NodeTestResult.self, from: Data(json.utf8))
        XCTAssertEqual(result.outbound, "@Source/HK")
        XCTAssertEqual(result.testURL, "https://www.gstatic.com/generate_204")
        XCTAssertEqual(result.status, 204)
        XCTAssertEqual(result.latencyMs, 305)
    }

    /// Counted and filtered through the request page's own filter (`DashboardRequestFilters`).
    func testApplicationFilterCountsAndUnknownApplication() throws {
        // Names no Mac has installed: an installed app would be shown by its bundle's name
        // (WeChat as 微信 on a Mac that has it), which made this depend on the machine.
        let names: [String?] = ["SluiceFixtureClient", " SluiceFixtureClient ", "SluiceOtherFixture", nil, "  "]
        let rows = try names.enumerated().map { index, name in
            var json: [String: Any] = ["id": index + 1, "time_ms": 1000, "network": "tcp", "target": "a.example:443",
                                       "policy": "DIRECT", "outbound": "DIRECT", "rule": "FINAL"]
            if let name { json["process"] = name }
            return DashboardRequest(try JSONDecoder().decode(Connection.self, from: JSONSerialization.data(withJSONObject: json)))
        }
        var filters = DashboardRequestFilters()
        let groups = filters.apply(to: rows, sortedBy: []).groups
        let client = ApplicationRequestFilter.key("SluiceFixtureClient")
        XCTAssertEqual(groups[client]?.count, 2)
        XCTAssertEqual(groups[ApplicationRequestFilter.unidentified]?.count, 2)
        XCTAssertEqual(groups.count, 3)
        filters.selectedGroup = client
        XCTAssertEqual(filters.apply(to: rows, sortedBy: []).rows.map(\.number).sorted(), [1, 2])
        filters.selectedGroup = ApplicationRequestFilter.unidentified
        XCTAssertEqual(filters.apply(to: rows, sortedBy: []).rows.map(\.number).sorted(), [4, 5])
        filters.selectedGroup = nil
        XCTAssertEqual(filters.apply(to: rows, sortedBy: []).rows.count, 5)
    }

    /// The unidentified group's words come from the title only, never from the key.
    func testTheUnidentifiedGroupIsTitledUnknownApp() throws {
        XCTAssertEqual(ApplicationRequestFilter.owner(nil).name, L("未识别的应用"))
        XCTAssertEqual(ApplicationRequestFilter.resolve("Safari", display: { $0 }).name, "Safari")
        // In English, through the app's own table (the test host runs in Chinese).
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Localization/en.lproj/Localizable.strings").standardized
        let english = try XCTUnwrap(NSDictionary(contentsOf: file) as? [String: String])
        XCTAssertEqual(Localization.Table(english).lookup("未识别的应用"), "Unknown app")
    }

    /// A process whose display name comes out empty keeps its own name: it is not listed with
    /// the requests the core named no process for.
    func testAnEmptyDisplayNameFallsBackToTheProcess() {
        XCTAssertEqual(ApplicationRequestFilter.resolve("SluiceFixtureClient", display: { _ in "" }).name, "SluiceFixtureClient")
        XCTAssertEqual(ApplicationRequestFilter.resolve(" SluiceFixtureClient ", display: { _ in "  " }).name, "SluiceFixtureClient")
        XCTAssertEqual(ApplicationRequestFilter.resolve("", display: { _ in "" }).key, ApplicationRequestFilter.unidentified)
        XCTAssertEqual(AppNames.named("", process: "helperd"), "helperd")
        XCTAssertEqual(AppNames.named("微信", process: "WeChat"), "微信")
    }

    func testProfileSnapshotInvalidatesAfterFileChanges() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".conf")
        defer { try? FileManager.default.removeItem(at: path) }
        let loader = ProfileSnapshotLoader()
        try "[Rule]\nFINAL,DIRECT\n".write(to: path, atomically: true, encoding: .utf8)
        let first = try await loader.load(path.path)
        let cached = try await loader.load(path.path)
        XCTAssertEqual(cached.text, first.text)
        XCTAssertEqual(cached.summary.finalPolicy, "DIRECT")
        try "[Rule]\nFINAL,MyProxy\n".write(to: path, atomically: true, encoding: .utf8)
        let next = try await loader.load(path.path)
        XCTAssertEqual(next.summary.finalPolicy, "MyProxy")
        XCTAssertNotEqual(next.text, first.text)
    }
}
