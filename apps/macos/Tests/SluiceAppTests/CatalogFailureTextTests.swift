import XCTest
@testable import SluiceApp

/// The nodes and policy pages say why the node catalog could not be read in its owner's words:
/// the subscription's problem as the core classified it, not the raw download error, which
/// `NoticeCatalog.explain` can only call “操作未完成” (test VM, 2026-12-07).
final class CatalogFailureTextTests: XCTestCase {
    @MainActor func testASubscriptionsOwnProblemWordsTheFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "CatalogFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let raw = "机场 Alpha: download http://x.invalid:8099/[REDACTED] download failed: Connection refused (os error 61)"
        XCTAssertEqual(core.catalogFailureText(raw), L("操作未完成"), "without the read's problem only the fallback is left")
        // The running core's problems are another source: never borrowed.
        core.receiveProblems([CoreProblem(code: "fetch.unreachable", subject: .init(kind: "subscription", name: "机场 Alpha"))])
        XCTAssertEqual(core.catalogFailureText(raw), L("操作未完成"))
        // The catalog read's problem for another subscription does not explain this warning.
        core.catalogProblems = [CoreProblem(code: "fetch.timeout", subject: .init(kind: "subscription", name: "备用 Beta"))]
        XCTAssertEqual(core.catalogFailureText(raw), L("操作未完成"))
        XCTAssertEqual(core.catalogFailureText("找不到 Sluice 内核"), "找不到 Sluice 内核")
        let own = CoreProblem(code: "fetch.unreachable", subject: .init(kind: "subscription", name: "机场 Alpha"))
        core.catalogProblems.append(own)
        XCTAssertEqual(core.catalogFailureText(raw), NoticeCatalog.notice(for: own).title)
        XCTAssertNotEqual(core.catalogFailureText(raw), L("操作未完成"))
    }

    /// The two pages read `Core.catalogFailureText`; neither words a catalog failure itself.
    func testThePagesReadTheOneWording() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/SluiceApp")
        for page in ["NodeBrowser.swift", "PolicyBrowserView.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(page), encoding: .utf8)
            XCTAssertFalse(text.contains("NoticeCatalog.explain("), page)
            XCTAssertTrue(text.contains("core.catalogFailureText("), page)
        }
    }
}
