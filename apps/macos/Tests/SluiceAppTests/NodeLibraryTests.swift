import CryptoKit
import SluiceTestSupport
import XCTest
@testable import SluiceApp

final class NodeLibraryTests: XCTestCase {
    /// Text that holds only a provider's words is told apart from text with nothing in it. The core
    /// is a script here: what it answers is `pasted_loopback_nodes_are_taken_and_notices_named`'s.
    @MainActor func testPastedNoticesAreNotCalledUnrecognized() async throws {
        let (core, _, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        let program = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: program) }
        for (notices, message) in [(#"["官网"]"#, "粘贴的内容是订阅提示信息，不是节点"), ("[]", "未识别到节点")] {
            try FixtureExecutable.write("#!/bin/sh\necho '{\"nodes\":[],\"chains\":[],\"skipped\":[],\"notices\":\(notices)}'\n", to: program)
            core.findCore = { program }
            let result = await core.addManualNodes(from: "x")
            XCTAssertEqual(result.error, L(message))
        }
    }

    let library = """
    [Subscription]
    机场 = policy-path="https://a.example/sub", update-interval=86400
    [Proxy]
    我的香港 = trojan, hk.example, 443, password=x
    [Proxy Group]
    香港转日本 = relay, 我的香港, @机场/日本%2001
    """
    let work = """
    [Node Scope]
    subscription = 机场
    node = 我的香港
    [Proxy Group]
    出口 = select, 我的香港, @机场/香港%2001, 香港转日本, use=机场
    只要香港 = select, 我的香港
    网络 = subnet, SSID:Home=我的香港, default=@机场/香港%2001
    全部 = select, use=*
    [Rule]
    DOMAIN,a.example,我的香港
    DOMAIN,b.example,@机场/香港%2001
    FINAL,出口
    """

