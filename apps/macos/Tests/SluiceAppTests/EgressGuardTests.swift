import XCTest
@testable import SluiceApp

final class EgressGuardTests: XCTestCase {
    func testIPv6ProtectionScopesTheSystemTunnelEvenWithoutNamedGuards() {
        for strict in [false, true] {
            for kill in [false, true] {
                for guards in [false, true] {
                    XCTAssertTrue(KillSwitchPolicy.networkExtensionIncludesAll(blockIPv6Bypass: true, strict: strict, killSwitch: kill, hasGuards: guards))
                    XCTAssertEqual(KillSwitchPolicy.networkExtensionIncludesAll(blockIPv6Bypass: false, strict: strict, killSwitch: kill, hasGuards: guards), strict && kill && guards)
                }
            }
        }
    }

    func testUpdateQuitAndTheDefaultQuitKeepProtectionUntilExplicitRelease() {
        XCTAssertTrue(KillSwitchPolicy.keepOnQuit(installingUpdate: true, userChoice: nil))
        XCTAssertTrue(KillSwitchPolicy.keepOnQuit(installingUpdate: true, userChoice: false))
        XCTAssertTrue(KillSwitchPolicy.keepOnQuit(installingUpdate: false, userChoice: nil))
        XCTAssertTrue(KillSwitchPolicy.keepOnQuit(installingUpdate: false, userChoice: true))
        XCTAssertFalse(KillSwitchPolicy.keepOnQuit(installingUpdate: false, userChoice: false))
    }
    private let config = """
    [General]
    http-listen = 127.0.0.1:6152

    [Proxy Group]
    IPEqual = select, A, B

    [Egress Guard]
    strict = true
    chatgpt = apps="com.openai.chat,com.openai.codex", domains="chatgpt.com,openai.com", policy=IPEqual, expect-ip="203.0.113.7/32", probe=https://chatgpt.com/cdn-cgi/trace

    [Rule]
    FINAL,DIRECT
    """

