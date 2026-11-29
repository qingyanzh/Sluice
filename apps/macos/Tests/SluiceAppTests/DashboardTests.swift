import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class DashboardTests: XCTestCase {
    func testRequestSnapshotRetainsActualRoutingAndByteCounts() throws {
        let request = try JSONDecoder().decode(Connection.self, from: Data(#"{"id":8,"time_ms":1800000000000,"network":"tcp","target":"api.example.com:443","src":"192.168.1.5:50600","policy":"Proxy","rule":"FINAL","outbound":"@Source/Node","process":"Browser","up":1024,"down":4096}"#.utf8))
        let row = DashboardRequest(request)
        XCTAssertEqual(row.id, "recent:8")
        XCTAssertEqual(row.up, 1024)
        XCTAssertEqual(row.down, 4096)
        XCTAssertEqual(row.host, "api.example.com")
        XCTAssertTrue(row.matches("source"))
        XCTAssertTrue(row.matches("Browser"))
        XCTAssertFalse(row.matches("not-a-match"))
        XCTAssertEqual(DashboardRequest.clientAddress(row.source), "192.168.1.5")
        XCTAssertEqual(DashboardRequest.clientAddress("[::1]:51000"), "[::1]")
        XCTAssertEqual(DashboardRequest.clientAddress(nil), "—")
    }

    @MainActor func testDashboardStaysLiveWhenMainWindowClosesAndFitsResizing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "DashboardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        core.connections = try (1...240).map { id in
            try JSONDecoder().decode(Connection.self, from: Data("""
            {"id":\(id),"time_ms":1800000000000,"end_ms":1800000001000,"network":"tcp","target":"long-hostname-\(id).example.com:443","policy":"Proxy","rule":"FINAL","outbound":"HK","process":"Browser","up":1024,"down":4096}
            """.utf8))
        }
        core.setWindowVisible(true, source: "dashboard")
        core.setWindowVisible(false)
        XCTAssertTrue(core.windowVisible, "Closing the main window must not suspend dashboard events")
        core.setWindowVisible(false, source: "dashboard")
        XCTAssertFalse(core.windowVisible)
        core.setWindowVisible(true)
        XCTAssertTrue(core.windowVisible)
        let controller = NSHostingController(rootView: DashboardView().environment(core))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        for width: CGFloat in [960, 1280, 1640, 960] {
            panel.setContentSize(NSSize(width: width, height: 720))
            controller.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            controller.view.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(controller.view.fittingSize.width, width)
            XCTAssertLessThanOrEqual(controller.view.fittingSize.height, 720)
            func table(in view: NSView) -> NSTableView? {
                if let table = view as? NSTableView { return table }
                return view.subviews.lazy.compactMap { table(in: $0) }.first
            }
            let tableView = try XCTUnwrap(table(in: controller.view))
            XCTAssertEqual(tableView.numberOfRows, 240)
            let scroll = try XCTUnwrap(tableView.enclosingScrollView)
            XCTAssertLessThanOrEqual(tableView.frame.width, scroll.contentView.bounds.width + 1,
                                     "populated tables must fit after growing and shrinking, including the vertical scroller")
            XCTAssertEqual(tableView.tableColumns.map(\.headerCell.stringValue),
                           ["时间", "客户端", "URL", "规则", "策略", "协议", "上传", "上传速率", "下载", "下载速率", "时长"].map(L),
                           "the request table's columns, in order")
            XCTAssertGreaterThan(try XCTUnwrap(tableView.enclosingScrollView).bounds.height, controller.view.bounds.height * 0.7,
                                 "Inspection controls must leave most of the window to requests")
            if let directory = ProcessInfo.processInfo.environment["SLUICE_UI_PREVIEW_DIRECTORY"],
               let image = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) {
                controller.view.cacheDisplay(in: controller.view.bounds, to: image)
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("dashboard-\(Int(width)).png"))
            }
        }
    }
}
