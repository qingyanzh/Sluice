import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The panel window and its views.
@MainActor final class DashboardTests: XCTestCase {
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

    /// Six views in the panel, the log last; each watches the feed under its own name.
    func testSixViewsAndOneObserverNameEach() {
        XCTAssertEqual(RequestsViewKind.allCases.map(\.title), ["最近", "活动", "DNS", "客户端", "流量", "日志"])
        let names = RequestsViewKind.allCases.map(\.observer)
        XCTAssertEqual(Set(names).count, names.count, "leaving one view must not stop another's feed")
        // AppKit keeps toolbars that share an identifier in step: the main window swapping pages
        // rewrote the other window's toolbar and crashed the app (test VM).
        XCTAssertNotEqual(PanelWindow.toolbarID, "main")
    }

    /// Jumps from elsewhere name the view they want; the panel takes it when it shows.
    @MainActor func testJumpsAskThePanelForTheirView() throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        core.showPanel(.logs)
        XCTAssertEqual(core.requestedPanelView, .logs)
        core.requestedPanelView = nil
        core.showPanel()
        XCTAssertNil(core.requestedPanelView, "without a view the panel keeps the one it shows")
        core.perform(NoticeAction.showLogs)
        XCTAssertEqual(core.requestedPanelView, .logs, "a notice's 查看日志 opens the panel's log")
        var filters = DashboardRequestFilters()
        filters.failedOnly = true
        filters.query = "x"
        filters.reveal()
        XCTAssertFalse(filters.failedOnly, "清除筛选 clears the failures-only filter too")
    }

    /// Method, status and type narrow together; a connection the core did not read passes only
    /// while none of them is set.
    @MainActor func testHTTPFiltersNarrowTogether() throws {
        func row(_ id: Int, _ exchange: String) throws -> DashboardRequest {
            DashboardRequest(try JSONDecoder().decode(Connection.self, from: Data("""
            {"id":\(id),"time_ms":1800000000000,"network":"http","target":"a.example:80","policy":"P","rule":"FINAL","outbound":"P","exchange":\(exchange)}
            """.utf8)))
        }
        func http(_ method: String, _ status: String, _ type: String, failed: Bool = false) -> String {
            #"{"method":"\#(method)","status":\#(status),"type":\#(type),"request_bytes":0,"response_bytes":9,"duration_ms":1,"failed":\#(failed)}"#
        }
        let rows = [try row(1, http("GET", "200", #""application/json""#)), try row(2, http("POST", "200", #""application/json""#)),
                    try row(3, http("GET", "404", #""text/html""#)), try row(4, http("GET", "null", "null", failed: true)), try row(5, "null")]
        func shown(_ change: (inout DashboardRequestFilters) -> Void) -> [UInt64] {
            var filters = DashboardRequestFilters(); change(&filters)
            return filters.apply(to: rows, sortedBy: [KeyPathComparator(\.number)]).rows.map(\.number)
        }
        XCTAssertEqual(shown { _ in }, [1, 2, 3, 4, 5])
        XCTAssertEqual(shown { $0.method = "GET" }, [1, 3, 4])
        XCTAssertEqual(shown { $0.method = "GET"; $0.type = .json }, [1])
        XCTAssertEqual(shown { $0.status = .client }, [3])
        XCTAssertEqual(shown { $0.status = .failed }, [4])
        XCTAssertEqual(shown { $0.method = "POST"; $0.status = .success; $0.query = "a.example" }, [2])
        XCTAssertEqual(rows.map { $0.exchange?.kind }, [.json, .json, .html, nil, nil])
    }

    @MainActor func testPanelStaysLiveWhenMainWindowClosesAndFitsResizing() async throws {
        if try SnapshotBaseline.runIsolated("DashboardTests/testPanelStaysLiveWhenMainWindowClosesAndFitsResizing",
                                            in: Self.self, scrollbars: "Always") { return }
        try await checkPanelResizing(scrollerStyle: .legacy)
    }

    @MainActor func testPanelFitsResizingWithOverlayScrollers() async throws {
        if try SnapshotBaseline.runIsolated("DashboardTests/testPanelFitsResizingWithOverlayScrollers", in: Self.self) { return }
        try await checkPanelResizing(scrollerStyle: .overlay)
    }

    /// AppKit caches its first scroll metrics. Each policy runs in a fresh process with its
    /// own argument-domain preference, independent of test order and the person's settings.
    @MainActor private func checkPanelResizing(scrollerStyle: NSScroller.Style) async throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        core.connections = try (1...240).map { id in
            try JSONDecoder().decode(Connection.self, from: Data("""
            {"id":\(id),"time_ms":1800000000000,"end_ms":1800000001000,"network":"tcp","target":"long-hostname-\(id).example.com:443","policy":"Proxy","rule":"FINAL","outbound":"HK","process":"Browser","up":1024,"down":4096}
            """.utf8))
        }
        core.setWindowVisible(true, source: "panel")
        core.setWindowVisible(false)
        XCTAssertTrue(core.windowVisible, "Closing the main window must not suspend the panel's events")
        core.setWindowVisible(false, source: "panel")
        XCTAssertFalse(core.windowVisible)
        core.setWindowVisible(true)
        XCTAssertTrue(core.windowVisible)
        let controller = NSHostingController(rootView: PanelWindow().environment(core).defaultAppStorage(core.preferences))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        // The panel's minimum is 880 pt: its sidebar and the system inspector beside the table.
        for width: CGFloat in [880, 960, 1280, 1640, 960] {
            panel.setContentSize(NSSize(width: width, height: 720))
            controller.view.layoutSubtreeIfNeeded()
            try await Self.settle(controller.view)
            XCTAssertLessThanOrEqual(controller.view.fittingSize.width, width)
            XCTAssertLessThanOrEqual(controller.view.fittingSize.height, 720)
            let tableView = try XCTUnwrap(Self.requestTable(in: controller.view))
            XCTAssertEqual(tableView.numberOfRows, 240)
            let scroll = try XCTUnwrap(tableView.enclosingScrollView)
            XCTAssertEqual(scroll.scrollerStyle, scrollerStyle)
            XCTAssertLessThanOrEqual(tableView.frame.width, Self.visibleWidth(scroll) + 1, "at \(width): " +
                                     "populated tables must fit after growing and shrinking, including the vertical scroller")
            XCTAssertEqual(tableView.tableColumns.map(\.headerCell.stringValue),
                           ["时间", "客户端", "方法", "状态", "URL", "类型", "大小", "响应耗时", "规则", "策略", "协议", "上传", "上传速率", "下载", "下载速率", "时长"].map(L),
                           "the request table's columns, in order")
            XCTAssertGreaterThan(try XCTUnwrap(tableView.enclosingScrollView).bounds.height, controller.view.bounds.height * 0.7,
                                 "Inspection controls must leave most of the window to requests")
        }
    }

    /// Waits until the table fits and has kept its width for half a second, or 15 s: the fit
    /// converges over run-loop turns, too wide in between, for as long as the machine is busy.
    @MainActor private static func settle(_ view: NSView) async throws {
        let clock = ContinuousClock(), start = clock.now
        var last: [CGFloat] = [], since = start
        while clock.now - start < .seconds(15) {
            view.layoutSubtreeIfNeeded()
            if let table = requestTable(in: view), let scroll = table.enclosingScrollView {
                let widths = [table.frame.width, visibleWidth(scroll)]
                if widths != last { last = widths; since = clock.now }
                if widths[0] <= widths[1] + 1, clock.now - since >= .milliseconds(500) { return }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @MainActor private static func requestTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.tableColumns.count == DashboardRequestsView.columns.columns.count { return table }
        return view.subviews.lazy.compactMap { requestTable(in: $0) }.first
    }

    /// The system inspector lies over the scroll view's trailing edge (its content inset).
    @MainActor private static func visibleWidth(_ scroll: NSScrollView) -> CGFloat {
        scroll.contentView.bounds.width - scroll.contentInsets.left - scroll.contentInsets.right
    }

    @MainActor private static func core() throws -> (Core, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("base.conf")
        try "[Rule]\nFINAL,DIRECT\n".write(to: config, atomically: true, encoding: .utf8)
        let suite = "DashboardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        return (core, { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) })
    }
}
