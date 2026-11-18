import XCTest
import SwiftUI
@testable import SluiceApp

final class ProxyChainTests: XCTestCase {
    private let text = "[Proxy]\nEntry=ss,127.0.0.1,1,encrypt-method=aes-128-gcm,password=fixture\nExit=ss,127.0.0.1,2,encrypt-method=aes-128-gcm,password=fixture\n[Rule]\nFINAL,DIRECT\n"
    func testDuplicateLocalNodeNamesProduceAValidationError() throws {
        XCTAssertEqual(try ProxyChainChanges.localNodeKinds(in: text).count, 2)
        let duplicate = text.replacingOccurrences(of: "Exit=ss", with: "Entry=ss")
        XCTAssertThrowsError(try ProxyChainChanges.localNodeKinds(in: duplicate)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Entry"))
            XCTAssertTrue(error.localizedDescription.contains("重复"))
        }
    }

    func testEmptyAndSingleMemberRelaysCanBeEditedAndReceiveAnIntermediateHop() throws {
        let empty = try XCTUnwrap(StructuredConfig("[Proxy Group]\nChain=relay\n").chainNodes.first?.value)
        XCTAssertTrue(empty.members.isEmpty)
        for members in [empty.members, ["Entry"], ["Entry", "Exit"]] {
            var hops = ProxyChainHop.editable(members)
            XCTAssertEqual(hops.count, 2)
            XCTAssertEqual(Array(hops.prefix(members.count)).map(\.node), members)
            let first = hops[0].id, last = hops[1].id
            ProxyChainHop.insertRelay(in: &hops)
            XCTAssertEqual(hops.count, 3)
            XCTAssertEqual(hops.first?.id, first)
            XCTAssertEqual(hops.last?.id, last)
            XCTAssertEqual(hops[1].node, "")
        }
        var emptyHops: [ProxyChainHop] = []
        ProxyChainHop.insertRelay(in: &emptyHops)
        XCTAssertEqual(emptyHops.map(\.node), [""])
    }

    func testChainRequiresDistinctOrderedProxyMembersAndAvoidsNameCollisions() throws {
        var group = StructuredConfig.Group(); group.name = "Chain"; group.type = "relay"; group.members = ["Entry", "Exit"]
        try ProxyChainChanges.validate(group)
        for members in [["Entry"], ["Entry", "Entry"], ["Entry", "DIRECT"], ["", "Exit"]] {
            group.members = members; XCTAssertThrowsError(try ProxyChainChanges.validate(group))
        }
        XCTAssertEqual(ProxyChainChanges.uniqueName(in: text), "Chain")
        XCTAssertEqual(ProxyChainChanges.uniqueName(in: text + "[Proxy Group]\nChain=relay,Entry,Exit\n"), "Chain 2")
    }
    func testDragOrderKeepsStableIdentitiesIncludingEmptyRows() {
        var hops = [ProxyChainHop(node: "Entry"), ProxyChainHop(node: ""), ProxyChainHop(node: "Exit")]
        let identities = hops.map(\.id)
        XCTAssertTrue(ProxyChainReorder.move(hops[2].id, onto: hops[0].id, in: &hops))
        XCTAssertEqual(hops.map(\.node), ["Exit", "Entry", ""])
        XCTAssertEqual(hops.map(\.id), [identities[2], identities[0], identities[1]])
        XCTAssertFalse(ProxyChainReorder.move(UUID(), onto: hops[0].id, in: &hops))
        let blank = [ProxyChainHop(node: ""), ProxyChainHop(node: "")]
        XCTAssertNotEqual(blank[0].id, blank[1].id)
    }
    func testChainNodesAreSeparateFromStrategiesAndDeleteOnlyWhenUnused() throws {
        let source = text + "[Proxy Group]\nChain=relay,Entry,Exit\nProxy=select,Chain,DIRECT\n"
        let document = StructuredConfig(source)
        XCTAssertEqual(document.strategyGroups.map { $0.value.name }, ["Proxy"])
        XCTAssertEqual(document.chainNodes.map { $0.value.name }, ["Chain"])
        XCTAssertFalse(StructuredConfig.Group.strategyTypes.contains("relay"))
        XCTAssertEqual(ProxyChainChanges.references(to: "Chain", in: source), ["Proxy"])
        XCTAssertEqual(ProxyChainChanges.references(to: "Chain", in: source, globalSelection: "Chain"), ["Proxy", L("全局出口")])
        XCTAssertEqual(ProxyChainChanges.references(to: "Chain", in: source, globalSelection: "DIRECT"), ["Proxy"])
        XCTAssertThrowsError(try ProxyChainChanges.removing("Chain", in: source))
        let final = source.replacingOccurrences(of: "FINAL,DIRECT", with: "FINAL,Chain")
        XCTAssertEqual(ProxyChainChanges.references(to: "Chain", in: final), ["Proxy", "FINAL"])
        let unused = source.replacingOccurrences(of: "Proxy=select,Chain,DIRECT", with: "Proxy=select,Entry,DIRECT")
        XCTAssertEqual(try ProxyChainChanges.removing("Chain", in: unused), unused.replacingOccurrences(of: "Chain=relay,Entry,Exit\n", with: ""))
        let record = NodeRecord(chain: document.chainNodes[0].value)
        XCTAssertTrue(record.isChain); XCTAssertEqual(record.reference, "Chain"); XCTAssertNil(record.copyableEndpoint)
        XCTAssertTrue(record.endpoint.contains("Entry → Exit"))
    }

