import AppKit
import XCTest
@testable import SluiceApp

final class CodexLocationTests: XCTestCase {
    private var workspace: URL!
    private var defaults: UserDefaults!
    private var suite: String!
    override func setUpWithError() throws {
        workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        suite = "CodexLocation." + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }
    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: workspace)
    }
    private var original: URL { workspace.appendingPathComponent("default/codex-desktop") }
    private func worker() throws -> Data {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("SluiceCodexExtension")
        guard FileManager.default.fileExists(atPath: binary.path) else { throw XCTSkip("extension product not beside test bundle") }
        return try Data(contentsOf: binary)
    }

    @MainActor func testCustomLocationPersistsAndCanReturnToDefaultBeforeInstalling() throws {
        let manager = CodexExtensionManager(root: original, defaults: defaults)
        let parent = workspace.appendingPathComponent("custom")
        let target = parent.appendingPathComponent("codex-desktop")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: target.path)
        let parentPermissions = try FileManager.default.attributesOfItem(atPath: parent.path)[.posixPermissions] as? NSNumber
        try manager.changeInstallationDirectory(to: parent)
        XCTAssertEqual(manager.installationDirectory.path, parent.appendingPathComponent("codex-desktop").path)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: parent.path)[.posixPermissions] as? NSNumber, parentPermissions)
        XCTAssertFalse(manager.usesDefaultDirectory)
        let reopened = CodexExtensionManager(root: original, defaults: defaults)
        XCTAssertEqual(reopened.installationDirectory.path, manager.installationDirectory.path)
        reopened.restoreDefaultDirectory()
        XCTAssertNil(reopened.error)
        XCTAssertTrue(reopened.usesDefaultDirectory)
        XCTAssertNil(defaults.string(forKey: CodexExtensionManager.locationKey))
        XCTAssertFalse(reopened.installed)
    }

    @MainActor func testMigrationPreservesSignatureDisabledStateAndAccountData() throws {
        let manager = CodexExtensionManager(root: original, defaults: defaults)
        let data = try worker()
        try manager.install(data: data, version: "test")
        manager.setEnabled(false)
        let accountData = workspace.appendingPathComponent("ExtensionData/accounts.json")
        try FileManager.default.createDirectory(at: accountData.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("account-metadata".utf8).write(to: accountData)
        let parent = workspace.appendingPathComponent("custom")
        try manager.changeInstallationDirectory(to: parent)
        XCTAssertTrue(manager.installed); XCTAssertFalse(manager.enabled)
        let target = parent.appendingPathComponent("codex-desktop")
        let binary = target.appendingPathComponent(CodexExtensionManager.digest(data) + "/SluiceCodexExtension")
        XCTAssertEqual(try Data(contentsOf: binary), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try String(contentsOf: accountData, encoding: .utf8), "account-metadata")
        let reopened = CodexExtensionManager(root: original, defaults: defaults)
        XCTAssertTrue(reopened.installed); XCTAssertFalse(reopened.enabled)
        reopened.restoreDefaultDirectory()
        XCTAssertNil(reopened.error); XCTAssertTrue(reopened.usesDefaultDirectory)
        XCTAssertEqual(try Data(contentsOf: original.appendingPathComponent(CodexExtensionManager.digest(data) + "/SluiceCodexExtension")), data)
    }

    @MainActor func testNonemptyDestinationDoesNotOverwriteExistingFilesOrSettings() throws {
        let manager = CodexExtensionManager(root: original, defaults: defaults)
        let data = try worker(); try manager.install(data: data, version: "test")
        let parent = workspace.appendingPathComponent("custom")
        let destination = parent.appendingPathComponent("codex-desktop")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let unrelated = destination.appendingPathComponent("notes.txt")
        try "keep-me".write(to: unrelated, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try manager.changeInstallationDirectory(to: parent))
        XCTAssertTrue(manager.usesDefaultDirectory); XCTAssertTrue(manager.installed)
        XCTAssertNil(defaults.string(forKey: CodexExtensionManager.locationKey))
        XCTAssertEqual(try String(contentsOf: unrelated, encoding: .utf8), "keep-me")
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.appendingPathComponent("installed.json").path))
    }

    @MainActor func testInvalidDestinationAndSymlinkKeepOriginalInstallation() throws {
        let manager = CodexExtensionManager(root: original, defaults: defaults)
        try manager.install(data: worker(), version: "test")
        let file = workspace.appendingPathComponent("file")
        try Data("not-a-folder".utf8).write(to: file)
        XCTAssertThrowsError(try manager.changeInstallationDirectory(to: file))
        let link = workspace.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: workspace)
        XCTAssertThrowsError(try manager.changeInstallationDirectory(to: link))
        XCTAssertTrue(manager.usesDefaultDirectory); XCTAssertTrue(manager.installed)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "not-a-folder")
    }

    @MainActor func testTamperedSourceCannotBeMigratedOrChangeSavedLocation() throws {
        let manager = CodexExtensionManager(root: original, defaults: defaults)
        let data = try worker(); try manager.install(data: data, version: "test")
        let binary = original.appendingPathComponent(CodexExtensionManager.digest(data) + "/SluiceCodexExtension")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data("changed".utf8).write(to: binary)
        let destination = workspace.appendingPathComponent("custom")
        XCTAssertThrowsError(try manager.changeInstallationDirectory(to: destination))
        XCTAssertTrue(manager.usesDefaultDirectory)
        XCTAssertNil(defaults.string(forKey: CodexExtensionManager.locationKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    @MainActor func testUninstallPreservesUnrelatedFilesAndAllowsReinstallInSameCustomFolder() async throws {
        let manager = CodexExtensionManager(root: original, defaults: defaults)
        let parent = workspace.appendingPathComponent("custom")
        try manager.changeInstallationDirectory(to: parent)
        let data = try worker(); try manager.install(data: data, version: "test")
        let root = manager.installationDirectory
        let notes = root.appendingPathComponent("notes.txt")
        let versionNotes = root.appendingPathComponent(CodexExtensionManager.digest(data) + "/version-notes.txt")
        try "keep-root".write(to: notes, atomically: true, encoding: .utf8)
        try "keep-version".write(to: versionNotes, atomically: true, encoding: .utf8)
        await manager.uninstall(eraseAccounts: false)
        XCTAssertNil(manager.error); XCTAssertFalse(manager.installed)
        XCTAssertEqual(try String(contentsOf: notes, encoding: .utf8), "keep-root")
        XCTAssertEqual(try String(contentsOf: versionNotes, encoding: .utf8), "keep-version")
        try manager.install(data: data, version: "test")
        XCTAssertTrue(manager.installed)
        XCTAssertEqual(try String(contentsOf: versionNotes, encoding: .utf8), "keep-version")
    }
}
