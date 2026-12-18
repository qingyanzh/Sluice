import XCTest
@testable import SluiceApp

@MainActor final class ProfileStoreTests: XCTestCase {
    private var directory: URL!
    private var source: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        source = directory.appendingPathComponent("original.conf")
        try "[General]\napi-listen = 127.0.0.1:6170\n".write(to: source, atomically: true, encoding: .utf8)
        suite = "ProfileStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: directory)
    }

    private func makeStore() throws -> ProfileStore {
        try ProfileStore(baseDirectory: directory.appendingPathComponent("profiles"),
                         defaults: defaults, seed: source)
    }

    func testProfileStateFollowsCopyRenameAndDeletionWithoutSharingFiles() throws {
        let store = try makeStore()
        let choices = Data(#"{"Proxy":"REJECT"}"#.utf8)
        try choices.write(to: store.selectionsURL(for: "Default"))
        try store.duplicate("Default", as: "Work")
        XCTAssertEqual(try Data(contentsOf: store.selectionsURL(for: "Work")), choices)
        try Data(#"{"Proxy":"DIRECT"}"#.utf8).write(to: store.selectionsURL(for: "Work"))
        XCTAssertEqual(try Data(contentsOf: store.selectionsURL(for: "Default")), choices)
        try store.rename("Work", to: "Travel")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.selectionsURL(for: "Work").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.selectionsURL(for: "Travel").path))
        try store.delete("Travel")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.selectionsURL(for: "Travel").path))
        XCTAssertEqual(try Data(contentsOf: store.selectionsURL(for: "Default")), choices)
    }

    func testNodeIdentitiesFollowTheProfileAndRenamesMoveBothFiles() throws {
        let store = try makeStore()
        let identities = Data(#"{"@Air/HK":"trojan|hk.example|443"}"#.utf8)
        try identities.write(to: store.selectionNodesURL(for: "Default"))
        try store.duplicate("Default", as: "Work")
        XCTAssertEqual(try Data(contentsOf: store.selectionNodesURL(for: "Work")), identities)
        try store.rename("Work", to: "Travel")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.selectionNodesURL(for: "Work").path))
        XCTAssertEqual(try Data(contentsOf: store.selectionNodesURL(for: "Travel")), identities)
        try store.delete("Travel")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.selectionNodesURL(for: "Travel").path))

        // A detached profile's groups get local names; choices and identities move with them.
        try Data(#"{"@Air/group/Main":"@Air/group/HK","Proxy":"@Air/HK"}"#.utf8).write(to: store.selectionsURL(for: "Default"))
        let files = SelectionFiles(config: store.url(for: "Default"))
        try files.rename { ["@Air/group/Main": "Main", "@Air/group/HK": "HK"][$0] ?? $0 }
        let choices = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: files.selections))
        XCTAssertEqual(choices, ["Main": "HK", "Proxy": "@Air/HK"])
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: files.nodes)), ["@Air/HK": "trojan|hk.example|443"])
    }

    func testProfileKindIsSmartOnlyWithATemplate() {
        XCTAssertEqual(ProfileKind.of("[Subscription]\nAir = policy-path=\"https://a.example/sub\"\n[Rule]\nFINAL,DIRECT\n"), .custom)
        XCTAssertEqual(ProfileKind.of("# template=true in a comment\n[Rule]\nFINAL,DIRECT\n"), .custom)
    }

    func testSmartProfilesFollowTheirTemplateAndRulesCanBeSkipped() {
        let smart = "[Subscription]\n机场 = policy-path=\"https://a.example/sub\"\nSluice 模板 = policy-path=\"sluice:template/smart-cn\", template=true, import-groups=true, import-rules=true\n[Rule]\nSUBSCRIPTION-RULES,Sluice 模板\nFINAL,默认出口\n"
        XCTAssertEqual(ProfileKind.of(smart), .smart(template: "Sluice 模板"))
        XCTAssertEqual(ProfileKind.of(smart).followed, ["Sluice 模板"])
        XCTAssertEqual(ProfileKind.custom.followed, [])
        let skipped = ManagedRules.setSkipped("ab12", source: "Sluice 模板", true, in: smart)!
        XCTAssertTrue(skipped.contains("SUBSCRIPTION-RULES,Sluice 模板,skip=ab12\n"))
        XCTAssertEqual(ManagedRules.skipped(source: "Sluice 模板", in: skipped), ["ab12"])
        let two = ManagedRules.setSkipped("cd34", source: "Sluice 模板", true, in: skipped)!
        XCTAssertEqual(ManagedRules.skipped(source: "Sluice 模板", in: two), ["ab12", "cd34"])
        XCTAssertEqual(ManagedRules.skipped(source: "Sluice 模板", in: ManagedRules.setSkipped("ab12", source: "Sluice 模板", false, in: two)!), ["cd34"])
        XCTAssertEqual(ManagedRules.clearSkipped(source: "Sluice 模板", in: two), smart)
        XCTAssertNil(ManagedRules.setSkipped("ab12", source: "其他", true, in: smart))
    }

    func testTheSubscriptionsPageOpensOnTheNodesPage() {
        UserDefaults.standard.set("all", forKey: "nodes.source")
        XCTAssertEqual(NodesPage.open(.subscriptions), .nodes)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "nodes.source"), "subs", "the list opens on the first subscription")
        UserDefaults.standard.set("sub:A", forKey: "nodes.source")
        XCTAssertEqual(NodesPage.open(.subscriptions), .nodes)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "nodes.source"), "sub:A", "a chosen subscription stays chosen")
        XCTAssertEqual(NodeSource(key: "sub:A"), .subscription("A"))
        XCTAssertEqual(NodesPage.open(.nodes), .nodes)
        XCTAssertFalse(Pane.ordered.contains(.subscriptions))
    }

    func testMigrationCopiesOriginalAndDoesNotRepeat() throws {
        let store = try makeStore()
        XCTAssertEqual(try store.names(), ["Default"])
        XCTAssertEqual(store.activeName, "Default")
        XCTAssertEqual(try Data(contentsOf: store.url(for: "Default")), try Data(contentsOf: source))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        try "changed original".write(to: source, atomically: true, encoding: .utf8)
        let reopened = try makeStore()
        XCTAssertEqual(try reopened.names(), ["Default"])
        XCTAssertNotEqual(try Data(contentsOf: reopened.url(for: "Default")), try Data(contentsOf: source))
    }

    func testCreateAndDuplicatePreserveContentsAndActiveSelection() throws {
        let store = try makeStore()
        let text = "# 工作配置\n[Rule]\nFINAL,DIRECT\n"
        try store.create(name: "工作", contents: text)
        try store.duplicate("工作", as: "Home")
        XCTAssertEqual(try String(contentsOf: store.url(for: "工作"), encoding: .utf8), text)
        XCTAssertEqual(try String(contentsOf: store.url(for: "Home"), encoding: .utf8), text)
        XCTAssertEqual(Set(try store.names()), Set(["Default", "工作", "Home"]))
        XCTAssertEqual(store.activeName, "Default")
    }

    func testSwitchPersistsAndMissingSwitchKeepsCurrentSelection() throws {
        let store = try makeStore()
        try store.create(name: "Work", contents: "work")
        try store.activate("Work")
        XCTAssertEqual(store.activeName, "Work")
        XCTAssertEqual(defaults.string(forKey: ProfileStore.activeNameKey), "Work")
        XCTAssertEqual(try makeStore().activeName, "Work")
        XCTAssertThrowsError(try store.activate("missing"))
        XCTAssertThrowsError(try store.activate("../original"))
        XCTAssertEqual(store.activeName, "Work")
        XCTAssertEqual(defaults.string(forKey: ProfileStore.activeNameKey), "Work")
    }

    func testRenameActiveUpdatesSelectionAndPreservesFile() throws {
        let store = try makeStore()
        let original = try Data(contentsOf: store.url(for: "Default"))
        try store.rename("Default", to: "Work")
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: "Default").path))
        XCTAssertEqual(try Data(contentsOf: store.url(for: "Work")), original)
        XCTAssertEqual(store.activeName, "Work")
        XCTAssertEqual(try makeStore().activeName, "Work")
        try store.rename("Work", to: "Work")
        XCTAssertEqual(store.activeName, "Work")
    }

    func testRenameInactiveAndDeleteDoNotChangeActiveProfile() throws {
        let store = try makeStore()
        try store.create(name: "Work", contents: "work")
        try store.rename("Work", to: "Home")
        XCTAssertEqual(try String(contentsOf: store.url(for: "Home"), encoding: .utf8), "work")
        XCTAssertEqual(store.activeName, "Default")
        try store.delete("Home")
        XCTAssertEqual(try store.names(), ["Default"])
        XCTAssertThrowsError(try store.delete("Default"))
        XCTAssertThrowsError(try store.delete("missing"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(for: "Default").path))
    }

    func testCanDeleteFormerActiveProfileAfterSwitching() throws {
        let store = try makeStore()
        try store.create(name: "Work", contents: "work")
        try store.activate("Work")
        try store.delete("Default")
        XCTAssertEqual(try store.names(), ["Work"])
        XCTAssertEqual(try makeStore().activeName, "Work")
    }

    func testDuplicateNamesNeverOverwriteExistingFiles() throws {
        let store = try makeStore()
        try store.create(name: "Work", contents: "keep me")
        XCTAssertThrowsError(try store.create(name: "work", contents: "replacement"))
        XCTAssertThrowsError(try store.duplicate("Default", as: "WORK"))
        XCTAssertThrowsError(try store.rename("Default", to: "Work"))
        XCTAssertEqual(try String(contentsOf: store.url(for: "Work"), encoding: .utf8), "keep me")
        XCTAssertEqual(store.activeName, "Default")
    }

    func testNameValidationRejectsUnsafeAndAmbiguousNames() throws {
        let store = try makeStore()
        let invalid = ["", " ", " Work", "Work ", ".", "..", ".hidden", "Work.", "../escape",
                       "folder/name", "folder\\name", "a:b", "a\nb", "a\u{0}b", "a\tb", "a?b",
                       "a*b", "a|b", "a\"b", "<name>", "Work.conf", "Work.CONF", String(repeating: "a", count: 241)]
        for name in invalid {
            XCTAssertThrowsError(try ProfileStore.validateName(name), name)
            XCTAssertThrowsError(try store.create(name: name, contents: "bad"), name)
            XCTAssertThrowsError(try store.rename("Default", to: name), name)
            XCTAssertThrowsError(try store.duplicate("Default", as: name), name)
        }
        for name in ["Work", "工作", "Home 2", "Office-v2", "v1.2", String(repeating: "a", count: 240)] {
            XCTAssertNoThrow(try ProfileStore.validateName(name), name)
        }
        XCTAssertEqual(try store.names(), ["Default"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("escape.conf").path))
    }

    func testListingIgnoresNonConfigsDirectoriesAndSymlinks() throws {
        let store = try makeStore()
        try "notes".write(to: store.baseDirectory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: store.url(for: "Folder"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: store.url(for: "Link"), withDestinationURL: source)
        XCTAssertEqual(try store.names(), ["Default"])
        XCTAssertThrowsError(try store.activate("Link"))
        XCTAssertThrowsError(try store.create(name: "Link", contents: "overwrite"))
        XCTAssertThrowsError(try store.delete("../original"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testUppercaseConfigurationExtensionKeepsActualPathForEveryOperation() throws {
        let store = try makeStore()
        let added = store.baseDirectory.appendingPathComponent("Travel.CONF")
        let original = "[Rule]\nFINAL,DIRECT\n"
        try original.write(to: added, atomically: true, encoding: .utf8)
        XCTAssertEqual(try store.names(), ["Default", "Travel"])
        XCTAssertEqual(store.url(for: "Travel").lastPathComponent, "Travel.CONF")
        XCTAssertEqual(try store.read("Travel"), original)
        try store.replace("Travel", contents: "[Rule]\nFINAL,REJECT\n", expected: original)
        try store.activate("Travel")
        XCTAssertEqual(try makeStore().activeName, "Travel")
        try store.rename("Travel", to: "Trip")
        XCTAssertFalse(FileManager.default.fileExists(atPath: added.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.url(for: "Trip").path))
        try store.activate("Default")
        try store.delete("Trip")
        XCTAssertEqual(try store.names(), ["Default"])
    }

    func testFolderDropDoesNotTreatForeignFormatsOrBackupFilesAsNativeConfigurations() throws {
        let store = try makeStore()
        for filename in ["foreign.yaml", "foreign.yml", "backup.conf.bak", "notes.config", ".hidden.conf"] {
            try "proxies: []".write(to: store.baseDirectory.appendingPathComponent(filename), atomically: true, encoding: .utf8)
        }
        XCTAssertEqual(try store.names(), ["Default"])
    }

    func testMissingSavedSelectionFallsBackToExistingProfile() throws {
        let store = try makeStore()
        try store.create(name: "Work", contents: "work")
        try store.activate("Work")
        try FileManager.default.removeItem(at: store.url(for: "Work"))
        XCTAssertEqual(try makeStore().activeName, "Default")
        XCTAssertEqual(defaults.string(forKey: ProfileStore.activeNameKey), "Default")
    }

    func testExistingProfilesDoNotRequireLegacyFile() throws {
        let store = try makeStore()
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(try makeStore().activeName, store.activeName)
    }

    func testDefaultMigrationSourceIsBesideProfilesDirectory() throws {
        let legacy = directory.appendingPathComponent("sluice.conf")
        try FileManager.default.copyItem(at: source, to: legacy)
        let store = try ProfileStore(baseDirectory: directory.appendingPathComponent("profiles"), defaults: defaults)
        XCTAssertEqual(store.activeName, "Default")
        XCTAssertEqual(try Data(contentsOf: store.url(for: "Default")), try Data(contentsOf: legacy))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testMigrationOfSymlinkCreatesIndependentRegularProfile() throws {
        let link = directory.appendingPathComponent("legacy.conf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let store = try ProfileStore(baseDirectory: directory.appendingPathComponent("profiles"),
                                     defaults: defaults, seed: link)
        XCTAssertEqual(try store.names(), ["Default"])
        let contents = try Data(contentsOf: source)
        try "external change".write(to: source, atomically: true, encoding: .utf8)
        XCTAssertEqual(try Data(contentsOf: store.url(for: "Default")), contents)
        XCTAssertTrue(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }

    func testUnreadableTextDoesNotReplaceActiveSelection() throws {
        let store = try makeStore()
        try Data([0xFF, 0xFE, 0xFF]).write(to: store.url(for: "Invalid"))
        XCTAssertThrowsError(try store.activate("Invalid"))
        XCTAssertEqual(store.activeName, "Default")
        XCTAssertEqual(defaults.string(forKey: ProfileStore.activeNameKey), "Default")
    }

    func testFailedMigrationDoesNotPersistSelectionOrCreateEmptyProfile() throws {
        try FileManager.default.removeItem(at: source)
        XCTAssertThrowsError(try makeStore())
        XCTAssertNil(defaults.string(forKey: ProfileStore.activeNameKey))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("profiles").path), [])
    }
}

extension ProfileStoreTests {
    func testDuplicatePreservesAnExistingOrphanedDestinationSidecar() throws {
        let store = try makeStore()
        let source = store.selectionsURL(for: "Default")
        let orphan = store.selectionsURL(for: "Copy")
        try Data("source state".utf8).write(to: source)
        try Data("unrelated existing state".utf8).write(to: orphan)
        XCTAssertThrowsError(try store.duplicate("Default", as: "Copy"))
        XCTAssertEqual(try Data(contentsOf: orphan), Data("unrelated existing state".utf8))
        XCTAssertEqual(try Data(contentsOf: source), Data("source state".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url(for: "Copy").path))
    }

    func testDeleteAndDuplicateRollBackEveryAttemptedWrite() throws {
        let store = try makeStore()
        try store.create(name: "Work", contents: "work")
        for (index, url) in store.stateURLs(for: "Work").enumerated() { try Data("state \(index)".utf8).write(to: url) }
        let originals = try Dictionary(uniqueKeysWithValues: ([store.url(for: "Work")] + store.stateURLs(for: "Work")).map { ($0, try Data(contentsOf: $0)) })
        for failureAt in 1...4 {
            var count = 0
            XCTAssertThrowsError(try store.delete("Work") { data, url in
                count += 1
                try ProfileFileEdits.write(data, to: url)
                if count == failureAt { throw APIError(message: "injected delete failure") }
            })
            for (url, bytes) in originals { XCTAssertEqual(try Data(contentsOf: url), bytes) }
            count = 0
            XCTAssertThrowsError(try store.duplicate("Work", as: "Copy") { data, url in
                count += 1
                try ProfileFileEdits.write(data, to: url)
                if count == failureAt { throw APIError(message: "injected duplicate failure") }
            })
            for url in [store.url(for: "Copy")] + store.stateURLs(for: "Copy") { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        }
    }
}
