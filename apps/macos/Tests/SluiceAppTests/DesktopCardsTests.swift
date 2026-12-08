import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class DesktopCardsTests: XCTestCase {
    func testEachCardHasItsOwnSwitchAndPaletteCommand() throws {
        let suite = "DesktopCards.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(DesktopCards.isEnabled(.guardStatus, defaults: defaults), "cards start hidden")
        DesktopCards.setEnabled(.guardStatus, true, defaults: defaults)
        XCTAssertTrue(DesktopCards.isEnabled(.guardStatus, defaults: defaults))
        XCTAssertFalse(DesktopCards.isEnabled(.accounts, defaults: defaults), "one switch does not turn on the other card")

        var snapshot = CommandPaletteModel.Snapshot()
        snapshot.guardCardShown = true
        XCTAssertNil(CommandPaletteModel.commands(snapshot).first { $0.id == AppCommand.accountsCard.id }, "the accounts card belongs to account switching")
        snapshot.accountsFeature = true
        let commands = CommandPaletteModel.commands(snapshot)
        XCTAssertEqual(commands.first { $0.id == AppCommand.guardCard.id }?.action, .desktopCard(.guardStatus, false))
        XCTAssertEqual(commands.first { $0.id == AppCommand.accountsCard.id }?.action, .desktopCard(.accounts, true))
    }

    func testCardsUseTheSystemWidgetGrid() {
        // macOS lays desktop widgets out in 180 pt cells; a card spans cells and is inset like a widget.
        XCTAssertEqual(DesktopCardSize.allCases, [.medium, .large], "no small card")
        XCTAssertEqual(DesktopCardSize.medium.size, CGSize(width: 344, height: 164))
        XCTAssertEqual(DesktopCardSize.large.size, CGSize(width: 344, height: 344))
        XCTAssertEqual(DesktopCardSize.medium.size.width + DesktopCardSize.gap, DesktopCardSize.cell * 2)
        XCTAssertNil(DesktopCardSize(rawValue: "small"), "a stored small size falls back to medium")
    }

    func testADroppedCardSnapsIntoLine() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let widget = CGRect(x: 1060, y: 720, width: 344, height: 164)
        // Dropped a little off, below a widget: aligns its left edge and stacks under it, a gap apart.
        let snapped = DesktopCards.snapped(CGRect(x: 1067, y: 530, width: 344, height: 164), to: [widget], in: screen)
        XCTAssertEqual(snapped, CGPoint(x: 1060, y: 720 - 16 - 164))
        // Near the screen's top-left: the inset edges.
        XCTAssertEqual(DesktopCards.snapped(CGRect(x: 25, y: 710, width: 344, height: 164), to: [], in: screen), CGPoint(x: 16, y: 720))
        // Far from everything: left where it was dropped.
        XCTAssertEqual(DesktopCards.snapped(CGRect(x: 500, y: 400, width: 344, height: 164), to: [widget], in: screen), CGPoint(x: 500, y: 400))
    }

    func testRecommendedDomainsAreOfferedForOlderGuards() throws {
        let preset = try XCTUnwrap(EgressGuardPreset.all.first { $0.id == "chatgpt" })
        var entry = preset.entry(policy: "", expect: [])
        XCTAssertTrue(preset.missingDomains(in: entry).isEmpty)
        entry.domains = ["chatgpt.com", "openai.com"]
        XCTAssertTrue(preset.missingDomains(in: entry).contains("oaistatic.com"))
        XCTAssertFalse(preset.missingDomains(in: entry).contains("chatgpt.com"))
        XCTAssertEqual(Set(EgressGuardPreset.all.map(\.id)).count, EgressGuardPreset.all.count, "preset ids are unique")
    }

    func testEveryCardFitsEverySize() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("guard.conf")
        try """
        [General]
        http-listen = 127.0.0.1:6152
        [Proxy Group]
        AI = select, DIRECT
        [Egress Guard]
        chatgpt = apps=com.openai.chat, domains=chatgpt.com, policy=AI, expect-ip=203.0.113.0/28
        claude = domains=claude.ai, policy=AI, expect-ip=203.0.113.0/28
        telegram = domains=telegram.org, policy=AI, expect-ip=203.0.113.0/28
        perplexity = domains=perplexity.ai, policy=AI, expect-ip=203.0.113.0/28
        mail = apps=com.apple.webkit.networking, policy=AI, expect-ip=203.0.113.0/28, ports=80;443
        [Rule]
        FINAL,DIRECT
        """.write(to: config, atomically: true, encoding: .utf8)
        let suite = "DesktopCardsRender.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        XCTAssertEqual(core.guardSettings.entries.count, 5)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let json = """
        {"strict":true,"recheck":60,"real":[],"guards":[{"name":"chatgpt","apps":[],"domains":["chatgpt.com"],"policy":"AI",
         "expect":["203.0.113.0/28"],"probe":null,"udp":false,"blocked":12,
         "recent":[{"time_ms":\(now),"target":"api.chatgpt-verylongsubdomain-example.com:443","node":"Bad","ips":["198.51.100.4"],"reason":"exit","process":"ChatGPT","process_path":null,"pid":10,"network":"TCP","request_id":7}],
         "nodes":[{"node":"Good","state":"verified","allowed":true,"ips":["203.0.113.7"],"checked_ms":1763000000000,"error":null}]}]}
        """
        EgressGuardState.shared.receive(try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8)))
        defer { EgressGuardState.shared.status = nil }
        let folder = ProcessInfo.processInfo.environment["SLUICE_ACTION_SNAPSHOTS"]
        for size in DesktopCardSize.allCases {
            let reset = Date().addingTimeInterval(2 * 3600 + 6 * 60)
            let weekReset = Date().addingTimeInterval(6 * 86400 + 22 * 3600 + 10 * 60)
            let accounts = [
                AccountSummary(tool: .chatGPT, name: "ChatGPT", account: "someone.with.a.long.name@example.com", detail: "Plus",
                               quotas: [SavedAccountQuota(title: "五小时额度", remaining: 72, resetsAt: reset, windowMinutes: 300),
                                        SavedAccountQuota(title: "周额度", remaining: 18, resetsAt: weekReset, windowMinutes: 10_080)],
                               status: nil, busy: false,
                               choices: [.init(id: "b", label: "work@example.com", enabled: true)], choose: { _ in }),
                AccountSummary(tool: .claude, name: "Claude", account: "me@example.com", detail: "Max",
                               quotas: [SavedAccountQuota(title: "五小时额度", remaining: 40, resetsAt: reset, windowMinutes: 300),
                                        SavedAccountQuota(title: "周额度", remaining: 90, resetsAt: weekReset, windowMinutes: 10_080)],
                               status: ("Claude 未运行，显示上次打开的账号", DS.ink3), busy: false,
                               choices: [.init(id: "default", label: "默认账号", enabled: true)], choose: { _ in }),
            ]
            for (name, kind, card) in [("guard", DesktopCardKind.guardStatus, AnyView(GuardDesktopCard(size: size))), ("accounts", .accounts, AnyView(AccountsDesktopCard(size: size))),
                                 ("accounts-filled", .accounts, AnyView(AccountsDesktopCard(size: size, preview: accounts))),
                                 ("accounts-chatgpt", .accounts, AnyView(AccountsDesktopCard(size: size, preview: [accounts[0]]))),
                                 ("accounts-claude", .accounts, AnyView(AccountsDesktopCard(size: size, preview: [accounts[1]]))),
                                 ("accounts-failed", .accounts, AnyView(AccountsDesktopCard(size: size, preview: [
                                    AccountSummary(tool: .chatGPT, name: "ChatGPT", account: "someone@example.com", detail: "Plus", quotas: [],
                                                   status: ("额度暂时无法读取，请稍后刷新", DS.fail), busy: false, choices: [], choose: { _ in })
                                 ])))] {
                let inner = size.content
                let view = card.environment(core)
                    .frame(width: inner.width, alignment: .topLeading).fixedSize(horizontal: false, vertical: true)
                let measure = NSHostingView(rootView: view)
                XCTAssertLessThanOrEqual(measure.fittingSize.height, inner.height + 0.5, "\(name) fits a \(size.rawValue) card")
                guard let folder else { continue }
                let framed = card.environment(core)
                    .modifier(DesktopCardSurface(kind: kind, size: size)).environment(core).padding(18).background(Backdrop())
                let dark = ProcessInfo.processInfo.environment["SLUICE_APPEARANCE"] == "dark"
                NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let hosting = NSHostingView(rootView: framed.environment(\.colorScheme, dark ? .dark : .light))
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: size.size.width + 36, height: size.size.height + 36),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSApplication.shared.appearance; window.contentView = hosting
                hosting.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(size.rawValue).png"))
                window.contentView = nil
            }
        }
    }

    /// The guard card's network words come from the one verdict (2b): layers 1–3 in the
    /// verdict's short title, a failed exit and confirming never as “waiting for the network”.
    func testGuardCardWordsTheNetworkFromTheVerdict() {
        func verdict(_ c: NetworkVerdictPresentation.Conclusion) -> NetworkVerdictPresentation {
            NetworkVerdictPresentation(conclusion: c, origin: .core, evidence: [], exitNode: "HK 01", exitReason: nil)
        }
        let paused = L("未验证的连接继续暂停")
        for (c, title) in [(NetworkVerdictPresentation.Conclusion.disconnected, "等待联网"), (.captive, "需要网页认证"), (.internetDown, "外网不通")] {
            let line = GuardDesktopCard.quietLine(verdict(c), held: 3)
            XCTAssertTrue(line.hasPrefix(L(title)) && line.hasSuffix(paused), "\(c): \(line)")
            XCTAssertTrue(verdict(c).networkDown, "\(c) holds the guard's unverified connections")
            XCTAssertEqual(EgressGuardPresentation.badge(nil, running: true, networkUnavailable: verdict(c).networkDown).0, "等待联网")
        }
        for c in [NetworkVerdictPresentation.Conclusion.exitFailed, .confirming(nil), .confirming(.exit), .normal] {
            XCTAssertFalse(verdict(c).networkDown, "\(c) is not a network outage")
            XCTAssertEqual(GuardDesktopCard.quietLine(verdict(c), held: 0), L("最近没有拦截"), "\(c)")
            XCTAssertEqual(GuardDesktopCard.quietLine(verdict(c), held: 2), String(format: L("%lld 次因无法验证出口暂停，未放行"), 2), "\(c)")
            XCTAssertNotEqual(EgressGuardPresentation.badge(nil, running: true, networkUnavailable: verdict(c).networkDown).0, "等待联网", "\(c)")
        }
    }
}
