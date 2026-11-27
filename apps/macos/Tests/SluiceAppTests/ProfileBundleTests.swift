import XCTest
@testable import SluiceApp

final class ProfileBundleTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-bundle-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "ProfileBundleTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func store(_ name: String, profiles: [String: String], library: String?) throws -> ProfileStore {
        let folder = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (profile, text) in profiles { try text.write(to: folder.appendingPathComponent(profile + ".conf"), atomically: true, encoding: .utf8) }
        if let library { try library.write(to: folder.appendingPathComponent("nodes.library"), atomically: true, encoding: .utf8) }
        return try ProfileStore(baseDirectory: folder, defaults: defaults)
    }

    /// A bundle folder as `export` lays it out, without going through a zip.
    private func bundleFolder(profiles: [String: String], active: String?) throws -> URL {
        let folder = directory.appendingPathComponent("bundle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (profile, text) in profiles { try text.write(to: folder.appendingPathComponent(profile + ".conf"), atomically: true, encoding: .utf8) }
        try "[Proxy]\nHK = direct\n".write(to: folder.appendingPathComponent("nodes.library"), atomically: true, encoding: .utf8)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let manifest = ProfileBundle.Manifest(created: Date(), profiles: profiles.keys.sorted(), active: active)
        try encoder.encode(manifest).write(to: folder.appendingPathComponent(ProfileBundle.manifestName))
        return folder
    }

    func testOnlyProfilesTheLibraryAndCoreStateAreAdmitted() {
        for name in ["Main.conf", "nodes.library", "Main.conf.selections.json", "Main.conf.selection-nodes.json", "Main.conf.node-regions.json", "sluice-bundle.json"] {
            XCTAssertTrue(ProfileBundle.admits(name), name)
        }
        for name in ["ca.key", "ca.crt", ".history", ".backup-x", "api-token-6170", "../Main.conf", "script-store.json"] {
            XCTAssertFalse(ProfileBundle.admits(name), name)
        }
    }

    func testABundleWithForeignFilesOrLinksIsRefused() throws {
        let folder = try bundleFolder(profiles: ["Main": "[Rule]\nFINAL,DIRECT\n"], active: "Main")
        XCTAssertNoThrow(try ProfileBundle.read(folder))
        try "secret".write(to: folder.appendingPathComponent("ca.key"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ProfileBundle.read(folder))
        try FileManager.default.removeItem(at: folder.appendingPathComponent("ca.key"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Other.conf"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        XCTAssertThrowsError(try ProfileBundle.read(folder), "a link is not followed")
    }

    func testAFailedCheckChangesNothing() async throws {
        let store = try store("current", profiles: ["Main": "current"], library: "[Proxy]\nOld = direct\n")
        let bundle = try ProfileBundle.read(try bundleFolder(profiles: ["Main": "bundled", "Work": "bundled work"], active: "Work"))
        do {
            try await ProfileBundle.restore(bundle, into: store) { $0.lastPathComponent == "Work.conf" ? "line 1: bad" : nil }
            XCTFail("a profile that fails the check stops the restore")
        } catch {}
        XCTAssertEqual(try store.read("Main"), "current")
        XCTAssertEqual(try store.names(), ["Main"])
    }

    func testARestoreReplacesTheSetAndKeepsABackup() async throws {
        let store = try store("current", profiles: ["Main": "current", "Old": "old"], library: "[Proxy]\nOld = direct\n")
        let bundle = try ProfileBundle.read(try bundleFolder(profiles: ["Main": "bundled", "Work": "bundled work"], active: "Work"))
        let backup = try await ProfileBundle.restore(bundle, into: store) { _ in nil }
        XCTAssertEqual(try store.names(), ["Main", "Work"])
        XCTAssertEqual(try store.read("Main"), "bundled")
        XCTAssertEqual(try String(contentsOf: store.baseDirectory.appendingPathComponent("nodes.library"), encoding: .utf8), "[Proxy]\nHK = direct\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.baseDirectory.appendingPathComponent(ProfileBundle.manifestName).path))
        XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("Old.conf"), encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("nodes.library"), encoding: .utf8), "[Proxy]\nOld = direct\n")
    }

    func testExportThenOpenRoundTrips() async throws {
        let store = try store("current", profiles: ["Main": "[Rule]\nFINAL,DIRECT\n"], library: "[Proxy]\nHK = direct\n")
        let zip = directory.appendingPathComponent("bundle.zip")
        try await ProfileBundle.export(store, active: "Main", to: zip)
        let mode = try FileManager.default.attributesOfItem(atPath: zip.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let opened = try await ProfileBundle.open(zip)
        XCTAssertEqual(opened.manifest.profiles, ["Main"])
        XCTAssertEqual(opened.manifest.active, "Main")
        XCTAssertEqual(try String(contentsOf: opened.folder.appendingPathComponent("Main.conf"), encoding: .utf8), "[Rule]\nFINAL,DIRECT\n")
    }

    /// A local subscription file outside the bundle's reach on the old Mac (another user
    /// folder) comes along, lands in the restored set's own folder, and the library reads it there.
    func testLocalSubscriptionFilesTravelAndTheLibraryFollows() async throws {
        let elsewhere = directory.appendingPathComponent("old Mac/subscription-files", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let file = elsewhere.appendingPathComponent("nodes.yaml")
        try "proxies: []\n".write(to: file, atomically: true, encoding: .utf8)
        let library = "[Subscription]\nLocal = policy-path=\"\(file.absoluteString)\", update-interval=86400\nRemote = policy-path=\"https://example.com/sub\", update-interval=86400\n"
        let source = try store("source", profiles: ["Main": "[Rule]\nFINAL,DIRECT\n"], library: library)
        let zip = directory.appendingPathComponent("bundle.zip")
        try await ProfileBundle.export(source, active: "Main", to: zip)
        try FileManager.default.removeItem(at: elsewhere.deletingLastPathComponent())

        let opened = try await ProfileBundle.open(zip)
        XCTAssertEqual(opened.manifest.format, 2)
        XCTAssertEqual(opened.manifest.localFiles, [file.path: "nodes.yaml"])

        // The new Mac already has a different file of that name: it is kept, the bundled one is numbered.
        let target = try store("target", profiles: ["Main": "current"], library: nil)
        let localFolder = target.baseDirectory.appendingPathComponent("subscription-files", isDirectory: true)
        try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: true)
        try "other".write(to: localFolder.appendingPathComponent("nodes.yaml"), atomically: true, encoding: .utf8)
        try await ProfileBundle.restore(opened, into: target) { _ in nil }

        let restored = localFolder.appendingPathComponent("nodes 2.yaml")
        XCTAssertEqual(try String(contentsOf: restored, encoding: .utf8), "proxies: []\n")
        XCTAssertEqual(try String(contentsOf: localFolder.appendingPathComponent("nodes.yaml"), encoding: .utf8), "other")
        let text = try String(contentsOf: target.baseDirectory.appendingPathComponent("nodes.library"), encoding: .utf8)
        let sources = NodeLibrary.contents(of: text).subscriptions
        XCTAssertEqual(sources.first { $0.name == "Local" }.flatMap { URL(string: $0.url)?.path }, restored.path)
        XCTAssertEqual(sources.first { $0.name == "Remote" }?.url, "https://example.com/sub")
    }

    func testABundleWhoseFilesDoNotMatchItsListIsRefused() throws {
        let folder = try bundleFolder(profiles: ["Main": "[Rule]\nFINAL,DIRECT\n"], active: "Main")
        let files = folder.appendingPathComponent("subscription-files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try "x".write(to: files.appendingPathComponent("unlisted.yaml"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ProfileBundle.read(folder))
        try FileManager.default.removeItem(at: files.appendingPathComponent("unlisted.yaml"))
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("link.yaml"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        XCTAssertThrowsError(try ProfileBundle.read(folder), "a link is not followed")
    }
}
