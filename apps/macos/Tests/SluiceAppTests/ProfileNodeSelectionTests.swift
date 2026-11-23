import XCTest
@testable import SluiceApp

final class ProfileNodeSelectionTests: XCTestCase {
    private let source = ProfileNodeSource(id: "subscription:旅行", name: "旅行", subscription: "旅行", nodes: ["A", "B"], icon: "link")

    func testAWholeSubscriptionFollowsUpdatesButDeselectingOneNodePinsTheRemainder() {
        var selection = ProfileNodeSelection()
        selection.toggleSource(source)
        XCTAssertFalse(selection.all)
        XCTAssertEqual(selection.scope(catalog: []), NodeScope(subscriptions: ["旅行"], nodes: []))
        selection.toggleNode("A", in: source)
        XCTAssertEqual(selection.subscriptions, [])
        XCTAssertEqual(selection.nodes, ["B"])
        XCTAssertEqual(selection.scope(catalog: []), NodeScope(nodes: ["B"]))
        XCTAssertFalse(selection.contains("C", in: source))
        selection.toggleSource(source)
        XCTAssertEqual(selection.subscriptions, ["旅行"])
        XCTAssertEqual(selection.nodes, [], "whole and individual choices must not duplicate each other")
    }

    func testManualGroupsAreSavedAsNodesAndDoNotBecomeSubscriptionReferences() {
        let manual = ProfileNodeSource(id: "manual", name: "手动添加", subscription: nil, nodes: ["节点1", "节点2"], icon: "server.rack")
        var selection = ProfileNodeSelection()
        selection.toggleSource(manual)
        XCTAssertEqual(selection.subscriptions, [])
        XCTAssertEqual(selection.scope(catalog: []), NodeScope(nodes: ["节点1", "节点2"]))
        selection.toggleNode("节点1", in: manual)
        XCTAssertFalse(selection.includesWhole(manual))
        selection.toggleSource(manual)
        XCTAssertTrue(selection.includesWhole(manual))
        selection.toggleSource(manual)
        XCTAssertFalse(selection.isValid, "an empty explicit choice must never save as all nodes")
    }

    func testSubscriptionNamesCannotCollideWithManualOrChainSections() {
        let library = """
        [Subscription]
        手动添加 = policy-path="https://example.test/sub"
        链路 = policy-path="https://example.test/sub2"
        [Proxy]
        A = trojan, example.test, 443, password=x
        [Proxy Group]
        C = relay, A
        """
        let sources = ProfileNodeSource.make(library: library, catalog: [])
        XCTAssertEqual(sources.count, 4)
        XCTAssertEqual(Set(sources.map(\.id)).count, 4)
        XCTAssertEqual(sources.filter { $0.subscription != nil }.map(\.name), ["手动添加", "链路"])
    }

    func testUnavailableWholeSubscriptionsRemainSelectedAndAllNodesIsExplicit() {
        let scope = NodeScope(subscriptions: ["暂时下载失败"], nodes: ["手动节点"])
        var selection = ProfileNodeSelection(scope: scope)
        XCTAssertTrue(selection.isValid)
        XCTAssertFalse(selection.all)
        XCTAssertEqual(selection.scope(catalog: []), scope)
        selection.all = true
        XCTAssertNil(selection.scope(catalog: []))
        selection.all = false
        XCTAssertEqual(selection.scope(catalog: []), scope, "changing modes must preserve the draft choice")
    }

    func testSingleNodesKeepTheirServerIdentityAcrossRefreshesAndRenames() throws {
        let old = SubscriptionNode(id: "@旅行/旧名称", name: "旧名称", source: "旅行", kind: "trojan", server: "jp.example.test", port: 443)
        let renamed = SubscriptionNode(id: "@旅行/新名称", name: "新名称", source: "旅行", kind: "trojan", server: "jp.example.test", port: 443)
        let identity = try XCTUnwrap(old.identity)
        var selection = ProfileNodeSelection(scope: NodeScope(nodes: [identity]), catalog: [old])
        XCTAssertEqual(selection.scope(catalog: []), NodeScope(nodes: [identity]), "a failed refresh must not change a server identity into its display reference")
        selection.remember(catalog: [renamed])
        XCTAssertEqual(selection.nodes, [renamed.id])
        XCTAssertEqual(selection.scope(catalog: [renamed]), NodeScope(nodes: [identity]))
        var missing = ProfileNodeSelection(scope: NodeScope(nodes: [identity]))
        XCTAssertTrue(missing.isValid)
        XCTAssertEqual(missing.scope(catalog: []), NodeScope(nodes: [identity]))
        missing.remember(catalog: [renamed])
        XCTAssertEqual(missing.nodes, [renamed.id])
        XCTAssertTrue(missing.unavailableNodes.isEmpty)
    }
}
