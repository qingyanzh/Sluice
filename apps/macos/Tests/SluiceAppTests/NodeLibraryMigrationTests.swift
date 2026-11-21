import XCTest
@testable import SluiceApp

final class NodeLibraryMigrationTests: XCTestCase {
    let work = """
    [General]
    loglevel = info
    [Subscription]
    A = policy-path="https://one.example/sub", policy-regex-filter="HK"
    [Proxy]
    香港 = trojan, hk.example, 443, password=x
    [Proxy Group]
    C = relay, 香港, @A/JP
    Main = select, 香港, C, @A/HK, use=A
    [Rule]
    DOMAIN,a.example,香港
    FINAL,Main
    """
    let travel = """
    [General]
    loglevel = info
    [Subscription]
    机场 = policy-path="https://one.example/sub"
    Sluice 模板 = policy-path="sluice:template/smart-cn", template=true, import-groups=true, import-rules=true
    [Proxy]
    香港 = trojan, hk.example, 443, password=x
    [Proxy Group]
    默认出口 = select, use=机场
    [Rule]
    SUBSCRIPTION-RULES,Sluice 模板
    FINAL,默认出口
    """
    let home = """
    [Proxy Group]
    香港 = select, DIRECT
    G = url-test, policy-path="https://two.example/sub", policy-regex-filter="JP", update-interval=7200
    Main = select, G, @G/JP%2001
    [Rule]
    FINAL,Main
    """
    let lab = """
    [Subscription]
    B = library, policy-regex-exclude="x3"
    [Proxy Group]
    P = select, use=B
    [Rule]
    FINAL,P
    """
    let legacyLibrary = "[Subscription]\nB = policy-path=\"https://three.example/sub\", update-interval=3600\n"

    private func migrateAll() -> NodeLibraryMigration.Result {
        NodeLibraryMigration.migrate(profiles: [("工作", work), ("旅行", travel), ("家", home), ("实验", lab)], legacyLibrary: legacyLibrary)
    }

    func testEverySourceMovesOncePerAddressAndNamesStayUnique() {
        let result = migrateAll()
        let library = NodeLibrary.contents(of: result.library)
        XCTAssertEqual(library.subscriptions.map(\.name), ["A", "G 订阅", "B"], "in profile order")
        XCTAssertEqual(library.subscriptions.first { $0.name == "A" }?.filter, "", "profiles disagree on A's filter, so the library keeps none")
        XCTAssertEqual(library.subscriptions.first { $0.name == "G 订阅" }?.intervalSeconds, 7200)
        XCTAssertEqual(library.nodes.map(\.name), ["香港（工作）"], "one node for the same definition; 家 already has a group called 香港")
        XCTAssertEqual(library.chains.map(\.name), ["C"])
        XCTAssertEqual(library.chains.first?.members, ["香港（工作）", "@A/JP"])
        XCTAssertEqual(result.moved.subscriptions, 3)
        XCTAssertEqual(result.moved.nodes, 1)
        XCTAssertEqual(result.moved.chains, 1)
    }

    func testACustomProfileKeepsItsRoutingWithReferencesRenamed() throws {
        let work = try XCTUnwrap(migrateAll().profiles["工作"])
        XCTAssertFalse(work.text.contains("[Subscription]\nA ="), "the source moved to the library")
        XCTAssertFalse(work.text.contains("香港 = trojan"))
        XCTAssertFalse(work.text.contains("C = relay"), "the chain moved too")
        XCTAssertTrue(work.text.contains("Main = select, 香港（工作）, C, @A/HK, use=A, node-filter=\"HK\""), work.text)
        XCTAssertTrue(work.text.contains("DOMAIN,a.example,香港（工作）"))
        XCTAssertEqual(work.renames["香港"], "香港（工作）")
    }

