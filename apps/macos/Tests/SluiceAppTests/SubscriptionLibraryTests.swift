import XCTest
@testable import SluiceApp

final class SubscriptionLibraryTests: XCTestCase {
    func testAddingReusesTheEntryForAnAddressAndNumbersATakenName() {
        var (text, name) = SubscriptionLibrary.adding(name: "机场", url: "https://a.example/sub", userAgent: "UA", intervalSeconds: 7200, to: "")
        XCTAssertEqual(name, "机场")
        XCTAssertTrue(text.contains("[Subscription]\n机场 = policy-path=\"https://a.example/sub\", update-interval=7200, user-agent=\"UA\""), text)
        let again = SubscriptionLibrary.adding(name: "别名", url: "https://a.example/sub", userAgent: "UA", to: text)
        XCTAssertEqual(again.name, "机场", "the same address is one entry")
        XCTAssertEqual(again.text, text)
        (text, name) = SubscriptionLibrary.adding(name: "机场", url: "https://b.example/sub", to: text)
        XCTAssertEqual(name, "机场 2")
        XCTAssertEqual(SubscriptionLibrary.entries(in: text).map(\.name), ["机场", "机场 2"])
    }

    func testReferencesReadTheirSourceFromTheLibraryAndKeepTheirOwnFilter() {
        let library = SubscriptionLibrary.entries(in: "[Subscription]\n机场 = policy-path=\"https://a.example/sub\", update-interval=7200, policy-regex-filter=\"HK\", user-agent=\"UA\"\n")
        let profile = "[Subscription]\n机场 = library\n本地 = policy-path=\"https://c.example\"\n缺失 = library, policy-regex-filter=\"JP\"\n其他=library,policy-regex-filter=\"US\"\n"
        let sources = SubscriptionSource.all(in: profile, statuses: [], library: library)
        XCTAssertEqual(sources.map(\.name), ["机场", "本地", "缺失", "其他"])
        XCTAssertEqual(sources.map(\.isShared), [true, false, true, true])
        XCTAssertEqual(sources[0].url, "https://a.example/sub")
        XCTAssertEqual(sources[0].userAgent, "UA")
        XCTAssertEqual(sources[0].intervalSeconds, 7200)
        XCTAssertEqual(sources[0].filter, "HK", "the library's filter applies unless the profile sets one")
        XCTAssertTrue(sources[2].isMissingFromLibrary)
        XCTAssertEqual(sources[2].filter, "JP")
        XCTAssertEqual(sources[3].filter, "US", "spacing does not matter")
        XCTAssertTrue(SubscriptionLibrary.entries(in: profile).allSatisfy { !$0.isShared }, "a library never holds references")
    }

    func testReferencingAProfileLineAndFindingItsUsers() {
        let text = "[Subscription]\n机场 = policy-path=\"https://a.example\", policy-regex-filter=\"HK\"\n[Proxy Group]\nP = select, use=机场\n"
        let referenced = SubscriptionLibrary.referencing("机场", as: "机场", filter: "HK", in: text)!
        XCTAssertTrue(referenced.contains("[Subscription]\n机场 = library, policy-regex-filter=\"HK\"\n[Proxy Group]\nP = select, use=机场"), referenced)
        XCTAssertNil(SubscriptionLibrary.referencing("无", as: "无", filter: "", in: text))
        let users = SubscriptionLibrary.users(of: "机场", in: [("A", referenced), ("B", text), ("C", "[Subscription]\n机场=library\n")])
        XCTAssertEqual(users, ["A", "C"])
    }