    func testStrategiesTreatAChainAsOneCandidateAndUseItsWholeRouteMeasurement() {
        let chain = PolicyGroup(group: "Chain", type: "relay", selected: "Entry", options: [GroupOption(name: "Entry", latencyMs: 10), GroupOption(name: "Exit", latencyMs: 20)])
        let proxy = PolicyGroup(group: "Proxy", type: "select", selected: "Chain", options: [GroupOption(name: "DIRECT", latencyMs: nil), GroupOption(name: "Chain", latencyMs: nil)])
        let groups = [chain, proxy]
        let lookup = PolicyLatencyLookup(groups: groups, measurements: ["Chain": 320, "Entry": 10])
        XCTAssertEqual(lookup.leaf("Proxy"), "Chain"); XCTAssertEqual(lookup.latency("Proxy"), 320)
        let org = PolicyOrganization(document: StructuredConfig(""), groups: groups, nodes: [])
        XCTAssertEqual(org.sections().flatMap(\.groups).map(\.group), ["Proxy"])
        XCTAssertTrue(MenuPolicyPresentation.testCandidates(groups: [chain], nodes: [], preferred: []).contains("Chain"))
    }

    @MainActor func testSavingMultipleChainsDoesNotChangeRoutingAndRenameRetainsReferences() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("base.conf")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let suite = "ProxyChainTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(file.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        guard core.coreBinary != nil else { throw XCTSkip("Build the release core first") }
        core.setMode("direct")
        var group = StructuredConfig.Group(); group.name = "Chain"; group.type = "relay"; group.members = ["Entry", "Exit"]
        var error = await core.saveProxyChain(group, originalName: nil, path: core.configPath, expected: core.readConfig())
        XCTAssertNil(error); XCTAssertEqual(core.summary.finalPolicy, "DIRECT"); XCTAssertEqual(core.mode, "direct")
        group.name = "Second"; group.members = ["Exit", "Entry"]
        error = await core.saveProxyChain(group, originalName: nil, path: core.configPath, expected: core.readConfig())
        XCTAssertNil(error)
        XCTAssertEqual(StructuredConfig(core.readConfig()).chainNodes.count, 2)
        core.setMode("global")
        core.selectGlobal("Chain")
        XCTAssertEqual(core.currentPolicyReference, "Chain")
        XCTAssertEqual(core.currentOutboundReference, "Chain", "The homepage must retain the whole chain, rather than show its entry hop or an unrelated strategy")
        XCTAssertEqual(ProxyChainChanges.references(to: "Chain", in: core.readConfig(), globalSelection: core.menuGlobalRoute.selected), [L("全局出口")])
        core.selectGlobal("DIRECT")
        XCTAssertEqual(core.currentOutboundReference, "DIRECT")
        core.setMode("direct")
        XCTAssertEqual(core.currentOutboundReference, "DIRECT")
        var proxy = StructuredConfig.Group(); proxy.name = "Proxy"; proxy.members = ["Chain", "Second", "DIRECT"]
        error = await core.savePolicyGroup(proxy, originalName: nil, usage: .init(), path: core.configPath, expected: core.readConfig(), knownGroups: core.policyGroups)
        XCTAssertNil(error)
        let blocked = await core.deleteProxyChain("Chain", path: core.configPath, expected: core.readConfig())
        XCTAssertNotNil(blocked); XCTAssertTrue(core.readConfig().contains("Chain"))
        group.name = "Renamed"; group.members = ["Entry", "Exit"]
        error = await core.saveProxyChain(group, originalName: "Chain", path: core.configPath, expected: core.readConfig())
        XCTAssertNil(error)
        XCTAssertEqual(StructuredConfig(core.readConfig()).strategyGroups.first?.value.members, ["Renamed", "Second", "DIRECT"])
        XCTAssertEqual(core.strategyGroups.map(\.group), ["Proxy"])
        XCTAssertEqual(core.summary.finalPolicy, "DIRECT"); XCTAssertEqual(core.mode, "direct")
        let snapshot = core.readConfig()
        group.name = "Invalid"; group.members = ["Proxy", "Entry"]
        error = await core.saveProxyChain(group, originalName: nil, path: core.configPath, expected: snapshot)
        XCTAssertNotNil(error); XCTAssertEqual(core.readConfig(), snapshot)
        error = await core.savePolicyGroup(group, originalName: nil, usage: .init(), path: core.configPath, expected: snapshot, knownGroups: core.policyGroups)
        XCTAssertNotNil(error); XCTAssertEqual(core.readConfig(), snapshot)
        XCTAssertFalse(core.updatingProxyChain)
    }
}
