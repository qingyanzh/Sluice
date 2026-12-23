import SwiftUI
import XCTest
@testable import SluiceApp

/// What the window's inspector shows follows an edit of the thing selected, without choosing it again.
@MainActor final class InspectorRefreshTests: XCTestCase {
    private func wait(_ seconds: TimeInterval = 0.4) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    /// The model behind the inspector's content, which its page keeps to itself.
    private func model<T>(_ type: T.Type, in value: Any, depth: Int = 6) -> T? {
        if let found = value as? T { return found }
        guard depth > 0 else { return nil }
        return Mirror(reflecting: value).children.lazy.compactMap { self.model(type, in: $0.value, depth: depth - 1) }.first
    }
    private func show(_ page: some View, _ core: Core, _ inspector: WindowInspector) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: page.environment(\.windowInspector, inspector).environment(core).defaultAppStorage(core.preferences))
        window.orderFront(nil)
        wait(0.8)
        return window
    }

    /// The guards and the decryption settings are read from the file: views are told when it was written.
    func testViewsLearnThatTheProfilesSettingsWereWritten() throws {
        let (core, cleanup) = try BusyPagesTests.core()
        defer { cleanup() }
        final class Told: @unchecked Sendable { var count = 0 } // main actor only
        let told = Told()
        withObservationTracking { _ = core.guardSettings } onChange: { told.count += 1 }
        withObservationTracking { _ = core.mitmSettings } onChange: { told.count += 1 }
        var settings = core.guardSettings
        settings.entries[0].expect = ["198.51.100.0/24"]
        try settings.applied(to: core.readConfig()).write(toFile: core.configPath, atomically: true, encoding: .utf8)
        core.refreshSummary()
        XCTAssertEqual(told.count, 2)
        XCTAssertEqual(core.guardSettings.entries.first?.expect, ["198.51.100.0/24"])
    }

    func testAnEditedNodeIsShownAsItIsNow() throws {
        let (core, _, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        core.findCore = { nil }
        let inspector = WindowInspector()
        core.reloading = true
        let window = show(NodesView(intent: .constant(nil), previewSelection: ["Library:公司跳板"]), core, inspector)
        defer { window.close() }
        let shown = try XCTUnwrap(inspector.content.flatMap { model(NodesInspection.self, in: $0) })
        XCTAssertEqual(shown.node?.endpoint, "jump.example.com:443")
        XCTAssertEqual(shown.nodeCommands?()[.rename]?.enabled, false)
        let library = core.nodeLibrary.read()
        try library.replacingOccurrences(of: "jump.example.com, 443", with: "new.example.com, 8443").write(to: core.nodeLibrary.file, atomically: true, encoding: .utf8)
        core.reloading = false
        wait()
        XCTAssertEqual(shown.node?.endpoint, "new.example.com:8443")
        XCTAssertEqual(shown.nodeCommands?()[.rename]?.enabled, true, "its commands stayed as they were during the save")
    }

    func testAGroupsCommandsReturnAfterASave() throws {
        let (core, _, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        core.findCore = { nil }
        let group = try XCTUnwrap(core.strategyGroups.first), inspector = WindowInspector()
        core.reloading = true
        core.requestedPolicyGroup = group.group
        let window = show(PolicyView(draft: ConfigDraft()), core, inspector)
        defer { window.close() }
        let shown = try XCTUnwrap(inspector.content.flatMap { model(PolicyInspection.self, in: $0) })
        XCTAssertEqual(shown.group, group.group)
        XCTAssertEqual(shown.groupCommands?()[.edit]?.enabled, false)
        core.reloading = false
        wait()
        XCTAssertEqual(shown.groupCommands?()[.edit]?.enabled, true)
    }
}
