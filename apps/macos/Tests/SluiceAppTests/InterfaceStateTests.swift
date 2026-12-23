import SluiceMenuKit
import XCTest
@testable import SluiceApp

final class InterfaceStateTests: XCTestCase {
    @MainActor
    func testSubscriptionValidatorAcceptsLocalFileURLs() {
        for url in ["https://example.test/sub", "http://127.0.0.1/sub", "file:///tmp/local%20nodes.txt"] {
            XCTAssertTrue(Core.isSubscriptionURL(url), url)
        }
        for url in ["/tmp/nodes.txt", "ftp://example.test/sub", ""] {
            XCTAssertFalse(Core.isSubscriptionURL(url), url)
        }
    }

    func testMenuBarSpeedUsesWholeKilobytesAndAtMostThreeDigits() {
        XCTAssertEqual(menuBarSpeed(0), "0 KB/s")
        XCTAssertEqual(menuBarSpeed(300), "0 KB/s")
        XCTAssertEqual(menuBarSpeed(2_600), "3 KB/s")
        XCTAssertEqual(menuBarSpeed(1_000_000), "1 MB/s")
        XCTAssertEqual(menuBarSpeed(12_340_000), "12 MB/s")
        XCTAssertEqual(menuBarSpeed(123_000_000), "123 MB/s")
        XCTAssertEqual(menuBarSpeed(1_000_000_000), "1 GB/s")
    }

    @MainActor
    func testDraftSurvivesNavigationAndDetectsExternalChanges() {
        let draft = ConfigDraft()
        draft.refresh(path: "a.conf", disk: "original")
        draft.text = "my edit"
        draft.refresh(path: "a.conf", disk: "original")
        XCTAssertEqual(draft.text, "my edit")
        XCTAssertFalse(draft.changedOnDisk)
        draft.refresh(path: "a.conf", disk: "external edit")
        XCTAssertEqual(draft.text, "my edit")
        XCTAssertEqual(draft.saved, "original")
        XCTAssertTrue(draft.changedOnDisk)
        draft.restore("external edit")
        XCTAssertFalse(draft.hasChanges)
        XCTAssertFalse(draft.changedOnDisk)
    }

    @MainActor
    func testUneditedDraftRefreshesAndNewFileStartsClean() {
        let draft = ConfigDraft()
        draft.refresh(path: "a.conf", disk: "old")
        draft.refresh(path: "a.conf", disk: "new")
        XCTAssertEqual(draft.text, "new")
        draft.text = "draft"
        draft.refresh(path: "b.conf", disk: "second file")
        XCTAssertEqual(draft.text, "second file")
        XCTAssertFalse(draft.hasChanges)
    }

    func testSubscriptionDisplayDoesNotExposeCredentialsOrToken() {
        let node = NodeRecord(line: "Airport = select, policy-path = https://user:secret@example.com/private?token=hidden, policy-regex-filter = HK", id: "1")
        XCTAssertTrue(node.isSubscription)
        XCTAssertEqual(node.endpoint, "example.com")
        XCTAssertEqual(node.filter, "HK")
        XCTAssertFalse(node.matches("secret", privacy: PrivacyDisplay()))
        XCTAssertFalse(node.matches("hidden", privacy: PrivacyDisplay()))
        XCTAssertNil(node.copyableEndpoint)
    }

    func testLocalSubscriptionsHaveNoCopyableServer() {
        for path in ["./nodes.txt", "file:///tmp/nodes.txt"] {
            let node = NodeRecord(line: "Local = select, policy-path=\(path)", id: "local")
            XCTAssertTrue(node.isSubscription)
            XCTAssertNil(node.copyableEndpoint)
        }
    }

    @MainActor
    func testUnsavedTextSurvivesNavigation() {
        let draft = ConfigDraft()
        draft.refresh(path: "a.conf", disk: "[Rule]\nFINAL,DIRECT\n")
        draft.text += "# unsaved\n"
        let unsaved = draft.text
        draft.refresh(path: "a.conf", disk: draft.saved)
        XCTAssertEqual(draft.text, unsaved)
        XCTAssertTrue(draft.hasChanges)
    }

    @MainActor
    func testStructuredSheetTitlesDistinguishAddingAndEditing() {
        for isNew in [true, false] {
            let rule = RuleConfigSheet(rule: .init(), isNew: isNew, policies: ["DIRECT"]) { _, _ in nil }
            let group = GroupConfigSheet(group: .init(), isNew: isNew, policies: ["DIRECT"]) { _ in nil }
            XCTAssertEqual(rule.title, isNew ? "添加规则" : "编辑规则")
            XCTAssertEqual(group.title, isNew ? "新建策略组" : "编辑策略组")
        }
    }

    /// A renamed group is not offered itself under the name the profile still has it by; the other
    /// groups and the built-in outbounds stay.
    @MainActor
    func testARenamedGroupIsNotOfferedItsOldName() {
        var group = StructuredConfig.Group()
        group.name = " New "
        let policies = ["DIRECT", "Old", "New", "Other", ""]
        XCTAssertEqual(GroupConfigSheet.offered(policies, to: group, openedAs: "Old"), ["DIRECT", "Other"])
        XCTAssertEqual(GroupConfigSheet.offered(policies, to: group, openedAs: nil), ["DIRECT", "Old", "Other"])
    }

    func testNodeMetadataSupportsIPv6AndTransports() {
        let node = NodeRecord(line: "HK = vless, 2001:db8::1, 443, uuid=test, tls=true, ws=true", id: "1")
        XCTAssertEqual(node.endpoint, "[2001:db8::1]:443")
        XCTAssertEqual(node.copyableEndpoint, "[2001:db8::1]:443")
        XCTAssertEqual(node.transport, "WebSocket / TLS")
        XCTAssertTrue(node.matches("vLeSs", privacy: PrivacyDisplay()))
        let hy2 = NodeRecord(line: "HY = hysteria2, example.com, 443, password=private", id: "2")
        XCTAssertEqual(hy2.transport, "QUIC / TLS")
    }

    func testOfflineRulesRejectMalformedIPv4AndNormalizeDomains() {
        let rules = [
            RuleRow(id: 1, type: "IP-CIDR", value: "1.2.3.0/24", policy: "DIRECT", options: ""),
            RuleRow(id: 2, type: "DOMAIN-SUFFIX", value: "example.com", policy: "Proxy", options: ""),
            RuleRow(id: 3, type: "FINAL", value: "", policy: "REJECT", options: ""),
        ]
        XCTAssertEqual(RuleMatcher.match("1.bad.2.3.4", in: rules)?.policy, "REJECT")
        XCTAssertEqual(RuleMatcher.match("1..2.3.4", in: rules)?.policy, "REJECT")
        XCTAssertEqual(RuleMatcher.match("1.2.3.4:80", in: rules)?.policy, "DIRECT")
        XCTAssertEqual(RuleMatcher.match("WWW.Example.com.:443", in: rules)?.policy, "Proxy")
    }
}
