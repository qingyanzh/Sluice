import XCTest
@testable import SluiceApp

final class NetworkPolicyConfigTests: XCTestCase {
    func testNetworkMappingsPreserveOrderCaseAndMACColonsAcrossAnEdit() throws {
        let original = "# keep\r\n[Proxy Group]\r\nNetwork = subnet, default=Proxy, SSID:Home-*=DIRECT, BSSID:AA:bb:CC:*=Proxy, IP-CIDR:10.0.0.0/8=Proxy\r\n[Rule]\r\nFINAL,Network\r\n"
        var document = StructuredConfig(original)
        let entry = try XCTUnwrap(document.groups.first)
        XCTAssertEqual(entry.value.members, [])
        XCTAssertEqual(entry.value.networkMappings.map(\.pattern), ["Home-*", "AA:bb:CC:*", "10.0.0.0/8"])
        document.setGroup(entry.value, at: entry.id)
        XCTAssertEqual(document.serialise(), original)
        var group = entry.value
        var conditions = group.networkMappings
        conditions.swapAt(0, 1)
        conditions[0].policy = "DIRECT"
        group.networkMappings = conditions
        document.setGroup(group, at: entry.id)
        let saved = try XCTUnwrap(StructuredConfig(document.serialise()).groups.first?.value)
        XCTAssertEqual(saved.networkMappings.map(\.pattern), ["AA:bb:CC:*", "Home-*", "10.0.0.0/8"])
        XCTAssertEqual(saved.networkMappings.first?.policy, "DIRECT")
        XCTAssertTrue(document.serialise().hasSuffix("[Rule]\r\nFINAL,Network\r\n"))
    }

    func testRenamingAndDeletingAnExitIncludesNetworkConditionsAndDefault() throws {
        let text = "[Proxy Group]\nProxy = select, DIRECT\nNetwork = subnet, default=Proxy, SSID:Home=Proxy, BSSID:aa:bb:*=DIRECT\n[Rule]\nFINAL,Network\n"
        var group = try XCTUnwrap(StructuredConfig(text).groups.first?.value)
        group.name = "Renamed"
        let saved = try PolicyChanges.upsert(group, originalName: "Proxy", usage: .init(), in: text, knownGroups: [])
        var document = StructuredConfig(saved)
        let network = try XCTUnwrap(document.groups.last?.value)
        XCTAssertEqual(network.defaultPolicy, "Renamed")
        XCTAssertEqual(network.networkMappings.map(\.policy), ["Renamed", "DIRECT"])
        XCTAssertThrowsError(try document.deleteBatch([document.groups[0].id], in: "Proxy Group"))
        var cyclic = group
        cyclic.members = ["Network"]
        XCTAssertThrowsError(try PolicyChanges.upsert(cyclic, originalName: "Renamed", usage: .init(), in: saved, knownGroups: []))
    }

    func testImportedNetworkCopyRetainsItsActualConditionsInsteadOfPlainMembers() throws {
        let json = #"{"group":"@Air/group/Network","type":"subnet","selected":"DIRECT","options":[{"name":"DIRECT"},{"name":"@Air/HK"}],"parameters":["default=@Air/HK","SSID:Home-*=DIRECT","BSSID:aa:bb:*= @Air/HK"]}"#
        let imported = try JSONDecoder().decode(PolicyGroup.self, from: Data(json.utf8))
        let organization = PolicyOrganization(document: StructuredConfig(""), groups: [imported])
        let copy = organization.ownedCopy(of: imported, named: "MyNetwork")
        XCTAssertTrue(copy.members.isEmpty)
        XCTAssertEqual(copy.defaultPolicy, "@Air/HK")
        XCTAssertEqual(copy.networkMappings.map(\.pattern), ["Home-*", "aa:bb:*"])
        XCTAssertNil(copy.strategyValidationError)
        XCTAssertEqual(StructuredConfig.Group(line: copy.serialised), copy)
        XCTAssertFalse(imported.isSelectable)
    }

    func testSmartPriorityValidationAndPerSitePresentation() throws {
        var smart = try XCTUnwrap(StructuredConfig.Group(line: #"Smart = smart, HK, JP, policy-priority="^HK:0.9;JP:1.2", url=https://example.test/, interval=300"#))
        XCTAssertNil(smart.strategyValidationError)
        XCTAssertTrue(smart.isAutomatic)
        smart.setParameter("policy-priority", to: "\"HK:0\"")
        XCTAssertNotNil(smart.strategyValidationError)
        smart.setParameter("policy-priority", to: "\"[:1\"")
        XCTAssertNotNil(smart.strategyValidationError)
        smart.setParameter("policy-priority", to: "")
        smart.members = ["DIRECT"]
        XCTAssertNotNil(smart.strategyValidationError)
        let oldCore = try JSONDecoder().decode(PolicyGroup.self, from: Data(#"{"group":"Smart","type":"smart","selected":"HK","options":[{"name":"HK"}]}"#.utf8))
        XCTAssertNil(oldCore.parameters)
        XCTAssertFalse(oldCore.isSelectable)
        XCTAssertTrue(oldCore.selectionDescription.contains("按站点"))
        let organization = PolicyOrganization(document: StructuredConfig(""), groups: [oldCore])
        XCTAssertEqual(organization.chain(from: "Smart"), ["Smart", "按目标站点智能选择"])
    }

    func testDefaultOnlyNetworkCanBeEditedWhileUntypedConditionsAndInvalidTypesAreRejected() throws {
        var group = try XCTUnwrap(StructuredConfig.Group(line: "Network = subnet, default=DIRECT"))
        XCTAssertNil(group.strategyValidationError)
        group = try XCTUnwrap(StructuredConfig.Group(line: "Network = subnet, default=DIRECT, Office=REJECT"))
        XCTAssertTrue(group.networkMappings.isEmpty, "a condition names its type")
        group = try XCTUnwrap(StructuredConfig.Group(line: "Network = subnet, default=DIRECT, SSID:Office=REJECT"))
        XCTAssertEqual(group.networkMappings.first?.serialised, "SSID:Office=REJECT")
        group = try XCTUnwrap(StructuredConfig.Group(line: "Network = subnet, default=DIRECT, TYPE:OTHER=REJECT"))
        XCTAssertNotNil(group.strategyValidationError)
        group = try XCTUnwrap(StructuredConfig.Group(line: "Network = subnet, default=DIRECT, use=Air"))
        XCTAssertNotNil(group.strategyValidationError)
    }

    func testBatchEditsCannotTurnNetworkConditionsIntoInvalidRegularGroups() throws {
        let text = "[Proxy Group]\nNetwork = subnet, default=DIRECT, SSID:Home=REJECT\n[Rule]\nFINAL,Network\n"
        var document = StructuredConfig(text)
        let id = try XCTUnwrap(document.groups.first?.id)
        XCTAssertThrowsError(try document.applyBatch(.init(groupType: "select"), to: [id], in: "Proxy Group"))
        XCTAssertThrowsError(try document.applyBatch(.init(url: "https://example.test/"), to: [id], in: "Proxy Group"))
        XCTAssertEqual(document.serialise(), text)
    }
}
