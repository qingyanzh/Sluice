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

extension ProfileBundleTests {
    func testRestoreRejectsEditsAndNewProfilesThatArriveWhileChecking() async throws {
        for add in [false, true] {
            let target = try store("target-\(add)", profiles: ["Main": "original"], library: nil)
            let bundle = try ProfileBundle.read(try bundleFolder(profiles: ["Main": "incoming"], active: "Main"))
            do {
                try await ProfileBundle.restore(bundle, into: target) { _ in
                    if add { try! target.create(name: "Concurrent", contents: "preserve concurrent") }
                    else { try! "external edit".write(to: target.url(for: "Main"), atomically: true, encoding: .utf8) }
                    return nil
                }
                XCTFail("a stale restore must not publish")
            } catch {}
            XCTAssertEqual(try target.read("Main"), add ? "original" : "external edit")
            if add { XCTAssertEqual(try target.read("Concurrent"), "preserve concurrent") }
        }
    }

    func testRestoreFailureAtEachFileRestoresOriginalSetAndPreservesUnrelatedFiles() async throws {
        for failureAt in 1...4 {
            let target = try store("target-fail-\(failureAt)", profiles: ["Main": "original", "Old": "old"], library: "old library")
            try Data("old choices".utf8).write(to: target.selectionsURL(for: "Main"))
            let unrelated = target.baseDirectory.appendingPathComponent("notes.txt")
            try Data("keep notes".utf8).write(to: unrelated)
            let originals = try Dictionary(uniqueKeysWithValues: ProfileBundle.currentFiles(target).map { ($0, try Data(contentsOf: $0)) })
            let bundle = try ProfileBundle.read(try bundleFolder(profiles: ["Main": "incoming", "Work": "new work"], active: "Work"))
            var writes = 0
            do {
                try await ProfileBundle.restore(bundle, into: target, publish: { data, url in
                    writes += 1
                    try ProfileFileEdits.write(data, to: url)
                    if writes == failureAt { throw APIError(message: "injected restore failure") }
                }) { _ in nil }
                XCTFail("injected write must fail")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(".backup-"), error.localizedDescription)
            }
            XCTAssertEqual(Set(try ProfileBundle.currentFiles(target)), Set(originals.keys))
            for (url, bytes) in originals { XCTAssertEqual(try Data(contentsOf: url), bytes) }
            XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep notes".utf8))
        }
    }

    func testManifestRejectsUnlistedProfilesAndDuplicateOrCaseConflictingNames() throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        for names in [["Main", "Main"], ["Main", "main"], ["Main"]] {
            let folder = try bundleFolder(profiles: ["Main": "main"], active: "Main")
            if names == ["Main"] { try "unlisted".write(to: folder.appendingPathComponent("Extra.conf"), atomically: true, encoding: .utf8) }
            try encoder.encode(ProfileBundle.Manifest(created: Date(), profiles: names, active: "Main")).write(to: folder.appendingPathComponent(ProfileBundle.manifestName))
            XCTAssertThrowsError(try ProfileBundle.read(folder))
        }
    }

    func testRepeatedRestoreUsesDistinctBackupsAndPreservesOriginalBackup() async throws {
        let target = try store("repeat-target", profiles: ["Main": "original"], library: nil)
        let bundle = try ProfileBundle.read(try bundleFolder(profiles: ["Main": "incoming"], active: "Main"))
        let first = try await ProfileBundle.restore(bundle, into: target) { _ in nil }
        let second = try await ProfileBundle.restore(bundle, into: target) { _ in nil }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try String(contentsOf: first.appendingPathComponent("Main.conf"), encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: second.appendingPathComponent("Main.conf"), encoding: .utf8), "incoming")
        XCTAssertEqual(try target.read("Main"), "incoming")
    }
}

extension ProfileBundleTests {
    func testRestoreRejectsCrossSetCaseAliasesAndExistingOrphanedState() async throws {
        let aliasTarget = try store("case-target", profiles: ["Main": "preserve case"], library: nil)
        let aliasBundle = try ProfileBundle.read(try bundleFolder(profiles: ["main": "incoming"], active: "main"))
        do { try await ProfileBundle.restore(aliasBundle, into: aliasTarget) { _ in nil }; XCTFail("cross-set case alias must be refused") }
        catch {}
        XCTAssertEqual(try aliasTarget.read("Main"), "preserve case")

        let target = try store("orphan-target", profiles: ["Old": "preserve old"], library: nil)
        let orphan = target.baseDirectory.appendingPathComponent("New.conf.selections.json")
        try Data("unrelated orphan".utf8).write(to: orphan)
        let folder = try bundleFolder(profiles: ["New": "incoming"], active: "New")
        try Data("new state".utf8).write(to: folder.appendingPathComponent(orphan.lastPathComponent))
        let bundle = try ProfileBundle.read(folder)
        do { try await ProfileBundle.restore(bundle, into: target) { _ in nil }; XCTFail("orphan belongs to the user") }
        catch {}
        XCTAssertEqual(try target.read("Old"), "preserve old")
        XCTAssertEqual(try Data(contentsOf: orphan), Data("unrelated orphan".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.url(for: "New").path))
    }
}

extension ProfileBundleTests {
    func testRollbackFailureIsReportedAndTheIndependentBackupRemainsComplete() async throws {
        let target = try store("rollback-failure", profiles: ["Main": "original", "Old": "old"], library: "old library")
        let bundle = try ProfileBundle.read(try bundleFolder(profiles: ["Main": "incoming"], active: "Main"))
        var writes = 0
        do {
            try await ProfileBundle.restore(bundle, into: target, publish: { data, url in
                writes += 1
                try ProfileFileEdits.write(data, to: url)
                if writes == 2 {
                    // Simulate an independent filesystem obstruction to undoing the first write.
                    let first = target.url(for: "Main")
                    try FileManager.default.removeItem(at: first)
                    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
                    throw APIError(message: "injected publish failure")
                }
            }) { _ in nil }
            XCTFail("a failed rollback must be reported")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(".backup-"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("Main.conf"), error.localizedDescription)
        }
        let backups = try FileManager.default.contentsOfDirectory(at: target.baseDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".backup-") }
        XCTAssertEqual(backups.count, 1)
        let backup = try XCTUnwrap(backups.first)
        XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("Main.conf"), encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("Old.conf"), encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent("nodes.library"), encoding: .utf8), "old library")
    }
}