    func testReadsTheSectionAndWritesItBackWithoutTouchingOthers() {
        var settings = EgressGuardSettings(config)
        XCTAssertTrue(settings.strict)
        XCTAssertEqual(settings.entries.count, 1)
        let entry = settings.entries[0]
        XCTAssertEqual(entry.apps, ["com.openai.chat", "com.openai.codex"])
        XCTAssertEqual(entry.domains, ["chatgpt.com", "openai.com"])
        XCTAssertEqual(entry.policy, "IPEqual")
        XCTAssertEqual(entry.expect, ["203.0.113.7/32"])
        XCTAssertEqual(entry.probe, "https://chatgpt.com/cdn-cgi/trace")
        XCTAssertFalse(entry.udp)
        XCTAssertEqual(entry.title, "ChatGPT", "a preset's own name")

        settings.entries[0].expect.append("198.51.100.0/28")
        settings.entries.append(EgressGuardPreset.all[1].entry(policy: "US Static", expect: ["192.0.2.9"]))
        settings.strict = false
        let text = settings.applied(to: config)
        XCTAssertTrue(text.contains("[Rule]\nFINAL,DIRECT"), "other sections stay")
        XCTAssertTrue(text.contains("IPEqual = select, A, B"))
        XCTAssertEqual(text.components(separatedBy: "[Egress Guard]").count, 2, "one section")
        let again = EgressGuardSettings(text)
        XCTAssertFalse(again.strict)
        XCTAssertEqual(again.entries.map(\.name), ["chatgpt", "claude"])
        XCTAssertEqual(again.entries[0].expect, ["203.0.113.7/32", "198.51.100.0/28"])
        XCTAssertEqual(again.entries[1].policy, "US Static", "a policy with a space survives quoting")
        XCTAssertTrue(text.contains(#"policy="US Static""#))

        var none = again
        none.entries = []
        let cleared = none.applied(to: text)
        XCTAssertFalse(cleared.contains("[Egress Guard]"), "nothing guarded: no section")
        XCTAssertTrue(cleared.contains("[Rule]\nFINAL,DIRECT"))
    }

    func testAddsTheSectionToAProfileWithoutOne() {
        var settings = EgressGuardSettings("[Rule]\nFINAL,DIRECT\n")
        XCTAssertTrue(settings.entries.isEmpty)
        XCTAssertTrue(settings.strict, "strict is the default")
        settings.entries = [EgressGuardPreset.all[0].entry(policy: "AI", expect: ["203.0.113.7/32"])]
        let text = settings.applied(to: "[Rule]\nFINAL,DIRECT\n")
        XCTAssertTrue(text.hasPrefix("[Rule]\nFINAL,DIRECT\n"))
        XCTAssertTrue(text.contains("[Egress Guard]\nstrict = true\nkill-switch = true\nblock-encrypted-dns = true\nlocal-dns = true\nblock-ipv6-bypass = true\nblock-webrtc-leak = true\nchatgpt = apps="))
        XCTAssertEqual(EgressGuardSettings(text).entries.first?.domains.first, "chatgpt.com")
    }

    func testIPv6AndWebRTCSwitchesRoundTripAndDefaultOn() {
        let fresh = EgressGuardSettings("[Rule]\nFINAL,DIRECT\n")
        XCTAssertTrue(fresh.blockIPv6Bypass && fresh.blockWebRTCLeak, "both protections are on unless turned off")
        var settings = fresh
        settings.entries = [EgressGuardPreset.all[0].entry(policy: "AI", expect: ["203.0.113.7/32"])]
        settings.blockIPv6Bypass = false
        settings.blockWebRTCLeak = false
        let read = EgressGuardSettings(settings.applied(to: "[Rule]\nFINAL,DIRECT\n"))
        XCTAssertFalse(read.blockIPv6Bypass)
        XCTAssertFalse(read.blockWebRTCLeak)
        XCTAssertTrue(read.strict, "the other switches keep their values")
    }

    func testTheExitFamilyRoundTripsAndIsLeftOutWhenNoAllowedExitIsInIt() {
        let text = "[Egress Guard]\nchatgpt = domains=\"chatgpt.com\", expect-ip=\"203.0.113.7/32\", exit-family=ipv4\n"
        var settings = EgressGuardSettings(text)
        XCTAssertEqual(settings.entries[0].exitFamily, "ipv4")
        XCTAssertEqual(settings.entries[0].allowedFamily, "ipv4")
        XCTAssertTrue(settings.entries[0].line.hasSuffix("exit-family=ipv4"))
        settings.entries[0].expect = ["2001:db8::9/128"]
        XCTAssertFalse(settings.entries[0].line.contains("exit-family"), "the core refuses a family no allowed exit is in")
        settings.entries[0].exitFamily = "any"
        XCTAssertEqual(EgressGuardSettings(settings.applied(to: text)).entries[0].exitFamily, "any", "the node's choice, picked as such, is kept")
        settings.entries[0].exitFamily = nil
        XCTAssertNil(EgressGuardSettings(settings.applied(to: text)).entries[0].exitFamily)
    }

    func testADualStackNodeSaysWhichFamilyItUsedAndOffersBothWaysOut() throws {
        let json = #"{"strict":true,"recheck":60,"real":[],"guards":[{"name":"chatgpt","mode":"route","exit_family":"any","policy":"","expect":["203.0.115.102/32"],"blocked":3,"nodes":[{"node":"US-01","state":"mismatch","allowed":false,"dual_stack":true,"ips":["2400:cb00:30::892"],"checked_ms":1,"error":null}]}]}"#
        let status = try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
        let node = try XCTUnwrap(status.guards.first?.nodes.first)
        XCTAssertEqual(status.guards.first?.exitFamily, "any")
        let dual = try XCTUnwrap(node.dualStackExit)
        XCTAssertEqual(node.stateText, "以 IPv6 出站")
        XCTAssertEqual(dual.wanted, "ipv4")
        XCTAssertEqual(dual.forceLabel, "改为仅 IPv4")
        XCTAssertEqual(dual.allowLabel, "加入允许的出口")
        XCTAssertEqual(dual.other, "2400:cb00:30::892/128")
        XCTAssertNil(DualStackExit(ips: ["203.0.115.102", "2400:cb00:30::892"]).allowLabel, "switching: only forcing a family settles it")
        XCTAssertEqual(ConnectionNote.guardText("US-01 leaves over both IPv4 and IPv6 (2400:cb00:30::892); allowed: 203.0.115.102/32"),
                       "出口守护拦截：US-01 为双栈节点，以 2400:cb00:30::892 出站，不在允许的出口 203.0.115.102/32 内")
    }

    @MainActor func testGuardBadgesShowRunningChecksReadErrorsAndMissingCandidates() throws {
        let json = #"{"strict":true,"recheck":60,"real":[],"guards":[{"name":"chatgpt","policy":"AI","expect":["203.0.113.7/32"],"blocked":0,"nodes":[{"node":"Node","state":null,"allowed":false,"dual_stack":false,"checking":true,"ips":[],"checked_ms":null,"error":null}]}]}"#
        let status = try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
        let entry = try XCTUnwrap(status.guards.first)
        XCTAssertTrue(entry.nodes[0].checking)
        XCTAssertEqual(EgressGuardPresentation.badge(entry, running: true).0, "检测中")
        XCTAssertEqual(EgressGuardPresentation.badge(entry, running: true, error: "无法读取").0, "状态读取失败")
        XCTAssertEqual(EgressGuardPresentation.badge(entry, running: false).0, "未运行")
        let empty = try JSONDecoder().decode(GuardStatus.Guard.self, from: Data(#"{"name":"empty","policy":"","expect":[],"blocked":0,"nodes":[]}"#.utf8))
        XCTAssertEqual(EgressGuardPresentation.badge(empty, running: true).0, "暂无可检测节点")
    }

    @MainActor func testRefusalWhileTheFirstCheckRanIsNotShownAsBlocking() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ms = Int64(now.timeIntervalSince1970 * 1000) - 5_000
        func status(reason: String) throws -> GuardStatus.Guard {
            let json = #"{"name":"chatgpt","policy":"","expect":["203.0.113.7/32"],"blocked":1,"nodes":[{"node":"Node","state":"verified","allowed":true,"dual_stack":false,"checking":false,"ips":["203.0.113.7"],"checked_ms":1,"error":null}],"recent":[{"time_ms":\#(ms),"target":"chatgpt.com:443","node":"Node","ips":[],"reason":"\#(reason)"}]}"#
            return try JSONDecoder().decode(GuardStatus.Guard.self, from: Data(json.utf8))
        }
        XCTAssertEqual(EgressGuardPresentation.badge(try status(reason: "the exit of Node is not checked yet"), running: true, now: now).0, "已核实",
                       "waiting for the first check after a launch is not a block once the exit is verified")
        // The word is the check's state, never an event (VM round 13): refusals are the count.
        XCTAssertEqual(EgressGuardPresentation.badge(try status(reason: "exit 198.51.100.4 of Node is outside 203.0.113.7/32"), running: true, now: now).0, "已核实")
    }

    @MainActor func testDisablingProtectionConfirmsSystemRulesAreGoneAndReportsFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("guard.conf")
        try config.write(to: path, atomically: true, encoding: .utf8)
        let suite = "GuardRelease.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(path.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let state = EgressGuardState.shared
        let wasOn = state.killSwitchOn, previousError = state.killSwitchError
        defer {
            state.killSwitchOn = wasOn; state.killSwitchError = previousError
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        var disabled = false
        state.killSwitchOn = false
        await core.releaseKillSwitch(disable: { _ in disabled = true }, readStatus: { false })
        XCTAssertTrue(disabled,"explicit release must clear persisted intent even if no enforcement was confirmed")
        disabled = false
        state.killSwitchOn = true
        await core.releaseKillSwitch(disable: { _ in disabled = true }, readStatus: { true })
        XCTAssertTrue(disabled)
        XCTAssertTrue(state.killSwitchOn, "a successful RPC alone does not confirm that the rules were removed")
        XCTAssertNotNil(state.killSwitchError)
        var settings = core.guardSettings
        settings.killSwitch = false
        XCTAssertTrue(EgressGuardPresentation.overall(settings, core: core, state: state).subline.contains("断网保护已开启"),
                      "the page reports the system rule that remains active even after the preference was saved off")
        await core.releaseKillSwitch(disable: { _ in }, readStatus: { false })
        XCTAssertFalse(state.killSwitchOn)
        XCTAssertNil(state.killSwitchError)
        // Said once, when it went off; releasing what was never on says nothing.
        let offs = { core.events.items.filter { $0.notice.code == .killSwitchOff }.reduce(0) { $0 + $1.count } }
        let before = offs()
        await core.releaseKillSwitch(disable: { _ in }, readStatus: { false })
        XCTAssertEqual(offs(), before)
    }

    /// 2026-11-24: enhanced mode failed to start (the root core could not read the MITM CA),
    /// the switch rolled the profile back, and the kill switch was lifted with it: guarded
    /// apps went out directly with the Mac's own address. A failure never lifts it.
    func testAFailedEnhancedStartHoldsTrafficBackInsteadOfLiftingTheKillSwitch() {
        XCTAssertEqual(KillSwitchPolicy.afterSwitch(to: .enhanced, succeeded: false, armed: true, wanted: false, carrying: false), .engageFailClosed,
                       "the rolled-back profile no longer asks for enhanced mode; armed is what counts")
        XCTAssertEqual(KillSwitchPolicy.afterSwitch(to: .enhanced, succeeded: false, armed: true, wanted: true, carrying: false), .engageFailClosed)
        for target in [TakeoverMode.system, .off] {
            XCTAssertEqual(KillSwitchPolicy.afterSwitch(to: target, succeeded: false, armed: true, wanted: false, carrying: false), .keep,
                           "a failed switch away from enhanced mode keeps whatever protection is on")
        }
        XCTAssertEqual(KillSwitchPolicy.afterSwitch(to: .enhanced, succeeded: false, armed: false, wanted: false, carrying: false), .release,
                       "nothing armed: nothing to hold")
    }

    func testOnlyTheUsersChoiceLiftsTheKillSwitch() {
        XCTAssertEqual(KillSwitchPolicy.afterSwitch(to: .enhanced, succeeded: true, armed: true, wanted: true, carrying: true), .engage)
        XCTAssertEqual(KillSwitchPolicy.afterSwitch(to: .system, succeeded: true, armed: true, wanted: false, carrying: false), .release,
                       "switching to the system proxy on purpose leaves strict protection")
        XCTAssertEqual(KillSwitchPolicy.afterSwitch(to: .off, succeeded: true, armed: true, wanted: false, carrying: false), .release)
        XCTAssertEqual(KillSwitchPolicy.afterSettingsChange(armed: true, wanted: true, carrying: false), .keep,
                       "a core that exited or never started is not a reason to let traffic out")
        XCTAssertEqual(KillSwitchPolicy.afterSettingsChange(armed: true, wanted: false, carrying: false), .keep)
        XCTAssertEqual(KillSwitchPolicy.afterSettingsChange(armed: true, wanted: true, carrying: true), .engage)
        XCTAssertEqual(KillSwitchPolicy.afterSettingsChange(armed: false, wanted: false, carrying: true), .release,
                       "turning strict mode or the kill switch off on the guard page lifts it")
    }

    func testValidatesAddressesAndRanges() {
        for good in ["203.0.113.7", "203.0.113.0/24", "2001:db8::1", "2001:db8::/48"] {
            XCTAssertTrue(EgressGuardSettings.isAddressOrRange(good), good)
        }
        for bad in ["0.0.0.0/0", "::/0", "203.0.113.0/33", "example.com", "203.0.113", "1.2.3.4/abc", ""] {
            XCTAssertFalse(EgressGuardSettings.isAddressOrRange(bad), bad)
        }
    }

    func testCoreGuardNotesReadAsChinese() {
        XCTAssertEqual(ConnectionNote.guardText("exit 203.0.113.7 verified"), "出口守护：出口 203.0.113.7 已核实")
        XCTAssertEqual(ConnectionNote.guardText("exit 198.51.100.4 of HK 01 is outside 203.0.113.0/28"),
                       "出口守护拦截：HK 01 的出口 198.51.100.4 不在允许范围 203.0.113.0/28 内")
        XCTAssertEqual(ConnectionNote.guardText("JP rotates its exit (203.0.113.1, 203.0.113.2)"), "出口守护拦截：JP 的出口不固定（203.0.113.1, 203.0.113.2）")
        XCTAssertEqual(ConnectionNote.guardText("JP exits from this machine's own address"), "出口守护拦截：JP 的出口为本机公网 IP")
        XCTAssertEqual(ConnectionNote.guardText("could not check the exit of JP: probe timed out"), "出口守护拦截：无法检测 JP 的出口：连接超时")
        XCTAssertEqual(ConnectionNote.guardText("could not check the exit of JP: received corrupt message of type InvalidContentType"), "出口守护拦截：无法检测 JP 的出口：TLS 握手失败")
        XCTAssertEqual(ConnectionNote.guardText("guarded UDP is blocked; the app falls back to TCP"), "出口守护已拦截 UDP，应用将改用 TCP")
        let verified = ConnectionNote(kind: "guard", node: "Good", ms: nil, detail: "exit 203.0.113.7 verified")
        let blocked = ConnectionNote(kind: "guard", node: nil, ms: nil, detail: "the exit of Good is not checked yet")
        XCTAssertEqual(verified.tone, "ok")
        XCTAssertEqual(blocked.tone, "fail")
    }

    func testDecodesTheCoreStatus() throws {
        let json = """
        {"strict":true,"recheck":60,"real":["192.0.2.50"],"guards":[{"name":"chatgpt","apps":[],"domains":["chatgpt.com"],"policy":"AI",
         "expect":["203.0.113.0/28"],"probe":"https://api.ipify.org/?format=json","udp":false,"blocked":3,
         "nodes":[{"node":"Good","state":"verified","allowed":true,"ips":["203.0.113.7"],"checked_ms":1763000000000,"error":null},
                  {"node":"Bad","state":"mismatch","allowed":false,"ips":["198.51.100.4"],"checked_ms":1763000000000,"error":null},
                  {"node":"New","state":null,"allowed":false,"ips":[],"checked_ms":null,"error":null}]}]}
        """
        let status = try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
        let g = try XCTUnwrap(status.status(of: "chatgpt"))
        XCTAssertEqual(g.blocked, 3)
        XCTAssertEqual(g.nodes.map(\.stateText), ["已核实", "出口不符", "检测中"])
        XCTAssertEqual(g.nodes.map(\.isProblem), [false, true, false])
        XCTAssertEqual(status.real, ["192.0.2.50"])
    }

    func testThePaletteOffersACheckOnlyWhenSomethingIsGuarded() {
        var snapshot = CommandPaletteModel.Snapshot(running: true)
        XCTAssertFalse(CommandPaletteModel.commands(snapshot).contains { $0.action == .checkGuard })
        snapshot.hasGuards = true
        XCTAssertTrue(CommandPaletteModel.commands(snapshot).contains { $0.action == .checkGuard })
        snapshot.running = false
        XCTAssertFalse(CommandPaletteModel.commands(snapshot).contains { $0.action == .checkGuard })
    }

    func testTheMailPresetGuardsWebContentOnlyAndRoundTripsItsPorts() throws {
        let mail = try XCTUnwrap(EgressGuardPreset.all.first { $0.id == "mail" })
        XCTAssertTrue(mail.apps.contains("com.apple.webkit.networking"), "Safari and Mail load remote content there")
        let entry = mail.entry(policy: "AI", expect: ["203.0.113.7/32"])
        XCTAssertTrue(entry.line.contains(#"ports="80,443""#))
        var settings = EgressGuardSettings("")
        settings.entries = [entry]
        let parsed = EgressGuardSettings(settings.applied(to: "[Rule]\nFINAL,DIRECT\n")).entries[0]
        XCTAssertEqual(parsed.ports, [80, 443])
        XCTAssertEqual(parsed.apps, mail.apps)
        var domainsOnly = entry; domainsOnly.apps = []; domainsOnly.domains = ["x.com"]
        XCTAssertFalse(domainsOnly.line.contains("ports="), "ports only ever limit apps")
    }

    func testEntryNamesComeFromBundleIdentifiers() {
        XCTAssertEqual(GuardableApp.entryName(for: "com.google.chrome", existing: []), "chrome")
        XCTAssertEqual(GuardableApp.entryName(for: "com.google.chrome", existing: ["chrome"]), "chrome-2")
        XCTAssertEqual(GuardableApp.entryName(for: "ru.keepcoder.telegram", existing: []), "telegram")
        XCTAssertEqual(GuardableApp.entryName(for: "com.todesktop.230313mzl4w4u92", existing: []), "230313mzl4w4u92")
    }

    func testRequestMenusOfferHandingTheHostOrTheAppToEachGuard() throws {
        let json = #"{"id":1,"time_ms":1763000000000,"network":"https","target":"u1.ct.mailer.example:443","policy":"Proxy","rule":"FINAL","outbound":"HK","process":"Mail","process_path":"/System/Applications/Mail.app/Contents/MacOS/Mail","src":"127.0.0.1:5","up":1,"down":2}"#
        let facts = RequestFacts(try JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
        let entries = RequestMenu.entries(for: facts, policies: [], canEditRules: true, canClose: false,
                                          guards: [RequestGuardTarget(name: "chatgpt", title: "ChatGPT")])
        guard let submenu = entries.first(where: { if case .submenu("加入出口守护", _) = $0 { return true }; return false }),
              case .submenu(_, let guards) = submenu, case .submenu("ChatGPT", let items) = guards.first else { return XCTFail("no guard submenu") }
        XCTAssertEqual(items.first, .action("此主机 u1.ct.mailer.example", enabled: true, .guardHost("u1.ct.mailer.example", guard: "chatgpt")))
        XCTAssertTrue(items.contains { if case .action(_, _, .guardApp(let path, "chatgpt")) = $0 { return path.contains("Mail.app") }; return false })
        XCTAssertFalse(RequestMenu.entries(for: facts, policies: [], canEditRules: true, canClose: false).contains {
            if case .submenu("加入出口守护", _) = $0 { return true }; return false
        }, "nothing to hand to without guards")
    }

    func testWatchModeIsTheDefaultAndRouteModeAndSwitchesRoundTrip() {
        var settings = EgressGuardSettings("")
        XCTAssertTrue(settings.localDNS && settings.blockEncryptedDNS && settings.killSwitch, "all on by default")
        var watch = EgressGuardPreset.all[0].entry(policy: "", expect: ["203.0.113.7/32"])
        XCTAssertFalse(watch.route)
        XCTAssertFalse(watch.line.contains("policy="), "watch mode needs no policy")
        XCTAssertFalse(watch.line.contains("mode="))
        watch.policy = "AI"
        var route = EgressGuardPreset.all[1].entry(policy: "US", expect: ["198.51.100.1"])
        route.route = true; route.nodes = ["US", "JP 01"]
        XCTAssertTrue(route.line.contains(#"mode=route, nodes="US,JP 01""#), route.line)
        XCTAssertEqual(EgressGuardSettings("[Egress Guard]\nc = domains=x.com, mode=route, policy=Old, expect-ip=1.2.3.4\n").entries[0].nodes, ["Old"],
                       "an older route entry with only policy= keeps that group as its exit node")
        settings.entries = [watch, route]
        settings.killSwitch = false; settings.blockEncryptedDNS = false; settings.localDNS = false
        let text = settings.applied(to: "[Rule]\nFINAL,DIRECT\n")
        XCTAssertTrue(text.contains("kill-switch = false\nblock-encrypted-dns = false\nlocal-dns = false"))
        let again = EgressGuardSettings(text)
        XCTAssertFalse(again.killSwitch || again.blockEncryptedDNS || again.localDNS)
        XCTAssertEqual(again.entries.map(\.route), [false, true])
        XCTAssertEqual(again.entries[0].policy, "AI", "a watch policy is kept as the one checked ahead")
    }

    func testAllowedRangesMatchExitsForTheCards() {
        XCTAssertTrue(EgressGuardSettings.range("203.0.115.39/32", contains: "203.0.115.39"))
        XCTAssertFalse(EgressGuardSettings.range("203.0.115.39/32", contains: "203.0.115.40"))
        XCTAssertTrue(EgressGuardSettings.range("198.51.100.0/28", contains: "198.51.100.15"))
        XCTAssertFalse(EgressGuardSettings.range("198.51.100.0/28", contains: "198.51.100.16"))
        XCTAssertTrue(EgressGuardSettings.range("203.0.113.7", contains: "203.0.113.7"), "a bare address")
        XCTAssertTrue(EgressGuardSettings.range("2001:db8::/48", contains: "2001:db8:0:1::5"))
        XCTAssertFalse(EgressGuardSettings.range("2001:db8::/48", contains: "203.0.113.7"), "families never mix")
    }

    func testBlockedRequestsDecodeForTheFeed() throws {
        let json = #"{"name":"chatgpt","policy":"","expect":["203.0.115.39/32"],"blocked":2,"nodes":[],"recent":[{"time_ms":1763000000000,"target":"chatgpt.com:443","node":"JP","ips":["203.0.115.114"],"reason":"exit 203.0.115.114 of JP is outside 203.0.115.39/32"},{"time_ms":1763000000000,"target":"chatgpt.com:443","node":null,"ips":[],"reason":"guarded UDP is blocked; the app falls back to TCP"}]}"#
        let g = try JSONDecoder().decode(GuardStatus.Guard.self, from: Data(json.utf8))
        XCTAssertEqual(g.recent.map(\.host), ["chatgpt.com", "chatgpt.com"])
        XCTAssertEqual(g.recent[0].ips, ["203.0.115.114"])
        XCTAssertEqual(g.recent[1].short, "UDP 已拦截")
        let old = #"{"name":"c","policy":"","expect":[],"blocked":0,"nodes":[]}"#
        XCTAssertTrue(try JSONDecoder().decode(GuardStatus.Guard.self, from: Data(old.utf8)).recent.isEmpty, "an older core has no feed")
    }

    @MainActor func testAppsSplitIntoInstalledRowsAndEditionsNotInstalled() {
        let apps = GuardApps(["com.apple.finder", "com.example.not-installed", "com.apple.webkit.networking"])
        XCTAssertEqual(apps.installed.map(\.id), ["com.apple.finder", "com.apple.webkit.networking"])
        XCTAssertEqual(apps.missing, ["com.example.not-installed"], "shown as a quiet line, never as an app called 未安装")
        XCTAssertEqual(apps.installed.last?.name, "Safari 与邮件的网页内容")
        XCTAssertEqual(GuardApps(["com.apple.finder", "com.apple.FINDER"]).installed.count, 1, "one installed app is listed once")
    }

    func testOtherProxyAppsAreNamedByTheirOwnNames() {
        let running: [(String?, String?)] = [("com.nssurge.surge-mac", "Surge"), ("com.west2online.ClashX", "ClashX"),
                                             ("com.example.unknown", "Clash Nyanpasu"), ("dev.sluice.Sluice", "Sluice"),
                                             ("com.apple.Safari", "Safari"), ("com.nssurge.surge-mac", "Surge")]
        XCTAssertEqual(OtherProxyApps.running(running), ["Surge", "ClashX", "Clash Nyanpasu"])
        let list = """
        Available network connection services in the current set (*=enabled):
        * (Connected)      E596 VPN (com.cloudflare.1dot1dot1dot1.macos) "Cloudflare WARP"   [VPN:com.cloudflare]
        * (Connected)      A1B2 VPN (dev.sluice.Sluice.Tunnel) "Sluice"                    [VPN:dev.sluice.Sluice.Tunnel]
        * (Disconnected)   C3D4 VPN (com.example.vpn) "Office VPN"                         [VPN:com.example.vpn]
        """
        XCTAssertEqual(OtherProxyApps.connectedTunnels(list), ["Cloudflare WARP"])
    }

    func testRequestsFromOtherDevicesAreListedByAddress() {
        XCTAssertEqual(AppNames.remoteDevice("192.168.1.20:52311"), "192.168.1.20")
        XCTAssertEqual(AppNames.remoteDevice("[fd00::5]:443"), "fd00::5")
        XCTAssertNil(AppNames.remoteDevice("127.0.0.1:5000"))
        XCTAssertNil(AppNames.remoteDevice("198.18.0.1:5000"), "enhanced-mode clients come from the tunnel")
        let key = AppNames.client(name: nil, path: nil, ownRequest: false, src: "192.168.1.20:52311")
        XCTAssertEqual(AppNames.device(key), "192.168.1.20")
        XCTAssertNil(AppNames.client(name: nil, path: nil, ownRequest: false, src: "127.0.0.1:5000"))
        XCTAssertEqual(AppNames.client(name: "curl", path: nil, ownRequest: false, src: "192.168.1.20:1"), "curl")
        // A process on this Mac the core may not see (a system service) is named as one.
        let system = AppNames.client(name: nil, path: nil, ownRequest: false, src: "127.0.0.1:61521", hidden: true)
        XCTAssertEqual(system, AppNames.systemClient)
        XCTAssertEqual(AppNames.display(system), "系统进程")
        XCTAssertNotNil(AppNames.explanation(system))
    }
}