    func testMigrationMovesPlainSourcesSharesAddressesAndRenamesReferences() {
        let library = SubscriptionLibrary.adding(name: "机场", url: "https://a.example/sub", to: "").text
        let profile = """
        [Subscription]
        A = policy-path="https://a.example/sub", policy-regex-filter="HK"
        新 = policy-path="https://b.example/sub", user-agent="UA", update-interval=7200
        已引用 = library
        托管 = policy-path="https://c.example/full", import-groups=true, import-rules=true
        Sluice 模板 = policy-path="sluice:template/smart-cn", template=true, import-groups=true, import-rules=true
        [Proxy Group]
        P = select, use=A|新, @A/HK 01
        [Rule]
        FINAL,P
        """
        let result = SubscriptionLibrary.migrate(profile, library: library)
        XCTAssertEqual(result.moved, 2)
        XCTAssertEqual(result.renamed, ["A": "机场"], "the same address reuses the library's name")
        XCTAssertTrue(result.text.contains("机场 = library, policy-regex-filter=\"HK\""), result.text)
        XCTAssertTrue(result.text.contains("新 = library\n"), result.text)
        XCTAssertTrue(result.text.contains("P = select, @机场/HK 01, use=机场|新"), result.text)
        XCTAssertTrue(result.text.contains("托管 = policy-path=") && result.text.contains("Sluice 模板 = policy-path="), "managed sources and templates stay")
        let entries = SubscriptionLibrary.entries(in: result.library)
        XCTAssertEqual(entries.map(\.name), ["机场", "新"])
        XCTAssertEqual(entries[1].userAgent, "UA")
        XCTAssertEqual(entries[1].intervalSeconds, 7200)
        XCTAssertEqual(SubscriptionLibrary.migrate(result.text, library: result.library).moved, 0, "running it again changes nothing")
    }

    func testAnAddressWithAnotherUserAgentIsItsOwnEntryAndANameClashStaysLocal() {
        let library = SubscriptionLibrary.adding(name: "机场", url: "https://a.example/sub", to: "").text
        XCTAssertEqual(SubscriptionLibrary.adding(name: "X", url: "https://a.example/sub", userAgent: "clash", to: library).name, "X")
        let clash = "[Subscription]\nA = policy-path=\"https://a.example/sub\"\n[Proxy]\n机场 = ss, h, 1, encrypt-method=aes-128-gcm, password=p\n"
        let result = SubscriptionLibrary.migrate(clash, library: library)
        XCTAssertEqual(result.moved, 0)
        XCTAssertEqual(result.skipped, ["A"])
        XCTAssertEqual(result.text, clash)
    }
}

/// Library rename and merge across real profile files, with the core stopped.
final class SubscriptionLibraryCoreTests: XCTestCase {
    override func setUpWithError() throws {
        // The active profile is saved through the core's check, as in the app.
        try XCTSkipIf(ProcessInfo.processInfo.environment["SLUICE_CORE"] == nil
            && !FileManager.default.isExecutableFile(atPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("target/release/sluice").path),
            "needs a built core (SLUICE_CORE or target/release/sluice)")
    }