    func testASmartProfileKeepsItsOwnNodesInItsScope() throws {
        let travel = try XCTUnwrap(migrateAll().profiles["旅行"])
        XCTAssertTrue(travel.text.contains("Sluice 模板 = policy-path=\"sluice:template/smart-cn\""), "the template stays")
        XCTAssertTrue(travel.text.contains("默认出口 = select, use=*"), travel.text)
        XCTAssertEqual(NodeScope.read(travel.text), NodeScope(subscriptions: ["A"], nodes: ["香港（工作）"]), "only what it used before, not 家's or 实验's")
        XCTAssertEqual(travel.renames[subscriptionNodeReference(source: "机场", name: "")], subscriptionNodeReference(source: "A", name: ""))
    }

    func testLegacySourceGroupsAndFirstLibraryReferencesBecomePlainUse() throws {
        let result = migrateAll()
        let home = try XCTUnwrap(result.profiles["家"])
        XCTAssertTrue(home.text.contains("G = url-test, use=G 订阅, node-filter=\"JP\""), home.text)
        XCTAssertTrue(home.text.contains("Main = select, G, @G%20订阅/JP%2001"), home.text)
        XCTAssertTrue(home.text.contains("香港 = select, DIRECT"), "a profile's group keeps its name")
        let lab = try XCTUnwrap(result.profiles["实验"])
        XCTAssertFalse(lab.text.contains("B = library"))
        XCTAssertTrue(lab.text.contains("P = select, use=B"))
        XCTAssertTrue(result.library.contains("policy-regex-exclude=\"x3\""), "its only user's filter moves with it")
    }

    func testAProfileWithNothingToMoveIsLeftAsItIs() {
        let plain = "[Proxy Group]\nMain = select, DIRECT\n[Rule]\nFINAL,Main\n"
        XCTAssertFalse(NodeLibraryMigration.needsMigration(plain))
        XCTAssertTrue(NodeLibraryMigration.needsMigration(work))
        XCTAssertTrue(NodeLibraryMigration.needsMigration(home))
        let result = NodeLibraryMigration.migrate(profiles: [("plain", plain)])
        XCTAssertEqual(result.profiles["plain"]?.text, plain)
        XCTAssertEqual(result.moved.subscriptions + result.moved.nodes + result.moved.chains, 0)
    }

    func testAFilterOnAGroupThatMixesSourcesIsLeftForTheUser() throws {
        let mixed = work.replacingOccurrences(of: "Main = select, 香港, C, @A/HK, use=A", with: "Main = select, 香港, use=A|Z")
            .replacingOccurrences(of: "[Proxy]", with: "Z = policy-path=\"https://z.example\"\n[Proxy]")
        let result = NodeLibraryMigration.migrate(profiles: [("工作", mixed), ("旅行", travel)])
        let notes = try XCTUnwrap(result.profiles["工作"]).notes
        XCTAssertEqual(notes.count, 1)
        XCTAssertTrue(notes[0].contains("Main"))
    }
}

/// The move with real files and the core: backup, report, saved choices, routing before
/// and after, and putting everything back.
final class NodeLibraryMigrationCoreTests: XCTestCase {
    private var core: URL? {
        if let path = ProcessInfo.processInfo.environment["SLUICE_CORE"] { return URL(fileURLWithPath: path) }
        let built = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("target/release/sluice")
        return FileManager.default.isExecutableFile(atPath: built.path) ? built : nil
    }

    private func route(_ profile: URL, _ host: String) throws -> String {
        let process = Process()
        process.executableURL = try XCTUnwrap(core)
        process.arguments = ["route", profile.path, host]
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        try process.run(); process.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return out.components(separatedBy: "\n").first { $0.contains("outbound:") }?.trimmingCharacters(in: .whitespaces) ?? out
    }

