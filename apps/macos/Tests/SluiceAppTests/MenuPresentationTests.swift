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

    func testAutomaticTestsDeduplicateAliasesPrioritizeCurrentLeafAndHonorProbeURL() {
        let node = SubscriptionNode(id: "@Airport/HK", name: "HK", source: "Airport", aliases: ["HK"])
        let groups = [group("Proxy", selected: "HK", options: ["HK", "@Airport/HK", "DIRECT", "REJECT"], url: "http://127.0.0.1/check")]
        XCTAssertEqual(MenuPolicyPresentation.testCandidates(groups: groups, nodes: [node], preferred: ["Proxy"]), ["@Airport/HK", "DIRECT"])
        let urls = MenuPolicyPresentation.probeURLs(groups: groups, nodes: [node])
        XCTAssertEqual(urls[node.id], "http://127.0.0.1/check")
        XCTAssertEqual(urls["HK"], urls[node.id])
        XCTAssertEqual(MenuPolicyPresentation.testCandidates(groups: [], nodes: [], preferred: ["DIRECT"]), ["DIRECT"])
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

    func testApplicationFilterCountsAndUnknownApplication() {
        let names: [String?] = ["WeChat", " WeChat ", "Safari", nil, "  "]
        let counts = ApplicationRequestFilter.counts(names)
        XCTAssertEqual(counts.first { $0.id == "WeChat" }?.count, 2)
        XCTAssertEqual(counts.first { $0.id == "未识别应用" }?.count, 2)
        XCTAssertTrue(ApplicationRequestFilter.admits(" WeChat ", selected: "WeChat"))
        XCTAssertFalse(ApplicationRequestFilter.admits("Safari", selected: "WeChat"))
        XCTAssertTrue(ApplicationRequestFilter.admits(nil, selected: "未识别应用"))
        XCTAssertTrue(ApplicationRequestFilter.admits(nil, selected: nil))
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
