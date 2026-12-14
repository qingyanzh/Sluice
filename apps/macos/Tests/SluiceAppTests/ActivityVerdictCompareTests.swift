import AppKit
import SwiftUI
import SluiceCodexShared
import XCTest
@testable import SluiceApp

/// Renders the real activity page offscreen in each network verdict, with the verdict injected
/// (the test VM's attach mode cannot produce these networks), for before-and-after review
/// Not a real window: no system glass, no inactive state.
/// `SLUICE_VERDICT_COMPARE=<folder>` writes `<state>-<wide|narrow>[-dark].png` there.
final class ActivityVerdictCompareTests: XCTestCase {
    typealias Path = CoreNetworkPath

    struct Case {
        let name: String
        var running = true
        var path: Path?
        var link = true
        /// The exit lookups fail the way they do on such a network.
        var lookupFails = false
        /// The failure the core's direct lookup prints (English, as the command line does).
        var directFailure = "error: ip-info: os error 65: No route to host"
        /// Takeover by the system proxy (default), enhanced mode, or none.
        var takeover: TakeoverMode = .system
        /// A Claude account in Sluice: its service row without a guard.
        var claude = false
        /// What the Proxy group has selected.
        var selected = "HK"
    }

    static let cases: [Case] = [
        Case(name: "1-normal", path: NetworkPathTests.path(verdict: .init(layer: nil, state: .ok))),
        Case(name: "2-link-down", path: path(.link, code: .noRouter, source: .dynamicStore), lookupFails: true),
        Case(name: "3-captive", path: path(.captive, code: .captiveRedirect, source: .directHTTP), lookupFails: true),
        Case(name: "4-internet-down", path: path(.internet, code: .internetSilent, source: .directProbe), lookupFails: true),
        Case(name: "5-exit-failed", path: path(.exit, code: .timeout, source: .quality, node: "HK"), lookupFails: true),
        Case(name: "6-stopped-offline", running: false, link: false, lookupFails: true),
        Case(name: "7-confirming", path: NetworkPathTests.path(verdict: .init(layer: .internet, state: .unknown), [.internet: .unknown, .exit: .unknown])),
        Case(name: "8-stopped-online", running: false),
        Case(name: "10-group-direct", path: NetworkPathTests.path(verdict: .init(layer: nil, state: .ok)), lookupFails: true, selected: "DIRECT"),
        Case(name: "9-enhanced-claude", path: NetworkPathTests.path(verdict: .init(layer: nil, state: .ok)), takeover: .enhanced, claude: true),
    ]

    static func path(_ layer: Path.Layer, code: Path.Code, source: Path.Source, node: String? = nil) -> Path {
        var path = NetworkPathTests.path(verdict: .init(layer: layer, state: .failed), code: code, node: node)
        // Layers above the failed one are not judged (design note: the core leaves them unknown).
        path.layers = path.layers.map { report in
            var report = report
            if report.layer == layer { report.source = source }
            if Path.Layer.allCases.firstIndex(of: report.layer)! > Path.Layer.allCases.firstIndex(of: layer)! { report.state = .unknown; report.code = nil }
            return report
        }
        return path
    }

    @MainActor func testRenderEachVerdict() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_VERDICT_COMPARE"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let restore = SnapshotBaseline.prepare()
        defer { restore() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        let filter = ProcessInfo.processInfo.environment["SLUICE_VERDICT_FILTER"]
        for item in Self.cases where filter.map({ item.name.hasPrefix($0) }) ?? true {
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
            FINAL,Proxy
            """.write(to: config, atomically: true, encoding: .utf8)
            let suite = "VerdictCompare.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(config.path, forKey: "configPath")
            defaults.set(false, forKey: "autoStart")
            defaults.set(true, forKey: GettingStartedStep.hiddenKey)
            CodexExtensionManager.claude.previewSnapshot(item.claude
                ? CodexSnapshot(accounts: [CodexAccount(id: "a", label: "工作", email: "a@example.com", workspace: "")], currentID: "a",
                                desktopRunning: false, credentialWarning: nil) : nil)
            defer { CodexExtensionManager.claude.previewSnapshot(nil) }
            let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
            core.automaticMeasuredAt = ["HK": .distantFuture, "JP": .distantFuture]
            let fails = item.lookupFails, running = item.running, direct = item.directFailure
            core.ipLookup = { family in
                if fails || family == .ipv6 {
                    if !running { throw APIError(message: direct) }
                    throw URLError(fails ? .timedOut : .cannotConnectToHost)
                }
                return PublicIPInfo(ip: "203.0.113.8", country: "美国", countryCode: "US", region: "加利福尼亚", regionCode: "CA", city: "圣何塞",
                                    isp: "Example Networks", policy: running ? "Proxy" : "DIRECT", provider: "test")
            }
            // Today at 00:05: the exit row writes a past moment as a time of day (6.7), the same
        // whenever the snapshot runs.
        core.ipLookupTime = { Calendar.current.startOfDay(for: Date()).addingTimeInterval(5 * 60) }
            core.localAddresses = { [LocalIPAddress(interface: "en0", address: "192.168.1.20", interfaceName: "Wi-Fi", interfaceSymbol: "wifi")] }
            core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
            core.linkUp = item.link
            if running {
                core.groups = [try JSONDecoder().decode(PolicyGroup.self, from: Data(#"{"group":"Proxy","type":"select","selected":"\#(item.selected)","options":[{"name":"HK","latency_ms":120},{"name":"JP","latency_ms":180},{"name":"DIRECT","latency_ms":20}]}"#.utf8))]
                core.previewState(.running)
                core.systemProxyOn = item.takeover != .off
                if item.takeover == .enhanced {
                    core.pendingTakeover = PendingTakeover(id: UUID(), control: .enhancedMode, target: .enhanced, keepCoreOnDisable: true)
                }
                core.receiveCoreNetwork(connectivity: nil, path: item.path)
            }
            // The exit lookups land before the first picture (the page's own task would race it).
            await core.refreshIPInfo(force: true)
            for (width, label) in [(CGFloat(1200), "wide"), (CGFloat(820), "narrow")] {
                for dark in [false, true] {
                    NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let page = ActivityView(pane: .constant(.activity), nodesIntent: .constant(nil))
                        .environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "zh_Hans_CN"))
                        .foregroundStyle(DS.ink).tint(DS.accent).background(DS.page).transaction(SnapshotBaseline.still)
                    let host = NSHostingView(rootView: page)
                    let window = SnapshotBaseline.window(width: width, height: 620)
                    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    window.contentView = host
                    SnapshotBaseline.settle(host, fixture: "\(item.name)-\(label)\(dark ? "-dark" : "")")
                    // The exit lookups run in the page's task: let them land.
                    try await Task.sleep(for: .seconds(1))
                    SnapshotBaseline.settle(host, fixture: "\(item.name)-\(label)\(dark ? "-dark" : "")")
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: folder.appendingPathComponent("\(item.name)-\(label)\(dark ? "-dark" : "").png"))
                    window.contentView = nil
                }
            }
            core.pendingTakeover = nil
            if running { core.previewState(.stopped) }
        }
    }
}