    @MainActor func testValidatedWriteCannotOverwriteAConcurrentEditOrPublishAfterCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = NodeLibrary(directory: root)
        try library.write("original")
        do {
            try await library.writeValidated("stale", expected: "original") { try library.write("newer") }
            XCTFail("a change made during validation must survive")
        } catch { XCTAssertEqual(library.read(), "newer") }
        var validated = false
        do {
            try await library.writeValidated("stale editor", expected: "original") { validated = true }
            XCTFail("stale editor must be rejected before validation")
        } catch { XCTAssertFalse(validated); XCTAssertEqual(library.read(), "newer") }
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await library.writeValidated("cancelled", expected: "newer") {}
        }
        do { try await cancelled.value; XCTFail("cancelled writes must not publish") }
        catch { XCTAssertEqual(library.read(), "newer") }
        try await library.writeValidated("accepted", expected: "newer") {}
        XCTAssertEqual(library.read(), "accepted")
    }

    func testSubscriptionIntervalsCannotOverflow() {
        XCTAssertEqual(SubscriptionSource.intervalSeconds(hours: .max), Int.max / 3600 * 3600)
        XCTAssertEqual(SubscriptionSource.intervalSeconds(hours: .min), 3600)
        XCTAssertEqual(SubscriptionSource.intervalSeconds(hours: 24), 86400)
    }

    func testContentsAndNamesAcrossTheLibraryAndEveryProfile() {
        let contents = NodeLibrary.contents(of: library)
        XCTAssertEqual(contents.subscriptions.map(\.name), ["机场"])
        XCTAssertEqual(contents.nodes.map(\.name), ["我的香港"])
        XCTAssertEqual(contents.chains.map(\.name), ["香港转日本"])
        let profiles = [("工作", work)]
        XCTAssertNil(NodeLibrary.nameProblem("新订阅", library: library, profiles: profiles))
        XCTAssertNotNil(NodeLibrary.nameProblem("出口", library: library, profiles: profiles), "a profile's group name is taken")
        XCTAssertNotNil(NodeLibrary.nameProblem("我的香港", library: library, profiles: profiles))
        XCTAssertNil(NodeLibrary.nameProblem("我的香港", library: library, profiles: profiles, except: "我的香港"), "keeping one's own name")
        XCTAssertNotNil(NodeLibrary.nameProblem("a,b", library: library, profiles: profiles))
        XCTAssertNotNil(NodeLibrary.nameProblem("DIRECT", library: library, profiles: profiles))
    }

    func testAddingFindsTheSameSourceAndRenamesClashes() {
        let taken = NodeLibrary.takenNames(library: library, profiles: [("工作", work)])
        let same = NodeLibrary.addingSubscription(name: "别名", url: "https://a.example/sub", to: library, taken: taken)
        XCTAssertEqual(same.name, "机场")
        XCTAssertTrue(same.existed)
        XCTAssertEqual(same.text, library)
        let other = NodeLibrary.addingSubscription(name: "出口", url: "https://b.example/sub", userAgent: "clash", intervalSeconds: 7200, to: library, taken: taken)
        XCTAssertEqual(other.name, "出口 2", "a profile's group already has the name")
        XCTAssertTrue(other.text.contains("出口 2 = policy-path=\"https://b.example/sub\", update-interval=7200, user-agent=\"clash\""), other.text)
        let empty = NodeLibrary.addingSubscription(name: "A", url: "https://c.example", to: "", taken: [:])
        XCTAssertTrue(empty.text.hasPrefix(NodeLibrary.header) && empty.text.contains("[Subscription]\nA = "))
        let nodes = NodeLibrary.addingNodes(["我的香港 = trojan, h2.example, 443, password=y", "落地 直连 = trojan, l.example, 443, password=z"],
                                            chains: ["落地 = relay, 我的香港, 落地 直连"], to: library, taken: taken)
        XCTAssertEqual(nodes.added, ["我的香港 2", "落地 直连", "落地"])
        XCTAssertTrue(nodes.text.contains("落地 = relay, 我的香港 2, 落地 直连"), "a chain follows its renamed hop: \(nodes.text)")
    }

    func testRenamingReachesGroupsRulesNetworkPoliciesScopesAndChains() {
        let renamed = NodeLibrary.editing(.node("我的香港"), to: "自建香港", inProfile: work)
        XCTAssertTrue(renamed.contains("出口 = select, 自建香港, @机场/香港%2001, 香港转日本, use=机场"), renamed)
        XCTAssertTrue(renamed.contains("网络 = subnet, SSID:Home=自建香港"), renamed)
        XCTAssertTrue(renamed.contains("DOMAIN,a.example,自建香港"))
        XCTAssertTrue(renamed.contains("node = 自建香港"))
        let subscription = NodeLibrary.editing(.subscription("机场"), to: "主力", inProfile: work)
        XCTAssertTrue(subscription.contains("@主力/香港%2001") && subscription.contains("use=主力") && subscription.contains("subscription = 主力")
                      && subscription.contains("default=@主力/香港%2001") && !subscription.contains("机场"), subscription)
        let libraryRenamed = NodeLibrary.editingLibrary(.node("我的香港"), to: "自建香港", in: library)
        XCTAssertTrue(libraryRenamed.contains("自建香港 = trojan, hk.example") && libraryRenamed.contains("香港转日本 = relay, 自建香港, @机场/日本%2001"), libraryRenamed)
        let chainRenamed = NodeLibrary.editingLibrary(.chain("香港转日本"), to: "经香港", in: library)
        XCTAssertTrue(chainRenamed.contains("经香港 = relay, 我的香港"), chainRenamed)
        XCTAssertTrue(NodeLibrary.editingLibrary(.subscription("机场"), to: "主力", in: library).contains("主力 = policy-path=\"https://a.example/sub\""))
    }

    func testScriptRulesParticipateInRenameAndDeletionProtection() {
        let text = "[Rule]\nSCRIPT,choose,我的香港,requires-resolve\nFINAL,DIRECT\n"
        let renamed = NodeLibrary.editing(.node("我的香港"), to: "New", inProfile: text)
        XCTAssertTrue(renamed.contains("SCRIPT,choose,New,requires-resolve"))
        let impacts = NodeLibrary.impact(ofRemoving: .node("我的香港"), in: [("work", text)])
        XCTAssertEqual(impacts.first?.rules, ["SCRIPT,choose,我的香港,requires-resolve"])
        XCTAssertEqual(impacts.first?.blocks, true)
    }

    func testRemovalNamesEveryGroupItEmptiesAndTheRulesAndChainsInTheWay() {
        let impact = NodeLibrary.impact(ofRemoving: .node("我的香港"), in: [("工作", work), ("空", "[Rule]\nFINAL,DIRECT\n")])
        XCTAssertEqual(impact.count, 1, "a profile that never used it is not listed")
        XCTAssertEqual(impact[0].groups, ["出口", "只要香港"])
        XCTAssertEqual(impact[0].networkPolicies, ["网络: SSID:Home"], "a network's policy is changed by hand, never dropped")
        XCTAssertTrue(impact[0].blocks)
        XCTAssertEqual(impact[0].emptied, ["只要香港"])
        XCTAssertEqual(impact[0].rules, ["DOMAIN,a.example,我的香港"])
        XCTAssertTrue(impact[0].scope)
        XCTAssertEqual(NodeLibrary.chains(through: .node("我的香港"), in: library), ["香港转日本"])
        XCTAssertEqual(NodeLibrary.chains(through: .subscription("机场"), in: library), ["香港转日本"])
        let removed = NodeLibrary.editing(.subscription("机场"), to: nil, inProfile: work)
        XCTAssertTrue(removed.contains("出口 = select, 我的香港, 香港转日本\n"), removed)
        XCTAssertTrue(removed.contains("全部 = select, use=*"), "every node stays every node")
        XCTAssertFalse(removed.contains("subscription = 机场"))
        let library = NodeLibrary.editingLibrary(.chain("香港转日本"), to: nil, in: self.library)
        XCTAssertFalse(library.contains("香港转日本"))
    }
}

