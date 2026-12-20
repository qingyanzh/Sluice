import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The main window and the panel in a real window with the system's toolbar, every page visited
/// from its sidebar row, twice over. Page snapshots draw one page off screen without a
/// toolbar and never switch, so they cannot see what switching leaves behind: toolbar items of
/// the pages before (the panel with six bells, 12-19), a search field still naming another view,
/// a sidebar that moves under the pointer. The windows sit off every screen and no core runs.
@MainActor final class WindowTourTests: XCTestCase {
    private struct Tour {
        let core: Core
        let window: NSWindow
        let cleanup: () -> Void
    }

    private func open(_ root: (Core) -> AnyView, size: NSSize) throws -> Tour {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        XCTAssertNil(core.api, "the tour never talks to a core")
        // Nothing of this Mac's network: no core to download rule data with, no exit lookup, no
        // address of its own.
        core.findCore = { nil }
        core.ipLookup = { _ in throw URLError(.cannotConnectToHost) }
        core.localAddresses = { [LocalIPAddress(interface: "en0", address: "192.168.1.20", interfaceName: "Wi-Fi", interfaceSymbol: "wifi")] }
        let controller = NSHostingController(rootView: root(core).defaultAppStorage(defaults).environment(core)
            .environment(\.locale, Locale(identifier: "zh_Hans_CN")))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        return Tour(core: core, window: window, cleanup: { window.close(); cleanup() })
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    /// Drawn: neither it nor anything around it is hidden or faded out (a page kept alive).
    private func isShown(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let v = current {
            if v.isHidden || v.alphaValue < 0.01 || (v.layer?.opacity ?? 1) < 0.01 { return false }
            current = v.superview
        }
        return true
    }

    /// The list at the window's leading edge that holds the pages.
    private func sidebar(_ window: NSWindow) throws -> NSTableView {
        let tables = views(NSTableView.self, in: try XCTUnwrap(window.contentView?.superview ?? window.contentView)).filter(isShown)
        return try XCTUnwrap(tables.filter { $0.convert($0.bounds, to: nil).minX < 60 }
            .max { $0.convert($0.visibleRect, to: nil).maxY < $1.convert($1.visibleRect, to: nil).maxY })
    }

    /// Runs the window until `state` has held for 40 turns in a row, at most `limit` seconds;
    /// returns every different state on the way.
    @discardableResult
    private func settle<S: Equatable>(_ window: NSWindow, limit: TimeInterval = 5, _ state: () -> S) -> [S] {
        var seen = [state()], same = 0
        let end = Date().addingTimeInterval(limit)
        while same < 40, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.008))
            window.contentView?.layoutSubtreeIfNeeded()
            let now = state()
            if now == seen.last { same += 1 } else { seen.append(now); same = 0 }
        }
        return seen
    }

    /// Chooses a row as a click does: the list selects it and writes the page's binding. (The
    /// window is never in front, and a list in such a window takes no mouse.)
    private func click(_ row: Int, of table: NSTableView) throws {
        XCTAssertTrue(table.window?.makeFirstResponder(table) == true)
        table.selectRowIndexes([row], byExtendingSelection: false)
    }

    /// `SLUICE_TOUR_SHOTS=<folder>`: each page as the window draws it, toolbar and sidebar included,
    /// to look at; the window stays off every screen.
    private func shoot(_ window: NSWindow, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_TOUR_SHOTS"].map({ URL(fileURLWithPath: $0) }) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l\(window.windowNumber)", folder.appendingPathComponent("\(name).png").path]
        try process.run()
        process.waitUntilExit()
    }

    private func toolbar(_ window: NSWindow) -> [String] {
        // SwiftUI's separators and spaces carry an identifier made anew each time.
        // Hidden items are not shown (the panel hides the ones a view has no use for).
        (window.toolbar?.items ?? []).filter { !$0.isHidden }.filter { !($0.label.isEmpty && $0.paletteLabel.isEmpty && UUID(uuidString: $0.itemIdentifier.rawValue) != nil) }.map { item in
            let label = item.label.isEmpty ? item.paletteLabel : item.label
            return label.isEmpty ? item.itemIdentifier.rawValue : label
        }
    }

    private func searchPrompt(_ window: NSWindow) -> String? {
        guard let root = window.contentView?.superview else { return nil }
        return views(NSSearchField.self, in: root).filter(isShown).first { $0.convert($0.bounds, to: nil).minX < 60 }?.placeholderString
    }

    /// Everything of the sidebar column that can move under the pointer, in the window: its rows,
    /// the column itself, the takeover switches, and the window's own frame. The search field gives
    /// way to the command palette's button on some pages; were that to take other room, the rows move.
    private func rowPlaces(_ window: NSWindow) -> [String] {
        guard let table = try? sidebar(window), let root = window.contentView?.superview else { return [] }
        func place(_ name: String, _ view: NSView) -> String {
            let f = view.convert(view.bounds, to: nil)
            return "\(name) \(Int(f.minX.rounded())),\(Int(f.minY.rounded())) \(Int(f.width.rounded()))x\(Int(f.height.rounded()))"
        }
        var out = ["window \(Int(window.frame.width))x\(Int(window.frame.height))"]
        if let scroll = table.enclosingScrollView {
            out.append(place("column", scroll))
            out.append("insets \(Int(scroll.contentInsets.top)) \(Int(scroll.contentInsets.bottom))")
        }
        for row in 0..<table.numberOfRows {
            let f = table.convert(table.rect(ofRow: row), to: nil)
            out.append("row\(row) \(Int(f.minX.rounded())),\(Int(f.minY.rounded())) \(Int(f.width.rounded()))")
        }
        let edge = table.convert(table.bounds, to: nil).maxX
        for view in views(NSControl.self, in: root) where !(view is NSTableView) && isShown(view) {
            let f = view.convert(view.bounds, to: nil)
            // A search field too: the main window's sidebar once drew the page's search on some
            // pages and the command button on others, so it changed under every click while its
            // rows stayed put (user 12-19, after three fixes that checked the rows alone).
            if f.minX < edge, f.width > 0, f.width < edge, view is NSSwitch || view is NSSegmentedControl || view is NSSearchField {
                out.append(place("\(type(of: view))", view))
            }
        }
        return out
    }

    /// What differs between two states, for a failure's message.
    private func moves(_ before: [String], _ states: [[String]]) -> [String] {
        states.filter { $0 != before }.map { state in
            zip(before, state).filter { $0 != $1 }.prefix(6).map { "\($0) -> \($1)" }.joined(separator: "; ")
                + (before.count == state.count ? "" : " (\(before.count) -> \(state.count) parts)")
        }
    }

    /// The panel since 12-19: its six views are the toolbar's segments, the sidebar lists each
    /// view's sources and stays on every view, each view's search is in the toolbar, and every view
    /// has an inspector.
    func testThePanelKeepsOneToolbarSearchAndSidebarThroughEveryView() throws {
        let tour = try open({ _ in AnyView(PanelWindow()) }, size: NSSize(width: 1280, height: 760))
        defer { tour.cleanup() }
        let window = tour.window
        tour.core.connections = try JSONDecoder().decode([Connection].self, from: Data("[\(PanelRequestsCompareTests.feed.joined(separator: ","))]".utf8))
        tour.core.connectionsLoaded = true
        settle(window) { toolbar(window) }
        var first: [RequestsViewKind: [String]] = [:]
        let prompts: [RequestsViewKind: String] = [.recent: "应用、目标或策略", .active: "应用、目标或策略", .dns: "域名、类型或解析结果",
                                                   .clients: "来源地址", .traffic: "应用、出口或订阅", .logs: "搜索日志"]
        for round in 1...2 {
            for kind in RequestsViewKind.allCases {
                tour.core.requestedPanelView = kind
                settle(window) { toolbar(window) + [toolbarSearchPrompt(window) ?? "-", sidebarShown(window) ? "sidebar" : "-"] }
                let items = toolbar(window)
                if round == 2 { try shoot(window, "panel-\(kind.rawValue)") }
                XCTAssertEqual(tour.core.preferences.string(forKey: RequestsViewKind.storageKey) ?? "recent", kind.rawValue, "visit \(round): the view did not show")
                XCTAssertLessThanOrEqual(items.filter { $0.contains("通知") }.count, 1, "\(kind), visit \(round): \(items)")
                if let earlier = first[kind] { XCTAssertEqual(items, earlier, "\(kind): the toolbar differs on the second visit") }
                first[kind] = items
                XCTAssertEqual(items.filter { $0.contains("检查器") }.count, 1, "\(kind), visit \(round): \(items)")
                XCTAssertEqual(toolbarSearchPrompt(window), prompts[kind].map { L($0) }, "\(kind), visit \(round): the search names another view")
                // Every view lists its sources there, so the column never folds on a switch.
                XCTAssertTrue(sidebarShown(window), "\(kind), visit \(round): the sidebar")
            }
        }
    }

    /// `SLUICE_PANEL_PERF=1`: how long the main thread is held after each switch of the panel's
    /// views, the second round (every view already built) as people switch. Prints, asserts
    /// nothing: a debug build's times are only comparable with each other.
    func testPanelSwitchTimes() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SLUICE_PANEL_PERF"] == "1")
        let tour = try open({ _ in AnyView(PanelWindow()) }, size: NSSize(width: 1280, height: 760))
        defer { tour.cleanup() }
        let window = tour.window
        tour.core.connections = try JSONDecoder().decode([Connection].self, from: Data("[\(PanelRequestsCompareTests.feed.joined(separator: ","))]".utf8))
        tour.core.connectionsLoaded = true
        settle(window) { toolbar(window) }
        var longest = 0.0, total = 0.0
        var turnStarted = 0.0
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, activity in
            let now = CFAbsoluteTimeGetCurrent()
            if activity == .afterWaiting { turnStarted = now; return }
            if turnStarted > 0 { let ms = (now - turnStarted) * 1000; longest = max(longest, ms); total += ms; turnStarted = 0 }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        let rounds = Int(ProcessInfo.processInfo.environment["SLUICE_PANEL_PERF_ROUNDS"] ?? "") ?? 3
        for round in 1...rounds {
            for kind in RequestsViewKind.allCases {
                longest = 0; total = 0
                let start = CFAbsoluteTimeGetCurrent()
                tour.core.requestedPanelView = kind
                // The switch's own work: the turn that sets it, then the window settling.
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
                let first = (CFAbsoluteTimeGetCurrent() - start) * 1000
                settle(window, limit: 3) { toolbar(window) + [toolbarSearchPrompt(window) ?? "-"] }
                print("panel-perf round=\(round) view=\(kind.rawValue) first=\(Int(first)) longestTurn=\(Int(longest)) busy=\(Int(total))")
            }
        }
    }

    /// The search field in the window's toolbar (the panel's).
    private func toolbarSearchPrompt(_ window: NSWindow) -> String? {
        guard let root = window.contentView?.superview else { return nil }
        let top = window.frame.height - 60
        return views(NSSearchField.self, in: root).filter(isShown).first { $0.convert($0.bounds, to: nil).minY > top }?.placeholderString
    }

    /// The sidebar column is open, with its list.
    private func sidebarShown(_ window: NSWindow) -> Bool {
        SplitColumnsKeepWindow.controllers(in: window).contains { split in
            split.splitViewItems.contains { $0.behavior == .sidebar && !$0.isCollapsed }
        }
    }

    func testTheMainWindowKeepsItsToolbarAndSidebarThroughEveryPage() throws {
        // The lowest height too: there the list scrolls, and a chosen row could be scrolled.
        for height in [860.0, 692.0] {
            let tour = try open({ _ in AnyView(MainView().themeRoot()) }, size: NSSize(width: 1120, height: height))
            defer { tour.cleanup() }
            let window = tour.window
            settle(window) { toolbar(window) + rowPlaces(window) }
            var first: [Int: [String]] = [:]
            for round in 1...2 {
                let count = try sidebar(window).numberOfRows
                for row in 0..<count {
                    let table = try sidebar(window)
                    // Titles are not pages; a row out of sight cannot be clicked.
                    let visible = table.enclosingScrollView.map { table.convert($0.contentView.bounds, from: $0.contentView) } ?? table.visibleRect
                    guard table.delegate?.tableView?(table, isGroupRow: row) != true,
                          (table as? NSOutlineView).map({ !$0.isExpandable($0.item(atRow: row)) }) ?? true,
                          visible.contains(table.rect(ofRow: row)) else { continue }
                    let before = rowPlaces(window)
                    try click(row, of: table)
                    let places = settle(window) { rowPlaces(window) }
                    settle(window) { toolbar(window) }
                    let items = toolbar(window)
                    if round == 2 { try shoot(window, "main-\(Int(height))-\(row)") }
                    XCTAssertEqual(table.selectedRow, row)
                    XCTAssertLessThanOrEqual(items.filter { $0.contains("通知") }.count, 1, "\(window.title), visit \(round): \(items)")
                    if let earlier = first[row] { XCTAssertEqual(items, earlier, "\(window.title): the toolbar differs on the second visit") }
                    first[row] = items
                    // One switch on a page with something to inspect, none on a page without (the
                    // fixture guards nothing and has no rule sets and no scripts).
                    let nothing: [Pane] = [.egressGuard, .ruleSets, .scripts]
                    let hasInspector = Pane.allCases.contains { L($0.title) == window.title && MainView.inspectorOwner($0) != nil && !nothing.contains($0) }
                    if round == 2 { XCTAssertEqual(items.filter { $0.contains("检查器") }.count, hasInspector ? 1 : 0, "\(window.title): \(items)") }
                    XCTAssertTrue(places.allSatisfy { $0 == before }, "\(window.title) at \(height), visit \(round): the sidebar moved: \(moves(before, places))")
                }
            }
            XCTAssertGreaterThan(first.count, 5, "the pages were clicked")
        }
    }

    /// The inspector column is opened and closed in AppKit first (`WindowInspector`): after a run
    /// of switches with no pause between them it matches the page on screen, and a column people
    /// closed stays closed through a visit elsewhere (review 12-19: two owners of one state).
    func testTheInspectorFollowsQuickSwitchesAndPeoplesChoice() throws {
        let tour = try open({ _ in AnyView(MainView().themeRoot()) }, size: NSSize(width: 1180, height: 820))
        defer { tour.cleanup() }
        let window = tour.window, core = tour.core
        func inspectorOpen() -> Bool {
            SplitColumnsKeepWindow.controllers(in: window).contains { split in
                split.splitViewItems.contains { $0.behavior == .inspector && !$0.isCollapsed }
            }
        }
        settle(window) { inspectorOpen() }
        for pane in [Pane.nodes, .profile, .policy, .dns, .rule, .accounts, .nodes, .service] {
            core.requestedPane = pane
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        settle(window) { inspectorOpen() }
        XCTAssertFalse(inspectorOpen(), "代理服务 has no inspector")
        core.requestedPane = .nodes
        settle(window) { inspectorOpen() }
        XCTAssertTrue(inspectorOpen(), "the nodes page opens its inspector")
        // People close it; another page and back, it stays closed.
        let toggle = try XCTUnwrap(window.toolbar?.items.first { $0.label.contains("检查器") || $0.paletteLabel.contains("检查器") })
        if let button = toggle.view as? NSButton ?? toggle.view?.subviews.compactMap({ $0 as? NSButton }).first { button.performClick(nil) }
        else if let action = toggle.action { NSApp.sendAction(action, to: toggle.target, from: toggle) }
        settle(window) { inspectorOpen() }
        let closedByPeople = !inspectorOpen()
        core.requestedPane = .profile
        settle(window) { inspectorOpen() }
        core.requestedPane = .nodes
        settle(window) { inspectorOpen() }
        if closedByPeople { XCTAssertFalse(inspectorOpen(), "closed by people, it stays closed on the way back") }
    }

    /// Hidden and shown again, the sidebar takes its room from the page: the columns together are
    /// as wide as the window. (The freeze on its first return shows only in a window on screen:
    /// `perf.sh`, VM 12-19.)
    func testTheSidebarComesBackWithinTheWindow() throws {
        let tour = try open({ _ in AnyView(MainView().themeRoot()) }, size: NSSize(width: 1120, height: 800))
        defer { tour.cleanup() }
        let window = tour.window
        settle(window) { rowPlaces(window) }
        window.setContentSize(NSSize(width: 1180, height: 800))
        settle(window) { rowPlaces(window) }
        func columns() -> [String] {
            SplitColumnsKeepWindow.controllers(in: window).flatMap { split in
                split.splitViewItems.filter { !$0.isCollapsed }.map { item in
                    let f = item.viewController.view.convert(item.viewController.view.bounds, to: nil)
                    return "\(Int(f.minX.rounded()))..\(Int(f.maxX.rounded()))"
                }
            }
        }
        let split = try XCTUnwrap(SplitColumnsKeepWindow.controllers(in: window).first { $0.splitViewItems.contains { $0.behavior == .sidebar } })
        let before = columns()
        XCTAssertGreaterThanOrEqual(before.count, 3)
        for _ in 1...2 {
            split.toggleSidebar(nil)
            settle(window) { columns() }
            split.toggleSidebar(nil)
            settle(window) { columns() }
            XCTAssertEqual(columns(), before)
        }
    }
}
