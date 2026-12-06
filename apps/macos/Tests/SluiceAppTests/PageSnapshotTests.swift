import AppKit
import SwiftUI
import XCTest
import SluiceCodexShared
@testable import SluiceApp

/// Hosts every page in a real window (AppKit controls included) and compares each with its
/// baseline (`SnapshotBaseline`); SLUICE_ACTION_SNAPSHOTS also writes them to a folder.
final class PageSnapshotTests: XCTestCase {
    @MainActor func testPageSnapshots() throws {
        guard SnapshotBaseline.active else { return }
        if try SnapshotBaseline.runIsolated("PageSnapshotTests/testPageSnapshots", in: Self.self) { return }
        let restore = SnapshotBaseline.prepare()
        defer { restore() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try """
        [General]
        [Proxy]
        HK = trojan, 1.2.3.4, 443, password=x
        JP = trojan, 5.6.7.8, 443, password=x
        [Proxy Group]
        Proxy = select, HK, JP, DIRECT
        [Rule]
        GEOSITE,category-ads-all,REJECT
        GEOIP,PRIVATE,DIRECT,no-resolve
        DOMAIN-SUFFIX,browserleaks.com,Proxy
        DOMAIN-KEYWORD,google,Proxy
        DST-PORT,25,DIRECT
        PROCESS-BUNDLE,com.openai.chat,Proxy
        FINAL,Proxy
        """.write(to: config, atomically: true, encoding: .utf8)
        let suite = "PageSnapshots.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        defaults.set(false, forKey: "autoStart")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        // The whole-window preview mounts MainView, which enables automatic latency tests.
        // Treat the fixture nodes as already measured, so it neither probes the network nor
        // changes the following dark snapshots according to when those probes finish.
        core.automaticMeasuredAt = ["HK": .distantFuture, "JP": .distantFuture]
        // The IP card shows fixed answers, not this Mac's network: its addresses and the timing
        // of a real lookup made the activity page differ from run to run.
        core.ipLookup = { family in
            guard family == .ipv4 else { throw URLError(.cannotConnectToHost) }
            return PublicIPInfo(ip: "203.0.113.8", country: "美国", countryCode: "US", region: "加利福尼亚", regionCode: "CA", city: "圣何塞",
                                isp: "Example Networks", policy: "DIRECT", provider: "test")
        }
        // Three hours back, so “N 小时前” reads the same however long rendering takes.
        core.ipLookupTime = { Date(timeIntervalSinceNow: -3 * 3600) }
        core.localAddresses = { [LocalIPAddress(interface: "en0", address: "192.168.1.20", interfaceName: "Wi-Fi", interfaceSymbol: "wifi")] }
        // Nor this Mac's system proxy: the pages draw a Mac with none set.
        core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
        // Fixed times, so the log page draws the same on every run.
        core.appendLog(time: "09:41:00", level: "INFO", message: "HTTPS chatgpt.com:443 (ChatGPT) -> Proxy [DOMAIN-SUFFIX,chatgpt.com] via HK")
        core.appendLog(time: "09:41:01", level: "WARN", message: "dns: upstream 1.1.1.1 timed out, using 8.8.8.8")
        core.appendLog(time: "09:41:02", level: "INFO", message: "TCP 17.253.144.10:443 (com.apple.WebKit) -> DIRECT [GEOIP,PRIVATE] via DIRECT")
        core.appendLog(time: "09:41:03", level: "ERROR", message: "proxy HK: connection refused")
        core.appendLog(time: "09:41:04", level: "APP", message: "system proxy set to 127.0.0.1:7890")
        core.appendLog(time: "09:41:05", level: "DEBUG", message: "rule set refreshed: 25 rules")
        let draft = ConfigDraft()
        // Two earlier versions for the history window (the first is selected when it opens).
        // At fixed times of today, so the list draws the same on every run.
        let morning = Calendar.current.startOfDay(for: Date()).addingTimeInterval(9.5 * 3600)
        _ = ProfileHistory.record(previous: "[General]\nallow-lan = true\n", of: URL(fileURLWithPath: core.configPath), now: morning)
        _ = ProfileHistory.record(previous: "[General]\n", of: URL(fileURLWithPath: core.configPath), now: morning.addingTimeInterval(60))
        let filter = ProcessInfo.processInfo.environment["SLUICE_SNAPSHOT_FILTER"]
        let pageWidth = Double(ProcessInfo.processInfo.environment["SLUICE_SNAPSHOT_WIDTH"] ?? "") ?? 820
        let widthSuffix = pageWidth == 820 ? "" : "-width-\(Int(pageWidth))"
        func included(_ name: String) -> Bool {
            filter.map { $0.split(separator: ",").contains(Substring(name)) } ?? true
        }
        let pages: [(String, AnyView)] = [
            ("activity", AnyView(ActivityView(pane: .constant(.activity), nodesIntent: .constant(nil)))),
            // The route section as the page draws it, in the system grouped form (design-system.md 9.4).
            ("activity-route", AnyView(Form { ExitRouteCard(pane: .constant(.activity)) }.formStyle(.grouped)
                .frame(width: 820, alignment: .top))),
            // Every conclusion the page can draw, so states the fixture cannot reach are seen too.
            ("activity-conclusions", AnyView(Self.activityConclusions())),
            // The panel window's six views (design-system.md 3.3).
            ("requests", AnyView(PanelView(pinned: .recent))),
            ("requests-active", AnyView(PanelView(pinned: .active))),
            ("requests-dns", AnyView(PanelView(pinned: .dns))),
            ("requests-clients", AnyView(PanelView(pinned: .clients))),
            ("requests-traffic", AnyView(PanelView(pinned: .traffic))),
            ("policy", AnyView(PolicyView(draft: draft))),
            ("subscriptions", AnyView(SubscriptionsView())),
            ("nodes", AnyView(NodesView(intent: .constant(nil)))),
            ("rules", AnyView(RuleView())),
            ("rules-selection", AnyView(RuleView(previewSelection: [3, 4, 6]))),
            ("guard", AnyView(EgressGuardPage())),
            ("logs", AnyView(PanelView(pinned: .logs))),
            ("dns", AnyView(DNSView())),
            ("rule-sets", AnyView(RuleSetsView())),
            ("modules", AnyView(ModulesView())),
            ("scripts", AnyView(ScriptsView())),
            ("rewrite", AnyView(RewriteView(certificateState: { .missing }))),
            ("proxy-service", AnyView(ProxyServicePage())),
            ("profile", AnyView(ConfigView(draft: draft))),
            ("settings", AnyView(SettingsWindow())),
            // 设置 → 扩展 (the accounts' page until 2026-12-05). Not the extension installed on this
            // Mac, nor its token logs: no extension at a fixed path (shown on the page; /var/empty
            // holds nothing) and fixed usage at a fixed time.
            ("extensions", AnyView(Self.extensionsSettings(ExtensionsView(manager: CodexExtensionManager(root: URL(fileURLWithPath: "/var/empty/Sluice/Extensions/codex-desktop"), defaults: defaults),
                                                                          tokens: TokenUsageStore(events: [.codex: Self.tokenEvents()], now: Self.tokenNow)))
                                        .defaultAppStorage(Self.featuresOn(defaults)))),
            // The ChatGPT account in use past the alert line, with a roomier saved account to go to.
            ("extensions-quota", AnyView(Self.extensionsSettings(ExtensionsView(manager: CodexExtensionManager.preview(Self.codexNearLimit()),
                                                                                tokens: TokenUsageStore(events: [.codex: Self.tokenEvents()], now: Self.tokenNow)))
                                        .defaultAppStorage(Self.featuresOn(defaults)))),
            ("guard-editor", AnyView(EgressGuardEditor(entry: EgressGuardSettings.Entry(name: "chatgpt", domains: ["chatgpt.com"], expect: ["203.0.115.164/32"], route: true),
                                                       isNew: false, existing: [], save: { _, _ in }, cancel: {}))),
            // The 高级 group collapsed (as first opened) and opened by choosing one of its pages.
            ("sidebar", AnyView(Sidebar(pane: .constant(.activity), draft: draft).frame(width: 240, height: 620)
                                    .defaultAppStorage(Self.sidebarDefaults(expanded: false)))),
            ("sidebar-advanced", AnyView(Sidebar(pane: .constant(.dns), draft: draft).frame(width: 240, height: 620)
                                             .defaultAppStorage(Self.sidebarDefaults(expanded: false)))),
        ] + (SnapshotBaseline.retinaFolder == nil || pageWidth != 820 ? [] : [
            // The whole window, for review only (it shows this Mac's own network, so it is never
            // recorded or compared): the sidebar, the page and how they sit together.
            ("window", AnyView(MainView().frame(width: 1180, height: 760))),
        ])
        var geo = StructuredConfig.Rule(); geo.type = "GEOIP"; geo.value = "CN"; geo.policy = "DIRECT"; geo.options = "no-resolve"
        var ruleSet = StructuredConfig.Rule(); ruleSet.type = "RULE-SET"; ruleSet.policy = "Proxy"
        ruleSet.value = PublicRuleSet.all.first { $0.name == "OpenAI" }!.url
        var domain = StructuredConfig.Rule(); domain.type = "DOMAIN"; domain.policy = "Proxy"
        let members = try JSONDecoder().decode(PolicyGroup.self, from: Data(#"{"group":"境外","type":"select","selected":"出口","options":[{"name":"出口","latency_ms":309},{"name":"DIRECT","latency_ms":87}]}"#.utf8))
        var both = StructuredConfig.Rule(); both.type = "AND"; both.value = "((DOMAIN-SUFFIX,example.com),(DST-PORT,443))"; both.policy = "Proxy"
        let reset = Date().addingTimeInterval(7_000)
        let q = { (a: Double, b: Double) in [SavedAccountQuota(title: "五小时额度", remaining: a, resetsAt: reset, windowMinutes: 300),
                                           SavedAccountQuota(title: "周额度", remaining: b, resetsAt: reset, windowMinutes: 10_080)] }
        let list = AccountSummary(tool: .chatGPT, name: "ChatGPT", account: "aurora@example.com", detail: "Plus", quotas: q(93, 26),
                                  status: nil, busy: false,
                                  choices: [.init(id: "a", label: "aurora@example.com", enabled: false, plan: "plus", quotas: q(93, 26), current: true),
                                            .init(id: "b", label: "alex@example.com", enabled: true, plan: "plus", quotas: q(100, 85)),
                                            .init(id: "c", label: "team@example.com", enabled: true, plan: "team", quotas: [])],
                                  choose: { _ in })
        let sample = try JSONDecoder().decode(Connection.self, from: Data(#"{"id":3106,"time_ms":1794760469000,"network":"tcp","target":"157.255.4.39:443","src":"198.18.0.1:61896","policy":"自动切换 → HK 01","rule":"GEOIP-DAT,https://gh-proxy.com/geoip.dat|CN","outbound":"HK 01","process":"LemonMonitor","process_path":"/Applications/Tencent Lemon.app/Contents/Library/LoginItems/LemonMonitor.app/Contents/MacOS/LemonMonitor","pid":3187,"up":700,"down":100,"end_ms":1794760528000,"remote":"157.255.4.39:443","country":"CN","asn":4134,"peak_up":700,"peak_down":100,"rule_ms":2,"connect_ms":41}"#.utf8))
        _ = AppNames.client(name: sample.process, path: sample.processPath, ownRequest: false)
        let sheets: [(String, AnyView)] = [
            ("account-list", AnyView(AccountList(summary: list) {})),
            ("rule-domain", AnyView(RuleConfigSheet(rule: domain, isNew: true, policies: ["DIRECT", "REJECT", "Proxy", "HK"], groups: ["Proxy"]) { _, _ in nil })),
            ("group-members", AnyView(GroupMembersSheet(group: members, usage: "规则引用 3"))),
            ("rule-geoip", AnyView(RuleConfigSheet(rule: geo, isNew: true, policies: ["DIRECT", "REJECT", "Proxy", "HK"], groups: ["Proxy"]) { _, _ in nil })),
            ("rule-set", AnyView(RuleConfigSheet(rule: ruleSet, isNew: true, policies: ["DIRECT", "REJECT", "Proxy", "HK"], groups: ["Proxy"]) { _, _ in nil })),
            ("rule-and", AnyView(RuleConfigSheet(rule: both, isNew: false, policies: ["DIRECT", "REJECT", "Proxy", "HK"], groups: ["Proxy"]) { _, _ in nil })),
            ("status-colours", AnyView(VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    TogglePill(title: "系统代理", icon: "globe", on: true, toolbar: true) {}
                    TogglePill(title: "增强模式", icon: "shield.lefthalf.filled", on: true, toolbar: true) {}
                    TogglePill(title: "桌面卡片", icon: "rectangle.on.rectangle", on: false, toolbar: true) {}
                    TogglePill(title: "系统代理", icon: "globe", on: true, warning: true, toolbar: true) {}
                }
                HStack(spacing: 10) {
                    TogglePill(title: "桌面卡片", icon: "rectangle.on.rectangle", on: true) {}
                    Button("保存当前账号") {}.glassButton()
                    Button("刷新状态") {}.glassButton()
                }
                HStack(spacing: 10) {
                    StatusBadge(text: "已开启", tone: DS.accent); StatusBadge(text: "出口已验证", tone: DS.ok)
                    StatusBadge(text: "终身授权", tone: DS.violet); StatusBadge(text: "127.0.0.1:6170")
                    StatusBadge(text: "需要更新", tone: DS.warn); StatusBadge(text: "1 处泄漏", tone: DS.fail)
                }
            }.padding(24).frame(width: 760, alignment: .leading))),
            ("status-orbs", AnyView(Self.statusOrbs())),
            ("notices", AnyView(Self.notices())),
            ("quota-alert-editor", AnyView(Self.quotaAlertEditors())),
            ("reorder-drag", AnyView(Self.reorderDrag())),
            ("loading", AnyView(VStack(alignment: .leading, spacing: 20) {
                LoadingRows(label: "正在加载规则…", rows: 5).frame(width: 760).glass()
                LoadingCards(label: "正在读取策略组…", count: 3).frame(width: 860)
            }.padding(24).background(DS.sheet))),
            ("events", AnyView(Self.eventList())),
            ("guide", AnyView(GuideWindow().frame(width: 420, height: 640))),
            ("interaction-states", AnyView(Self.interactionStates())),
            ("tokens-hover-late", AnyView(TokenUsageSection(tool: .codex, report: Self.tokenReport(), loading: false, previewHover: 2).frame(width: 820).padding(20))),
            ("tokens-hover-early", AnyView(TokenUsageSection(tool: .codex, report: Self.tokenReport(), loading: false, previewHover: 26).frame(width: 820).padding(20))),
            ("policy-flow", AnyView(PolicyFlowCanvas(layout: Self.flow(), focus: .constant(nil)).padding(32).frame(width: 1180, height: 640, alignment: .topLeading))),
            ("policy-flow-focus", AnyView(PolicyFlowCanvas(layout: Self.flow(), focus: .constant("出口")).padding(32).frame(width: 1180, height: 640, alignment: .topLeading))),
            ("settings-general", AnyView(SettingsPaneContent(pane: .general).frame(width: 720, height: 620))),
            ("settings-network", AnyView(SettingsPaneContent(pane: .network).frame(width: 720, height: 620))),
            ("settings-appearance", AnyView(SettingsPaneContent(pane: .appearance).frame(width: 720, height: 620))),
            ("settings-places", AnyView(SettingsPaneContent(pane: .places).frame(width: 720, height: 620))),
            ("group-types", AnyView(SheetChoiceList(choices: GroupConfigSheet.typeChoices, selection: "url-test") { _ in }.background(DS.sheet))),
            ("traffic-1", AnyView(Self.traffic(1))), ("traffic-2", AnyView(Self.traffic(2))), ("traffic-3", AnyView(Self.traffic(3))),
            ("traffic-4", AnyView(Self.traffic(4))), ("traffic-6", AnyView(Self.traffic(6))),
            ("live-traffic-narrow", AnyView(Self.liveTraffic(width: 320))),
            ("live-traffic", AnyView(Self.liveTraffic(width: 336))),
            ("live-traffic-wide", AnyView(Self.liveTraffic(width: 480))),
            ("profile-history", AnyView(ProfileHistorySheet())),
            ("new-profile", AnyView(NewProfileSheet())),
            ("node-scope", AnyView(NodeScopeSheet(profile: "base"))),
            ("problem-notice", AnyView(ProblemNoticeView(notice: ProblemNotice(id: UUID(), notice: NoticeCatalog.notice(for: CoreProblem(code: "network.restore_failed", raw: "networksetup exited 1"))), dismiss: {}, showLogs: {}))),
            ("proxy-chain", AnyView(ProxyChainEditor(group: StructuredConfig.Group(), path: core.configPath, snapshot: core.readConfig(), originalName: nil))),
            ("profile-entry", AnyView(ProfileConfigEntrySheet(request: ProfilePageEdit(section: "URL Rewrite", line: nil, snapshot: core.readConfig(), path: core.configPath), title: "URL 重写") { _ in nil })),
            ("dns-general", AnyView(DNSGeneralSheet(request: ProfilePageEdit(section: "General", line: nil, snapshot: core.readConfig(), path: core.configPath)) {})),
            ("rewrite-mitm", AnyView(RewriteMitmSheet(request: ProfilePageEdit(section: "MITM", line: nil, snapshot: core.readConfig(), path: core.configPath)) {})),
            ("profile-name", AnyView(ProfileNameSheet(action: .duplicate("base")) { _ in })),
            ("module-args", AnyView(ModuleArgumentsSheet(entry: ModuleEntry(name: "示例模块", location: "https://example.test/a.sgmodule", arguments: [("key", "value")]), status: nil) { _ in })),
            ("add-module", AnyView(AddModuleSheet(existing: []) { _ in })),
            ("add-subscription", AnyView(AddSubscriptionSheet())),
            ("add-node", AnyView(AddNodeSheet())),
            ("add-external-node", AnyView(ExternalNodeSheet(node: ExternalNode(name: "我的工具", exec: "/usr/local/bin/tool", args: "-c /Users/me/tool.json", port: 7890)))),
            ("group-new", AnyView(GroupConfigSheet(group: StructuredConfig.Group(), isNew: true, policies: ["DIRECT", "REJECT", "Proxy", "HK"]) { _ in nil })),
            ("group-editor-members", AnyView(GroupConfigSheet(group: { var group = StructuredConfig.Group(); group.name = "Proxy"; group.type = "select"
                group.members = ["HK", "DIRECT", "REJECT", "Proxy"]; return group }(), isNew: false, policies: ["DIRECT", "REJECT", "Proxy", "HK"]) { _ in nil })),
            ("batch-edit", AnyView(ConfigBatchEditSheet(section: "Rule", count: 3, policies: ["DIRECT", "Proxy"]) { _ in nil })),
            ("diagnostics", AnyView(SendDiagnosticsSheet())),
            ("request-detail", AnyView(RequestInspector(row: DashboardRequest(sample), active: false, filter: { _ in }).frame(width: 980, height: 430))),
            ("guard-options-full", AnyView(EgressGuardView().frame(width: 820).padding(20))),
            ("guard-udp-choice", AnyView(VStack(alignment: .leading, spacing: 10) {
                Text("UDP 与 HTTP/3").font(DS.body)
                GuardUDPModePicker(mode: .constant(.quic))
                Text("UDP 出口独立验证，与 TCP 不一致时拦截").font(DS.footnote).foregroundStyle(DS.ink3)
            }.frame(width: 380).padding(20))),
            ("guard-protocols", AnyView(Self.guardProtocols(width: 520))),
            ("guard-protocols-narrow", AnyView(Self.guardProtocols(width: 300))),
            ("guard-protocols-legacy", AnyView(GuardProtocolSummary(mode: .block,
                nodes: [GuardStatus.Node(node: "旧版内核", state: "verified", allowed: true, ips: ["203.0.113.9"], checkedMs: nil, error: nil)],
                ech: L("运行后显示内核的 ECH 策略")).frame(width: 380).padding(20))),
            ("guard-quic", AnyView(EgressGuardEditor(entry: Self.quicEntry(), isNew: false, existing: ["claude"], guardsMail: false, save: { _, _ in }, cancel: {}))),
            ("guard-claude", AnyView(EgressGuardEditor(entry: EgressGuardPreset.builtIn.first { $0.id == "claude" }!.entry(policy: "Proxy", expect: ["203.0.113.0/28"]),
                                                       isNew: false, existing: ["claude"], guardsMail: false, save: { _, _ in }, cancel: {}))),
        ]
        for dark in [false, true] {
        // The app's own appearance too, not only the window's: dark cards and controls take
        // their matte look from it (`InterfaceTheme.current`), as they do in the running app.
        NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        for (name, sheet) in sheets where included(name) {
            let host = NSHostingView(rootView: sheet.environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "zh_Hans_CN")).foregroundStyle(DS.ink).tint(DS.accent).background(DS.sheet).transaction(SnapshotBaseline.still))
            let window = SnapshotBaseline.window(width: 860, height: 640)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            SnapshotBaseline.settle(host)
            XCTAssertFalse(core.isMeasuringLatency, "snapshot fixtures must not start network probes")
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try SnapshotBaseline.check(bitmap, name: "sheet-\(name)\(dark ? "-dark" : "")")
            SnapshotBaseline.liveCapture(window, name: "sheet-\(name)\(dark ? "-dark" : "")")
            window.contentView = nil
        }
        }
        for dark in [false, true] {
        // The app's own appearance too, not only the window's: dark cards and controls take
        // their matte look from it (`InterfaceTheme.current`), as they do in the running app.
        NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        for (name, page) in pages where included(name) {
            let host = NSHostingView(rootView: page.environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "zh_Hans_CN")).foregroundStyle(DS.ink).tint(DS.accent).background(DS.page).transaction(SnapshotBaseline.still))
            let window = SnapshotBaseline.window(width: name == "settings" ? max(860, pageWidth) : pageWidth, height: 640)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            SnapshotBaseline.settle(host)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try SnapshotBaseline.check(bitmap, name: "page-\(name)\(widthSuffix)\(dark ? "-dark" : "")", compare: name != "window")
            SnapshotBaseline.liveCapture(window, name: "page-\(name)\(widthSuffix)\(dark ? "-dark" : "")")
            window.contentView = nil
        }
        }
    }

    static func quicEntry() -> EgressGuardSettings.Entry {
        var entry = EgressGuardPreset.builtIn.first { $0.id == "claude" }!.entry(policy: "Proxy", expect: ["203.0.113.0/28"])
        entry.udpMode = .quic
        return entry
    }

    static func guardProtocols(width: CGFloat) -> some View {
        var nodes: [GuardStatus.Node] = []
        for (name, capability, state) in [("已验证出口", "supported", "verified"), ("HTTP 节点", "unsupported", "unchecked"),
                                          ("出口不一致", "supported", "mismatch"), ("暂时不可用", "supported", "failed")] {
            var node = GuardStatus.Node(node: name, state: "verified", allowed: true, ips: ["203.0.113.9"], checkedMs: nil, error: nil)
            node.udpCapability = capability
            node.udpExit = GuardUDPExit(state: state)
            nodes.append(node)
        }
        return GuardProtocolSummary(mode: .quic, nodes: nodes, ech: GuardPrivacyText.ech("proxy_https")).frame(width: width).padding(20)
    }

    /// The activity page's conclusion in each state `ActivitySummary` can reach.
    @MainActor static func activityConclusions() -> some View {
        func facts(_ state: Core.State, _ change: (inout ActivitySummary.Facts) -> Void = { _ in }) -> ActivitySummary.Facts {
            var f = ActivitySummary.Facts(state: state, takingOver: true, takeoverTitle: "系统代理", hasNodes: true, network: .allFine,
                                          mode: "规则判定", exit: "HK", profile: "Default", listening: "HTTP 7890 · SOCKS5 7891")
            change(&f)
            return f
        }
        let cases: [ActivitySummary.Facts] = [
            facts(.running),
            facts(.running) { $0.takingOver = false },
            facts(.stopped) { $0.takingOver = false },
            facts(.stopped) { $0.takingOver = false; $0.hasNodes = false },
            facts(.running) { $0.problems = [("订阅“机场 A”将在 3 天后到期", false)] },
            facts(.running) { $0.attention = ["订阅“机场 B”3 天后到期"] },
            facts(.running) { $0.network = .make(running: true, path: NetworkPathTests.path(verdict: .init(layer: .internet, state: .failed), code: .internetSilent), connectivity: nil, link: true) },
            facts(.running) { $0.network = .make(running: true, path: NetworkPathTests.path(verdict: .init(layer: .exit, state: .failed), code: .timeout, node: "HK 01"), connectivity: nil, link: true) },
            facts(.stopped) { $0.takingOver = false; $0.network = .make(running: false, path: nil, connectivity: nil, link: false) },
            facts(.running) { $0.network = .make(running: true, path: NetworkPathTests.path(verdict: .init(layer: .internet, state: .unknown)), connectivity: nil, link: true) },
            facts(.stopped) { $0.proxyWithoutCore = true },
            facts(.failed("端口 7890 已被其他程序占用")),
        ]
        return VStack(alignment: .leading, spacing: 28) {
            ForEach(cases.indices, id: \.self) { index in
                ConclusionHeader(summary: ActivitySummary.make(cases[index])) { EmptyView() }
            }
        }
        .padding(DS.gutter).frame(width: 820, alignment: .leading)
    }

    /// The activity hero's state mark in every state, each in a hero card beside its title, and the
    /// egress guard's mark: one image shows whether the states tell apart in both appearances.
    static func statusOrbs() -> some View {
        let states: [(Core.State, String, HeroTone)] = [(.running, "运行中", .violet), (.starting, "正在启动", .graphite),
                                                        (.stopped, "已停止", .graphite), (.failed("内核退出"), "启动失败", .red)]
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                ForEach(states.indices, id: \.self) { index in
                    HStack(spacing: 14) {
                        StatusOrb(state: states[index].0)
                        Text(states[index].1).font(DS.display)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .heroCard(states[index].2)
                }
                HStack(spacing: 14) {
                    StatusOrb(state: .stopped, attention: true)
                    Text("代理未运行").font(DS.display)
                }
                .frame(maxWidth: .infinity, alignment: .leading).heroCard(.graphite)
            }
            HStack(spacing: 14) {
                HStack(spacing: 14) {
                    StateOrb(symbol: "lock.shield.fill", tone: DS.ok, pulsing: true)
                    Text("守护中").font(DS.display)
                }
                .frame(maxWidth: .infinity, alignment: .leading).heroCard(.graphite)
                HStack(spacing: 14) {
                    StateOrb(symbol: "exclamationmark.shield.fill", tone: DS.fail)
                    Text("出口异常").font(DS.display)
                }
                .frame(maxWidth: .infinity, alignment: .leading).heroCard(.graphite)
                HStack(spacing: 14) {
                    StateOrb(symbol: "lock.shield", tone: DS.ink3)
                    Text("未守护").font(DS.display)
                }
                .frame(maxWidth: .infinity, alignment: .leading).heroCard(.graphite)
            }
        }
        .padding(24).frame(width: 1180, alignment: .leading)
    }

    /// Two saved ChatGPT accounts: the one in use nearly out of its five-hour quota.
    static func codexNearLimit() -> CodexSnapshot {
        // The page judges against the real clock, so the windows reset from now.
        let now = Date()
        func account(_ id: String, _ email: String, session: Double, week: Double) -> CodexAccount {
            var account = CodexAccount(id: id, label: email, email: email, workspace: id, plan: "plus")
            account.usage = [CodexQuota(name: "primary", usedPercent: session, windowMinutes: 300, resetsAt: now.addingTimeInterval(5_430)),
                             CodexQuota(name: "secondary", usedPercent: week, windowMinutes: 10_080, resetsAt: now.addingTimeInterval(300_000))]
            account.checkedAt = tokenNow.addingTimeInterval(-120)
            return account
        }
        return CodexSnapshot(accounts: [account("a", "aurora@example.com", session: 93, week: 41),
                                        account("b", "alex@example.com", session: 12, week: 30)],
                             currentID: "a", desktopRunning: true, credentialWarning: nil)
    }

    /// The bell's event list with the kinds of events people meet: a quota alert, a leak, a core
    /// that ended, an action that failed, a subscription update and a status line.
    @MainActor static func eventList() -> some View {
        let events = AppEvents()
        let at = tokenNow
        _ = events.post(NoticeCatalog.proxyListening(http: "127.0.0.1:6252", socks: "127.0.0.1:6253"), now: at.addingTimeInterval(-3_600))
        _ = events.post(NoticeCatalog.subscriptionUpdated("RESIP", summary: "28 个节点", leftOut: false), now: at.addingTimeInterval(-1_800))
        _ = events.post(NoticeCatalog.actionFailed("更新订阅", raw: "connect to sub.example.com:443: timed out"), now: at.addingTimeInterval(-900))
        _ = events.post(NoticeCatalog.coreExited(status: 1), now: at.addingTimeInterval(-600))
        _ = events.post(NoticeCatalog.guardLeak(app: "Codex", guard: "ChatGPT", remote: "103.252.115.53:443", enhanced: false, key: "chatgpt.codex"), now: at.addingTimeInterval(-300))
        let advice = ClaudeQuotaAdvice(account: "a", window: .session, used: 82, resetsAt: at.addingTimeInterval(8_040), target: "b", targetRemaining: 64)
        let text = ClaudeQuotaWatch.text(advice, label: { $0 == "a" ? "alex@example.com" : "team@example.com" }, now: at)
        _ = events.post(NoticeCatalog.claudeQuota(title: text.title, reason: text.hint, exhausted: false, key: advice.identity), now: at)
        return AppEventsView(events: events, showLogs: {}).fixedSize(horizontal: true, vertical: false).padding(12).background(DS.sheet)
    }

    /// A drag in the middle: two rows picked up together (faded), the slot open where they would
    /// land, with its insertion line, and the image under the pointer.
    static func reorderDrag() -> some View {
        let rows = ["DOMAIN-SUFFIX  apple.com", "DOMAIN-SUFFIX  icloud.com", "DOMAIN-KEYWORD  google",
                    "GEOIP  CN", "RULE-SET  OpenAI", "FINAL"]
        let state = ReorderState(dragging: [2, 3], gap: 5)
        return HStack(alignment: .top, spacing: 24) {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, title in
                    HStack { Text(verbatim: "\(index + 1)").font(DS.codeSmall).foregroundStyle(DS.ink3).frame(width: 24, alignment: .leading)
                        Text(verbatim: title).font(DS.code); Spacer() }
                        .padding(.horizontal, 12).frame(height: 30)
                        .background(index % 2 == 1 ? DS.zebra : .clear)
                        .reorderRow(list: "preview", id: index + 1, index: index, count: rows.count, state: .constant(state), accepts: true,
                                    moving: nil, allows: { _, _ in true }, perform: { _, _ in false },
                                    preview: { _ in ReorderPreview(title: "", count: 0) })
                }
            }
            .frame(width: 420).glass()
            ReorderPreview(title: "DOMAIN-SUFFIX,icloud.com", count: 2)
        }
        .padding(24).background(DS.sheet)
    }

    /// The alert line's popover: on at 90%, on at 82% under the pointer, and off (the line kept).
    static func quotaAlertEditors() -> some View {
        HStack(alignment: .top, spacing: 20) {
            QuotaAlertEditor(threshold: .constant(90), storageKey: "snapshot.quota", changed: {})
            QuotaAlertEditor(threshold: .constant(82), storageKey: "snapshot.quota", changed: {}).environment(\.previewHover, true)
            QuotaAlertEditor(threshold: .constant(0), storageKey: "snapshot.quota", changed: {})
        }
        .background(DS.sheet).environment(\.onCard, true)
        .padding(20)
    }

    /// The in-page notices in their real uses: a quota near its line and used up (accounts page),
    /// a partial guard (guard page), a failure with a close button and a sign-in wait.
    static func notices() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ClaudeQuotaNotice(advice: ClaudeQuotaAdvice(account: "a", window: .session, used: 82, resetsAt: tokenNow.addingTimeInterval(8_040),
                                                        target: "b", targetRemaining: 64),
                              label: { $0 == "a" ? "alex@example.com" : "team@example.com" }, switchAccount: {}, now: tokenNow)
            ClaudeQuotaNotice(advice: ClaudeQuotaAdvice(account: "a", window: .week, used: 100, resetsAt: tokenNow.addingTimeInterval(200_000),
                                                        target: nil, targetRemaining: nil),
                              label: { _ in "alex@example.com" }, switchAccount: nil, now: tokenNow)
            Notice(tone: DS.warn, icon: "exclamationmark.shield", title: "出口守护部分生效",
                   detail: "未开启增强模式：不读取系统代理的程序会绕开守护，只能事后发现") {
                Button("开启增强模式") {}.glassButton(prominent: true)
            }
            Notice(tone: DS.fail, icon: "exclamationmark.triangle", title: "扩展操作未完成", detail: "无法写入扩展目录：权限不足") {
                Button("关闭") {}.glassButton()
            }
            Notice(tone: DS.info, icon: "person.crop.circle", title: "请在 Claude 完成登录", detail: "登录后自动读取邮箱、套餐和额度") {
                Button("取消等待") {}.glassButton()
            }
        }
        .padding(24).frame(width: 860, alignment: .leading)
    }

    /// Every control and tappable surface at rest and under the pointer, side by side: hover is
    /// the feedback a still image of a page never shows.
    static func interactionStates() -> some View {
        func set(_ hover: Bool) -> some View {
            VStack(alignment: .leading, spacing: 16) {
                Text(hover ? "悬停" : "静止").font(DS.bodyStrong).foregroundStyle(DS.ink3)
                HStack(spacing: 10) {
                    Button("添加订阅") {}.glassButton(prominent: true)
                    Button("编辑") {}.glassButton()
                    Button {} label: { Image(systemName: "arrow.triangle.2.circlepath") }.buttonStyle(RoundIconStyle())
                    Menu("排序") { Button("默认") {} }.glassMenu()
                }
                HStack(spacing: 16) {
                    Button("查看规则") {}.inlineLink()
                    Button("全部清除") {}.inlineLink(faint: true)
                    Button {} label: { Image(systemName: "ellipsis") }.buttonStyle(MoreIconStyle())
                }
                Button {} label: {
                    HStack(spacing: 10) {
                        IconTile(symbol: "square.and.pencil", size: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自定义").font(DS.body)
                            Text("自定义应用与域名").font(DS.footnote).foregroundStyle(DS.ink3)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(DS.footnote).foregroundStyle(DS.ink3)
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading).glass()
                }
                .buttonStyle(TileButtonStyle())
                VStack(spacing: 0) {
                    Button {} label: {
                        HStack(spacing: 12) {
                            ThemedGlyph(symbol: "globe.asia.australia", tint: DS.teal, size: 24)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("默认出口").font(DS.footnote).foregroundStyle(DS.ink2)
                                Text("HK").font(DS.bodyStrong)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(DS.footnote).foregroundStyle(DS.ink3)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12).contentShape(Rectangle())
                    }
                    .buttonStyle(RowButtonStyle())
                }
                .padding(8).glass()
            }
            .environment(\.previewHover, hover)
            .frame(width: 360, alignment: .leading)
        }
        return HStack(alignment: .top, spacing: 32) { set(false); set(true) }.padding(24)
    }

    /// The token charts' "now": a fixed day, so their dates and columns are the same every day.
    static let tokenNow = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 15))!

    /// Thirty days of Codex usage up to `tokenNow`, four models a day.
    /// 设置 → 扩展 as the settings window lays it out, with the given accounts view.
    static func extensionsSettings(_ accounts: ExtensionsView) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.sectionGap) {
                OptionalFeatureSettings()
                accounts
            }
            .padding(.horizontal, DS.gutter).padding(.top, 4).padding(.bottom, DS.gutter)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A sidebar's own remembered state, fresh for each render.
    static func sidebarDefaults(expanded: Bool) -> UserDefaults {
        let defaults = UserDefaults(suiteName: "PageSnapshots.sidebar.\(UUID().uuidString)")!
        defaults.set(expanded, forKey: Sidebar.advancedExpandedKey)
        return defaults
    }

    /// Both optional features on, in the test's own defaults (设置 → 扩展).
    static func featuresOn(_ defaults: UserDefaults) -> UserDefaults {
        for feature in OptionalFeature.allCases { defaults.set(true, forKey: feature.key) }
        return defaults
    }

    static func tokenEvents() -> [TokenEvent] {
        (0..<30).flatMap { day -> [TokenEvent] in
            let date = Calendar.current.date(byAdding: .day, value: -day, to: tokenNow)!
            return ["gpt-6.1-sol", "gpt-5.8-sol", "gpt-6-astra", "gpt-5.5"].enumerated().map { index, model in
                TokenEvent(date: date, source: "Codex Desktop", model: model, account: nil, id: nil,
                           counts: TokenCounts(input: 100_000 * (index + 1), cacheRead: 2_000_000 * ((day % 5) + 1), cacheWrite: 0, output: 50_000))
            }
        }
    }

    static func tokenReport() -> TokenReport {
        TokenReport.make(tokenEvents(), tool: .codex, now: tokenNow, calendar: .current) { _ in nil }
    }

    /// Populated traffic must fit a half-width dashboard card, including its footer.
    static func liveTraffic(width: CGFloat) -> some View {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let history: [TrafficRatePoint] = (0..<60).map { (i: Int) -> TrafficRatePoint in
            let up = Double(2 + (i % 9)) * 1024.0
            let down = Double(8 + (i % 17)) * 1024.0
            return TrafficRatePoint(time: time.addingTimeInterval(Double(i)), up: up, down: down)
        }
        return TrafficCard(up: DisplayedRate(), down: DisplayedRate(), history: history,
                           totalUp: 22 * 1024 * 1024, totalDown: 76 * 1024 * 1024,
                           topApp: ("TencentMeeting", 2560), proxyShare: 0)
            .frame(width: width)
    }

    /// The subscription traffic card's content for `count` subscriptions, at the card's size.
    static func traffic(_ count: Int) -> some View {
        let names = ["RESIP", "测试", "魔戒", "工作", "备用", "家里"]
        let items = (0..<count).map { index -> SubscriptionTrafficLayout.Item in
            let json = #"{"group":"\#(names[index])","url":"x","download":\#(UInt64(index + 1) * 60_000_000_000),"total":200000000000,"node_count":3}"#
            let status = try? JSONDecoder().decode(SubscriptionStatus.self, from: Data(json.utf8))
            return .init(name: names[index], status: index == 2 ? nil : status, today: UInt64(index + 1) * 170_000_000,
                         week: [1, 3, 2, 5, 4, 6, 7].map { UInt64($0) * 40_000_000 })
        }
        return DashboardCard(title: "订阅流量", icon: "chart.bar.xaxis", tint: DS.violet, note: "今日 · 1 GB") {
            SubscriptionTrafficLayout(items: items)
        }
        .frame(width: 520, height: DS.dashboardCardHeight).padding(20)
    }

    static func flow() -> PolicyFlowLayout {
        let nodes = ["美国 Verizon · 主线 AnyTLS", "美国 Verizon · 备用 AnyTLS"]
        let groups: [(name: String, type: String, members: [String])] = [
            ("境内", "select", ["DIRECT", "出口"]), ("境外", "select", ["出口", "DIRECT"]), ("默认", "select", ["出口", "DIRECT"]),
            ("出口", "select", ["自动"] + nodes), ("自动", "url-test", nodes + ["HK 01", "HK 02", "JP 01", "SG 01"])]
        var rules: [(number: Int, type: String, policy: String)] = []
        for i in 1...4 { rules.append((i, i < 3 ? "GEOSITE" : "GEOIP", "境内")) }
        for i in 5...23 { rules.append((i, i < 10 ? "DOMAIN-SUFFIX" : "IP-CIDR", "DIRECT")) }
        for i in 24...26 { rules.append((i, "DOMAIN-SET", "境外")) }
        rules.append((27, "FINAL", "默认"))
        return PolicyFlowLayout(groups: groups, rules: rules)
    }
}