final class NodeScopeTests: XCTestCase {
    func testEmptySelectionIsNotAllNodesAndSurvivesSaving() {
        let profile = "[Rule]\nFINAL,DIRECT\n"
        let empty = NodeScope.write(NodeScope(), in: profile)
        XCTAssertTrue(empty.contains("[Node Scope]"))
        XCTAssertEqual(NodeScope.read(empty), NodeScope())
        XCTAssertEqual(NodeScope.read("[Node Scope]\n# no nodes selected\n[Rule]\nFINAL,DIRECT\n"), NodeScope())
        XCTAssertNil(NodeScope.read(NodeScope.write(nil, in: empty)))
    }

    let catalog = [SubscriptionNode(id: "@A/HK", name: "HK", source: "A", kind: "trojan", server: "HK.example", port: 443),
                   SubscriptionNode(id: "@A/JP", name: "JP", source: "A", kind: "trojan", server: "jp.example", port: 443),
                   SubscriptionNode(id: "@B/US", name: "US", source: "B", kind: "ss", server: "us.example", port: 8388)]

    func testPickedNodesBecomeServerIdentitiesAndComeBackTicked() {
        let scope = NodeScope.from(subscriptions: ["B"], picked: ["@A/HK", "@B/US", "我的节点"], catalog: catalog)
        XCTAssertEqual(scope.subscriptions, ["B"])
        XCTAssertEqual(scope.nodes, ["trojan|hk.example|443", "我的节点"], "a node of a whole subscription is not listed again")
        XCTAssertEqual(scope.picked(in: catalog), ["@A/HK", "我的节点"])
    }

    func testNewNodesAreLeftOutOnlyOfASubscriptionTakenInPart() {
        let scope = NodeScope(subscriptions: ["B"], nodes: ["trojan|hk.example|443"])
        XCTAssertTrue(scope.leavesOutNewNodes(of: "A", catalog: catalog), "only HK of A is taken")
        XCTAssertFalse(scope.leavesOutNewNodes(of: "B", catalog: catalog), "the whole of B is taken")
        XCTAssertFalse(NodeScope(subscriptions: ["B"]).leavesOutNewNodes(of: "A", catalog: catalog), "A is not used at all")
    }

    func testTheSectionIsWrittenBeforeTheGroupsAndRemovedForEveryNode() {
        let profile = "[General]\nloglevel = info\n[Proxy Group]\n默认出口 = select, use=*\n[Rule]\nFINAL,默认出口\n"
        let scoped = NodeScope.write(NodeScope(subscriptions: ["A"], nodes: ["ss|us.example|8388"]), in: profile)
        XCTAssertTrue(scoped.contains("[Node Scope]\nsubscription = A\nnode = ss|us.example|8388\n\n[Proxy Group]"), scoped)
        XCTAssertEqual(NodeScope.read(scoped), NodeScope(subscriptions: ["A"], nodes: ["ss|us.example|8388"]))
        let rewritten = NodeScope.write(NodeScope(subscriptions: ["B"]), in: scoped)
        XCTAssertEqual(NodeScope.read(rewritten), NodeScope(subscriptions: ["B"]), "one section, replaced")
        XCTAssertEqual(NodeScope.write(nil, in: scoped), profile)
        XCTAssertNil(NodeScope.read(profile))
    }
}

