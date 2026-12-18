import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The nodes and policy pages with a realistic amount of data (two subscriptions, dozens of
/// nodes, a handful of groups), written as images when SLUICE_ACTION_SNAPSHOTS names a folder.
final class RichPageSnapshotTests: XCTestCase {
    @MainActor func testRichPageSnapshots() throws {
        guard SnapshotBaseline.exportFolder != nil || SnapshotBaseline.retinaFolder != nil else { return }
        if try SnapshotBaseline.runIsolated("RichPageSnapshotTests/testRichPageSnapshots", in: Self.self) { return }
        let restore = SnapshotBaseline.prepare()
        defer { restore() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        let (core, defaults, cleanup) = try Self.fixture()
        defer { cleanup() }
        let filter = ProcessInfo.processInfo.environment["SLUICE_SNAPSHOT_FILTER"]
        let pages: [(String, AnyView)] = [
            ("rich-nodes", AnyView(NodesView(intent: .constant(nil)))),
            ("rich-policy", AnyView(PolicyView(draft: ConfigDraft()))),
        ]
        let width = Double(ProcessInfo.processInfo.environment["SLUICE_SNAPSHOT_WIDTH"] ?? "") ?? 1100
        for dark in [false, true] {
            NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for (name, page) in pages where filter.map({ $0.split(separator: ",").contains(Substring(name)) }) ?? true {
                let host = NSHostingView(rootView: page.defaultAppStorage(defaults).environment(core).environment(\.locale, Locale(identifier: "zh_Hans_CN")).environment(\.colorScheme, dark ? .dark : .light).tint(DS.accent).background(DS.page).transaction(SnapshotBaseline.still))
                let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 760),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                SnapshotBaseline.settle(host, fixture: "\(name)\(dark ? "-dark" : "")")
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try SnapshotBaseline.check(bitmap, name: "page-\(name)-width-\(Int(width))\(dark ? "-dark" : "")", compare: false)
                window.contentView = nil
            }
        }
    }

    /// Two subscriptions, dozens of nodes with latencies, a handful of groups, in this test's own
    /// folder and defaults; `cleanup` removes both.
    @MainActor static func fixture() throws -> (core: Core, defaults: UserDefaults, cleanup: () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("base.conf")
        try """
        [General]
        [Proxy Group]
        境内 = select, DIRECT, 出口
        境外 = select, 出口, DIRECT
        默认 = select, 出口, DIRECT
        出口 = select, 自动, use=RESIP
        自动 = url-test, use=RESIP
        [Rule]
        GEOSITE,cn,境内
        GEOIP,CN,境内
        FINAL,默认
        """.write(to: config, atomically: true, encoding: .utf8)
        // SLUICE_REVIEW_ADVANCED: rule sets, two modules and three scripts, for the Advanced pages
        // (run with SLUICE_CORE pointing nowhere, so no catalog is loaded over them).
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_ADVANCED"] != nil {
            var text = try String(contentsOf: config, encoding: .utf8)
            text = text.replacingOccurrences(of: "FINAL,默认", with: """
            RULE-SET,https://rules.example.net/surge/Apple.list,境内
            DOMAIN-SET,https://rules.example.net/surge/reject.list,境外
            FINAL,默认

            [Module]
            BoxJs = https://modules.example.net/boxjs.sgmodule, enabled=true
            Block Ads = /Users/example/Modules/ads.sgmodule, enabled=false

            [Script]
            sub-info = type=http-response, pattern=^https://example\\.com/api, script-path=https://scripts.example.net/sub-info.js
            daily-check = type=cron, cronexp="0 9 * * *", script-path=~/Scripts/daily-check.js
            dns-fix = type=dns, script-path=~/Scripts/dns-fix.js, enabled=false
            """)
            try text.write(to: config, atomically: true, encoding: .utf8)
        }
        // SLUICE_REVIEW_SERVICE: listening ports and LAN sharing on, for the proxy service page.
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_SERVICE"] != nil {
            let text = try String(contentsOf: config, encoding: .utf8).replacingOccurrences(of: "[General]\n", with: """
            [General]
            http-listen = 127.0.0.1:6252
            socks5-listen = 127.0.0.1:6253
            api-listen = 127.0.0.1:6170
            allow-lan = true
            gateway-mode = true

            """)
            try text.write(to: config, atomically: true, encoding: .utf8)
        }
        // SLUICE_REVIEW_GUARD: two guarded services, for the egress guard page.
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_GUARD"] != nil {
            let handle = try FileHandle(forWritingTo: config)
            handle.seekToEndOfFile()
            handle.write(Data("""

            [Egress Guard]
            strict = true
            chatgpt = apps="com.openai.chat", domains="chatgpt.com,openai.com", policy=出口, expect-ip="203.0.113.7/32,198.51.100.0/28"
            claude = domains="claude.ai,anthropic.com", policy=出口, expect-ip="203.0.113.7/32"
            """.utf8))
            try handle.close()
        }
        try """
        [Subscription]
        RESIP = policy-path="https://example.com/a", update-interval=86400
        魔戒 = policy-path="https://example.com/b", update-interval=43200
        [Proxy]
        家里 = socks5, 192.168.1.2, 1080
        公司跳板 = trojan, jump.example.com, 443, password=x
        [Proxy Group]
        家里出口 = relay, 家里, 公司跳板
        """.write(to: root.appendingPathComponent(NodeLibrary.fileName), atomically: true, encoding: .utf8)
        let suite = "RichSnapshots.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defaults.set("all", forKey: "nodes.source")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        // The library sits beside the active profile, inside this test's own folder.
        XCTAssertTrue(core.nodeLibrary.file.path.hasPrefix(root.path))
        try FileManager.default.createDirectory(at: core.nodeLibrary.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: root.appendingPathComponent(NodeLibrary.fileName), to: core.nodeLibrary.file)

        let regions = ["香港", "台湾", "日本", "新加坡", "美国", "英国", "韩国"]
        var nodes: [SubscriptionNode] = []
        for i in 0..<28 {
            let name = "\(regions[i % regions.count]) \(String(format: "%02d", i + 1)) · IEPL 专线 \(i % 3 == 0 ? "x2" : "x1")"
            nodes.append(SubscriptionNode(id: subscriptionNodeReference(source: "RESIP", name: name), name: name, source: "RESIP", kind: i % 2 == 0 ? "anytls" : "trojan",
                                          server: "node\(i).resip.example.net", port: 443))
        }
        for i in 0..<9 {
            let name = "\(regions[i % 5])-\(i + 1) Hysteria2"
            nodes.append(SubscriptionNode(id: subscriptionNodeReference(source: "魔戒", name: name), name: name, source: "魔戒", kind: "hysteria2",
                                          server: "mj\(i).example.org", port: 8443))
        }
        core.catalogNodes = nodes
        core.catalogLoadedAt = Date()
        for (index, node) in nodes.enumerated() where index % 4 != 3 {
            core.nodeLatencies[node.id] = index % 11 == 5 ? -1 : 40 + (index * 37) % 400
        }
        // Nothing from this Mac: no system proxy reading, no node is really measured, and a
        // takeover asked for by mistake fails before it reaches the Helper or the proxy settings.
        core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
        core.takeoverSystemOverride = TakeoverSystem(prepare: { throw CancellationError() },
                                                     set: { _, _, _ in throw CancellationError() },
                                                     status: { _, _, _ in SystemProxy.Status() },
                                                     checkEnhanced: { _ in throw CancellationError() })
        let known = core.nodeLatencies
        core.nodeProbe = { _, _, node, _ in
            let ms = known[node]
            return NodeTestResult(node: node, outbound: nil, ok: (ms ?? -1) >= 0, connectMs: nil,
                                  latencyMs: ms.flatMap { $0 >= 0 ? $0 : nil }, status: nil, error: ms == nil ? "fixture" : nil)
        }
        let statuses = [#"{"group":"RESIP","url":"x","download":223870000000,"total":378170000000,"expire":1830000000,"node_count":28}"#,
                        #"{"group":"魔戒","url":"x","download":190000000000,"total":200000000000,"node_count":9}"#]
        core.subscriptions = try statuses.map { try JSONDecoder().decode(SubscriptionStatus.self, from: Data($0.utf8)) }
        let main = nodes[0].id, backup = nodes[1].id
        func option(_ name: String, _ latency: Int?) -> GroupOption { GroupOption(name: name, latencyMs: latency) }
        core.groups = [
            PolicyGroup(group: "境内", type: "select", selected: "DIRECT", options: [option("DIRECT", nil), option("出口", nil)]),
            PolicyGroup(group: "境外", type: "select", selected: "出口", options: [option("出口", nil), option("DIRECT", nil)]),
            PolicyGroup(group: "默认", type: "select", selected: "出口", options: [option("出口", nil), option("DIRECT", nil)]),
            PolicyGroup(group: "出口", type: "select", selected: "自动", options: [option("自动", 302)] + nodes.prefix(12).map { option($0.id, core.nodeLatencies[$0.id]) }),
            PolicyGroup(group: "自动", type: "url-test", selected: main, options: [option(main, 302), option(backup, 745)] + nodes.dropFirst(2).prefix(10).map { option($0.id, core.nodeLatencies[$0.id]) }),
        ]

        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_SERVICE"] != nil {
            core.state = .running
            core.localAddresses = { [LocalIPAddress(interface: "en0", address: "192.168.1.20", interfaceName: "Wi-Fi", interfaceSymbol: "wifi")] }
        }
        return (core, defaults, { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) })
    }

    /// The real settings window on this Mac, for review: each pane named in
    /// `SLUICE_REVIEW_SETTINGS=general,network,…` (all by default) as `settings-<pane>[-dark].png` in
    /// `SLUICE_REVIEW_SETTINGS_WINDOW=<folder>`, with the fixture's core (nothing started or read).
    @MainActor func testSettingsInTheRealWindow() throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["SLUICE_REVIEW_SETTINGS_WINDOW"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (core, defaults, cleanup) = try Self.fixture()
        defer { cleanup() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        NSApp.setActivationPolicy(.regular)
        let controller = NSHostingController(rootView: SettingsWindow().defaultAppStorage(defaults).environment(core)
            .environment(\.locale, Locale(identifier: "zh_Hans_CN")))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 1000, height: 720))
        if let screen = NSScreen.screens.first {
            window.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.maxY - 40))
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(2))
        let panes = env["SLUICE_REVIEW_SETTINGS"].map { $0.split(separator: ",").map(String.init) } ?? SettingsWindowPane.allCases.map(\.rawValue)
        for pane in panes {
            defaults.set(pane, forKey: SettingsWindowPane.storageKey)
            for dark in [false, true] {
                NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                RunLoop.main.run(until: Date().addingTimeInterval(1.2))
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-x", "-o", "-l\(window.windowNumber)", folder.appendingPathComponent("settings-\(pane)\(dark ? "-dark" : "").png").path]
                try process.run()
                process.waitUntilExit()
            }
        }
    }

    /// The real main window on this Mac with the nodes page open, for review: a titled, resizable
    /// window with the system toolbar and sidebar, the fixture's data, no core started. Runs only
    /// when SLUICE_REVIEW_WINDOW names a folder; writes nodes-<width>[-dark].png there.
    @MainActor func testNodesPageInTheRealWindow() throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_REVIEW_WINDOW"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The app's own scroll bars (`applicationWillFinishLaunching`): thin overlay ones, whatever
        // the system setting; the test host would otherwise draw the thick column a mouse brings.
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
        defer { UserDefaults.standard.removeObject(forKey: "AppleShowScrollBars") }
        let (core, defaults, cleanup) = try Self.fixture()
        defer { cleanup() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        NSApp.setActivationPolicy(.regular)
        // SLUICE_REVIEW_PANE=policy: the policy page instead of the nodes page.
        switch ProcessInfo.processInfo.environment["SLUICE_REVIEW_PANE"] {
        case "policy": core.requestedPane = .policy
        case "rules": core.requestedPane = .rule
        case "tokens":
            core.requestedPane = .tokenUsage
            TokenUsageStore.shared = TokenUsageStore(events: [.codex: PageSnapshotTests.tokenEvents()], now: PageSnapshotTests.tokenNow)
        case "accounts", "accounts-claude":
            // Two saved accounts each, the ChatGPT one in use near its five-hour line.
            core.requestedPane = .accounts
            CodexExtensionManager.reviewCodex = .preview(PageSnapshotTests.codexNearLimit())
            CodexExtensionManager.reviewClaude = .claudePreview()
            try PageSnapshotTests.fillAccounts(defaults, hidden: false, defaultEmail: true, legacyDefaultLabel: nil, now: Date())
            defaults.set(ProcessInfo.processInfo.environment["SLUICE_REVIEW_PANE"] == "accounts-claude" ? "claude" : "chatGPT", forKey: "extensions.tool")
        // Any other page by its name (`egressGuard`, `ruleSets`, `modules`, `scripts`, `rewrite`,
        // `dns`, `service`, `profile`).
        case let name?: core.requestedPane = Pane(rawValue: name) ?? .nodes
        default: core.requestedPane = .nodes
        }
        // SLUICE_REVIEW_FLOW: live connections and a guard for the activity page's exit flow
        // (Chrome split between two exits, guarded AI apps, one refusal).
        // The live mode's second count: each connection has moved its rate's bytes per second.
        var liveTick = 0
        var rebuildFlow: (() throws -> Void)?
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_FLOW"] != nil {
            func conn(_ id: Int, _ app: String, _ policy: String, _ out: String, _ down: Int) -> String {
                let rule = ["AI": "RULE-SET,ai", "DIRECT": "GEOIP,CN", "媒体": "RULE-SET,streaming"][policy] ?? "MATCH"
                let target = ["Google Chrome": policy == "AI" ? "gemini.google.com:443" : "www.youtube.com:443", "ChatGPT": "chatgpt.com:443",
                              "Claude": "claude.ai:443", "YouTube": "rr3.googlevideo.com:443", "WeChat": "weixin.qq.com:443"][app] ?? "example.com:443"
                return #"{"id":\#(id),"start_ms":0,"network":"tcp","target":"\#(target)","rule":"\#(rule)","policy":"\#(policy)","chain":["\#(policy)","\#(out)"],"outbound":"\#(out)","process":"\#(app)","up":\#(liveTick * down / 40),"down":\#(liveTick * down),"rate_up":\#(down / 40),"rate_down":\#(down)}"#
            }
            let list = [conn(1, "Google Chrome", "Proxy", "🇭🇰 香港 01", 2_900_000), conn(2, "Google Chrome", "AI", "🇺🇸 美国 02", 200_000),
                        conn(3, "ChatGPT", "AI", "🇺🇸 美国 02", 860_000), conn(4, "Claude", "AI", "🇺🇸 美国 02", 310_000),
                        conn(5, "YouTube", "媒体", "🇯🇵 日本 03", 820_000), conn(6, "WeChat", "DIRECT", "DIRECT", 240_000),
                        conn(7, "Slack", "Proxy", "🇭🇰 香港 01", 90_000), conn(8, "Mail", "Proxy", "🇭🇰 香港 01", 40_000)]
            core.activeConnections = try JSONDecoder().decode([ActiveConnection].self, from: Data(("[" + list.joined(separator: ",") + "]").utf8))
            rebuildFlow = {
                let list = [conn(1, "Google Chrome", "Proxy", "🇭🇰 香港 01", 2_900_000), conn(2, "Google Chrome", "AI", "🇺🇸 美国 02", 200_000),
                            conn(3, "ChatGPT", "AI", "🇺🇸 美国 02", 860_000), conn(4, "Claude", "AI", "🇺🇸 美国 02", 310_000),
                            conn(5, "YouTube", "媒体", "🇯🇵 日本 03", 820_000), conn(6, "WeChat", "DIRECT", "DIRECT", 240_000),
                            conn(7, "Slack", "Proxy", "🇭🇰 香港 01", 90_000), conn(8, "Mail", "Proxy", "🇭🇰 香港 01", 40_000)]
                core.activeConnections = try JSONDecoder().decode([ActiveConnection].self, from: Data(("[" + list.joined(separator: ",") + "]").utf8))
            }
            // The requests the core keeps, for the panel's traffic table: the open ones above plus
            // some that ended, with their bytes.
            func request(_ id: Int, _ app: String, _ policy: String, _ out: String, _ down: Int, open: Bool = false) -> String {
                let end = open ? "" : #","end_ms":1800000060000"#
                let rate = open ? #","rate_up":\#(down / 4000),"rate_down":\#(down / 100)"# : ""
                return #"{"id":\#(id),"time_ms":1800000000000\#(end),"network":"tcp","target":"example.com:443","policy":"\#(policy)","rule":"MATCH","outbound":"\#(out)","process":"\#(app)","up":\#(down / 30),"down":\#(down)\#(rate)}"#
            }
            let requests = [request(11, "Google Chrome", "Proxy", "🇭🇰 香港 01", 1_840_000_000, open: true), request(12, "Google Chrome", "AI", "🇺🇸 美国 02", 96_000_000, open: true),
                            request(13, "ChatGPT", "AI", "🇺🇸 美国 02", 420_000_000, open: true), request(14, "Claude", "AI", "🇺🇸 美国 02", 233_000_000),
                            request(15, "YouTube", "媒体", "🇯🇵 日本 03", 3_100_000_000, open: true), request(16, "WeChat", "DIRECT", "DIRECT", 512_000_000),
                            request(17, "Slack", "Proxy", "🇭🇰 香港 01", 38_000_000), request(18, "Mail", "Proxy", "🇭🇰 香港 01", 12_400_000),
                            request(19, "Google Chrome", "DIRECT", "DIRECT", 310_000_000), request(20, "Gemini", "AI", "REJECT", 0)]
            core.connections = try JSONDecoder().decode([Connection].self, from: Data(("[" + requests.joined(separator: ",") + "]").utf8))
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            let guardJSON = #"{"strict":false,"recheck":300,"real":[],"guards":[{"name":"chatgpt","policy":"AI","expect":["198.51.100.0/24"],"blocked":1,"nodes":[{"node":"🇺🇸 美国 02","state":"ok","allowed":true,"ips":["198.51.100.24"],"checked_ms":\#(now)}],"recent":[{"time_ms":\#(now - 60_000),"target":"gemini.google.com:443","node":"🇺🇸 美国 02","ips":[],"reason":"the exit of 🇺🇸 美国 02 is not checked yet","process":"Gemini"}]}]}"#
            // Fixed answers for everything the inspector reads, never this Mac's network.
            core.ipLookup = { family in
                if family == .ipv6 { return PublicIPInfo(ip: "2001:db8::24", country: "中国香港", countryCode: "HK", region: nil, regionCode: nil, city: nil, isp: "AS64500 示例数据中心", policy: "DIRECT", provider: "test") }
                return PublicIPInfo(ip: "203.0.113.8", country: "中国香港", countryCode: "HK", region: nil, regionCode: nil, city: nil, isp: "AS64500 示例数据中心", policy: "DIRECT", provider: "test")
            }
            core.localAddresses = { [LocalIPAddress(interface: "en0", address: "192.168.1.20", interfaceName: "Wi-Fi", interfaceSymbol: "wifi")] }
            core.groups = try JSONDecoder().decode([PolicyGroup].self, from: Data(#"[{"group":"AI","type":"select","selected":"🇺🇸 美国 02","options":[{"name":"🇺🇸 美国 02","latency_ms":168},{"name":"🇺🇸 美国 05","latency_ms":201},{"name":"🇯🇵 日本 01","latency_ms":-1}]}]"#.utf8))
            try (String(contentsOfFile: core.configPath, encoding: .utf8)
                .replacingOccurrences(of: "FINAL,默认", with: "DOMAIN-SUFFIX,openai.com,AI\nDOMAIN-SUFFIX,claude.ai,AI\nFINAL,默认") + """

            [Egress Guard]
            kill-switch = true
            chatgpt = apps="com.openai.chat,com.anthropic.claudefordesktop", policy=AI, expect-ip=198.51.100.0/24, udp=quic
            """).write(toFile: core.configPath, atomically: true, encoding: .utf8)
            core.catalogNodes = [SubscriptionNode(id: "us02", name: "🇺🇸 美国 02", source: "魔戒", kind: "Hysteria2", server: "us02.example.net", port: 443)]
            core.nodeTests["🇺🇸 美国 02"] = try JSONDecoder().decode(NodeTestResult.self, from: Data(#"{"node":"🇺🇸 美国 02","ok":true,"connect_ms":92,"latency_ms":168}"#.utf8))
            // SLUICE_REVIEW_PICK=exit:<id> or app:<id>: open the page with that selected.
            if let pick = ProcessInfo.processInfo.environment["SLUICE_REVIEW_PICK"] {
                let parts = pick.split(separator: ":", maxSplits: 1).map(String.init)
                ActivityView.startingSelection = parts.first == "app" ? .app(parts[1]) : .exit(parts[1])
            }
            EgressGuardState.shared.status = try JSONDecoder().decode(GuardStatus.self, from: Data(guardJSON.utf8))
            let expire = Int(Date().timeIntervalSince1970) + 19 * 86_400, soon = Int(Date().timeIntervalSince1970) + 3 * 86_400
            core.subscriptions = try JSONDecoder().decode([SubscriptionStatus].self, from: Data(#"[{"group":"魔戒","url":"https://sub.example.net/a","upload":8000000000,"download":200000000000,"total":352000000000,"expire":\#(expire),"node_count":28},{"group":"RESIP","url":"https://sub.example.net/b","upload":1000000000,"download":45000000000,"total":50000000000,"expire":\#(soon),"node_count":6}]"#.utf8))
            var history: [TrafficRatePoint] = []
            for i in 0..<60 {
                let wave: Double = sin(Double(i) / 6) * 1_400_000
                let down: Double = 2_400_000 + wave + Double(i) * 30_000
                let up: Double = 120_000 + Double(i % 7) * 15_000
                history.append(TrafficRatePoint(time: Date().addingTimeInterval(Double(i - 60)), up: up, down: down))
            }
            core.rateHistory = history
            core.stats = try JSONDecoder().decode(TrafficStats.self, from: Data(#"{"up":860000000,"down":12400000000,"active":23,"policies":[{"name":"Proxy","up":500000000,"down":8800000000},{"name":"AI","up":300000000,"down":1900000000},{"name":"DIRECT","up":60000000,"down":1700000000}],"nodes":[{"name":"🇺🇸 美国 02","up":210000000,"down":3800000000}],"history":[]}"#.utf8))
        }
        // SLUICE_REVIEW_LIVE (with SLUICE_REVIEW_FLOW): the page as it is used: nodes in the profile,
        // the system proxy on, the network fine, and the connections' bytes growing each second
        // while the window shows (the exit list reads growth, so a fixed list reads zero).
        var liveTicks: (() -> Void)?
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_LIVE"] != nil {
            core.state = .running
            try (String(contentsOfFile: core.configPath, encoding: .utf8) + "\n[Proxy]\nHK = socks5, 127.0.0.1, 1080\n")
                .write(toFile: core.configPath, atomically: true, encoding: .utf8)
            core.refreshSummary()
            core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
            core.systemProxyOn = true
            core.receiveCoreNetwork(connectivity: nil, path: NetworkPathTests.path(verdict: .init(layer: nil, state: .ok)))
            liveTicks = {
                liveTick += 1
                try? rebuildFlow?()
                core.activeConnectionsAt = Date()
                core.systemProxyOn = true
            }
        }
        // SLUICE_REVIEW_COLLAPSED: every source folded, to check the source rows alone.
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_COLLAPSED"] != nil {
            defaults.set(["sub:RESIP", "sub:魔戒", "manual", "chains", "own"].joined(separator: "\n"), forKey: "nodes.collapsed")
        }
        // SLUICE_REVIEW_NO_INSPECTOR: the inspector left closed, to check its switch stays.
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_NO_INSPECTOR"] != nil { defaults.set(false, forKey: "nodes.inspector") }
        // One window for every shot, its size and appearance changed between them: a second window
        // would join the first one's toolbar family (one identifier), which AppKit keeps in step
        // and which throws when their items differ.
        // SLUICE_REVIEW_PANEL=<view>: the panel window on that view (`recent`, `active`, `dns`,
        // `clients`, `traffic`, `logs`) instead of the main window.
        let panelView = ProcessInfo.processInfo.environment["SLUICE_REVIEW_PANEL"].flatMap(RequestsViewKind.init(rawValue:))
        if let panelView { defaults.set(panelView.rawValue, forKey: RequestsViewKind.storageKey) }
        let root = panelView == nil ? AnyView(MainView().themeRoot()) : AnyView(PanelWindow().foregroundStyle(DS.ink))
        let controller = NSHostingController(rootView: root.defaultAppStorage(defaults).environment(core)
            .environment(\.locale, Locale(identifier: "zh_Hans_CN")))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func place(width: Double) {
            // Never under the window's minimum, as a real window: SwiftUI's (the sidebar, the
            // page's minimum and the inspector).
            // SLUICE_REVIEW_HEIGHT: a taller window, to see a page's lower rows.
            let height = ProcessInfo.processInfo.environment["SLUICE_REVIEW_HEIGHT"].flatMap(Double.init) ?? 760
            let minimum = controller.sizeThatFits(in: CGSize(width: 1, height: height)).width
            window.setContentSize(NSSize(width: max(width, minimum), height: height))
            // The screen with the menu bar, where people look; `main` can be another display.
            if let screen = NSScreen.screens.first {
                window.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.maxY - 40))
            }
        }
        place(width: 1300)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(2.5))
        if let liveTicks { for _ in 0..<6 { liveTicks(); RunLoop.main.run(until: Date().addingTimeInterval(1)) } }
        // SLUICE_REVIEW_SIDEBAR_FOCUS: keyboard focus in the sidebar, for its emphasised (blue) selection.
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_SIDEBAR_FOCUS"] != nil {
            func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
            if let sidebar = (window.contentView.map(views) ?? []).compactMap({ $0 as? NSTableView })
                .min(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }) {
                window.makeFirstResponder(sidebar)
                RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            }
        }
        // SLUICE_REVIEW_SWITCH=<rounds>: switch between the ⌘1–⌘5 pages (or SLUICE_REVIEW_SWITCH_ORDER,
        // raw values joined by commas) and print how long each switch takes to draw the sidebar's
        // row and then the page (a debug build: compare runs, not absolute numbers).
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_SWITCH"] != nil {
            let order: [Pane] = ProcessInfo.processInfo.environment["SLUICE_REVIEW_SWITCH_ORDER"].map { $0.split(separator: ",").compactMap { Pane(rawValue: String($0)) } } ?? [.policy, .nodes, .rule, .egressGuard, .activity]
            for round in 1...(ProcessInfo.processInfo.environment["SLUICE_REVIEW_SWITCH"].flatMap(Int.init) ?? 2) {
                for pane in order {
                    // The page is in the view tree (`PerformanceProbe.pageAppeared`), then drawn.
                    PerformanceProbe.lastAppeared = nil
                    let start = CACurrentMediaTime()
                    core.requestedPane = pane
                    // The frame that answers the click (the sidebar's row), then the page itself:
                    // the main window builds it after that frame (`MainView.selection`).
                    RunLoop.main.run(until: Date().addingTimeInterval(0.001))
                    window.displayIfNeeded()
                    let feedback = CACurrentMediaTime()
                    while PerformanceProbe.lastAppeared != pane.rawValue, CACurrentMediaTime() - start < 2 { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
                    window.contentView?.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let end = CACurrentMediaTime()
                    print("SWITCH", round, pane.rawValue, Int((end - start) * 1000), "ms: row drawn after", Int((feedback - start) * 1000))
                    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
                }
            }
            return
        }
        // SLUICE_REVIEW_SWITCH with SLUICE_REVIEW_PANEL: switch the panel's views in turn and print
        // how long each takes to be drawn.
        if let rounds = ProcessInfo.processInfo.environment["SLUICE_REVIEW_PANEL_SWITCH"].flatMap(Int.init), panelView != nil {
            for round in 1...rounds {
                for view in [RequestsViewKind.active, .dns, .clients, .traffic, .logs, .recent] {
                    PerformanceProbe.lastAppeared = nil
                    let start = CACurrentMediaTime()
                    core.requestedPanelView = view
                    while PerformanceProbe.lastAppeared != "panel.\(view.rawValue)", CACurrentMediaTime() - start < 2 { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
                    window.contentView?.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    print("PANEL-SWITCH", round, view.rawValue, Int((CACurrentMediaTime() - start) * 1000), "ms")
                    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                }
            }
            return
        }
        // SLUICE_REVIEW_SELECT=<row>: select that row, as a click would, to show what follows
        // (a subscription's inspector).
        if let index = ProcessInfo.processInfo.environment["SLUICE_REVIEW_SELECT"].flatMap(Int.init) {
            func table(in view: NSView) -> NSTableView? {
                if let table = view as? NSTableView, table.numberOfRows > index, table.tableColumns.count >= 3 { return table }
                return view.subviews.lazy.compactMap(table(in:)).first
            }
            if let table = window.contentView.flatMap(table(in:)) {
                // SLUICE_REVIEW_WIDTHS: select rows in turn and report the table's width after each,
                // which must not change (a changing width moves the selection's right end).
                if ProcessInfo.processInfo.environment["SLUICE_REVIEW_WIDTHS"] != nil {
                    var widths: [CGFloat] = []  // safe-area right × 1000 + the selected row view's right end
                    for row in [0, 2, 1, 3, 0, -1] {
                        if row < 0 { table.deselectAll(nil) } else { table.selectRowIndexes([row], byExtendingSelection: false) }
                        for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)); let rowView = table.selectedRow >= 0 ? table.rowView(atRow: table.selectedRow, makeIfNecessary: false) : nil
                            widths.append((table.enclosingScrollView?.safeAreaInsets.right ?? -1) * 1000 + (rowView.map { $0.convert($0.bounds, to: nil).maxX } ?? 0)) }
                    }
                    print("TABLE-WIDTHS", Set(widths).sorted())
                }
                // SLUICE_REVIEW_EXPAND=<row>: open that parent row first (a policy group).
                if let open = ProcessInfo.processInfo.environment["SLUICE_REVIEW_EXPAND"].flatMap(Int.init),
                   let outline = table as? NSOutlineView, let item = outline.item(atRow: open) {
                    outline.expandItem(item)
                    RunLoop.main.run(until: Date().addingTimeInterval(1))
                }
                table.selectRowIndexes([index], byExtendingSelection: false)
                RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            }
        }
        // SLUICE_REVIEW_CLICKS: click rows with real mouse events and log, frame by frame, every
        // geometry the selection's look depends on, to find what moves.
        if ProcessInfo.processInfo.environment["SLUICE_REVIEW_CLICKS"] != nil {
            NSApp.finishLaunching()
            func pump(_ seconds: Double) {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end {
                    if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
                    NSApp.updateWindows()
                }
            }
            func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
            func frame(_ v: NSView) -> NSRect { v.convert(v.bounds, to: nil) }
            func probe() -> String {
                let all = window.contentView.map(views) ?? []
                guard let table = all.compactMap({ $0 as? NSTableView }).first(where: { $0.tableColumns.count >= 3 }) else { return "no table" }
                let r = table.selectedRow
                let rowView = r >= 0 ? table.rowView(atRow: r, makeIfNecessary: false) : nil
                let scroll = table.enclosingScrollView
                let scroller = scroll?.verticalScroller
                let cols = table.tableColumns.map { Int($0.width.rounded()) }
                let splits = all.compactMap { $0 as? NSSplitView }.map { $0.subviews.map { Int(frame($0).width) } }
                let rv = rowView.map { "\(Int(frame($0).minX))..\(Int(frame($0).maxX))" } ?? "-"
                let sc = scroller.map { "\($0.isHidden ? "hid" : "vis") a\(String(format: "%.2f", $0.alphaValue)) w\(Int($0.frame.width))" } ?? "-"
                return "row=\(r) rowView=\(rv) table=\(Int(frame(table).width)) clip=\(Int(scroll.map { frame($0.contentView).width } ?? 0)) scroll=\(Int(scroll.map { frame($0).width } ?? 0)) scroller=\(sc) style=\(scroll?.scrollerStyle.rawValue ?? -1) cols=\(cols) splits=\(splits) key=\(window.isKeyWindow) fr=\(type(of: window.firstResponder as Any))"
            }
            pump(1.5)
            let all = window.contentView.map(views) ?? []
            NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); pump(0.5)
            if let table = all.compactMap({ $0 as? NSTableView }).first(where: { $0.tableColumns.count >= 3 }) {
                print("TABLE at \(frame(table)) rows \(table.numberOfRows)")
                for row in [1, 3, 0, 2, 1] {
                    let rect = table.rect(ofRow: row)
                    let point = table.convert(NSPoint(x: rect.midX / 2, y: rect.midY), to: nil)
                    print("CLICK row \(row)")
                    func event(_ type: NSEvent.EventType) -> NSEvent {
                        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                    }
                    // The table tracks the press until the release: the release waits in the queue.
                    NSApp.postEvent(event(.leftMouseUp), atStart: false)
                    window.sendEvent(event(.leftMouseDown))
                    var last = ""
                    let start = Date()
                    while Date().timeIntervalSince(start) < 1.2 {
                        pump(0.016)
                        let now = probe()
                        if now != last { print(String(format: "  +%.3f ", Date().timeIntervalSince(start)) + now); last = now }
                    }
                }
            }
        }
        // SLUICE_REVIEW_SCROLL=<points>: scroll the nodes table, to see what passes under the toolbar.
        if let offset = ProcessInfo.processInfo.environment["SLUICE_REVIEW_SCROLL"].flatMap(Double.init) {
            func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
            if let table = (window.contentView.map(views) ?? []).compactMap({ $0 as? NSTableView }).first(where: { $0.tableColumns.count >= 3 }),
               let clip = table.enclosingScrollView?.contentView {
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: clip.bounds.origin.y + offset))
                table.enclosingScrollView?.reflectScrolledClipView(clip)
                RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            }
        }
        for dark in [false, true] {
            NSApplication.shared.appearance = nil  // as the app: on the window only (ThemeRoot)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            defaults.set(dark ? "dark" : "light", forKey: "appearance")
            for width in [1300.0, 900.0] {
                place(width: width)
                RunLoop.main.run(until: Date().addingTimeInterval(1.5))
                // Live traffic kept flowing for every shot, dark ones too.
                if let liveTicks { for _ in 0..<3 { liveTicks(); RunLoop.main.run(until: Date().addingTimeInterval(1)) } }
                let name = "nodes-\(Int(width))\(dark ? "-dark" : "")"
                if !dark {
                    func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
                    for table in (window.contentView.map(views) ?? []).compactMap({ $0 as? NSTableView }) where table.tableColumns.count >= 3 {
                        print("ROW-HEIGHTS", table.rowSizeStyle.rawValue, table.effectiveRowSizeStyle.rawValue, (0..<min(table.numberOfRows, 6)).map { Int(table.rect(ofRow: $0).height) })
                        // Each disclosure triangle's centre against its row's centre (0 = centred).
                        var offsets: [String] = []
                        for row in 0..<min(table.numberOfRows, 6) {
                            guard let rowView = table.rowView(atRow: row, makeIfNecessary: false) else { continue }
                            for button in views(rowView).compactMap({ $0 as? NSButton }) where button.frame.width < 24 {
                                let mid = button.convert(NSPoint(x: 0, y: button.bounds.midY), to: rowView).y
                                offsets.append("r\(row):h\(Int(rowView.bounds.height)) off\(String(format: "%.1f", mid - rowView.bounds.midY))")
                            }
                        }
                        print("TRIANGLES", offsets)
                        print("COLUMNS", Int(table.bounds.width), table.tableColumns.filter { !$0.isHidden }.map { "\($0.title):\(Int($0.width))" })
                    }
                }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-x", "-o", "-l\(window.windowNumber)", folder.appendingPathComponent("\(name).png").path]
                try process.run()
                process.waitUntilExit()
            }
        }
        // SLUICE_REVIEW_HOLD=<seconds>: leave the window on screen, light and wide, to be used by hand.
        if let hold = ProcessInfo.processInfo.environment["SLUICE_REVIEW_HOLD"].flatMap(Double.init) {
            NSApplication.shared.appearance = nil
            // SLUICE_REVIEW_APPEARANCE=system|dark: left to the system (跟随系统), or dark; light by default.
            let chosen = ProcessInfo.processInfo.environment["SLUICE_REVIEW_APPEARANCE"] ?? "light"
            window.appearance = chosen == "system" ? nil : NSAppearance(named: chosen == "dark" ? .darkAqua : .aqua)
            defaults.set(chosen == "system" ? "system" : chosen == "dark" ? "dark" : "light", forKey: "appearance")
            place(width: 1300)
            // A test process runs no application event loop: hand the mouse and keyboard events to
            // the window ourselves, so its controls work.
            NSApp.finishLaunching()
            let end = Date().addingTimeInterval(hold)
            while Date() < end, window.isVisible {
                if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                NSApp.updateWindows()
            }
        }
    }
}

