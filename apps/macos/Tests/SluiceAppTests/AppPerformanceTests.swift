import AppKit
import Combine
import SwiftUI
import XCTest
@testable import SluiceApp

final class AppPerformanceTests: XCTestCase {
    @MainActor func testSearchControlUsesItsRequestedWidthWithoutOverflow() {
        for width: CGFloat in [160, 200, 240, 360] {
            let controller = NSHostingController(rootView: SearchField(prompt: "搜索节点或策略组", text: .constant(""), width: width))
            let size = controller.sizeThatFits(in: NSSize(width: width, height: 40))
            XCTAssertEqual(size.width, width, accuracy: 0.5)
        }
    }

    @MainActor func testHighVolumeLogsPublishOnceAndClearDoesNotResurrectPendingLines() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "AppPerformance.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root, discoverExisting: false)
        var publications = 0
        let subscription = core.live.$logs.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }
        core.clearLogs(); publications = 0
        for i in 0..<500 { core.appendLog(level: "INFO", message: "Event \(i)", coalesce: true) }
        XCTAssertEqual(publications, 0)
        // Until the batch is out, not a fixed 180 ms: a loaded machine published it later (VM CI
        // 12-16, run beside the test VM). Then a moment more, in which no second one may come.
        let deadline = Date().addingTimeInterval(5)
        while publications == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(core.logs.count, 500)
        XCTAssertEqual(core.logs.first?.message, "Event 0")
        XCTAssertEqual(core.logs.last?.message, "Event 499")
        for i in 0..<100 { core.appendLog(level: "INFO", message: "Pending \(i)", coalesce: true) }
        core.clearLogs()
        // Past any batch the pending lines could have gone out in, with room for a loaded machine.
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(core.logs.isEmpty)
        core.appendLog(level: "ERROR", message: "Immediate failure")
        XCTAssertEqual(core.logs.last?.message, "Immediate failure")
        print("AUDIT_LOG_BATCH: 500 events -> 1 publication; immediate errors and clearing preserved")
    }

    func testIndexedReferencesMatchFullScanOnLargeProfile() {
        let groups = (0..<200).map { i in
            PolicyGroup(group: "G\(i)", type: "select", selected: "DIRECT", options: (0..<100).map { GroupOption(name: "G\(($0 + i) % 200)", latencyMs: nil) })
        }
        let text = "[Rule]\n" + (0..<2000).map { "DOMAIN,d\($0).test,G\($0 % 200)" }.joined(separator: "\n") + "\nFINAL,G0\n"
        let document = StructuredConfig(text)
        let start = Date()
        let expected = groups.map { group in
            (document.rules.map(\.value).filter { $0.policy == group.group }.count,
             groups.filter { $0.options.contains { $0.name == group.group } }.map(\.group))
        }
        let scanTime = Date().timeIntervalSince(start)
        let indexedStart = Date()
        let organization = PolicyOrganization(document: document, groups: groups)
        for (i, group) in groups.enumerated() {
            XCTAssertEqual(organization.ruleReferences(to: group.group).count, expected[i].0)
            XCTAssertEqual(organization.parentReferences(to: group.group), expected[i].1)
        }
        let indexedTime = Date().timeIntervalSince(indexedStart)
        print(String(format: "AUDIT_POLICY_INDEX: 200 groups / 20,000 options / 2,001 rules; scan %.2f ms, indexed build+lookup %.2f ms", scanTime * 1000, indexedTime * 1000))
    }

    @MainActor func testDraftParserTracksEditsAndRestore() {
        let draft = ConfigDraft()
        draft.text = "[Rule]\nDOMAIN,a.test,REJECT\nFINAL,DIRECT\n"
        XCTAssertEqual(draft.document.rules.count, 2)
        draft.restore("[Rule]\nFINAL,REJECT\n")
        XCTAssertEqual(draft.document.rules.count, 1)
        XCTAssertEqual(draft.document.rules.first?.value.policy, "REJECT")
    }
}