/// Library edits across real profile files, with the core stopped and its checks run.
final class NodeLibraryCoreTests: XCTestCase {
    private var sandbox: OfflineCoreResources?

    override func setUpWithError() throws {
        try XCTSkipIf(Core.developmentCore == nil, "needs a built core (cargo build, or SLUICE_CORE)")
        sandbox = try OfflineCoreResources()
    }

    override func tearDown() {
        sandbox?.restore()
        sandbox = nil
    }

    @MainActor private func core(_ profiles: [String: String], library: String) throws -> (Core, URL, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("profiles")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let nodes = root.appendingPathComponent("nodes.txt")
        try "HK = trojan, hk.example, 443, password=fixture\nJP = trojan, jp.example, 443, password=fixture\n".write(to: nodes, atomically: true, encoding: .utf8)
        for (name, text) in profiles { try text.write(to: dir.appendingPathComponent("\(name).conf"), atomically: true, encoding: .utf8) }
        try library.replacingOccurrences(of: "NODES", with: nodes.absoluteString).write(to: dir.appendingPathComponent(NodeLibrary.fileName), atomically: true, encoding: .utf8)
        let suite = "NodeLibrary.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(dir.appendingPathComponent("工作.conf").path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: dir, discoverExisting: false)
        return (core, dir, { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) })
    }

    let library = "[Subscription]\n机场 = policy-path=\"NODES\"\n[Proxy]\n自建 = trojan, own.example, 443, password=x\n"

    @MainActor func testRenamingReachesEveryProfileAndItsSavedChoices() async throws {
        let profile = "[General]\napi-listen=127.0.0.1:0\n[Proxy Group]\nMain = select, 自建, @机场/HK, use=机场\n[Rule]\nFINAL,Main\n"
        let (core, dir, cleanup) = try core(["工作": profile, "旅行": profile], library: library)
        defer { cleanup() }
        let travelChoices = dir.appendingPathComponent("旅行.conf").appendingPathExtension("selections.json")
        try JSONEncoder().encode(["Main": "自建"]).write(to: travelChoices)
        let read = { (name: String) in try String(contentsOf: dir.appendingPathComponent("\(name).conf"), encoding: .utf8) }
        let nodeError = await core.renameLibraryItem(.node("自建"), to: "自建香港")
        XCTAssertNil(nodeError)
        XCTAssertTrue(try read("工作").contains("Main = select, 自建香港, @机场/HK, use=机场"))
        XCTAssertTrue(try read("旅行").contains("自建香港"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: travelChoices)), ["Main": "自建香港"])
        let subscriptionError = await core.renameLibraryItem(.subscription("机场"), to: "主力")
        XCTAssertNil(subscriptionError)
        XCTAssertTrue(try read("旅行").contains("@主力/HK, use=主力"))
        XCTAssertTrue(core.nodeLibrary.read().contains("主力 = policy-path="))
        let clash = await core.renameLibraryItem(.subscription("主力"), to: "Main")
        XCTAssertNotNil(clash, "a profile's group already has the name")
    }

    @MainActor func testRemovalIsRefusedWhileARuleUsesItAndOtherwiseReachesEveryProfile() async throws {
        let profile = "[General]\napi-listen=127.0.0.1:0\n[Proxy Group]\nMain = select, DIRECT, 自建, use=机场\n[Rule]\nDOMAIN,a.example,自建\nFINAL,Main\n"
        let (core, dir, cleanup) = try core(["工作": profile], library: library)
        defer { cleanup() }
        let refused = await core.removeLibraryItem(.node("自建"))
        XCTAssertNotNil(refused)
        XCTAssertTrue(core.nodeLibrary.read().contains("自建 = trojan"), "nothing changed")
        let removed = await core.removeLibraryItem(.subscription("机场"))
        XCTAssertNil(removed)
        let text = try String(contentsOf: dir.appendingPathComponent("工作.conf"), encoding: .utf8)
        XCTAssertTrue(text.contains("Main = select, DIRECT, 自建\n"), text)
        XCTAssertFalse(core.nodeLibrary.read().contains("机场"))
    }

    @MainActor func testExternalNodesAreSavedEditedAndRenamedThroughTheCoresCheck() async throws {
        let (core, dir, cleanup) = try core(["工作": "[General]\napi-listen=127.0.0.1:0\n[Proxy Group]\nMain = select, DIRECT, 工具\n[Rule]\nFINAL,Main\n"], library: library)
        defer { cleanup() }
        let missing = await core.saveExternalNode(ExternalNode(name: "工具", exec: "/no/such", port: 7890), originalName: nil)
        XCTAssertNotNil(missing)
        let node = ExternalNode(name: "工具", exec: "/bin/sh", args: #"-c "sleep 60""#, port: 7890)
        let added = await core.saveExternalNode(node, originalName: nil)
        XCTAssertNil(added)
        XCTAssertTrue(core.nodeLibrary.read().contains(node.line), core.nodeLibrary.read())
        var edited = node
        edited.port = 7891; edited.udp = false; edited.name = "本机工具"
        let saved = await core.saveExternalNode(edited, originalName: "工具")
        XCTAssertNil(saved)
        let library = core.nodeLibrary.read()
        XCTAssertTrue(library.contains("本机工具 = external, exec=/bin/sh, args=\"-c \\\"sleep 60\\\"\", socks-port=7891, udp=false"), library)
        XCTAssertFalse(library.contains("工具 = external, exec=/bin/sh, args=\"-c \\\"sleep 60\\\"\", socks-port=7890"))
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("工作.conf"), encoding: .utf8).contains("Main = select, DIRECT, 本机工具"), "the rename reaches profiles")
        var chain = StructuredConfig.Group()
        chain.name = "经香港到工具"; chain.type = "relay"; chain.members = ["@机场/HK", "本机工具"]
        let refused = await core.saveLibraryChain(chain, originalName: nil)
        XCTAssertNotNil(refused, "a program on this Mac is no later hop")
        chain.members = ["本机工具", "@机场/HK"]
        let first = await core.saveLibraryChain(chain, originalName: nil)
        XCTAssertNil(first)
        let pasted = await core.addManualNodes(from: "别的 = external, exec=/bin/sh, socks-port=7000")
        XCTAssertEqual(pasted.skipped.map(\.key), [SkippedNode.externalKey], "pasted text never brings a program in")
        XCTAssertFalse(core.nodeLibrary.read().contains("别的"))
    }

    @MainActor func testChainsAreNodesOnlyAndABrokenLibraryNeverReachesTheFile() async throws {
        let (core, _, cleanup) = try core(["工作": "[General]\napi-listen=127.0.0.1:0\n[Proxy Group]\nMain = select, DIRECT, use=*\n[Rule]\nFINAL,Main\n"], library: library)
        defer { cleanup() }
        var chain = StructuredConfig.Group()
        chain.name = "经自建到香港"; chain.type = "relay"; chain.members = ["自建", "@机场/HK"]
        let request = ChainEditorRequest.library(core: core, group: chain)
        XCTAssertTrue(request.inLibrary)
        XCTAssertEqual(request.path, core.nodeLibrary.file.path)
        let profileBefore = core.readConfig()
        let saved = await core.saveLibraryChain(request.group, originalName: nil)
        XCTAssertEqual(core.readConfig(), profileBefore, "Activity chains belong to the shared library")
        XCTAssertNil(saved)
        XCTAssertTrue(core.nodeLibrary.read().contains("经自建到香港 = relay, 自建, @机场/HK"))
        var throughGroup = chain
        throughGroup.name = "经组"; throughGroup.members = ["Main", "自建"]
        let refused = await core.saveLibraryChain(throughGroup, originalName: nil)
        XCTAssertNotNil(refused, "a policy group is not a hop")
        let before = core.nodeLibrary.read()
        let broken = await core.writeLibrary(before + "\n[Rule]\nFINAL,DIRECT\n")
        XCTAssertNotNil(broken)
        XCTAssertEqual(core.nodeLibrary.read(), before, "the core's check keeps a broken library out")
        var renamed = chain
        renamed.name = "自建香港链"
        let renameError = await core.saveLibraryChain(renamed, originalName: "经自建到香港")
        XCTAssertNil(renameError)
        XCTAssertTrue(core.nodeLibrary.read().contains("自建香港链 = relay"))
    }

    @MainActor func testNewProfilesTakeNodesFromTheLibraryAndNeverHoldSubscriptions() async throws {
        let (core, dir, cleanup) = try core(["工作": "[General]\napi-listen=127.0.0.1:0\n[Rule]\nFINAL,DIRECT\n"], library: library)
        defer { cleanup() }
        let read = { (name: String) in try String(contentsOf: dir.appendingPathComponent("\(name).conf"), encoding: .utf8) }
        try await core.createCustomProfile(name: "空白", start: .blank)
        XCTAssertTrue(try read("空白").contains("默认出口 = select, use=*\n") && read("空白").contains("FINAL,默认出口"))
        try await core.createCustomProfile(name: "起步", start: .sluiceRules(.cn))
        let start = try read("起步")
        XCTAssertFalse(start.contains("template=true"), "a copy of the rules, not managed")
        XCTAssertFalse(start.contains("SUBSCRIPTION-RULES"))
        XCTAssertTrue(start.contains("GEOSITE,cn,DIRECT") && start.contains("[Proxy Group]"), start)
        try await core.createSmartProfile(name: "新手", template: .global, addresses: [])
        let smart = try read("新手")
        XCTAssertTrue(smart.contains("template=true") && smart.contains("默认出口 = select, use=*"), smart)
        XCTAssertEqual(ConfigText.lines(of: "Subscription", in: smart).count, 1, "only the template; nodes come from the library")
    }

    @MainActor func testNewProfilesKeepTheChosenScopeBeforeTemplateExpansion() async throws {
        let (core, dir, cleanup) = try core(["工作": "[General]\napi-listen=127.0.0.1:0\n[Rule]\nFINAL,DIRECT\n"], library: library)
        defer { cleanup() }
        let scope = NodeScope(nodes: ["自建"])
        try await core.createCustomProfile(name: "仅选专线", start: .blank, scope: scope)
        XCTAssertEqual(NodeScope.read(try String(contentsOf: dir.appendingPathComponent("仅选专线.conf"), encoding: .utf8)), scope)
        try await core.createSmartProfile(name: "智能专线", template: .global, addresses: [], scope: scope)
        XCTAssertEqual(NodeScope.read(try String(contentsOf: dir.appendingPathComponent("智能专线.conf"), encoding: .utf8)), scope)
        try await core.createCustomProfile(name: "规则专线", start: .sluiceRules(.global), scope: scope)
        let custom = try String(contentsOf: dir.appendingPathComponent("规则专线.conf"), encoding: .utf8)
        XCTAssertEqual(NodeScope.read(custom), scope)
        XCTAssertFalse(custom.contains("template=true"))
    }

    @MainActor func testCustomProfilesCanBeCreatedBeforeAddingANodeSource() async throws {
        let (core, dir, cleanup) = try core(["工作": "[General]\napi-listen=127.0.0.1:0\n[Rule]\nFINAL,DIRECT\n"], library: "")
        defer { cleanup() }
        try await core.createCustomProfile(name: "先建空白", start: .blank)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("先建空白.conf").path))
        try await core.createCustomProfile(name: "先建推荐", start: .sluiceRules(.global))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("先建推荐.conf").path))
    }

    /// As in Surge, a local subscription file is copied into Sluice's own folder and used from
    /// there: the root core in enhanced mode cannot read Desktop, Documents or Downloads.
    @MainActor func testLocalSubscriptionFilesAreCopiedIntoSluicesFolder() async throws {
        let (core, dir, cleanup) = try core(["工作": "[General]\napi-listen=127.0.0.1:0\n[Rule]\nFINAL,DIRECT\n"], library: "")
        defer { cleanup() }
        let outside = dir.deletingLastPathComponent().appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let file = outside.appendingPathComponent("zeng0.yaml")
        try "HK = trojan, hk.example, 443, password=a\n".write(to: file, atomically: true, encoding: .utf8)
        let copy = core.subscriptionFilesFolder.appendingPathComponent("zeng0.yaml")

        let added = await core.addLibrarySubscription(name: "zeng0", url: file.absoluteString)
        XCTAssertNil(added.error, added.error ?? "")
        let source = try XCTUnwrap(NodeLibrary.contents(of: core.nodeLibrary.read()).subscriptions.first { $0.name == "zeng0" })
        XCTAssertEqual(URL(string: source.url)?.path, copy.path, "the library reads the copy")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "HK = trojan, hk.example, 443, password=a\n")
        // The same content again is the same subscription; other content gets its own copy.
        XCTAssertEqual(try core.importingSubscriptionFile(file.absoluteString), copy.absoluteString)
        try "JP = trojan, jp.example, 443, password=b\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(URL(string: try core.importingSubscriptionFile(file.absoluteString))?.lastPathComponent, "zeng0 2.yaml")
        // A file already in the folder, and remote addresses, are used as they are.
        XCTAssertEqual(try core.importingSubscriptionFile(copy.absoluteString), copy.absoluteString)
        XCTAssertEqual(try core.importingSubscriptionFile("https://a.example/sub"), "https://a.example/sub")
    }

    /// An existing subscription the core cannot read is fixed in one step: copied into
    /// Sluice's folder and pointed there, its other settings kept.
    @MainActor func testAFailingSubscriptionFileIsCopiedAndRepointed() async throws {
        let (core, dir, cleanup) = try core(["工作": "[General]\napi-listen=127.0.0.1:0\n[Rule]\nFINAL,DIRECT\n"],
                                            library: "[Subscription]\nzeng0 = policy-path=\"NODES\", update-interval=3600, user-agent=\"clash\"\n")
        defer { cleanup() }
        let original = dir.deletingLastPathComponent().appendingPathComponent("nodes.txt")
        let message = "subscription \"zeng0\": download failed: read \(original.path): Operation not permitted (os error 1)"
        XCTAssertEqual(core.librarySubscription(readingFile: original.path)?.name, "zeng0")
        let error = await core.copySubscriptionFileIntoSluice(path: original.path)
        XCTAssertNil(error, error ?? "")
        let line = try XCTUnwrap(ConfigText.lines(of: "Subscription", in: core.nodeLibrary.read()).first)
        XCTAssertTrue(line.contains("subscription-files/nodes.txt"), line)
        XCTAssertTrue(line.contains("update-interval=3600") && line.contains("user-agent=\"clash\""), line)
        XCTAssertNil(core.librarySubscription(readingFile: original.path), "nothing reads the original any more")
        _ = message
    }

    @MainActor func testPastedNodesJoinTheLibraryUnderFreeNames() async throws {
        let (core, _, cleanup) = try core(["工作": "[General]\napi-listen=127.0.0.1:0\n[Proxy Group]\n香港 = select, DIRECT\n[Rule]\nFINAL,香港\n"], library: library)
        defer { cleanup() }
        let result = await core.addManualNodes(from: "trojan://pw@a.example:443#香港\ntrojan://pw@b.example:443#自建\nnot a node\n")
        XCTAssertNil(result.error)
        XCTAssertEqual(result.added, ["香港 2", "自建 2"], "names already taken get a number")
        XCTAssertEqual(result.skipped.count, 1)
        let subscription = await core.addLibrarySubscription(name: "", url: "https://b.example/sub")
        XCTAssertEqual(subscription.name, String(format: L("订阅 %lld"), 1), "an unnamed subscription never shows its address's host")
    }
}

