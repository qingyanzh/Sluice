import XCTest
@testable import SluiceApp

/// `PrivacyDisplay`: the masks are partial and stable, and the hidden kinds persist in the
/// injected defaults (no real preferences read).
final class PrivacyDisplayTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        suite = "PrivacyDisplayTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testEmailKeepsItsFirstCharacterAndDomain() {
        XCTAssertEqual(PrivacyDisplay.maskEmail("alice@example.com"), "a•••@example.com")
        XCTAssertEqual(PrivacyDisplay.maskEmails(in: "工作 (bob.smith@mail.co.uk)"), "工作 (b•••@mail.co.uk)")
        // A note the person wrote is no email and stays.
        XCTAssertEqual(PrivacyDisplay(hidden: [.account]).account("工作"), "工作")
        // Masking twice reads the same: the mask is no email.
        XCTAssertEqual(PrivacyDisplay.maskEmails(in: "a•••@example.com"), "a•••@example.com")
    }

    func testIPKeepsTheLastTwoPieces() {
        XCTAssertEqual(PrivacyDisplay.maskIP("203.0.115.53"), "•••.•••.115.53")
        XCTAssertEqual(PrivacyDisplay.maskIP("2001:db8:0:0:0:0:a1b2:c3d4"), "•••:a1b2:c3d4")
        // Canonical, so two spellings of one address read the same.
        XCTAssertEqual(PrivacyDisplay.maskIP("2001:DB8::A1B2:00C3"), "•••:a1b2:c3")
        XCTAssertEqual(PrivacyDisplay.maskIP("not an address"), "•••")
        XCTAssertEqual(PrivacyDisplay.maskAddresses(in: "1.2.3.4, 2001:db8::1", PrivacyDisplay.maskIP), "•••.•••.3.4, •••:0:1")
        // A time is not an address.
        XCTAssertEqual(PrivacyDisplay.maskAddresses(in: "12:30:05", PrivacyDisplay.maskIP), "12:30:05")
    }

    func testURLKeepsTheSchemeAndTopLevelDomainOnly() {
        XCTAssertEqual(PrivacyDisplay.maskURL("https://sub.example.com/api/v1?token=abc"), "https://•••.com")
        XCTAssertEqual(PrivacyDisplay.maskURL("file:///Users/x/sub.yaml"), "file://•••")
        XCTAssertEqual(PrivacyDisplay.maskURL("no url"), "•••")
    }

    func testHostAndServerKeepTheLastLabelAndPort() {
        XCTAssertEqual(PrivacyDisplay.maskHost("hk1.example.com"), "•••.com")
        XCTAssertEqual(PrivacyDisplay.maskHost("198.2.236.251"), "•••.251")
        XCTAssertEqual(PrivacyDisplay.maskHost("localhost"), "•••")
        XCTAssertEqual(PrivacyDisplay.maskEndpoint("hk1.example.com:443"), "•••.com:443")
        XCTAssertEqual(PrivacyDisplay.maskEndpoint("[2001:db8::1]:8388"), "[•••:1]:8388")
        XCTAssertEqual(PrivacyDisplay.maskEndpoint("2001:db8::1"), "•••:1")
    }

    func testShownValuesFollowTheHiddenKinds() {
        let shown = PrivacyDisplay()
        XCTAssertEqual(shown.account("alice@example.com"), "alice@example.com")
        XCTAssertEqual(shown.exitIP("203.0.115.53"), "203.0.115.53")
        let hidden = PrivacyDisplay(hidden: Set(PrivacyDisplay.Kind.allCases))
        XCTAssertEqual(hidden.account("alice@example.com"), "a•••@example.com")
        XCTAssertEqual(hidden.exitIP("203.0.115.53"), "•••.•••.115.53")
        XCTAssertEqual(hidden.subscription("https://a.b.net/x"), "https://•••.net")
        XCTAssertEqual(hidden.subscriptionHost("a.b.net"), "•••.net")
        XCTAssertEqual(hidden.subscriptionHost("本地文件"), "本地文件")
        XCTAssertEqual(hidden.server("hk.example.com:443"), "•••.com:443")
        // Stable: the same input reads the same each time.
        XCTAssertEqual(hidden.server("hk.example.com:443"), hidden.server("hk.example.com:443"))
    }

    func testHiddenKindsPersistInTheInjectedDefaults() {
        XCTAssertTrue(PrivacyDisplay.current(defaults).hidden.isEmpty, "nothing hidden by default")
        PrivacyDisplay.set(.exitIP, hidden: true, in: defaults)
        PrivacyDisplay.set(.account, hidden: true, in: defaults)
        XCTAssertEqual(PrivacyDisplay.current(defaults).hidden, [.exitIP, .account])
        XCTAssertEqual(defaults.string(forKey: PrivacyDisplay.key), "account,exit-ip")
        PrivacyDisplay.set(.exitIP, hidden: false, in: defaults)
        XCTAssertEqual(PrivacyDisplay.current(defaults).hidden, [.account])
        // An unknown word stored by a later version is ignored, not a crash.
        defaults.set("server,someday", forKey: PrivacyDisplay.key)
        XCTAssertEqual(PrivacyDisplay.current(defaults).hidden, [.server])
    }

    func testOutsideNamesReadTheOwner() {
        let usage = ["default": ClaudeAccountUsageEntry(email: "alice@example.com")]
        defaults.set(try! JSONEncoder().encode(usage), forKey: "claudeDesktop.directUsage")
        XCTAssertEqual(ClaudeAccountNames.label("default", defaults: defaults), "alice@example.com")
        PrivacyDisplay.set(.account, hidden: true, in: defaults)
        XCTAssertEqual(ClaudeAccountNames.label("default", defaults: defaults), "a•••@example.com")
    }

    func testRedactMasksFreeTextByTheHiddenKinds() {
        let text = "alice@example.com 经 203.0.115.53、2001:db8:1::a1b2:c3d4 出站，本机 192.168.1.5、10.0.0.2、127.0.0.1、::1、fe80::1"
        XCTAssertEqual(PrivacyDisplay.redact(text: text, hidden: []), text)
        XCTAssertEqual(PrivacyDisplay.redact(text: text, hidden: [.account]),
                       "a•••@example.com 经 203.0.115.53、2001:db8:1::a1b2:c3d4 出站，本机 192.168.1.5、10.0.0.2、127.0.0.1、::1、fe80::1")
        // Exits masked; loopback, private and link-local stay (no exit address).
        XCTAssertEqual(PrivacyDisplay.redact(text: text, hidden: [.exitIP]),
                       "alice@example.com 经 •••.•••.115.53、•••:a1b2:c3d4 出站，本机 192.168.1.5、10.0.0.2、127.0.0.1、::1、fe80::1")
        XCTAssertEqual(PrivacyDisplay.redact(text: "100.64.0.1 172.20.1.1 172.32.1.1", hidden: [.exitIP]), "100.64.0.1 172.20.1.1 •••.•••.1.1")
        // Kinds that free text does not carry leave it alone; a time is no address.
        XCTAssertEqual(PrivacyDisplay.redact(text: "hk.example.com:443 12:30:05", hidden: [.server, .subscription, .exitIP]), "hk.example.com:443 12:30:05")
        // Drawn again, the same.
        let once = PrivacyDisplay.redact(text: text, hidden: [.account, .exitIP])
        XCTAssertEqual(PrivacyDisplay.redact(text: once, hidden: [.account, .exitIP]), once)
    }

    func testEventsAreMaskedWhenDrawnNotWhenStored() {
        var notice = NoticeCatalog.claudeQuota(title: "alice@example.com 五小时额度即将用完", reason: "出口 203.0.115.53", exhausted: false, key: "k")
        notice.title = "alice@example.com 五小时额度即将用完"
        let event = AppEvent(id: UUID(), key: "k", date: Date(), notice: notice)
        XCTAssertEqual(event.title, "alice@example.com 五小时额度即将用完", "the event keeps its words")
        let hidden = PrivacyDisplay(hidden: [.account, .exitIP])
        XCTAssertEqual(event.title(hidden), "a•••@example.com 五小时额度即将用完")
        XCTAssertEqual(event.hint(hidden), event.hint.map { PrivacyDisplay.redact(text: $0, hidden: hidden.hidden) })
        XCTAssertEqual(event.title(PrivacyDisplay()), event.title, "shown again at once when the kind is shown")
    }

    func testRenameStartsEmptyOverAHiddenEmailNoteAndKeepsIt() {
        let hidden = PrivacyDisplay(hidden: [.account])
        let draft = AccountNoteDraft(note: "alice@example.com", privacy: hidden)
        XCTAssertEqual(draft.text, "")
        XCTAssertEqual(draft.prompt, "a•••@example.com")
        XCTAssertEqual(draft.saved("  "), "alice@example.com", "an empty field keeps the old note, never the mask")
        XCTAssertEqual(draft.saved(" 工作 "), "工作")
        // A plain note prefills as before, and so does an email note while accounts show.
        let plain = AccountNoteDraft(note: "工作", privacy: hidden)
        XCTAssertEqual(plain.text, "工作")
        XCTAssertNil(plain.placeholder)
        XCTAssertEqual(plain.saved(""), "")
        let shown = AccountNoteDraft(note: "alice@example.com", privacy: PrivacyDisplay())
        XCTAssertEqual(shown.text, "alice@example.com")
        XCTAssertNil(shown.placeholder)
    }

    func testSearchMatchesTheMaskedServerOnly() {
        let node = NodeRecord(line: "HK = ss, hk1.secret-host.com, 8388, encrypt-method=aes-128-gcm, password=x", id: "HK")
        XCTAssertTrue(node.matches("secret-host"))
        let hidden = PrivacyDisplay(hidden: [.server])
        XCTAssertFalse(node.matches("secret-host", privacy: hidden), "a hidden server is not found by its name")
        XCTAssertFalse(node.matches("hk1", privacy: hidden))
        XCTAssertTrue(node.matches("8388", privacy: hidden), "what is shown still matches")
        XCTAssertTrue(node.matches("HK", privacy: hidden))
        // A subscription's host follows 订阅地址, not 节点服务器.
        let source = NodeRecord(line: "Sub = select, policy-path=https://sub.provider.net/x?token=1", id: "Sub")
        XCTAssertTrue(source.matches("provider", privacy: hidden))
        XCTAssertFalse(source.matches("provider", privacy: PrivacyDisplay(hidden: [.subscription])))
    }
}
