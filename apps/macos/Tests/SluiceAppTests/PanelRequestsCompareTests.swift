import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// Renders the panel's request view (最近) offscreen with a fixed feed: many rows, long host
/// names, refused and failed requests, a selected row in the inspector, for before-and-after
/// review of the table sample page. Not a real window: no toolbar, no
/// system glass, no inactive state; those are looked at in the test VM.
/// `SLUICE_PANEL_COMPARE=<folder>` writes `<case>-<width>[-dark].png` there.
final class PanelRequestsCompareTests: XCTestCase {
    struct Case {
        let name: String
        var running = true
        var loaded = true
        var rows = true
        /// The request the inspector shows (`recent:<id>`), nil for none.
        var selected: Int?
        var widths: [CGFloat] = [680, 1100, 1500]
    }

    static let cases: [Case] = [
        Case(name: "1-data", selected: nil, widths: [680, 820, 1100, 1500]),
        Case(name: "2-select-geoip", selected: 108, widths: [1100]),
        Case(name: "3-select-ruleset", selected: 103, widths: [1100]),
        Case(name: "4-select-final", selected: 101, widths: [1100]),
        Case(name: "5-select-refused", selected: 105, widths: [1100]),
        Case(name: "6-select-failed", selected: 104, widths: [1100]),
        Case(name: "7-select-removed-group", selected: 110, widths: [1100]),
        Case(name: "8-empty", rows: false, widths: [1100]),
        Case(name: "9-loading", loaded: false, rows: false, widths: [1100]),
        Case(name: "10-stopped", running: false, rows: false, widths: [1100]),
    ]