final class ProfileFileEditsTests: XCTestCase {
    func testFailureRestoresProfilesLibraryAndStateAndRetainsLegacyLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["nodes.library", "a.conf", "a.conf.selections.json", "subscriptions.library", "new.conf"]
        let urls = names.map { root.appendingPathComponent($0) }
        for url in urls.dropLast() { try Data(url.lastPathComponent.utf8).write(to: url) }
        let changes = try urls.enumerated().map { index, url in
            ProfileFileEdits.Change(url: url, original: try ProfileFileEdits.read(url), updated: index == 3 ? nil : Data("new".utf8))
        }
        var count = 0
        XCTAssertThrowsError(try ProfileFileEdits.apply(changes) { data, url in
            count += 1
            try ProfileFileEdits.write(data, to: url)
            if count == changes.count { throw APIError(message: "injected write failure") }
        })
        for change in changes { XCTAssertEqual(try ProfileFileEdits.read(change.url), change.original) }
        try ProfileFileEdits.apply(changes)
        for change in changes { XCTAssertEqual(try ProfileFileEdits.read(change.url), change.updated) }
    }
    func testStaleFilesAreRejectedBeforeAnyWriteAndSymlinksAreRefused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("a.conf"), second = root.appendingPathComponent("b.conf")
        try Data("newer".utf8).write(to: second)
        XCTAssertThrowsError(try ProfileFileEdits.apply([
            .init(url: first, original: nil, updated: Data("new".utf8)),
            .init(url: second, original: Data("old".utf8), updated: nil)
        ]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(try Data(contentsOf: second), Data("newer".utf8))
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: second)
        XCTAssertThrowsError(try ProfileFileEdits.read(first))
        XCTAssertEqual(try Data(contentsOf: second), Data("newer".utf8))
    }
    func testBothChoiceFilesArePreparedBeforeEitherIsRenamed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SelectionFiles(config: root.appendingPathComponent("a.conf"))
        let original = Data(#"{"Main":"Old"}"#.utf8)
        try original.write(to: files.selections)
        try Data("malformed".utf8).write(to: files.nodes)
        XCTAssertThrowsError(try files.rename { $0 == "Old" ? "New" : $0 })
        XCTAssertEqual(try Data(contentsOf: files.selections), original)
        try Data(#"{"Old":"trojan|host|443"}"#.utf8).write(to: files.nodes)
        try files.rename { $0 == "Old" ? "New" : $0 }
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: files.selections)), ["Main": "New"])
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: Data(contentsOf: files.nodes)), ["New": "trojan|host|443"])
    }
}

