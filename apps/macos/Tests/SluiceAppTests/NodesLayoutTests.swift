import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class NodesLayoutTests: XCTestCase {
    /// The Nodes page must fit the narrowest window (900 pt minus the sidebar) without
    /// forcing a wider minimum; SNAPSHOT_OUT also writes what it looks like.
    @MainActor func testNodesToolbarFitsTheNarrowestWindow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try "[General]\n[Proxy]\nHK = trojan, 1.2.3.4, 443, password=x\n[Proxy Group]\nProxy = select, HK, DIRECT\n[Rule]\nFINAL,Proxy\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "NodesLayout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let nodes = (0..<28).map { NodeRecord(line: "HK\($0) = trojan, example.com, 443, password=x", id: "node\($0)", section: "Proxy") }
        let status = SubscriptionStatus(group: "RESIP", url: "x", download: 223_870_000_000, total: 378_170_000_000, expire: 1_830_000_000)
        let summary = NodeSectionHeader(title: "RESIP", nodes: nodes,
                                        latency: { $0.id == "node0" ? -1 : 120 }, icon: "globe", status: status)
            .environment(core).environment(\.locale, Locale(identifier: "zh_Hans_CN"))
        let header = NSHostingController(rootView: summary)
        let wide = header.sizeThatFits(in: CGSize(width: 900, height: 1000))
        let narrow = header.sizeThatFits(in: CGSize(width: 330, height: 1000))
        XCTAssertLessThanOrEqual(narrow.width, 330)
        XCTAssertGreaterThan(narrow.height, wide.height + 20, "health and quota must wrap rather than collapse into dots")
        XCTAssertFalse(core.isMeasuringLatency)
        let view = NodesView(intent: .constant(nil)).environment(core).foregroundStyle(DS.ink).background(DS.page)
        for width in [900 - DS.sidebarWidth, 1000] {
            // Offered exactly this width, the page must not come back wider.
            // SwiftUI's own layout at the offered width: what the window would give it.
            let measured = NSHostingController(rootView: view.frame(height: 560)).sizeThatFits(in: CGSize(width: width, height: 560))
            XCTAssertLessThanOrEqual(measured.width, width, "the page must fit \(width) pt")
            let renderer = ImageRenderer(content: view.frame(width: width, height: 560))
            if let folder = ProcessInfo.processInfo.environment["SLUICE_ACTION_SNAPSHOTS"], let image = renderer.cgImage {
                try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("nodes-\(Int(width)).png"))
            }
        }
    }

    /// Every page fits the narrowest window: offered 688 pt, none comes back wider.
    @MainActor func testEveryPageFitsTheNarrowestWindow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try "[General]\n[Proxy]\nHK = trojan, 1.2.3.4, 443, password=x\n[Proxy Group]\nProxy = select, HK, DIRECT\n[Rule]\nFINAL,Proxy\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "PagesLayout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let draft = ConfigDraft()
        let pages: [(String, AnyView)] = [
            ("activity", AnyView(ActivityView(pane: .constant(.activity), nodesIntent: .constant(nil)))),
            // Settings are a window of their own (with its own sidebar), not a page here.
            ("requests", AnyView(RequestsView())),
            ("policy", AnyView(PolicyView(draft: draft))),
            ("subscriptions", AnyView(SubscriptionsView())),
            ("nodes", AnyView(NodesView(intent: .constant(nil)))),
            ("rules", AnyView(RuleView())),
            ("logs", AnyView(LogsView())),
            ("dns", AnyView(DNSView())),
            ("profile", AnyView(ConfigView(draft: draft))),
        ]
        let width = 900 - DS.sidebarWidth
        for (name, page) in pages {
            let measured = NSHostingController(rootView: page.environment(core).frame(height: 600)).sizeThatFits(in: CGSize(width: width, height: 600))
            XCTAssertLessThanOrEqual(measured.width, width, "\(name) must fit \(width) pt")
        }
    }
}
