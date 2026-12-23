import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The main window and the panel in a real window with the system's toolbar, every page visited
/// from its sidebar row, twice over. Page snapshots draw one page off screen without a
/// toolbar and never switch, so they cannot see what switching leaves behind: toolbar items of
/// the pages before (the panel with six bells), a search field still naming another view,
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
        core.localAddresses = { [LocalIPAddress(interface: "en0", address: "192.168.1.20", interfaceName: "Wi-Fi")] }
        let controller = NSHostingController(rootView: root(core).defaultAppStorage(defaults).environment(core)
            .environment(\.locale, Locale(identifier: "zh_Hans_CN")))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: controller)
        // `SLUICE_TOUR_DARK=1`: the tour in dark appearance, to look at with `SLUICE_TOUR_SHOTS`.
        if ProcessInfo.processInfo.environment["SLUICE_TOUR_DARK"] == "1" { window.appearance = NSAppearance(named: .darkAqua) }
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
            // rows stayed put (after three fixes that checked the rows alone).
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

    /// The panel: its six views are the toolbar's segments, the sidebar lists each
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
                // The view is not written to the store on a switch (a write re-evaluates every
                // view reading `@AppStorage`, kept views included); it is stored as the panel closes.
                XCTAssertNil(tour.core.preferences.string(forKey: RequestsViewKind.storageKey), "visit \(round): stored on a switch")
                XCTAssertLessThanOrEqual(items.filter { $0.contains("通知") }.count, 1, "\(kind), visit \(round): \(items)")
                if let earlier = first[kind] { XCTAssertEqual(items, earlier, "\(kind): the toolbar differs on the second visit") }
                first[kind] = items
                XCTAssertEqual(items.filter { $0.contains("检查器") }.count, 1, "\(kind), visit \(round): \(items)")
                XCTAssertEqual(toolbarSearchPrompt(window), prompts[kind].map { L($0) }, "\(kind), visit \(round): the search names another view")
                // Every view lists its sources there, so the column never folds on a switch.
                XCTAssertTrue(sidebarShown(window), "\(kind), visit \(round): the sidebar")
            }
        }
        // Closed, the panel remembers the last view for the next time it opens.
        window.contentViewController = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(tour.core.preferences.string(forKey: RequestsViewKind.storageKey), RequestsViewKind.allCases.last?.rawValue)
    }

    /// The main menu's 请求 reads the selected request through the scene's focused values
    /// (`requestCommands`). The request views sit in their own AppKit hosts (`PanelKeptHost`);
    /// what they publish must still reach the menu, read here as the menu reads it.
    func testTheRequestMenuSeesTheSelectedRequest() throws {
        final class Seen { var entries: Int?; var commands: Int? }
        struct Probe: View {
            let seen: Seen
            @FocusedValue(\.requestCommands) private var context
            var body: some View {
                Color.clear.onChange(of: context?.entries.count, initial: true) { _, n in seen.entries = n }
            }
        }
        let seen = Seen()
        let tour = try open({ _ in AnyView(PanelWindow().background(Probe(seen: seen))) }, size: NSSize(width: 1280, height: 760))
        defer { tour.cleanup() }
        let window = tour.window
        tour.core.connections = try JSONDecoder().decode([Connection].self, from: Data("[\(PanelRequestsCompareTests.feed.joined(separator: ","))]".utf8))
        tour.core.connectionsLoaded = true
        tour.core.requestedPanelView = .recent
        window.makeKeyAndOrderFront(nil)
        settle(window) { toolbar(window) }
        // The requests table: the widest table in the window, the sidebar's list being narrower.
        let root = try XCTUnwrap(window.contentView?.superview)
        let table = try XCTUnwrap(views(NSTableView.self, in: root).filter { isShown($0) && $0.numberOfRows > 50 }.max { $0.bounds.width < $1.bounds.width })
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([0], byExtendingSelection: false)
        settle(window) { seen.entries ?? -1 }
        XCTAssertNotNil(seen.entries, "the menu saw no request context")
        XCTAssertGreaterThan(seen.entries ?? 0, 0, "the menu saw the context but no entries for the selected request")
    }

    /// 请求 is about the view on screen and its own selection; on a view without requests it has nothing.
    func testTheRequestMenuFollowsTheView() throws {
        final class Seen { var context: RequestMenuContext? }
        struct Probe: View {
            let seen: Seen
            @FocusedValue(\.requestCommands) private var context
            var body: some View { let _ = { seen.context = context }(); Color.clear }
        }
        let seen = Seen()
        let tour = try open({ _ in AnyView(PanelWindow().background(Probe(seen: seen))) }, size: NSSize(width: 1280, height: 760))
        defer { tour.cleanup() }
        let window = tour.window, core = tour.core
        core.state = .running
        core.connections = Array(try Self.requestPool(20)); core.connectionsLoaded = true
        core.activeConnections = try JSONDecoder().decode([ActiveConnection].self, from: Data(#"""
        [{"id":900,"start_ms":1800000000000,"network":"tcp","target":"open.test:443","src":"127.0.0.1:5","rule":"FINAL","policy":"DIRECT","chain":[],"outbound":"DIRECT","process":"curl","up":1,"down":1,"rate_up":0,"rate_down":0}]
        """#.utf8))
        window.makeKeyAndOrderFront(nil)
        func show(_ view: RequestsViewKind) { core.requestedPanelView = view; settle(window) { [toolbar(window).description, "\(seen.context?.entries.count ?? -1)"] } }
        func table(rows: Int) throws -> RequestTableView {
            try XCTUnwrap(views(RequestTableView.self, in: try XCTUnwrap(window.contentView)).first { isShown($0) && $0.numberOfRows == rows })
        }
        func can(_ command: AppCommand) -> Bool? { seen.context.flatMap { RequestMenu.action(command, in: $0.entries)?.enabled } }
        show(.recent)
        try table(rows: 20).selectRowIndexes([0], byExtendingSelection: false)
        settle(window) { seen.context?.entries.count ?? -1 }
        XCTAssertNotNil(can(.trace))
        XCTAssertNotNil(seen.context?.commands[.clearRequests])

        show(.active)
        XCTAssertEqual(seen.context?.entries.count, 0, "nothing is selected here")
        XCTAssertNil(seen.context?.commands[.clearRequests], "open connections are not cleared")
        try table(rows: 1).selectRowIndexes([0], byExtendingSelection: false)
        settle(window) { seen.context?.entries.count ?? -1 }
        XCTAssertEqual(can(.disconnect), true)
        for view in [RequestsViewKind.dns, .clients, .traffic, .logs] { show(view); XCTAssertNil(seen.context, "\(view)") }
        show(.recent)
        XCTAssertNotNil(can(.trace), "its own selection again")
        XCTAssertNotEqual(can(.disconnect), true)
    }

    /// The 最近 view's native table (`NativeRequestTable`) does what its SwiftUI table did: a
    /// header click sorts, the header menu hides a column and remembers it, a selected row stays
    /// selected as new requests arrive, Esc clears it (the menu's view of it:
    /// `testTheRequestMenuSeesTheSelectedRequest`).
    func testTheNativeRequestTableSortsChoosesColumnsAndKeepsTheSelection() throws {
        let tour = try open({ _ in AnyView(PanelWindow()) }, size: NSSize(width: 1280, height: 760))
        defer { tour.cleanup() }
        let window = tour.window, core = tour.core
        let pool = try Self.requestPool(40)
        core.connections = Array(pool.prefix(30))
        core.connectionsLoaded = true
        core.requestedPanelView = .recent
        settle(window) { toolbar(window) }
        let root = try XCTUnwrap(window.contentView?.superview)
        let table = try XCTUnwrap(views(RequestTableView.self, in: root).first { isShown($0) })
        XCTAssertEqual(table.numberOfRows, 30)
        func cell(_ row: Int, _ column: String) -> String {
            let index = table.column(withIdentifier: NSUserInterfaceItemIdentifier(column))
            return (table.view(atColumn: index, row: row, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue ?? ""
        }
        // Newest first, as the SwiftUI table sorted by the request number.
        XCTAssertEqual(table.sortDescriptors.first?.key, "time")
        // A header click: by URL, ascending.
        table.sortDescriptors = [NSSortDescriptor(key: "url", ascending: true)]
        settle(window) { cell(0, "url") }
        let urls = (0..<table.numberOfRows).map { cell($0, "url") }
        XCTAssertEqual(urls, urls.sorted(), "sorted by URL")
        // The header menu hides a column, and the choice is kept where the SwiftUI table kept it.
        let menu = try XCTUnwrap(table.headerView?.menu)
        let protocolItem = try XCTUnwrap(menu.items.firstIndex { $0.representedObject as? String == "protocol" })
        let column = try XCTUnwrap(table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("protocol")))
        let wasHidden = column.isHidden
        menu.performActionForItem(at: protocolItem)
        settle(window) { column.isHidden }
        XCTAssertNotEqual(column.isHidden, wasHidden)
        let stored = FittedColumns<DashboardRequest>.decode(core.preferences.data(forKey: "panel.recent.columns") ?? Data())
        XCTAssertEqual(stored[visibility: "protocol"], wasHidden ? .visible : .hidden)
        // A selected row stays selected as new requests come in.
        XCTAssertTrue(window.makeFirstResponder(table))
        table.selectRowIndexes([3], byExtendingSelection: false)
        let chosen = cell(3, "url")
        core.connections = Array(pool.prefix(35))
        settle(window) { table.numberOfRows }
        XCTAssertEqual(table.numberOfRows, 35)
        XCTAssertGreaterThanOrEqual(table.selectedRow, 0, "the selection survives new rows")
        XCTAssertEqual(cell(table.selectedRow, "url"), chosen, "and stays on the same request")
        // Esc clears it.
        table.cancelOperation(nil)
        settle(window) { table.selectedRow }
        XCTAssertEqual(table.selectedRow, -1)
    }

    /// `SLUICE_PANEL_PERF=1`: how long the main thread is held after each switch of the panel's
    /// views, the second round on (every view already built) as people switch. Prints, asserts
    /// nothing: a debug build's times are only comparable with each other. `SLUICE_PANEL_DATA=heavy`
    /// fills the panel as in daily use, `SLUICE_PANEL_LIVE=1` keeps the feed moving meanwhile,
    /// `SLUICE_PANEL_PERF_ROUNDS` sets the rounds.
    func testPanelSwitchTimes() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SLUICE_PANEL_PERF"] == "1")
        let tour = try open({ _ in AnyView(PanelWindow()) }, size: NSSize(width: 1280, height: 760))
        defer { tour.cleanup() }
        let window = tour.window
        tour.core.connections = try JSONDecoder().decode([Connection].self, from: Data("[\(PanelRequestsCompareTests.feed.joined(separator: ","))]".utf8))
        tour.core.connectionsLoaded = true
        if ProcessInfo.processInfo.environment["SLUICE_PANEL_DATA"] == "heavy" { try Self.fillAsInUse(tour.core) }
        // `SLUICE_PANEL_LIVE=1`: the feed keeps moving while the views are switched, as the core's
        // event stream does: 3 requests and 5 log lines every 0.25 s, every open connection's
        // rate each second. Decoded beforehand, so the timer only swaps values in.
        var live: Timer?
        if ProcessInfo.processInfo.environment["SLUICE_PANEL_LIVE"] == "1" {
            let core = tour.core
            let pool = try Self.requestPool(4_000)
            let rates = try (0..<2).map { try Self.activeList(phase: $0) }
            var next = 0, tick = 0
            live = Timer(timeInterval: 0.25, repeats: true) { _ in
                MainActor.assumeIsolated {
                    tick += 1
                    var list = core.connections
                    for _ in 0..<3 { list.append(pool[next % pool.count]); next += 1 }
                    if list.count > 2000 { list.removeFirst(list.count - 2000) }
                    core.connections = list
                    var logs = core.logs
                    for k in 0..<5 { logs.append(LogLine(id: 100_000 + tick * 5 + k, time: "23:59:59", level: "INFO", message: "HTTPS live.example.com:443 (Safari) -> Proxy [FINAL] via HK")) }
                    if logs.count > 2000 { logs.removeFirst(logs.count - 2000) }
                    core.logs = logs
                    if tick % 4 == 0 { core.activeConnections = rates[(tick / 4) % 2] }
                }
            }
            RunLoop.main.add(live!, forMode: .common)
        }
        defer { live?.invalidate() }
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
                if round == rounds { try shoot(window, "panel-in-use-\(kind.rawValue)") }
                print("panel-perf round=\(round) view=\(kind.rawValue) first=\(Int(first)) longestTurn=\(Int(longest)) busy=\(Int(total))")
            }
        }
    }

    /// `SLUICE_MAIN_PERF=1`: how long the main thread is held from a request for each page until its
    /// window has settled, the pages people switch between most, off screen. Prints, asserts nothing.
    func testMainPageSwitchTimes() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SLUICE_MAIN_PERF"] == "1")
        let tour = try open({ _ in AnyView(MainView().themeRoot()) }, size: NSSize(width: 1280, height: 820))
        defer { tour.cleanup() }
        let window = tour.window
        settle(window) { toolbar(window) }
        var turnStarted = 0.0, longest = 0.0, total = 0.0
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, activity in
            let now = CFAbsoluteTimeGetCurrent()
            if activity == .afterWaiting { turnStarted = now; return }
            if turnStarted > 0 { let ms = (now - turnStarted) * 1000; longest = max(longest, ms); total += ms; turnStarted = 0 }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        var taken: [Pane: [(Double, Double)]] = [:]
        for round in 1...6 {
            for pane in [Pane.policy, .nodes, .rule, .nodes, .activity, .nodes] {
                longest = 0; total = 0
                tour.core.requestedPane = pane
                settle(window, limit: 2) { toolbar(window) }
                if round > 1 { taken[pane, default: []].append((longest, total)) }
            }
        }
        func middle(_ values: [Double]) -> Int { Int(values.sorted()[values.count / 2]) }
        for (pane, times) in taken.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            print("main-perf page=\(pane.rawValue) longestTurn=\(middle(times.map(\.0))) busy=\(middle(times.map(\.1))) n=\(times.count)")
        }
    }

    /// A panel as in daily use: the 2,000 recent requests the core keeps, 300 open connections,
    /// 2,000 log lines (half of them routing lines). The DNS view reads the core's API, which a
    /// test has not: it stays empty.
    static func fillAsInUse(_ core: Core) throws {
        let hosts = ["github.com", "api.github.com", "objects.githubusercontent.com", "www.google.com", "fonts.gstatic.com",
                     "update.code.visualstudio.com", "registry.npmjs.org", "static.example.cn", "chatgpt.com", "claude.ai",
                     "www.youtube.com", "rr3.googlevideo.com", "weixin.qq.com", "slack.com", "api.example.org"]
        let apps = ["Safari", "Google Chrome", "Code", "Terminal", "ChatGPT", "Claude", "Slack", "Mail", "Music", "WeChat", "curl", "node"]
        let recent = (0..<2000).map { i in
            let host = hosts[i % hosts.count]
            return PanelRequestsCompareTests.request(10_000 + i, "\(host):443", rule: i % 3 == 0 ? "FINAL" : "DOMAIN-SUFFIX,\(host)",
                                                     policy: i % 4 == 0 ? "DIRECT" : "Proxy", outbound: i % 4 == 0 ? "DIRECT" : (i % 3 == 0 ? "JP" : "HK"),
                                                     process: apps[i % apps.count], up: 1_000 + i * 37, down: 20_000 + i * 913, open: i % 7 == 0)
        }
        core.connections = try JSONDecoder().decode([Connection].self, from: Data("[\(recent.joined(separator: ","))]".utf8))
        let active = (0..<300).map { i in
            let host = hosts[i % hosts.count]
            return #"{"id":\#(50_000 + i),"start_ms":\#(1_765_000_000_000 + i * 900),"network":"\#(i % 9 == 0 ? "udp" : "https")","target":"\#(host):443","src":"127.0.0.1:\#(20_000 + i)","#
                + #""rule":"\#(i % 3 == 0 ? "FINAL" : "DOMAIN-SUFFIX,\(host)")","policy":"\#(i % 4 == 3 ? "DIRECT" : "Proxy")","chain":[],"#
                + #""outbound":"\#(i % 4 == 3 ? "DIRECT" : "HK")","process":"\#(apps[i % apps.count])","up":\#(12_000 + i * 310),"down":\#(480_000 + i * 9_100),"#
                + #""rate_up":\#(i % 2 == 0 ? 1_200 + i * 3 : 0),"rate_down":\#(i % 2 == 0 ? 48_000 + i * 210 : 0)}"#
        }
        core.activeConnections = try JSONDecoder().decode([ActiveConnection].self, from: Data("[\(active.joined(separator: ","))]".utf8))
        core.activeConnectionsLoaded = true
        core.logs = (0..<2000).map { i in
            let host = hosts[i % hosts.count]
            let message = i % 2 == 0 ? "HTTPS \(host):443 (\(apps[i % apps.count])) -> Proxy [DOMAIN-SUFFIX,\(host)] via HK"
                : ["dns: resolved \(host) in \(i % 40) ms", "[HK] connected \(host):443 in \(200 + i % 90) ms", "rule-set updated: ai (\(i) rules)"][i % 3]
            return LogLine(id: i, time: String(format: "23:%02d:%02d", (i / 60) % 60, i % 60), level: i % 50 == 0 ? "WARN" : "INFO", message: message)
        }
    }

    /// Requests the live feed appends, numbered after the 2,000 kept ones.
    static func requestPool(_ count: Int) throws -> [Connection] {
        let hosts = ["github.com", "chatgpt.com", "www.google.com", "claude.ai", "slack.com", "registry.npmjs.org"]
        let apps = ["Safari", "Google Chrome", "Code", "ChatGPT", "Claude", "Slack"]
        let rows = (0..<count).map { i in
            PanelRequestsCompareTests.request(100_000 + i, "\(hosts[i % hosts.count]):443", rule: "DOMAIN-SUFFIX,\(hosts[i % hosts.count])",
                                              policy: i % 4 == 0 ? "DIRECT" : "Proxy", outbound: i % 4 == 0 ? "DIRECT" : "HK",
                                              process: apps[i % apps.count], up: 900 + i, down: 30_000 + i * 17)
        }
        return try JSONDecoder().decode([Connection].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
    }

    /// The 300 open connections with their rates at one of two moments.
    static func activeList(phase: Int) throws -> [ActiveConnection] {
        let hosts = ["github.com", "chatgpt.com", "www.google.com", "claude.ai", "slack.com", "registry.npmjs.org"]
        let apps = ["Safari", "Google Chrome", "Code", "ChatGPT", "Claude", "Slack"]
        let rows = (0..<300).map { i in
            #"{"id":\#(50_000 + i),"start_ms":\#(1_765_000_000_000 + i * 900),"network":"https","target":"\#(hosts[i % hosts.count]):443","src":"127.0.0.1:\#(20_000 + i)","#
            + #""rule":"FINAL","policy":"Proxy","chain":[],"outbound":"HK","process":"\#(apps[i % apps.count])","#
            + #""up":\#(12_000 + i * 310 + phase * 4_000),"down":\#(480_000 + i * 9_100 + phase * 90_000),"#
            + #""rate_up":\#((i + phase) % 2 == 0 ? 1_200 + i * 3 : 0),"rate_down":\#((i + phase) % 2 == 0 ? 48_000 + i * 210 : 0)}"#
        }
        return try JSONDecoder().decode([ActiveConnection].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
    }

    /// The search field in the window's toolbar (the panel's).
    private func toolbarSearchPrompt(_ window: NSWindow) -> String? {
        // Toolbar items can live outside the content view's ancestor tree on macOS.
        // Inspect the search item's own view before checking the window hierarchy.
        for item in window.toolbar?.items ?? [] where !item.isHidden {
            if let view = item.view, let field = views(NSSearchField.self, in: view).first {
                return field.placeholderString
            }
        }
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
                    // Titles are not pages; a row out of sight, or under the bars over the list, cannot
                    // be clicked (chosen another way it is brought out:
                    // `testTheChosenSidebarRowIsNeverUnderTheTakeoverBar`).
                    let visible = table.enclosingScrollView.map { scroll in
                        var seen = scroll.contentView.bounds
                        seen.origin.y += scroll.contentInsets.top; seen.size.height -= scroll.contentInsets.top + scroll.contentInsets.bottom
                        return table.convert(seen, from: scroll.contentView)
                    } ?? table.visibleRect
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
    /// closed stays closed through a visit elsewhere (two owners of one state).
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
        // Folded by AppKit alone, the switch still says open: the column comes back.
        core.requestedPane = .policy
        settle(window) { inspectorOpen() }
        guard inspectorOpen() else { return XCTFail("the policy page opens its inspector") }
        SplitColumnsKeepWindow.controllers(in: window).flatMap(\.splitViewItems).first { $0.behavior == .inspector }?.isCollapsed = true
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(inspectorOpen(), "folded by AppKit, it comes back")
    }

    /// The panel's switch says what its column is, as it opens, after its window changes size, with
    /// a request selected, and after one press.
    func testThePanelsInspectorIsWhatItsSwitchSays() throws {
        for (first, then) in [(1120.0, 1120.0), (880, 1500), (1500, 1120), (1120, 1500)] {
            let tour = try open({ _ in AnyView(PanelWindow()) }, size: NSSize(width: first, height: 760))
            defer { tour.cleanup() }
            let window = tour.window, core = tour.core
            func item() -> NSSplitViewItem? {
                SplitColumnsKeepWindow.controllers(in: window).lazy.compactMap { $0.splitViewItems.first { $0.behavior == .inspector } }.first
            }
            func isOpen() -> Bool {
                guard let item = item(), !item.isCollapsed else { return false }
                let view = item.viewController.view, frame = view.convert(view.bounds, to: nil)
                return frame.width >= 100 && frame.maxX <= (window.contentView?.bounds.width ?? 0) + 1
            }
            func says() -> String? { (window.toolbar?.items ?? []).filter { !$0.isHidden }.map(\.label).first { $0.contains("检查器") } }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.setContentSize(NSSize(width: then, height: 700))
            let rows = (1...14).map { #"{"id":\#($0),"time_ms":\#(1_800_000_000_000 + $0),"end_ms":\#(1_800_000_001_000 + $0),"network":"http","target":"a.test:80","policy":"DIRECT","rule":"FINAL","outbound":"DIRECT","process":"curl","up":1,"down":1,"http":true,"url":"http://a.test/\#($0)"}"# }
            core.connections = try JSONDecoder().decode([Connection].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
            core.connectionsLoaded = true
            core.requestedPanelView = .recent
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            settle(window) { isOpen() }
            func check(_ when: String) { XCTAssertEqual(says(), isOpen() ? "隐藏检查器" : "显示检查器", "\(Int(first)) to \(Int(then)), \(when)") }
            check("opened")
            let table = try XCTUnwrap(views(RequestTableView.self, in: try XCTUnwrap(window.contentView)).first { isShown($0) && $0.numberOfRows == 14 })
            table.selectRowIndexes([1], byExtendingSelection: false)
            settle(window) { isOpen() }
            check("a request selected")
            XCTAssertTrue(isOpen(), "it opens with its inspector")
            // AppKit folds a column by itself while it lays the window out, and tells no one.
            item()?.isCollapsed = true
            RunLoop.main.run(until: Date().addingTimeInterval(1))
            XCTAssertTrue(isOpen(), "folded by AppKit, it comes back")
            check("folded by AppKit")
            XCTAssertEqual(window.contentView?.bounds.width ?? 0, then, accuracy: 1, "the window kept its width")
        }
    }

    /// The activity page with traffic shows its inspector as the window opens, on the way back from
    /// another page, and after its window was made narrower: a page column that asked for the width
    /// it last had left the inspector no room, and it stayed shut behind a switch that said open
    /// (without traffic the page was narrow enough to hide it).
    func testTheActivityPageKeepsItsInspectorWithTraffic() throws {
        for (width, late) in [(DS.windowMinWidth, false), (1180.0, true), (1700.0, true)] {
            let tour = try open({ core in
                if !late { try? ActivityFixture.fill(core, problem: true) }
                return AnyView(MainView().themeRoot())
            }, size: NSSize(width: width, height: 820))
            defer { tour.cleanup() }
            let window = tour.window, core = tour.core
            // Each column where it is in the window: an open one pushed past the edge is not shown.
            func columns() -> String {
                let edge = window.contentView?.bounds.width ?? 0
                return SplitColumnsKeepWindow.controllers(in: window).flatMap { split in
                    split.splitViewItems.map { item in
                        let view = item.viewController.view, frame = view.convert(view.bounds, to: nil)
                        let name = item.behavior == .inspector ? "inspector" : item.behavior == .sidebar ? "sidebar" : "page"
                        return "\(name) \(item.isCollapsed || frame.maxX > edge + 1 || frame.width < 100 ? "shut" : "\(Int(frame.minX))+\(Int(frame.width))")"
                    }
                }.joined(separator: ", ")
            }
            if late {
                // As at launch: the window first, then the core answers.
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                try ActivityFixture.fill(core, problem: false)
                window.setContentSize(NSSize(width: width, height: 860))
            }
            func inspectorOpen() -> Bool { columns().contains("inspector") && !columns().contains("inspector shut") }
            // Traffic arrives after the window: the page is laid out again with its cards.
            for _ in 0..<3 { core.activeConnectionsAt = Date(); settle(window) { columns() } }
            XCTAssertTrue(inspectorOpen(), "\(Int(width)), as the window opens: \(columns())")
            for pane in [Pane.nodes, .activity, .service, .activity] {
                core.requestedPane = pane
                settle(window) { columns() }
                XCTAssertEqual(inspectorOpen(), pane != .service, "\(Int(width)), \(pane.title): \(columns())")
            }
        }
    }

    /// Hidden and shown again, the sidebar takes its room from the page: the columns together are
    /// as wide as the window. (The freeze on its first return shows only in a window on screen:
    /// `perf.sh`.)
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

    /// The chosen page's row is clear of the takeover bar however it was chosen, and stays so as the
    /// window gets shorter: one chosen in the list itself was left under the bar.
    func testTheChosenSidebarRowIsNeverUnderTheTakeoverBar() throws {
        let tour = try open({ _ in AnyView(MainView().themeRoot()) }, size: NSSize(width: 1120, height: 640))
        defer { tour.cleanup() }
        let window = tour.window
        settle(window) { rowPlaces(window) }
        let table = try sidebar(window), scroll = try XCTUnwrap(table.enclosingScrollView)
        func check(_ how: String) {
            settle(window) { rowPlaces(window) }
            XCTAssertGreaterThan(scroll.contentInsets.bottom, 60, "the bar's room")
            let row = table.rect(ofRow: table.selectedRow), seen = scroll.contentView.bounds
            XCTAssertGreaterThanOrEqual(row.minY, seen.minY + scroll.contentInsets.top - 1, how)
            XCTAssertLessThanOrEqual(row.maxY, seen.maxY - scroll.contentInsets.bottom + 1, how)
        }
        tour.core.requestedPane = .service
        check("asked for")
        tour.core.requestedPane = .activity
        check("the first page")
        for row in [table.numberOfRows - 2, table.numberOfRows - 1] { try click(row, of: table); check("chosen in the list, row \(row)") }
        window.setContentSize(NSSize(width: 1120, height: 760))
        check("taller")
        window.setContentSize(NSSize(width: 1120, height: 640))
        check("shorter again")
    }

    /// At every width and in both languages the panel shows which view it is on, every view can be
    /// chosen, and the search is there: nothing goes into the toolbar's overflow menu.
    func testThePanelsToolbarFitsAtEveryWidth() throws {
        for english in [false, true] {
            func run() throws {
                let tour = try open({ _ in AnyView(PanelWindow()) }, size: NSSize(width: 1280, height: 640))
                defer { tour.cleanup() }
                let window = tour.window
                func check(_ kind: RequestsViewKind, _ how: String) throws {
                    let how = "\(english ? "en" : "zh") \(kind) \(how)"
                    settle(window) { toolbar(window) + (window.toolbar?.visibleItems ?? []).map(\.itemIdentifier.rawValue) }
                    // Not the split view's own separator, which has nothing to press.
                    let items = (window.toolbar?.items ?? []).filter { !$0.isHidden && !($0 is NSTrackingSeparatorToolbarItem) }, seen = Set((window.toolbar?.visibleItems ?? []).map(ObjectIdentifier.init))
                    XCTAssertEqual(items.filter { !seen.contains(ObjectIdentifier($0)) }.map { "\($0.itemIdentifier.rawValue) \($0.label)" }, [], "\(how): in the overflow menu")
                    let segments = views(NSSegmentedControl.self, in: try XCTUnwrap(window.contentView?.superview)).filter(isShown)
                        .first { $0.segmentCount == RequestsViewKind.allCases.count }
                    if let segments {
                        XCTAssertEqual(segments.selectedSegment, RequestsViewKind.allCases.firstIndex(of: kind), how)
                        XCTAssertGreaterThanOrEqual(PanelToolbarFit.segmentsWidth, segments.frame.width, "\(how): the estimate")
                    } else {
                        XCTAssertTrue(items.contains { $0.menuFormRepresentation?.title == L(kind.title) }, "\(how): the menu names the view")
                    }
                    XCTAssertTrue(toolbarSearchPrompt(window) != nil || items.contains { $0.label == L("搜索") }, "\(how): the search")
                }
                for width in [1280, 1180, 1100, 1020, 960, 880] {
                    window.setContentSize(NSSize(width: CGFloat(width), height: 640))
                    tour.core.requestedPanelView = .recent
                    try check(.recent, "\(width)")
                    try shoot(window, "fit-\(english ? "en" : "zh")-\(width)")
                }
                for kind in RequestsViewKind.allCases { tour.core.requestedPanelView = kind; try check(kind, "narrowest") }
                // The room the sidebar leaves goes to the window's own buttons.
                let split = try XCTUnwrap(SplitColumnsKeepWindow.controllers(in: window).first { $0.splitViewItems.contains { $0.behavior == .sidebar } })
                split.toggleSidebar(nil)
                for width in [880, 960, 1040, 1100] {
                    window.setContentSize(NSSize(width: CGFloat(width), height: 640))
                    try check(.logs, "\(width), sidebar folded")
                }
                try shoot(window, "fit-\(english ? "en" : "zh")-folded")
            }
            if english { try EnglishFixture.run(run) } else { try run() }
        }
    }

    /// The pane under the list never leaves it fewer than six rows, however tall it was dragged in a
    /// larger window.
    func testTheListKeepsSixRowsOverATallDetailPane() throws {
        let tour = try open({ _ in AnyView(PanelWindow()) }, size: NSSize(width: 1100, height: 900))
        defer { tour.cleanup() }
        let window = tour.window, core = tour.core
        core.preferences.set(700.0, forKey: "pane.height.panel.exchange")
        let rows = (1...20).map { #"{"id":\#($0),"time_ms":\#(1_800_000_000_000 + $0),"end_ms":\#(1_800_000_001_000 + $0),"network":"http","target":"a.test:80","policy":"DIRECT","rule":"FINAL","outbound":"DIRECT","process":"curl","up":1,"down":1,"http":true,"url":"http://a-long-host.example.com:18110/v1/collections/items/\#($0)/details.json"}"# }
        core.connections = try JSONDecoder().decode([Connection].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
        core.connectionsLoaded = true
        core.requestedPanelView = .recent
        settle(window) { toolbar(window) }
        let table = try XCTUnwrap(views(RequestTableView.self, in: try XCTUnwrap(window.contentView)).first { isShown($0) && $0.numberOfRows == 20 })
        let scroll = try XCTUnwrap(table.enclosingScrollView)
        func seen() -> CGFloat { scroll.contentView.bounds.height - scroll.contentInsets.top - scroll.contentInsets.bottom }
        let alone = seen()
        table.selectRowIndexes([3], byExtendingSelection: false)
        for height in [900, 640, 532] {
            window.setContentSize(NSSize(width: 1100, height: CGFloat(height)))
            settle(window) { [seen()] }
            XCTAssertLessThan(seen(), alone, "the pane is there")
            XCTAssertGreaterThanOrEqual(seen(), 6 * DS.panelRowHeight, "\(height)")
        }
        try shoot(window, "six-rows")
    }
}