    @MainActor private func core(_ profiles: [String: String], library: String) throws -> (Core, URL, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A local node list, so the core's checks never reach the network.
        let nodes = root.appendingPathComponent("nodes.txt")
        try "HK = trojan, hk.example, 443, password=fixture\nJP = trojan, jp.example, 443, password=fixture\n".write(to: nodes, atomically: true, encoding: .utf8)
        let local = { (text: String) in text.replacingOccurrences(of: "https://a.example/sub", with: nodes.absoluteString) }
        for (name, text) in profiles { try local(text).write(to: dir.appendingPathComponent("\(name).conf"), atomically: true, encoding: .utf8) }
        try local(library).write(to: dir.appendingPathComponent(SubscriptionLibrary.fileName), atomically: true, encoding: .utf8)
        let suite = "SubscriptionLibrary.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(dir.appendingPathComponent("工作.conf").path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: dir, discoverExisting: true)
        return (core, dir, { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) })
    }

    @MainActor func testRenamingALibraryEntryRenamesEveryReferenceAndSavedChoice() async throws {
        let profile = "[General]\napi-listen=127.0.0.1:0\n[Subscription]\n机场 = library\n[Proxy Group]\nMain = select, DIRECT, @机场/HK, use=机场\n[Rule]\nFINAL,Main\n"
        let (core, dir, cleanup) = try core(["工作": profile, "旅行": profile.replacingOccurrences(of: "机场 = library", with: "机场 = library, policy-regex-filter=\"JP\"")],
                                             library: "[Subscription]\n机场 = policy-path=\"https://a.example/sub\", update-interval=86400\n")
        defer { cleanup() }
        let travelChoices = dir.appendingPathComponent("旅行.conf").appendingPathExtension("selections.json")
        try JSONEncoder().encode(["Main": "@机场/HK"]).write(to: travelChoices)
        XCTAssertEqual(Set(core.libraryUsers(of: "机场")), ["工作", "旅行"])
        let error = await core.renameLibrarySubscription("机场", to: "主力")
        XCTAssertNil(error)
        XCTAssertEqual(SubscriptionLibrary(directory: dir).entries.map(\.name), ["主力"], "the old entry goes once every profile moved")
        for name in ["工作", "旅行"] {
            let text = try String(contentsOf: dir.appendingPathComponent("\(name).conf"), encoding: .utf8)
            XCTAssertTrue(text.contains("主力 = library") && text.contains("use=主力") && text.contains("@主力/HK") && !text.contains("机场"), "\(name): \(text)")
        }
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("旅行.conf"), encoding: .utf8).contains("主力 = library, policy-regex-filter=\"JP\""))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: travelChoices)), ["Main": "@主力/HK"])
        let clash = await core.renameLibrarySubscription("主力", to: "Main")
        XCTAssertNotNil(clash, "a name a profile already uses is refused")
        XCTAssertEqual(SubscriptionLibrary(directory: dir).entries.map(\.name), ["主力"])
        XCTAssertNotNil(core.deleteLibrarySubscription("主力"), "an entry in use is kept")
    }

    @MainActor func testMergingMovesEveryProfilesOwnSubscriptionsAndSharesTheAddress() async throws {
        let make = { (name: String) in "[General]\napi-listen=127.0.0.1:0\n[Subscription]\n\(name) = policy-path=\"https://a.example/sub\"\n[Proxy Group]\nMain = select, use=\(name)\n[Rule]\nFINAL,Main\n" }
        let (core, dir, cleanup) = try core(["工作": make("机场"), "旅行": make("Air")], library: "")
        defer { cleanup() }
        let result = await core.migrateSubscriptionsToLibrary()
        XCTAssertEqual(result.moved, 2, "\(result.problems)")
        let entries = SubscriptionLibrary(directory: dir).entries
        XCTAssertEqual(entries.count, 1, "one address, one entry")
        let shared = try XCTUnwrap(entries.first?.name)
        for name in ["工作", "旅行"] {
            let text = try String(contentsOf: dir.appendingPathComponent("\(name).conf"), encoding: .utf8)
            XCTAssertTrue(text.contains("\(shared) = library") && text.contains("use=\(shared)"), "\(name): \(text)")
        }
        XCTAssertEqual(core.deleteLibrarySubscription("没有"), "订阅库中没有「没有」")
    }
}

final class RegionRecheckTests: XCTestCase {
    func testWeeklyRecheckRunsOnlyWhenOnRunningSmartIdleAndAWeekOld() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let due = { (enabled: Bool, running: Bool, smart: Bool, busy: Bool, last: Date?) in
            Core.regionRecheckDue(enabled: enabled, running: running, smart: smart, busy: busy, lastCheck: last, now: now)
        }
        XCTAssertTrue(due(true, true, true, false, nil), "never checked")
        XCTAssertTrue(due(true, true, true, false, now.addingTimeInterval(-7 * 86400)))
        XCTAssertFalse(due(true, true, true, false, now.addingTimeInterval(-6 * 86400)))
        XCTAssertFalse(due(false, true, true, false, nil), "off by default")
        XCTAssertFalse(due(true, false, true, false, nil))
        XCTAssertFalse(due(true, true, false, false, nil), "custom profiles have no region groups")
        XCTAssertFalse(due(true, true, true, true, nil), "one check at a time")
    }
}
