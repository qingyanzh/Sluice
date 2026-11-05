import XCTest
@testable import SluiceApp

final class ProfileDirectoryMonitorTests: XCTestCase {
    @MainActor func testFinderStyleCopiesRenamesAndRemovalsRefreshCoreWithoutChangingSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let legacy = root.appendingPathComponent("legacy.conf")
        try "[General]\napi-listen=127.0.0.1:6170\n[Rule]\nFINAL,DIRECT\n".write(to: legacy, atomically: true, encoding: .utf8)
        defaults.set(legacy.path, forKey: "configPath")
        let folder = root.appendingPathComponent("profiles")
        let core = Core(defaults: defaults, profilesDirectory: folder, discoverExisting: false)
        let originalPath = core.configPath
        let added = folder.appendingPathComponent("工作.CONF")
        try FileManager.default.copyItem(at: legacy, to: added)
        try await eventually { core.profileNames.contains("工作") }
        XCTAssertEqual(core.configPath, originalPath)
        XCTAssertEqual(core.activeProfileName, "Default")
        let renamed = folder.appendingPathComponent("旅行.conf")
        try FileManager.default.moveItem(at: added, to: renamed)
        try await eventually { core.profileNames.contains("旅行") && !core.profileNames.contains("工作") }
        try FileManager.default.removeItem(at: renamed)
        try await eventually { core.profileNames == ["Default"] }
        XCTAssertEqual(core.configPath, originalPath)
        XCTAssertFalse(core.isActive, "Directory discovery must not start the core or change proxy settings")
    }

    @MainActor func testMonitorReattachesWhenTheDirectoryIsReplaced() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var changes = 0
        let monitor = ProfileDirectoryMonitor(directory: folder) { changes += 1 }
        try await eventually { changes > 0 }
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("previous"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let before = changes
        try await eventually { changes > before }
        let reattached = changes
        try "[Rule]\nFINAL,DIRECT\n".write(to: folder.appendingPathComponent("New.conf"), atomically: true, encoding: .utf8)
        try await eventually { changes > reattached }
        withExtendedLifetime(monitor) {}
    }

    @MainActor private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Profile directory change was not delivered")
    }
}
