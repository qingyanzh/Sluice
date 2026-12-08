import AppKit
import SwiftUI
import XCTest
import SluiceMenuKit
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
        // A subscription's row: its name and after it the count and the plan in the shared
        // reading ("剩余 41% · …到期"), one line at the rows' fixed height at the narrowest table.
        let status = SubscriptionStatus(group: "RESIP", url: "x", download: 223_870_000_000, total: 378_170_000_000, expire: 1_830_000_000)
        XCTAssertEqual(NodeSourceCell.planParts(status).first, L("剩余 \(DisplayFormat.percent(1 - (status.usedFraction ?? 0), rounding: .down))"))
        let section = NodeTableSection(id: "sub:RESIP", title: "RESIP", subscription: "RESIP", status: status, rows: [])
        let header = NSHostingController(rootView: NodeSourceCell(section: section).environment(\.locale, Locale(identifier: "zh_Hans_CN")))
        let fitted = header.sizeThatFits(in: CGSize(width: 900 - DS.sidebarWidth, height: 200))
        XCTAssertLessThanOrEqual(fitted.width, 900 - DS.sidebarWidth)
        XCTAssertLessThanOrEqual(fitted.height, DS.tableRowHeight, "the source row keeps one line within the table row height at the narrowest window")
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
            ("policy", AnyView(PolicyView(draft: draft))),
            ("subscriptions", AnyView(SubscriptionsView())),
            ("nodes", AnyView(NodesView(intent: .constant(nil)))),
            ("rules", AnyView(RuleView())),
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
