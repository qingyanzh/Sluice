import XCTest
@testable import SluiceApp

/// `PrivacyDisplay`: the masks are partial and stable, free text is masked by the kinds hidden,
/// and the hidden kinds persist in the injected defaults (no real preferences read).
@MainActor final class PrivacyDisplayTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        suite = "PrivacyDisplayTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testEmailKeepsItsEndsAndTheDomainsLastLabel() {
        XCTAssertEqual(PrivacyDisplay.maskEmail("alice.z@mail.example.com"), "a•••z@•••.com")
        XCTAssertEqual(PrivacyDisplay.maskEmail("a@example.org"), "a•••@•••.org")
        XCTAssertEqual(PrivacyDisplay.maskEmails(in: "工作 (bob.smith@mail.co.uk)"), "工作 (b•••h@•••.uk)")
        // A note the person wrote is no email and stays: it is what tells two masked accounts apart.
        XCTAssertEqual(PrivacyDisplay(hidden: [.account]).account("工作"), "工作")
        XCTAssertEqual(PrivacyDisplay.maskEmail("anna@gmail.com"), PrivacyDisplay.maskEmail("alba@gmail.com"), "the note is what differs")
        // Masking twice reads the same: the mask is no email.
        XCTAssertEqual(PrivacyDisplay.maskEmails(in: "a•••z@•••.com"), "a•••z@•••.com")
    }

    func testIPKeepsItsLastPiece() {
        XCTAssertEqual(PrivacyDisplay.maskIP("203.0.115.53"), "•••.•••.•••.53")
        XCTAssertEqual(PrivacyDisplay.maskIP("2001:db8:0:0:0:0:a1b2:c3d4"), "•••:c3d4")
        // Canonical, so two spellings of one address read the same.
        XCTAssertEqual(PrivacyDisplay.maskIP("2001:DB8::A1B2:00C3"), "•••:c3")
        // IPv4-mapped and NAT64 read as their IPv4.
        XCTAssertEqual(PrivacyDisplay.maskIP("::ffff:203.0.115.251"), "•••.•••.•••.251")
        XCTAssertEqual(PrivacyDisplay.maskIP("64:ff9b::cb00:73fb"), "•••.•••.•••.251")
        XCTAssertEqual(PrivacyDisplay.maskIP("not an address"), "•••")
    }

    func testAddressesStandAlone() {
        let mask = { PrivacyDisplay.maskAddresses(in: $0, PrivacyDisplay.maskIP) }
        XCTAssertEqual(mask("1.2.3.4, 2001:db8::1"), "•••.•••.•••.4, •••:1")
        XCTAssertEqual(mask("出口 1.2.3.4。"), "出口 •••.•••.•••.4。")
        XCTAssertEqual(mask("exit 1.2.3.4."), "exit •••.•••.•••.4.", "a full stop after an address")
        XCTAssertEqual(mask("1.2.3.4:443"), "•••.•••.•••.4:443", "a port after an address")
        XCTAssertEqual(mask("connect to 1.2.3.4:443: refused"), "connect to •••.•••.•••.4:443: refused", "and a colon after the port")
        XCTAssertEqual(mask("::ffff:1.2.3.4 and 64:ff9b::1.2.3.4"), "•••.•••.•••.4 and •••.•••.•••.4", "the dotted tail")
        // Not addresses: inside a longer number or word, a time, a path of names.
        XCTAssertEqual(mask("1234.5.6.7"), "1234.5.6.7")
        XCTAssertEqual(mask("v1.2.3.4a"), "v1.2.3.4a")
        XCTAssertEqual(mask("12:30:05"), "12:30:05")
        XCTAssertEqual(mask("std::io::Error"), "std::io::Error")
    }

    func testOnlyPublicAddressesAreExits() {
        for address in ["192.168.1.5", "10.0.0.2", "127.0.0.1", "100.64.0.1", "172.20.1.1", "169.254.1.1", "198.18.0.1", "198.19.255.1",
                        "192.0.2.1", "198.51.100.1", "203.0.113.9", "224.0.0.251", "255.255.255.255", "240.0.0.1", "0.0.0.0",
                        "::1", "::", "fe80::1", "fd00::1", "ff02::fb", "2001:db8::1", "::ffff:10.0.0.1", "64:ff9b::a00:1"] {
            XCTAssertFalse(PrivacyDisplay.isPublic(address), address)
        }
        for address in ["172.32.1.1", "203.0.115.53", "2400:cb00::1", "::ffff:203.0.115.251"] {
            XCTAssertTrue(PrivacyDisplay.isPublic(address), address)
        }
    }

    func testURLKeepsTheSchemeAndTopLevelDomainOnly() {
        XCTAssertEqual(PrivacyDisplay.maskURL("https://sub.example.com/api/v1?token=abc"), "https://•••.com")
        XCTAssertEqual(PrivacyDisplay.maskURL("file:///Users/x/sub.yaml"), "file://•••")
        XCTAssertEqual(PrivacyDisplay.maskURL("no url"), "•••")
    }

    func testHostAndServerKeepTheLastLabelAndPort() {
        XCTAssertEqual(PrivacyDisplay.maskHost("hk1.example.com"), "•••.com")
        XCTAssertEqual(PrivacyDisplay.maskHost("203.0.115.251"), "•••.•••.•••.251")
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
        XCTAssertEqual(hidden.account("alice@example.com"), "a•••e@•••.com")
        XCTAssertEqual(hidden.exitIP("203.0.115.53"), "•••.•••.•••.53")
        XCTAssertEqual(hidden.subscription("https://a.b.net/x"), "https://•••.net")
        XCTAssertEqual(hidden.subscriptionHost("a.b.net"), "•••.net")
        XCTAssertEqual(hidden.subscriptionHost("本地文件"), "本地文件")
        // An address as host keeps nothing (VM round 17 read “订阅 · •••.1”).
        XCTAssertEqual(hidden.subscriptionHost("10.0.0.1"), "•••")
        XCTAssertEqual(hidden.subscription("http://203.0.115.1:8080/sub?token=1"), "http://•••")
        XCTAssertEqual(hidden.server("hk.example.com:443"), "•••.com:443")
        // An allowed exit: a single address is an exit IP, a range is a setting.
        XCTAssertEqual(hidden.exitRange("203.0.115.53/32"), "•••.•••.•••.53/32")
        XCTAssertEqual(hidden.exitRange("2400:cb00::1/128"), "•••:1/128")
        XCTAssertEqual(hidden.exitRange("203.0.115.0/24"), "203.0.115.0/24")
        XCTAssertEqual(shown.exitRange("203.0.115.53/32"), "203.0.115.53/32")
        // A subscription named after its host reads as the host does; another name stays.
        XCTAssertEqual(hidden.subscriptionName("sub.provider.net", url: "https://sub.provider.net/x"), "•••.net")
        XCTAssertEqual(hidden.subscriptionName("工作", url: "https://sub.provider.net/x"), "工作")
        XCTAssertEqual(shown.subscriptionName("sub.provider.net", url: "https://sub.provider.net/x"), "sub.provider.net")
        // Stable: the same input reads the same each time.
        XCTAssertEqual(hidden.server("hk.example.com:443"), hidden.server("hk.example.com:443"))
    }

    func testRedactMasksFreeTextByTheHiddenKinds() {
        let text = "alice@example.com 经 203.0.115.53、2001:db8:1::a1b2:c3d4 出站，本机 192.168.1.5、10.0.0.2、127.0.0.1、::1、fe80::1"
        XCTAssertEqual(PrivacyDisplay.redact(text: text, hidden: [], servers: KnownServers.Known()), text)
        XCTAssertEqual(PrivacyDisplay.redact(text: text, hidden: [.account], servers: KnownServers.Known()),
                       "a•••e@•••.com 经 203.0.115.53、2001:db8:1::a1b2:c3d4 出站，本机 192.168.1.5、10.0.0.2、127.0.0.1、::1、fe80::1")
        // Exits masked; loopback, private, link-local and documentation addresses stay.
        XCTAssertEqual(PrivacyDisplay.redact(text: "经 203.0.115.53、2400:cb00::a1b2 出站，本机 192.168.1.5、127.0.0.1、::1、fe80::1、2001:db8::1", hidden: [.exitIP], servers: KnownServers.Known()),
                       "经 •••.•••.•••.53、•••:a1b2 出站，本机 192.168.1.5、127.0.0.1、::1、fe80::1、2001:db8::1")
        // Drawn again, the same.
        let once = PrivacyDisplay.redact(text: text, hidden: [.account, .exitIP], servers: KnownServers.Known())
        XCTAssertEqual(PrivacyDisplay.redact(text: once, hidden: [.account, .exitIP], servers: KnownServers.Known()), once)
    }

    /// The core names a node's server in its raw errors (`src/util.rs`: “connect to {host}:{port}”,
    /// “resolve {host}”): hidden, every endpoint and every known server is masked.
    func testRedactMasksServersInRawErrors() {
        let known = KnownServers.of(["hk1.example.com:443", "203.0.115.251:8388"])
        let hidden: Set<PrivacyDisplay.Kind> = [.server]
        XCTAssertEqual(PrivacyDisplay.redact(text: "connect to hk1.example.com:443: connection refused", hidden: hidden, servers: known),
                       "connect to •••.com:443: connection refused")
        XCTAssertEqual(PrivacyDisplay.redact(text: "resolve hk1.example.com: no addresses", hidden: hidden, servers: known),
                       "resolve •••.com: no addresses")
        XCTAssertEqual(PrivacyDisplay.redact(text: "connect to 203.0.115.251:8388 and [2400:cb00::1]:443", hidden: hidden, servers: known),
                       "connect to •••.•••.•••.251:8388 and [•••:1]:443")
        XCTAssertEqual(PrivacyDisplay.redact(text: "server 203.0.115.251 down", hidden: hidden, servers: known), "server •••.•••.•••.251 down")
        // Any host:port, known or not; loopback and private endpoints stay.
        XCTAssertEqual(PrivacyDisplay.redact(text: "connect to other.node.net:8443", hidden: hidden, servers: known), "connect to •••.net:8443")
        XCTAssertEqual(PrivacyDisplay.redact(text: "listen 127.0.0.1:6252, 192.168.1.2:53, localhost:6170", hidden: hidden, servers: known),
                       "listen 127.0.0.1:6252, 192.168.1.2:53, localhost:6170")
        // A known host inside a longer name is not that host; a time is no endpoint.
        XCTAssertEqual(PrivacyDisplay.redact(text: "xhk1.example.com 12:30:05", hidden: hidden, servers: known), "xhk1.example.com 12:30:05")
        // Shown: nothing changes.
        XCTAssertEqual(PrivacyDisplay.redact(text: "connect to hk1.example.com:443", hidden: [], servers: known), "connect to hk1.example.com:443")
    }

    func testKnownServersAreTheCatalogsHosts() {
        let known = KnownServers.of(["hk1.example.com:443", "[2400:cb00::1]:8388", "127.0.0.1:1080", "192.168.1.2:1080", "203.0.115.251:8388", "localhost:1"])
        // Every server counts, wherever it lives; a loopback host only by its endpoint.
        XCTAssertEqual(Set(known.hosts), ["hk1.example.com", "2400:cb00::1", "192.168.1.2", "203.0.115.251"])
        XCTAssertEqual(known.endpoints, ["hk1.example.com:443", "[2400:cb00::1]:8388", "127.0.0.1:1080", "192.168.1.2:1080", "203.0.115.251:8388"])
    }

    /// VM round 17: SOCKS nodes on `127.0.0.1:1088` and `203.0.113.20:1080` stayed in the logs
    /// (and the log search found them) while the nodes table masked them.
    func testLogsMaskNodeServersWhereverTheyLive() {
        let known = KnownServers.of(["127.0.0.1:1088", "203.0.113.20:1080"])
        let hidden: Set<PrivacyDisplay.Kind> = [.server]
        XCTAssertEqual(PrivacyDisplay.redact(text: "connect to upstream proxy: connect to 203.0.113.20:1080: connection refused", hidden: hidden, servers: known),
                       "connect to upstream proxy: connect to •••.•••.•••.20:1080: connection refused")
        XCTAssertEqual(PrivacyDisplay.redact(text: "node 台湾 01 127.0.0.1:1088 failed; server 203.0.113.20", hidden: hidden, servers: known),
                       "node 台湾 01 •••.•••.•••.1:1088 failed; server •••.•••.•••.20")
        // The core's own loopback listener is no node server and stays.
        XCTAssertEqual(PrivacyDisplay.redact(text: "api 127.0.0.1:6170 ready", hidden: hidden, servers: known), "api 127.0.0.1:6170 ready")
        // The log page shows and searches the masked lines.
        KnownServers.set(["127.0.0.1:1088", "203.0.113.20:1080"])
        defer { KnownServers.set([]) }
        let logs = [LogLine(id: 1, time: "10:00:00", level: "WARN", message: "connect to upstream proxy: connect to 203.0.113.20:1080"),
                    LogLine(id: 2, time: "10:00:01", level: "WARN", message: "connect to 127.0.0.1:1088: refused"),
                    LogLine(id: 3, time: "10:00:02", level: "INFO", message: "api 127.0.0.1:6170 ready")]
        let privacy = PrivacyDisplay(hidden: [.server])
        XCTAssertTrue(LogsView.shown(logs, privacy: privacy, filter: "203.0.113").isEmpty, "a search never finds a hidden server")
        XCTAssertTrue(LogsView.shown(logs, privacy: privacy, filter: "1088").map(\.id) == [2], "the port is shown and found")
        XCTAssertFalse(LogsView.shown(logs, privacy: privacy, filter: "").contains { $0.message.contains("203.0.113.20") || $0.message.contains("127.0.0.1:1088") },
                       LogsView.shown(logs, privacy: privacy, filter: "").map(\.message).joined(separator: " | "))
        XCTAssertEqual(LogsView.shown(logs, privacy: PrivacyDisplay(), filter: "203.0.113").map(\.id), [1])
    }

    func testEventsAreMaskedWhenDrawnNotWhenStored() {
        var notice = NoticeCatalog.claudeQuota(title: "t", reason: "出口 203.0.115.53，经 hk1.example.com:443", exhausted: false, key: "k")
        notice.title = "alice@example.com 五小时额度即将用完"
        let event = AppEvent(id: UUID(), key: "k", date: Date(), notice: notice)
        XCTAssertEqual(event.title, "alice@example.com 五小时额度即将用完", "the event keeps its words")
        XCTAssertEqual(event.hint, "出口 203.0.115.53，经 hk1.example.com:443")
        let hidden = PrivacyDisplay(hidden: [.account, .exitIP, .server])
        XCTAssertEqual(event.title(hidden), "a•••e@•••.com 五小时额度即将用完")
        XCTAssertEqual(event.hint(hidden), "出口 •••.•••.•••.53，经 •••.com:443")
        XCTAssertEqual(event.title(PrivacyDisplay()), event.title, "shown again at once when the kind is shown")
        XCTAssertEqual(event.hint(PrivacyDisplay()), event.hint)
    }

    func testRenameStartsEmptyOverAHiddenEmailNoteAndKeepsIt() {
        let hidden = PrivacyDisplay(hidden: [.account]), shown = PrivacyDisplay()
        let draft = AccountNoteDraft(note: "alice@example.com", privacy: hidden)
        XCTAssertEqual(draft.text, "")
        XCTAssertEqual(draft.prompt(hidden), "a•••e@•••.com")
        XCTAssertEqual(draft.saved("  ", privacy: hidden), "alice@example.com", "an empty field keeps the note, never the mask")
        XCTAssertEqual(draft.saved("  ", privacy: shown), "alice@example.com", "still kept when emails are shown again before saving")
        XCTAssertEqual(draft.saved(" 工作 ", privacy: hidden), "工作")
        // A plain note prefills as before.
        let plain = AccountNoteDraft(note: "工作", privacy: hidden)
        XCTAssertEqual(plain.text, "工作")
        XCTAssertFalse(plain.keepsOnEmpty)
        XCTAssertEqual(plain.prompt(hidden), "例如 工作")
        XCTAssertEqual(plain.saved("", privacy: hidden), "")
        // An email note opened while shown prefills; hidden before saving, an empty field keeps it.
        let opened = AccountNoteDraft(note: "alice@example.com", privacy: shown)
        XCTAssertEqual(opened.text, "alice@example.com")
        XCTAssertEqual(opened.saved("", privacy: hidden), "alice@example.com", "the choice is read when saving")
        XCTAssertEqual(opened.saved("", privacy: shown), "")
    }

    func testSearchMatchesTheMaskedServerOnly() {
        let node = NodeRecord(line: "HK = ss, hk1.secret-host.com, 8388, encrypt-method=aes-128-gcm, password=x", id: "HK")
        XCTAssertTrue(node.matches("secret-host", privacy: PrivacyDisplay()))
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

    func testUnnamedSubscriptionsAreNumberedNotNamedAfterTheirHost() {
        XCTAssertEqual(Core.unnamedSubscription(taken: []), "订阅 1")
        XCTAssertEqual(Core.unnamedSubscription(taken: ["订阅 1", "订阅 2"]), "订阅 3")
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
        XCTAssertEqual(ClaudeAccountNames.label("default", defaults: defaults), "a•••e@•••.com")
        XCTAssertEqual(ClaudeAccountNames.unmasked("default", defaults: defaults), "alice@example.com", "an event keeps the name")
    }

    /// VM round 18: with 订阅地址 hidden, the core's lines kept the subscriptions' addresses
    /// (“1 nodes from http://127.0.0.1:8096/mid.txt”, “download http://127.0.0.1:1/[REDACTED]”),
    /// and searching “127.0.0.1” found them.
    func testLogsMaskSubscriptionAddresses() {
        KnownServers.setSubscriptions(["http://127.0.0.1:8096/mid.txt", "http://127.0.0.1:1/sub?token=x", "https://sub.provider.net/api?t=1", "sluice:template/smart"])
        defer { KnownServers.setSubscriptions([]) }
        let hidden: Set<PrivacyDisplay.Kind> = [.subscription]
        XCTAssertEqual(PrivacyDisplay.redact(text: "group Mid30: 1 nodes from http://127.0.0.1:8096/mid.txt", hidden: hidden),
                       "group Mid30: 1 nodes from http://•••")
        XCTAssertEqual(PrivacyDisplay.redact(text: "download http://127.0.0.1:1/[REDACTED]: connect to 127.0.0.1:1: refused", hidden: hidden),
                       "download http://•••: connect to •••: refused")
        XCTAssertEqual(PrivacyDisplay.redact(text: "fetch https://sub.provider.net/other/path failed, sub.provider.net:443 down.", hidden: hidden),
                       "fetch https://•••.net failed, •••.net down.")
        // Another port on the same host is no subscription (the core's own API); shown, nothing changes.
        XCTAssertEqual(PrivacyDisplay.redact(text: "api http://127.0.0.1:6170/v1 and 127.0.0.1:6170", hidden: hidden), "api http://127.0.0.1:6170/v1 and 127.0.0.1:6170")
        XCTAssertEqual(PrivacyDisplay.redact(text: "from http://127.0.0.1:8096/mid.txt", hidden: []), "from http://127.0.0.1:8096/mid.txt")
        // The log page shows and searches the masked lines.
        let logs = [LogLine(id: 1, time: "10:00:00", level: "INFO", message: "group Mid30: 1 nodes from http://127.0.0.1:8096/mid.txt"),
                    LogLine(id: 2, time: "10:00:01", level: "WARN", message: "download http://127.0.0.1:1/[REDACTED]: refused"),
                    LogLine(id: 3, time: "10:00:02", level: "INFO", message: "api 127.0.0.1:6170 ready")]
        let privacy = PrivacyDisplay(hidden: [.subscription])
        XCTAssertEqual(LogsView.shown(logs, privacy: privacy, filter: "127.0.0.1").map(\.id), [3], "a search never finds a hidden address")
        XCTAssertEqual(LogsView.shown(logs, privacy: privacy, filter: "8096").map(\.id), [])
        XCTAssertEqual(LogsView.shown(logs, privacy: PrivacyDisplay(), filter: "127.0.0.1").map(\.id), [1, 2, 3])
    }
}
