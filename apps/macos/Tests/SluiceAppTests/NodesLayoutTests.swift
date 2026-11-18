import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class NodesLayoutTests: XCTestCase {
    @MainActor func testPolicyOptionsFitShortAndLongNamesAtTwoWidths() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try "[General]\n[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "PolicyLayout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let shortNames = ["HK", "JP"]
        let longNames = [
            "@Airport/香港%20高速专线%20跨境视频与流媒体优化%20长期稳定线路%2001",
            "United States Los Angeles Premium Streaming and Download Route 02",
            String(repeating: "VeryLongUnbrokenNodeName", count: 5),
        ]

        func render(_ names: [String], width: CGFloat, label: String) throws -> [CGRect] {
            let group = PolicyGroup(group: "Proxy", type: "select", selected: names[0],
                                    options: names.map { GroupOption(name: $0, latencyMs: 38) })
            let measurement = PolicyLayoutMeasurement()
            let view = RecordingPolicyOptionsLayout(measurement: measurement) {
                ForEach(group.options, id: \.name) { option in
                    OptionChip(group: group, option: option, interactive: false)
                }
            }.environmentObject(core).padding(DS.cardPadding).background(DS.surface)
            let host = NSHostingController(rootView: view)
            let size = host.sizeThatFits(in: CGSize(width: width + 2 * DS.cardPadding, height: 1000))
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host.view
            defer { window.contentView = nil }
            host.view.layoutSubtreeIfNeeded()
            if let folder = ProcessInfo.processInfo.environment["SLUICE_ACTION_SNAPSHOTS"] {
                let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
                host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent("policy-\(label)-\(Int(width)).png"))
            }
            let frames = measurement.frames
            XCTAssertEqual(frames.count, names.count)
            for (index, frame) in frames.enumerated() {
                XCTAssertGreaterThanOrEqual(frame.minX, 0)
                XCTAssertLessThanOrEqual(frame.maxX, width)
                XCTAssertGreaterThanOrEqual(frame.width, min(width, 120))
                XCTAssertLessThanOrEqual(frame.width, 320)
                for previous in frames.prefix(index) { XCTAssertFalse(frame.intersects(previous), "Tiles must not overlap") }
            }
            return frames
        }

        // Card content widths in the narrowest app window and a wider window.
        var denseHeights: [CGFloat] = []
        var longHeights: [CGFloat] = []
        for width: CGFloat in [592, 944] {
            let short = try render(shortNames, width: width, label: "short")
            XCTAssertEqual(short[0].minY, short[1].minY, "A small group stays in one compact row")
            XCTAssertLessThan(short[1].maxX, 320, "Short names must not stretch to fill the card")
            let long = try render(longNames, width: width, label: "long")
            for frame in long {
                XCTAssertGreaterThan(frame.width, short[0].width, "Names determine tile width")
                XCTAssertGreaterThan(frame.height, short[0].height, "Long names should wrap")
                XCTAssertLessThanOrEqual(frame.height, short[0].height + 20, "Names use at most two lines")
            }
            longHeights.append(long.map(\.maxY).max() ?? 0)
            let dense = try render((1...6).map { "HK \($0)" }, width: width, label: "dense")
            denseHeights.append(dense.map(\.maxY).max() ?? 0)
            let mixed = try render(shortNames + longNames, width: width, label: "mixed")
            XCTAssertLessThan(mixed[0].width, mixed[2].width)
        }
        XCTAssertGreaterThan(denseHeights[0], denseHeights[1], "Wider windows fit more columns")
        XCTAssertGreaterThan(longHeights[0], longHeights[1], "Long tiles also use newly available columns")
        _ = try render(longNames, width: 220, label: "constrained")
    }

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
        let view = NodesView(intent: .constant(nil)).environmentObject(core).foregroundStyle(DS.ink).background(DS.page)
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
            ("settings", AnyView(OverviewView())),
            ("requests", AnyView(RequestsView())),
            ("policy", AnyView(PolicyView(draft: draft))),
            ("subscriptions", AnyView(SubscriptionsView())),
            ("nodes", AnyView(NodesView(intent: .constant(nil)))),
            ("rules", AnyView(RuleView(pane: .constant(.rule), draft: draft))),
            ("logs", AnyView(LogsView())),
            ("dns", AnyView(DNSView())),
            ("profile", AnyView(ConfigView(draft: draft))),
        ]
        let width = 900 - DS.sidebarWidth
        for (name, page) in pages {
            let measured = NSHostingController(rootView: page.environmentObject(core).frame(height: 600)).sizeThatFits(in: CGSize(width: width, height: 600))
            XCTAssertLessThanOrEqual(measured.width, width, "\(name) must fit \(width) pt")
        }
    }
}

private final class PolicyLayoutMeasurement {
    var frames: [CGRect] = []
}

/// Observe the real chips through the same measurements used to place them.
private struct RecordingPolicyOptionsLayout: Layout {
    let measurement: PolicyLayoutMeasurement
    private let layout = PolicyOptionsLayout()

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        measurement.frames = layout.frames(width: bounds.width, subviews: subviews)
        layout.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
    }
}
