import XCTest
import SluiceClaudeShared
@testable import SluiceApp

final class ClaudeExtensionTests: XCTestCase {
    @MainActor func testIndependentInstallMigrationAndUninstallPreserveAccounts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "ClaudeExtension." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("SluiceClaudeExtension")
        let data = try Data(contentsOf: binary)
        defaults.set(Data("existing-account-metadata".utf8), forKey: "claudeDesktop.profiles")
        let manager = CodexExtensionManager(root: root.appendingPathComponent("default/claude-desktop"), defaults: defaults, kind: .claude)
        try manager.install(data: data, version: "test")
        XCTAssertTrue(manager.installed)
        XCTAssertTrue(manager.enabled)
        let reply = try await manager.executeClaude(ClaudeExtensionRequest(.status))
        XCTAssertEqual(reply.protocolVersion, 1)
        XCTAssertNil(reply.error)
        XCTAssertTrue(reply.supportsDesktopAccounts)
        let status = try await manager.executeClaude(.init(.desktopStatus, directory: root.appendingPathComponent("not-signed-in")))
        XCTAssertEqual(status.desktopStatus?.loggedIn, false)
        manager.setEnabled(false)
        try manager.changeInstallationDirectory(to: root.appendingPathComponent("custom"))
        XCTAssertEqual(manager.installationDirectory.lastPathComponent, "claude-desktop")
        XCTAssertFalse(manager.enabled)
        let reopened = CodexExtensionManager(root: root.appendingPathComponent("default/claude-desktop"), defaults: defaults, kind: .claude)
        XCTAssertTrue(reopened.installed)
        XCTAssertFalse(reopened.enabled)
        XCTAssertNil(defaults.string(forKey: CodexExtensionManager.locationKey))
        reopened.restoreDefaultDirectory()
        XCTAssertNil(reopened.error)
        XCTAssertTrue(reopened.usesDefaultDirectory)
        await reopened.uninstall(eraseAccounts: false)
        XCTAssertNil(reopened.error)
        XCTAssertFalse(reopened.installed)
        XCTAssertEqual(defaults.data(forKey: "claudeDesktop.profiles"), Data("existing-account-metadata".utf8))
    }

    @MainActor func testMissingExtensionCannotRunAndWrongExtensionIsRejected() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = CodexExtensionManager(root: root, kind: .claude)
        do {
            _ = try await manager.executeClaude(ClaudeExtensionRequest(.status))
            XCTFail("Missing extensions must not run")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let wrong = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("SluiceCodexExtension")
        XCTAssertThrowsError(try manager.install(data: Data(contentsOf: wrong), version: "wrong"))
        XCTAssertFalse(manager.installed)
    }

    func testDownloadOriginsAreIsolatedByExtension() {
        let claude = URL(string: "https://sluice.top/extensions/claude-desktop/manifest.json")!
        let codex = URL(string: "https://sluice.top/extensions/codex-desktop/manifest.json")!
        XCTAssertTrue(AccountExtensionKind.claude.trusts(claude))
        XCTAssertFalse(AccountExtensionKind.claude.trusts(codex))
        XCTAssertFalse(AccountExtensionKind.codex.trusts(claude))
        XCTAssertFalse(AccountExtensionKind.claude.trusts(URL(string: "https://other.test/extensions/claude-desktop/file")!))
    }

    func testOldSameVersionWorkerIsNotAssumedToSupportNewDesktopRequests() throws {
        let old = try JSONDecoder().decode(ClaudeExtensionReply.self, from: Data(#"{"protocolVersion":1}"#.utf8))
        XCTAssertFalse(old.supportsDesktopAccounts)
        XCTAssertFalse(ClaudeExtensionReply(capabilities: ["desktopStatus"]).supportsDesktopAccounts)
        XCTAssertTrue(ClaudeExtensionReply(capabilities: ClaudeExtensionReply.requiredCapabilities).supportsDesktopAccounts)
    }
}
