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
        let view = NodesView(intent: .constant(nil)).environmentObject(core).foregroundStyle(DS.ink).background(DS.page)
        let hosting = NSHostingView(rootView: view)
        for width in [900 - DS.sidebarWidth, 1000] {
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: 560)
            hosting.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(hosting.fittingSize.width, width, "the toolbar must not need more than \(width) pt")
            if let out = ProcessInfo.processInfo.environment["SNAPSHOT_OUT"] {
                let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out.replacingOccurrences(of: ".png", with: "-nodes-\(Int(width)).png")))
            }
        }
    }
}
