import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// Empty, loading and error states, backed only by a private configuration and fixed local data;
/// empty and error are compared with baselines, loading (an animating spinner) is only exported.
final class AcceptanceSnapshotTests: XCTestCase {
    @MainActor func testEmptyLoadingAndErrorStates() throws {
        guard SnapshotBaseline.active else { return }
        if try SnapshotBaseline.runIsolated("AcceptanceSnapshotTests/testEmptyLoadingAndErrorStates", in: Self.self) { return }
        let restore = SnapshotBaseline.prepare()
        let appearance = NSApplication.shared.appearance
        defer { restore(); NSApplication.shared.appearance = appearance }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("empty.conf")
        try "[General]\n[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "AcceptanceSnapshots.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        defaults.set(false, forKey: "autoStart")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        core.catalogLoadedAt = .distantFuture
        core.systemProxyStatus = { _, _, _ in SystemProxy.Status() }
        for state in ["empty", "loading", "error"] {
            // The error state has a subscription in the profile itself: with none, a failed catalog
            // read hides no node and the nodes page still leads with adding nodes (design-system 9.2).
            if state == "error" {
                try "[General]\n[Subscription]\n机场 = policy-path=\"https://sub.example/nodes\"\n[Rule]\nFINAL,DIRECT\n"
                    .write(toFile: core.configPath, atomically: true, encoding: .utf8)
            }
            core.loadingCatalog = state == "loading"
            core.catalogError = state == "error" ? "订阅节点未能读取，已保留原有配置" : nil
            var views: [(String, AnyView)] = [
                ("nodes", AnyView(NodesView(intent: .constant(nil)))),
                ("policy", AnyView(PolicyView(draft: ConfigDraft()))),
            ]
            if state == "empty" {
                views += [("requests", AnyView(PanelView(pinned: .recent))), ("logs", AnyView(PanelView(pinned: .logs))),
                          ("subscriptions", AnyView(SubscriptionsView())), ("dns-cache", AnyView(PanelView(pinned: .dns)))]
            }
            for width in [620.0, 820.0] {
                for dark in [false, true] {
                    NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    for (name, view) in views {
                        // Each fixture window its own toolbar identifier (a toolbar family duplicated inspector items).
                        let host = NSHostingView(rootView: view.environment(\.windowToolbarID, "acceptance.\(UUID().uuidString)").environment(core).defaultAppStorage(defaults)
                            .environment(\.locale, Locale(identifier: "zh_Hans_CN")).environment(\.colorScheme, dark ? .dark : .light)
                            .tint(DS.accent).background(DS.page).transaction(SnapshotBaseline.still))
                        // The panel is never narrower than 880 pt (its sidebar and the system inspector, 12-18).
                        let panel = ["requests", "logs", "dns-cache"].contains(name)
                        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: panel ? max(880, width) : width, height: 640),
                                              styleMask: [.titled], backing: .buffered, defer: false)
                        window.appearance = NSApplication.shared.appearance
                        window.contentView = host
                        SnapshotBaseline.settle(host, fixture: "\(state)-\(name)-\(Int(width))\(dark ? "-dark" : "")")
                        XCTAssertFalse(core.isMeasuringLatency)
                        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        // Progress spinners animate in AppKit: review the loading state without
                        // recording their arbitrary phase as a deterministic baseline.
                        try SnapshotBaseline.check(bitmap, name: "state-\(name)-\(state)-width-\(Int(width))\(dark ? "-dark" : "")",
                                                   compare: state != "loading")
                        window.contentView = nil
                    }
                }
            }
        }
    }
}