/// The core run by these tests reads its rule databases from a folder of its own, never this
/// Mac's `~/Library/Caches/Sluice` or the network: the smart templates' check needs a GeoSite
/// database, which an offline machine (the VM CI) cannot download, and a cached copy on this
/// Mac made the tests depend on it. The folder holds a small database with every category the
/// templates name; the template site points at an empty folder, so the built-in templates
/// are used and the signed database falls back to that cached one; downloads are refused.
struct OfflineCoreResources {
    let root: URL
    private let saved: [String: String?]
    private static let names = ["SLUICE_CACHE_DIR", "SLUICE_TEMPLATE_BASE", "SLUICE_DOWNLOAD_PROXY"]
    /// `crate::geosite::DEFAULT_DATABASE`, cached under the first 24 hex digits of its SHA-256.
    static let defaultDatabase = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat"

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-offline-\(UUID().uuidString)")
        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let digest = SHA256.hash(data: Data(Self.defaultDatabase.utf8)).map { String(format: "%02x", $0) }.joined()
        try Self.database(Self.templateCategories()).write(to: cache.appendingPathComponent("\(digest.prefix(24)).dat"))
        saved = Dictionary(uniqueKeysWithValues: Self.names.map { ($0, ProcessInfo.processInfo.environment[$0]) })
        setenv("SLUICE_CACHE_DIR", cache.path, 1)
        setenv("SLUICE_TEMPLATE_BASE", root.appendingPathComponent("no-templates").path, 1)
        // Any download left goes through a loopback port nobody listens on and fails at once,
        // on a connected Mac as in the offline VM.
        setenv("SLUICE_DOWNLOAD_PROXY", "127.0.0.1:9", 1)
    }

    func restore() {
        for (name, value) in saved { if let value { setenv(name, value, 1) } else { unsetenv(name) } }
        try? FileManager.default.removeItem(at: root)
    }

    /// Every `GEOSITE,<category>[@attribute]` in the repository's smart templates.
    static func templateCategories() throws -> Set<String> {
        let templates = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../resources/templates").standardizedFileURL
        var categories = Set<String>()
        for file in try FileManager.default.contentsOfDirectory(at: templates, includingPropertiesForKeys: nil) where file.pathExtension == "yaml" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in text.matches(of: try Regex(#"GEOSITE,([^,)@\s]+)"#)) { if let name = match.output[1].substring { categories.insert(String(name)) } }
        }
        return categories
    }

    /// A V2Ray `geosite.dat` (protobuf `GeoSiteList`): each category holds one domain, marked
    /// `cn` so that `category@cn` matches too.
    static func database(_ categories: Set<String>) -> Data {
        func varint(_ value: Int) -> [UInt8] {
            var value = value, bytes: [UInt8] = []
            repeat { var byte = UInt8(value & 0x7f); value >>= 7; if value > 0 { byte |= 0x80 }; bytes.append(byte) } while value > 0
            return bytes
        }
        func field(_ number: Int, _ bytes: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(bytes.count) + bytes }
        var list: [UInt8] = []
        for category in categories.sorted() {
            // type 2: the domain and its subdomains.
            let domain = [0x08, 2] + field(2, Array("\(category.lowercased()).fixture.example".utf8)) + field(3, field(1, Array("cn".utf8)))
            list += field(1, field(1, Array(category.uppercased().utf8)) + field(2, domain))
        }
        return Data(list)
    }
}
