import AppKit
import SluiceMenuKit
import XCTest
@testable import SluiceApp

/// The status menu's 测试延迟 row counts this group's options as the core reports them
/// (design-system.md 9.5): "正在测试… 12/60", the value only, in the app's menu and the helper's.
final class MenuTestProgressTests: XCTestCase {
    func testTitleShowsTheCountOnlyWhileTesting() {
        let count = LatencyTestProgress(done: 12, total: 60)
        XCTAssertEqual(MenuLatencyTestView.title(testing: true, progress: count, failed: false, finished: false, translate: { $0 }), "正在测试… 12/60")
        XCTAssertEqual(MenuLatencyTestView.title(testing: true, progress: nil, failed: false, finished: false, translate: { $0 }), "正在测试…",
                       "Before the first result there is no count yet")
        XCTAssertEqual(MenuLatencyTestView.title(testing: false, progress: count, failed: false, finished: true, translate: { $0 }), "测试完成 · 重新测试")
        XCTAssertEqual(MenuLatencyTestView.title(testing: false, progress: nil, failed: true, finished: true, translate: { $0 }), "测试失败 · 点按重试")
        XCTAssertEqual(MenuLatencyTestView.title(testing: false, progress: nil, failed: false, finished: false, translate: { $0 }), "测试延迟")
        let english = ["正在测试…": "Testing…"]
        XCTAssertEqual(MenuLatencyTestView.title(testing: true, progress: count, failed: false, finished: false, translate: { english[$0] ?? $0 }), "Testing… 12/60")
    }

    func testShownCountNeedsMoreThanOneOptionWithinRange() {
        XCTAssertEqual(LatencyTestProgress.shown(done: 0, total: 60), LatencyTestProgress(done: 0, total: 60))
        XCTAssertEqual(LatencyTestProgress.shown(done: 60, total: 60), LatencyTestProgress(done: 60, total: 60))
        XCTAssertNil(LatencyTestProgress.shown(done: 1, total: 1), "One option alone has nothing to count")
        XCTAssertNil(LatencyTestProgress.shown(done: 61, total: 60))
        XCTAssertNil(LatencyTestProgress.shown(done: -1, total: 60))
    }

    @MainActor func testControlUpdatesTheValueInPlace() {
        var testing = false, count: LatencyTestProgress?
        let control = MenuLatencyTestView(isTesting: { testing }, failure: { false }, progress: { count }) { testing = true }
        let frame = control.frame
        control.runTest()
        XCTAssertEqual(control.button.title, "正在测试…")
        XCTAssertNil(control.progressNow)
        count = LatencyTestProgress(done: 12, total: 60); control.refresh()
        XCTAssertEqual(control.button.title, "正在测试… 12/60")
        XCTAssertEqual(control.progressNow, count)
        XCTAssertEqual(control.frame, frame, "Only the words change: the row keeps its size")
        testing = false; control.refresh()
        XCTAssertEqual(control.button.title, "测试完成 · 重新测试")
        XCTAssertNil(control.progressNow, "A finished test shows no count")
    }

    func testHelperDocumentCarriesTheCountAndReadsOlderDocuments() throws {
        let row = MenuRowData.LatencyTest(testing: true, failed: false, progress: LatencyTestProgress(done: 3, total: 9))
        let decoded = try JSONDecoder().decode(MenuRowData.LatencyTest.self, from: JSONEncoder().encode(row))
        XCTAssertEqual(decoded, row)
        let older = try JSONDecoder().decode(MenuRowData.LatencyTest.self, from: Data(#"{"testing":true,"failed":false}"#.utf8))
        XCTAssertNil(older.progress)
    }

    func testStreamFramesCarryTheCoreCount() throws {
        var parser = GroupTestStreamParser()
        for byte in #"{"kind":"result","done":12,"total":60,"name":"HK","latency_ms":17}"#.utf8 { _ = try parser.append(byte) }
        guard case .result(let option, _, let count) = try parser.finish() else { return XCTFail("Expected a result frame") }
        XCTAssertEqual(option.name, "HK")
        XCTAssertEqual(count, LatencyTestProgress(done: 12, total: 60))
        var older = GroupTestStreamParser()
        for byte in #"{"kind":"result","name":"HK","latency_ms":17}"#.utf8 { _ = try older.append(byte) }
        guard case .result(_, _, let none) = try older.finish() else { return XCTFail("Expected a result frame") }
        XCTAssertNil(none, "A core older than the count shows no count")
    }

    @MainActor func testCoreGivesEachGroupItsOwnCountWhileItRuns() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "MenuTestProgress.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        core.groupTestCounts = ["Proxy": .init(done: 12, total: 60), "Video": .init(done: 1, total: 1)]
        XCTAssertNil(core.groupTestProgress("Proxy"), "Not testing: no count")
        core.testingGroups = ["Proxy", "Video", "Auto"]
        XCTAssertEqual(core.groupTestProgress("Proxy"), LatencyTestProgress(done: 12, total: 60))
        XCTAssertNil(core.groupTestProgress("Video"), "One option alone shows no count")
        XCTAssertNil(core.groupTestProgress("Auto"), "No result yet: no count")

        XCTAssertNil(core.batchTestProgress)
        core.batchTotal = 5; core.batchPendingNodes = ["A", "B"]
        XCTAssertEqual(core.batchTestProgress, LatencyTestProgress(done: 3, total: 5))
        XCTAssertEqual(core.nodeTestProgress?.done, 3, "The nodes page reads the same count")
    }
}
