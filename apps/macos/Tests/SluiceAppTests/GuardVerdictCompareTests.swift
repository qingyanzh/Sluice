import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// Renders the real guard page offscreen in each network verdict, with the verdict and a guard
/// status injected, for before-and-after review. Not a real window:
/// no system glass, no inactive state. `SLUICE_GUARD_COMPARE=<folder>` writes `<state>[-dark].png`.
final class GuardVerdictCompareTests: XCTestCase {
    @MainActor func testRenderEachVerdict() async throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_GUARD_COMPARE"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let restore = SnapshotBaseline.prepare()
        defer { restore() }
        let appearance = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = appearance }
        let cases: [(String, CoreNetworkPath)] = [
            ("1-normal", NetworkPathTests.path(verdict: .init(layer: nil, state: .ok))),
            ("2-link-down", ActivityVerdictCompareTests.path(.link, code: .noRouter, source: .dynamicStore)),
            ("3-captive", ActivityVerdictCompareTests.path(.captive, code: .captiveRedirect, source: .directHTTP)),
            ("4-internet-down", ActivityVerdictCompareTests.path(.internet, code: .internetSilent, source: .directProbe)),
            ("5-exit-failed", ActivityVerdictCompareTests.path(.exit, code: .timeout, source: .quality, node: "HK")),
            ("6-confirming", NetworkPathTests.path(verdict: .init(layer: .internet, state: .unknown), [.internet: .unknown, .exit: .unknown])),
        ]
        for (name, path) in cases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let config = root.appendingPathComponent("base.conf")
            try """
            [General]
            [Proxy]
            HK = trojan, 1.2.3.4, 443, password=x
            [Proxy Group]
            AI = select, HK
            [Rule]
            FINAL,AI
            [Egress Guard]
            chatgpt = domains="chatgpt.com", policy=AI, expect-ip="203.0.113.7/32"
            """.write(to: config, atomically: true, encoding: .utf8)
            let suite = "GuardCompare.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(config.path, forKey: "configPath")
            defaults.set(false, forKey: "autoStart")
            let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
            core.previewState(.running)
            core.receiveCoreNetwork(connectivity: nil, path: path)
            let ms = Int64(Date().timeIntervalSince1970 * 1000) - 5_000
            let json = #"{"strict":true,"recheck":60,"real":[],"guards":[{"name":"chatgpt","policy":"AI","expect":["203.0.113.7/32"],"blocked":1,"nodes":[{"node":"HK","state":"failed","allowed":false,"dual_stack":false,"checking":false,"ips":[],"checked_ms":1,"error":"timed out"}],"recent":[{"time_ms":\#(ms),"target":"chatgpt.com:443","node":"HK","ips":[],"reason":"could not check the exit of HK: timed out"}]}]}"#
            let state = EgressGuardState.shared
            let previous = state.status
            defer { state.status = previous }
            state.status = try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
            for dark in [false, true] {
                NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let page = ScrollView { EgressGuardView().padding(DS.gutter) }
                    .environment(core).defaultAppStorage(defaults).environment(\.locale, Locale(identifier: "zh_Hans_CN"))
                    .foregroundStyle(DS.ink).tint(DS.accent).background(DS.page).transaction(SnapshotBaseline.still)
                let host = NSHostingView(rootView: page)
                let window = SnapshotBaseline.window(width: 1000, height: 760)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                SnapshotBaseline.settle(host, fixture: "egress-guard\(dark ? "-dark" : "")")
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("\(name)\(dark ? "-dark" : "").png"))
                window.contentView = nil
            }
            core.previewState(.stopped)
        }
    }
}