    /// Opt-in: migrates a copy of a real profiles folder (`SLUICE_MIGRATION_SAMPLE`) and
    /// compares each profile's routing for common destinations before and after. The
    /// folder itself is never written; downloads use the user's cache.
    @MainActor func testARealProfilesFolderMovesWithTheSameRouting() async throws {
        guard let path = ProcessInfo.processInfo.environment["SLUICE_MIGRATION_SAMPLE"] else { throw XCTSkip("set SLUICE_MIGRATION_SAMPLE") }
        let sample = URL(fileURLWithPath: path)
        try XCTSkipIf(core == nil, "needs a built core")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: sample, to: dir)
        let profiles = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".conf") }.sorted()
        let hosts = ["www.google.com", "www.baidu.com", "chatgpt.com", "claude.ai", "www.youtube.com", "www.apple.com", "github.com", "t.me", "example.com"]
        func routes() throws -> [String: [String]] {
            Dictionary(uniqueKeysWithValues: try profiles.map { name in (name, try hosts.map { try route(dir.appendingPathComponent(name), $0) }) })
        }
        let before = try routes()
        let suite = "Migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(dir.appendingPathComponent(profiles[0]).path, forKey: "configPath")
        let app = Core(defaults: defaults, profilesDirectory: dir, discoverExisting: true)
        await app.migrateToNodeLibraryIfNeeded()
        let report = try XCTUnwrap(app.migrationReport)
        print("MIGRATION moved subscriptions/nodes/chains:", report.moved, "needs attention:", report.needsAttention)
        let after = try routes()
        var changed: [String] = []
        for name in profiles {
            for (index, host) in hosts.enumerated() where before[name]![index] != after[name]![index] {
                changed.append("\(name) \(host): \(before[name]![index]) → \(after[name]![index])")
            }
        }
        print("MIGRATION routing changes:\n" + (changed.isEmpty ? "none" : changed.joined(separator: "\n")))
        print("MIGRATION library:\n" + NodeLibrary.contents(of: app.nodeLibrary.read()).subscriptions.map(\.name).joined(separator: ", "))
        XCTAssertTrue(changed.isEmpty, changed.joined(separator: "\n"))
    }

    @MainActor func testMovingKeepsRoutingAndCanBeUndone() async throws {
        try XCTSkipIf(core == nil, "needs a built core (SLUICE_CORE or target/release/sluice)")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let nodes = root.appendingPathComponent("nodes.txt")
        try "HK = trojan, hk.example, 443, password=x\nJP = trojan, jp.example, 443, password=x\n".write(to: nodes, atomically: true, encoding: .utf8)
        let work = "[General]\napi-listen=127.0.0.1:0\n[Subscription]\nA = policy-path=\"\(nodes.absoluteString)\"\n[Proxy]\n自建 = trojan, own.example, 443, password=x\n[Proxy Group]\nMain = select, @A/JP, 自建, use=A\n[Rule]\nDOMAIN,a.example,自建\nFINAL,Main\n"
        let travel = "[General]\napi-listen=127.0.0.1:0\n[Subscription]\n机场 = policy-path=\"\(nodes.absoluteString)\"\n[Proxy Group]\n出口 = select, @机场/HK, use=机场\n[Rule]\nFINAL,出口\n"
        try work.write(to: dir.appendingPathComponent("工作.conf"), atomically: true, encoding: .utf8)
        try travel.write(to: dir.appendingPathComponent("旅行.conf"), atomically: true, encoding: .utf8)
        try JSONEncoder().encode(["出口": "@机场/HK"]).write(to: dir.appendingPathComponent("旅行.conf.selections.json"))
        let before = try ["工作": (route(dir.appendingPathComponent("工作.conf"), "a.example"), route(dir.appendingPathComponent("工作.conf"), "b.example")),
                          "旅行": (route(dir.appendingPathComponent("旅行.conf"), "b.example"), "")]
        let suite = "Migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(dir.appendingPathComponent("工作.conf").path, forKey: "configPath")
        let app = Core(defaults: defaults, profilesDirectory: dir, discoverExisting: true)
        await app.migrateToNodeLibraryIfNeeded()
        let report = try XCTUnwrap(app.migrationReport)
        XCTAssertEqual(report.moved, [1, 1, 0], "one source for one address, one manual node")
        XCTAssertTrue(report.needsAttention.isEmpty, "\(report.needsAttention)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: URL(fileURLWithPath: report.backup).appendingPathComponent("工作.conf").path))
        let library = NodeLibrary.contents(of: app.nodeLibrary.read())
        XCTAssertEqual(library.subscriptions.map(\.name), ["A"])
        let travelAfter = try String(contentsOf: dir.appendingPathComponent("旅行.conf"), encoding: .utf8)
        XCTAssertTrue(travelAfter.contains("出口 = select, @A/HK, use=A") && !travelAfter.contains("policy-path"), travelAfter)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("旅行.conf.selections.json"))), ["出口": "@A/HK"])
        XCTAssertEqual(try route(dir.appendingPathComponent("工作.conf"), "a.example"), before["工作"]!.0, "the same rule, the same exit")
        XCTAssertEqual(try route(dir.appendingPathComponent("工作.conf"), "b.example"), before["工作"]!.1)
        XCTAssertEqual(try route(dir.appendingPathComponent("旅行.conf"), "b.example").replacingOccurrences(of: "@A/", with: "@机场/"), before["旅行"]!.0)
        await app.migrateToNodeLibraryIfNeeded()
        XCTAssertEqual(app.migrationReport?.at, report.at, "the move happens once")
        let restored = await app.restoreNodeLibraryBackup()
        XCTAssertNil(restored)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("旅行.conf"), encoding: .utf8), travel)
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.nodeLibrary.file.path), "there was no node library before")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: dir.appendingPathComponent("旅行.conf.selections.json"))), ["出口": "@机场/HK"])
    }

    @MainActor func testFullImportsBecomeCustomOrAreFlaggedWhenTheirSourceCannotBeRead() async throws {
        try XCTSkipIf(core == nil, "needs a built core (SLUICE_CORE or target/release/sluice)")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("clash.yaml")
        try "proxies:\n  - {name: HK, type: trojan, server: hk.example, port: 443, password: x}\nproxy-groups:\n  - {name: 节点选择, type: select, proxies: [HK]}\nrules:\n  - DOMAIN-SUFFIX,a.example,节点选择\n  - MATCH,DIRECT\n"
            .write(to: source, atomically: true, encoding: .utf8)
        let managed = { (url: String) in "[General]\napi-listen=127.0.0.1:0\n[Subscription]\n机场 = policy-path=\"\(url)\", import-groups=true, import-rules=true\n[Proxy Group]\n默认出口 = select, use=机场\n[Rule]\nSUBSCRIPTION-RULES,机场\nFINAL,默认出口\n" }
        try managed(source.absoluteString).write(to: dir.appendingPathComponent("跟随.conf"), atomically: true, encoding: .utf8)
        let broken = managed("file:///nonexistent/clash.yaml")
        try broken.write(to: dir.appendingPathComponent("坏的.conf"), atomically: true, encoding: .utf8)
        let suite = "Migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(dir.appendingPathComponent("跟随.conf").path, forKey: "configPath")
        let app = Core(defaults: defaults, profilesDirectory: dir, discoverExisting: true)
        await app.migrateToNodeLibraryIfNeeded()
        let report = try XCTUnwrap(app.migrationReport)
        XCTAssertEqual(Array(report.needsAttention.keys), ["坏的"])
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("坏的.conf"), encoding: .utf8), broken, "left exactly as it was")
        let followed = try String(contentsOf: dir.appendingPathComponent("跟随.conf"), encoding: .utf8)
        XCTAssertFalse(followed.contains("import-groups") || followed.contains("SUBSCRIPTION-RULES"), followed)
        XCTAssertFalse(followed.contains("policy-path"), "its source moved to the library: \(followed)")
        XCTAssertTrue(followed.contains("DOMAIN-SUFFIX,a.example"), "its rules are local now: \(followed)")
        XCTAssertTrue(NodeLibrary.contents(of: app.nodeLibrary.read()).subscriptions.contains { $0.url == source.absoluteString })
        XCTAssertEqual(try route(dir.appendingPathComponent("跟随.conf"), "x.a.example").contains("HK"), true)
        // The flagged one can be made custom by hand, keeping only what it wrote itself.
        let converted = await app.convertKeepingLocalRules("坏的")
        XCTAssertNil(converted)
        XCTAssertNil(app.migrationReport?.needsAttention["坏的"])
        XCTAssertFalse(try String(contentsOf: dir.appendingPathComponent("坏的.conf"), encoding: .utf8).contains("import-groups"))
    }
}