    /// One recorded request as the core reports it (`GET /v1/connections`).
    static func request(_ id: Int, _ target: String, rule: String, policy: String, outbound: String, process: String,
                        network: String = "https", up: Int = 0, down: Int = 0, ms: Int = 840, open: Bool = false,
                        notes: String = "", remote: String? = "203.0.113.7:443", country: String? = "HK") -> String {
        let start = 1_765_000_000_000 + id * 1_700
        let end = open ? "" : #","end_ms":\#(start + ms)"#
        let place = remote.map { #","remote":"\#($0)""# } ?? ""
        let region = country.map { #","country":"\#($0)","asn":4134"# } ?? ""
        let rates = open ? #","rate_up":1200,"rate_down":483000"# : ""
        return #"{"id":\#(id),"time_ms":\#(start),"network":"\#(network)","target":"\#(target)","src":"127.0.0.1:5\#(id)","#
            + #""policy":"\#(policy)","rule":"\#(rule)","outbound":"\#(outbound)","process":"\#(process)","pid":\#(400 + id),"#
            + #""up":\#(up),"down":\#(down),"peak_up":2048,"peak_down":91000,"rule_ms":2,"connect_ms":38\#(end)\#(place)\#(region)\#(rates),"#
            + #""notes":[\#(notes)]}"#
    }

    static let feed: [String] = {
        let geoip = "GEOIP-DAT,https://gh-proxy.example.net/https://github.com/Loyalsoldier/geoip/releases/latest/download/geoip.dat|CN"
        var rows = [
            request(101, "telemetry.long-subdomain.region-1.service.example-analytics-platform.com:443", rule: "FINAL", policy: "Proxy", outbound: "HK",
                    process: "Safari", up: 3_210, down: 48_221),
            request(102, "chatgpt.com:443", rule: "DOMAIN-SUFFIX,chatgpt.com", policy: "Proxy", outbound: "HK", process: "ChatGPT",
                    up: 81_002, down: 2_340_118, open: true),
            request(103, "gateway.icloud.com:443", rule: "RULE-SET,https://rules.example.net/surge/Apple.list", policy: "DIRECT", outbound: "DIRECT",
                    process: "Mail", up: 4_100, down: 120_400, remote: "17.248.1.2:443", country: "US"),
            request(104, "api.example.org:443", rule: "DOMAIN-KEYWORD,example", policy: "Proxy", outbound: "JP", process: "curl",
                    notes: #"{"kind":"rule","node":"Proxy","detail":"DOMAIN-KEYWORD,example"},{"kind":"failed","node":"JP","ms":5012,"detail":"connection refused"}"#,
                    remote: nil, country: nil),
            request(105, "ads.doubleclick.net:443", rule: "GEOSITE,category-ads-all", policy: "REJECT", outbound: "REJECT", process: "Google Chrome",
                    notes: #"{"kind":"rejected"}"#, remote: nil, country: nil),
            request(106, "17.253.144.10:443", rule: "GEOIP,PRIVATE", policy: "DIRECT", outbound: "DIRECT", process: "com.apple.WebKit.Networking",
                    network: "tcp", up: 900, down: 1_200, remote: "17.253.144.10:443", country: "US"),
            request(107, "stun.l.google.com:19302", rule: "DST-PORT,19302", policy: "DIRECT", outbound: "DIRECT", process: "Google Chrome",
                    network: "udp", up: 212, down: 180, open: true),
            request(108, "www.baidu.com:443", rule: geoip, policy: "DIRECT", outbound: "DIRECT", process: "Safari",
                    up: 2_400, down: 88_000, remote: "110.242.68.3:443", country: "CN"),
            request(109, "pixel.tracking.example.com:443", rule: "DOMAIN,pixel.tracking.example.com", policy: "REJECT", outbound: "REJECT",
                    process: "Safari", notes: #"{"kind":"rejected"}"#, remote: nil, country: nil),
            request(110, "music.example.jp:443", rule: "PROCESS-BUNDLE,com.example.music", policy: "Streaming", outbound: "JP",
                    process: "Music", up: 1_800, down: 9_400_000),
        ]
        // Ordinary rows, so the table scrolls and the counts are a busy panel's.
        let hosts = ["github.com", "api.github.com", "objects.githubusercontent.com", "www.google.com", "fonts.gstatic.com",
                     "update.code.visualstudio.com", "registry.npmjs.org", "static.example.cn"]
        for i in 0..<110 {
            let host = hosts[i % hosts.count]
            rows.append(request(200 + i, "\(host):443", rule: i % 3 == 0 ? "FINAL" : "DOMAIN-SUFFIX,\(host)",
                                policy: i % 4 == 0 ? "DIRECT" : "Proxy", outbound: i % 4 == 0 ? "DIRECT" : "HK",
                                process: ["Safari", "Google Chrome", "Code", "Terminal"][i % 4], up: 1_000 + i * 37, down: 20_000 + i * 913))
        }
        return rows
    }()

    @MainActor func testRenderRequestsView() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_PANEL_COMPARE"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let restore = SnapshotBaseline.prepare()
        defer { restore() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        let filter = ProcessInfo.processInfo.environment["SLUICE_PANEL_FILTER"]
        let connections = try JSONDecoder().decode([Connection].self, from: Data("[\(Self.feed.joined(separator: ","))]".utf8))
        for item in Self.cases where filter.map({ f in f.split(separator: ",").contains { item.name.hasPrefix($0) } }) ?? true {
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
            GEOIP-DAT,https://gh-proxy.example.net/https://github.com/Loyalsoldier/geoip/releases/latest/download/geoip.dat|CN,DIRECT
            GEOSITE,category-ads-all,REJECT
            RULE-SET,https://rules.example.net/surge/Apple.list,DIRECT
            GEOIP,PRIVATE,DIRECT,no-resolve
            DOMAIN-KEYWORD,example,Proxy
            FINAL,Proxy
            """.write(to: config, atomically: true, encoding: .utf8)
            let suite = "PanelCompare.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(config.path, forKey: "configPath")
            defaults.set(false, forKey: "autoStart")
            let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
            core.automaticMeasuredAt = ["HK": .distantFuture, "JP": .distantFuture]
            core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
            if item.running {
                core.groups = [try JSONDecoder().decode(PolicyGroup.self, from: Data(#"{"group":"Proxy","type":"select","selected":"HK","options":[{"name":"HK","latency_ms":120},{"name":"JP","latency_ms":180},{"name":"DIRECT","latency_ms":20}]}"#.utf8))]
                core.previewState(.running)
                core.connectionsLoaded = item.loaded
                if item.rows { core.connections = connections }
            }
            let only = ProcessInfo.processInfo.environment["SLUICE_PANEL_WIDTHS"].map { $0.split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) } }
            for width in only ?? item.widths {
                for dark in [false, true] {
                    NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    if let id = item.selected { core.requestFocus = RequestFocus(requestID: id, host: "") }
                    let page = PanelView(pinned: .recent)
                        .environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "zh_Hans_CN"))
                        .environment(\.pageWidth, width)
                        .foregroundStyle(DS.ink).tint(DS.accent).background(DS.page).transaction(SnapshotBaseline.still)
                    let host = NSHostingView(rootView: page)
                    let window = SnapshotBaseline.window(width: width, height: 640)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = host
                    SnapshotBaseline.settle(host, fixture: "\(item.name)-\(Int(width))\(dark ? "-dark" : "")")
                    // The inspector's rule position and the column fit land a turn later.
                    try await Task.sleep(for: .milliseconds(1500))
                    SnapshotBaseline.settle(host, fixture: "\(item.name)-\(Int(width))\(dark ? "-dark" : "")")
                    // The table's own geometry, read only to check the fit: no column runs past
                    // the visible width (no horizontal scrolling), and the spacing it adds.
                    if let table = Self.tables(in: host).first, let clip = table.enclosingScrollView?.contentView {
                        let shown = table.tableColumns.filter { !$0.isHidden }
                        let used = shown.reduce(CGFloat(0)) { $0 + $1.width }
                        print("PANEL-FIT \(item.name) \(Int(width)) spacing=\(table.intercellSpacing.width) inset=\(table.rect(ofColumn: 0).minX) "
                              + "columns=\(shown.map(\.identifier.rawValue).count) used=\(Int(used)) table=\(Int(table.frame.width)) clip=\(Int(clip.bounds.width))")
                        if ProcessInfo.processInfo.environment["SLUICE_PANEL_DUMP"] != nil { print("PANEL-SAVED", String(decoding: defaults.data(forKey: "panel.recent.columns") ?? Data(), as: UTF8.self)) }
                        XCTAssertLessThanOrEqual(table.frame.width, clip.bounds.width + 1, "\(item.name) at \(width): the table scrolls sideways")
                    }
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: folder.appendingPathComponent("\(item.name)-\(Int(width))\(dark ? "-dark" : "").png"))
                    // Dragged narrower and wider in the same window, as people resize it.
                    if item.name == "1-data", width == 1500, !dark {
                        for next in [CGFloat(1220), 980, 820, 700, 900, 1300, 1500] {
                            window.setContentSize(NSSize(width: next, height: 640))
                            SnapshotBaseline.settle(host, fixture: "\(item.name)-\(Int(width))\(dark ? "-dark" : "")")
                            try await Task.sleep(for: .milliseconds(1500))
                            SnapshotBaseline.settle(host, fixture: "\(item.name)-\(Int(width))\(dark ? "-dark" : "")")
                            if let table = Self.tables(in: host).first, let clip = table.enclosingScrollView?.contentView {
                                let visible = clip.bounds.width - clip.contentInsets.left - clip.contentInsets.right
                                print("PANEL-DRAG \(Int(next)) columns=\(table.tableColumns.filter { !$0.isHidden }.count) table=\(Int(table.frame.width)) clip=\(Int(clip.bounds.width)) visible=\(Int(visible)) insets=\(clip.contentInsets) scrollInsets=\(table.enclosingScrollView!.contentInsets)")
                                XCTAssertLessThanOrEqual(table.frame.width, visible + 1, "dragged to \(next): the table scrolls sideways")
                            }
                        }
                    }
                    window.contentView = nil
                }
            }
            if item.running { core.previewState(.stopped) }
        }
    }

    /// The real panel window on this Mac, for review: a titled, resizable window with the system
    /// toolbar, the fixture's requests, live connections and log, no core started and nothing
    /// polled (the profile has no API port, and the window never reports itself visible, so no
    /// live feed is asked for). Runs only with `SLUICE_PANEL_WINDOW=<folder>`, which gets
    /// `<view>-<width>[-dark].png`; `SLUICE_PANEL_VIEWS=recent,active,logs` picks the views,
    /// `SLUICE_PANEL_WIDTHS=1100,760` the window widths, and
    /// `SLUICE_PANEL_SELECT=<request id>` selects a request in 最近.
    @MainActor func testPanelInTheRealWindow() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["SLUICE_PANEL_WINDOW"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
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
        Streaming = select, JP, HK
        [Rule]
        GEOSITE,category-ads-all,REJECT
        RULE-SET,https://rules.example.net/surge/Apple.list,DIRECT
        GEOIP,PRIVATE,DIRECT,no-resolve
        DOMAIN-KEYWORD,example,Proxy
        FINAL,Proxy
        """.write(to: config, atomically: true, encoding: .utf8)
        let suite = "PanelWindow.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        defaults.set(false, forKey: "autoStart")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        XCTAssertNil(core.api, "the review never talks to a core")
        core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
        core.automaticMeasuredAt = ["HK": .distantFuture, "JP": .distantFuture]
        core.groups = [try JSONDecoder().decode(PolicyGroup.self, from: Data(#"{"group":"Proxy","type":"select","selected":"HK","options":[{"name":"HK","latency_ms":120},{"name":"JP","latency_ms":180},{"name":"DIRECT"}]}"#.utf8))]
        core.previewState(.running)
        core.connectionsLoaded = true
        core.connections = try JSONDecoder().decode([Connection].self, from: Data("[\(Self.feed.joined(separator: ","))]".utf8))
        let hosts = ["chatgpt.com:443", "api.github.com:443", "stun.l.google.com:19302", "gateway.icloud.com:443", "music.example.jp:443",
                     "update.code.visualstudio.com:443", "www.google.com:443", "registry.npmjs.org:443"]
        let processes = ["ChatGPT", "Safari", "Google Chrome", "Mail", "Music", "Code", "Safari", "Terminal"]
        let active = hosts.enumerated().map { i, host in
            #"{"id":\#(900 + i),"start_ms":\#(1_765_000_000_000 + i * 9_000),"network":"\#(i == 2 ? "udp" : "https")","target":"\#(host)","src":"127.0.0.1:6\#(i)00","#
            + #""rule":"\#(i % 3 == 0 ? "FINAL" : "DOMAIN-SUFFIX,\(host.split(separator: ":")[0])")","policy":"\#(i % 4 == 3 ? "DIRECT" : "Proxy")","chain":[],"#
            + #""outbound":"\#(i % 4 == 3 ? "DIRECT" : "HK")","process":"\#(processes[i])","up":\#(12_000 + i * 3_100),"down":\#(480_000 + i * 91_000),"#
            + #""rate_up":\#(i % 2 == 0 ? 1_200 + i * 300 : 0),"rate_down":\#(i % 2 == 0 ? 48_000 + i * 21_000 : 0)}"#
        }
        core.activeConnections = try JSONDecoder().decode([ActiveConnection].self, from: Data("[\(active.joined(separator: ","))]".utf8))
        core.activeConnectionsLoaded = true
        let words: [(String, String)] = [
            ("INFO", "listening on 127.0.0.1:7890 (http, socks5)"), ("INFO", "config loaded: 6 rules, 2 groups, 2 proxies"),
            ("DEBUG", "dns: resolved chatgpt.com -> 104.18.32.47 in 18 ms"), ("INFO", "[HK] connected chatgpt.com:443 in 212 ms"),
            ("WARN", "[JP] api.example.org:443 connect timed out after 5000 ms"), ("INFO", "rule GEOSITE,category-ads-all matched ads.doubleclick.net"),
            ("ERROR", "[JP] api.example.org:443 connection refused"), ("INFO", "subscription RESIP updated: 28 nodes"),
            ("DEBUG", "route: gateway.icloud.com via DIRECT (RULE-SET Apple.list)"), ("INFO", "health check: HK 120 ms, JP 180 ms"),
        ]
        core.logs = (0..<60).map { i in
            let (level, message) = words[i % words.count]
            return LogLine(id: i, time: String(format: "21:%02d:%02d.%03d", 10 + i / 30, (i * 7) % 60, (i * 37) % 1000), level: level, message: message)
        }
        let controller = NSHostingController(rootView: PanelView()
            .environment(\.windowToolbarID, PanelWindow.toolbarID)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Backdrop())
            .navigationTitle("面板").hidingSystemToolbarTitle().themeRoot().tint(DS.accent)
            .frame(minWidth: 680, minHeight: 480)
            .modifier(PanelWidthReader())
            .environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "zh_Hans_CN")))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func place(_ width: Double) {
            window.setContentSize(NSSize(width: width, height: 680))
            if let screen = NSScreen.screens.first {
                window.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.maxY - 40))
            }
        }
        NSApp.setActivationPolicy(.regular)
        place(1100)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(2000))
        let views = (env["SLUICE_PANEL_VIEWS"] ?? "recent,active,logs").split(separator: ",").compactMap { RequestsViewKind(rawValue: String($0)) }
        for kind in views {
            defaults.set(kind.rawValue, forKey: RequestsViewKind.storageKey)
            if kind == .recent, let id = env["SLUICE_PANEL_SELECT"].flatMap(Int.init) { core.requestFocus = RequestFocus(requestID: id, host: "") }
            for dark in [false, true] {
                NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                for width in (env["SLUICE_PANEL_WIDTHS"] ?? "1100,760").split(separator: ",").compactMap({ Double($0) }) {
                    place(width)
                    try await Task.sleep(for: .milliseconds(1500))
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    process.arguments = ["-x", "-o", "-l\(window.windowNumber)", folder.appendingPathComponent("\(kind.rawValue)-\(Int(width))\(dark ? "-dark" : "").png").path]
                    try process.run()
                    process.waitUntilExit()
                }
            }
        }
        core.previewState(.stopped)
    }

    @MainActor static func tables(in view: NSView) -> [NSTableView] {
        if let table = view as? NSTableView, table.numberOfColumns > 4 { return [table] }
        return view.subviews.flatMap { tables(in: $0) }
    }
}

/// The panel window's width and toolbar text mode, as `PanelWindow` passes them down.
private struct PanelWidthReader: ViewModifier {
    @State private var pageWidth: CGFloat = .infinity
    @State private var showsText = false
    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { pageWidth = $0 }
            .environment(\.pageWidth, pageWidth)
            .environment(\.toolbarShowsText, showsText)
            .background(ToolbarShowsTextReader(showsText: $showsText))
    }
}
