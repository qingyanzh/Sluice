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
