import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The nodes page's own table and gauge in a real window off every screen, with a list as long as
/// people's: what a click, a key, a fold, a narrow window and a visit elsewhere leave behind.
@MainActor final class NodesTableTests: XCTestCase {
    private struct Page { let core: Core, window: FrontWindow, table: NodesTableView, defaults: UserDefaults, cleanup: () -> Void }

    /// Two subscriptions' 118 nodes, a day of tests, three groups using a node each.
    static func fill(_ core: Core) throws {
        let regions = [("香港", 42), ("台湾", 68), ("日本", 78), ("新加坡", 92), ("韩国", 104), ("美国", 168), ("英国", 232), ("德国", 214)]
        var nodes: [SubscriptionNode] = [], days: [String: NodeDay] = [:], state: UInt64 = 7
        func random(_ below: Int) -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int((state >> 33) % UInt64(below)) }
        core.nodeLatencies = [:]
        for (source, count, kinds) in [("RESIP", 46, ["anytls", "trojan"]), ("魔戒", 72, ["hysteria2", "tuic", "vless"])] {
            for i in 0..<count {
                let (region, base) = regions[random(regions.count)]
                let name = "\(region) \(String(format: "%02d", i + 1)) · \(source == "RESIP" ? "IEPL 专线" : "BGP")" + ["", "", " x2", " x0.5"][random(4)]
                let node = SubscriptionNode(id: subscriptionNodeReference(source: source, name: name), name: name, source: source, kind: kinds[random(kinds.count)],
                                            server: "n\(i).\(source == "RESIP" ? "resip.example.net" : "mj.example.org")", port: 443)
                nodes.append(node)
                let roll = random(100)
                if roll < 8 { continue }
                core.nodeLatencies[node.id] = roll < 12 ? -1 : max(18, base + random(base) / 2 - base / 5)
                var day = NodeDay()
                for hour in (random(3))..<NodeDay.hours {
                    let failures = roll < 12 && hour > 20 ? 6 : random(100) < (random(8) == 0 ? 20 : 2) ? [1, 2, 3, 6][random(4)] : 0
                    day.hours[hour] = .init(samples: 6, failures: failures, averageMs: failures == 6 ? nil : base + random(20))
                    day.total.samples += 6; day.total.failures += failures
                }
                day.total.averageMs = base + 8
                days[node.id] = day
            }
        }
        core.catalogNodes = nodes
        core.catalogLoadedAt = Date()
        core.groups = [("默认", 3), ("AI", 7), ("媒体", 12)].map { name, index in
            PolicyGroup(group: name, type: "select", selected: nodes[index].id, options: nodes.prefix(20).map { GroupOption(name: $0.id, latencyMs: core.nodeLatencies[$0.id]) })
        }
        NodeDayHistory.shared.days = days
    }

    private func open(_ root: AnyView = AnyView(MainView().themeRoot()), size: NSSize = NSSize(width: 1280, height: 820)) throws -> Page {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        core.findCore = { nil }
        core.ipLookup = { _ in throw URLError(.cannotConnectToHost) }
        core.localAddresses = { [LocalIPAddress(interface: "en0", address: "192.168.1.20", interfaceName: "Wi-Fi")] }
        try Self.fill(core)
        let kept = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.contains("nodes.native") }
        kept.keys.forEach(UserDefaults.standard.removeObject)
        let controller = NSHostingController(rootView: root.defaultAppStorage(defaults).environment(core).environment(\.locale, Locale(identifier: "zh_Hans_CN")))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = FrontWindow(contentViewController: controller)
        window.front = true
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        core.requestedPane = .nodes
        wait(1.2)
        let table = try XCTUnwrap(find(NodesTableView.self, in: window.contentView))
        return Page(core: core, window: window, table: table, defaults: defaults, cleanup: { window.close(); NodeDayHistory.shared.days = [:]; cleanup() })
    }
    private func wait(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        return view as? T ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }
    private func title(_ page: Page, _ row: Int) -> String? {
        page.table.view(atColumn: 0, row: row, makeIfNecessary: true).flatMap { ($0 as? NSTableCellView)?.textField?.stringValue }
    }
    private func click(_ page: Page, _ row: Int, x: CGFloat) {
        let rect = page.table.rect(ofRow: row), point = page.table.convert(NSPoint(x: x, y: rect.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: page.window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0).map { NSApp.postEvent($0, atStart: false) }
        }
        let end = Date().addingTimeInterval(0.5)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        }
    }
    /// The first row under the header, which lies over the clip view.
    private func toTop(_ table: NSTableView) {
        guard let scroll = table.enclosingScrollView else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: -scroll.contentView.contentInsets.top)); wait(0.2)
    }
    private func press(_ page: Page, _ key: NSEvent.SpecialKey, code: UInt16) {
        let text = String(UnicodeScalar(key.rawValue).map(Character.init) ?? " ")
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: page.window.windowNumber, context: nil,
                         characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code).map(page.table.keyDown)
        wait(0.45)
    }

    func testRowsFoldSelectAndKeepTheirStripes() throws {
        let page = try open(size: NSSize(width: 1280, height: 700))
        defer { page.cleanup() }
        let table = page.table, all = table.numberOfRows
        // Two subscriptions, the hand-added nodes and the chains, each with a row of its own.
        XCTAssertGreaterThan(all, 120)
        click(page, 5, x: 220)
        XCTAssertEqual(table.selectedRowIndexes, [5], "a click selects its row")
        // The arrow folds the source; the rows under it slide up and keep their own stripes.
        func stripes() -> [String: Bool] {
            let range = table.rows(in: table.visibleRect)
            return Dictionary((range.location..<(range.location + range.length)).compactMap { row in
                guard let view = table.rowView(atRow: row, makeIfNecessary: false) as? CardRowView, let name = title(page, row), !name.isEmpty else { return nil }
                return (name, view.striped)
            }, uniquingKeysWith: { a, _ in a })
        }
        table.scrollRowToVisible(60); wait(0.3)
        let before = stripes()
        toTop(table)
        click(page, 0, x: 20)
        XCTAssertEqual(table.numberOfRows, all - 46, "folded")
        table.scrollRowToVisible(20); wait(0.3)
        let shared = Set(before.keys).intersection(stripes().keys), after = stripes()
        XCTAssertGreaterThan(shared.count, 3, "some rows are seen both times")
        XCTAssertTrue(shared.allSatisfy { before[$0] == after[$0] }, "a source folded away turned the stripes under it")
        toTop(table)
        click(page, 0, x: 20)
        XCTAssertEqual(table.numberOfRows, all, "opened again")
        // The keyboard: from a node to its source, closed and opened, as Finder's list.
        table.selectRowIndexes([4], byExtendingSelection: false); wait(0.2)
        press(page, .leftArrow, code: 123)
        XCTAssertEqual(table.selectedRowIndexes, [0])
        press(page, .leftArrow, code: 123)
        XCTAssertEqual(table.numberOfRows, all - 46)
        press(page, .rightArrow, code: 124)
        XCTAssertEqual(table.numberOfRows, all)
        table.cancelOperation(nil); wait(0.2)
        XCTAssertTrue(table.selectedRowIndexes.isEmpty, "Esc clears the selection")
    }

    /// Nodes keep their source's order: a row pulled at goes nowhere and stays (`CardTableTests`).
    func testARowPulledAtStays() throws {
        let page = try open()
        defer { page.cleanup() }
        toTop(page.table)
        for row in [0, 2] {
            let rect = page.table.rect(ofRow: row), from = page.table.convert(NSPoint(x: 200, y: rect.midY), to: nil)
            func event(_ type: NSEvent.EventType, _ by: CGFloat) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: from.x + by / 3, y: from.y - by), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: page.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            for by in [6, 12, 20] as [CGFloat] { NSApp.postEvent(try event(.leftMouseDragged, by), atStart: false) }
            NSApp.postEvent(try event(.leftMouseUp, 20), atStart: false)
            page.table.mouseDown(with: try event(.leftMouseDown, 0))
            while NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) != nil {}
            wait(0.2)
            XCTAssertTrue(page.table.hiddenRowIndexes.isEmpty)
            XCTAssertEqual(page.table.rect(ofRow: row).height, rect.height)
        }
    }

    func testTheRowsMenuIsThePagesOwn() throws {
        let page = try open(size: NSSize(width: 1280, height: 700))
        defer { page.cleanup() }
        let owner = try XCTUnwrap(page.table.owner), menu = try XCTUnwrap(page.table.menu)
        // With no row clicked: adding.
        owner.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.count, 3)
        // The header offers the columns that may go, those shown checked.
        let columns = try XCTUnwrap(page.table.headerView?.menu)
        owner.menuNeedsUpdate(columns)
        XCTAssertEqual(columns.items.map(\.title), ["协议", "地区", "服务器", "24 小时可用率"])
        XCTAssertEqual(columns.items.first { $0.title == "地区" }?.state, .off)
        XCTAssertEqual(columns.items.first { $0.title == "24 小时可用率" }?.state, .on)
        // Sorted from a header: each source by itself, the source rows where they were.
        page.table.sortDescriptors = [NSSortDescriptor(key: "latency", ascending: true)]
        wait(0.5)
        XCTAssertEqual(page.defaults.string(forKey: "nodes.sort"), "latency")
        XCTAssertTrue(page.table.isGroupRowForTests(0))
        page.table.sortDescriptors = [NSSortDescriptor(key: "uptime", ascending: false)]
        wait(0.5)
        XCTAssertEqual(page.defaults.string(forKey: "nodes.sort"), "uptime-desc")
    }

    func testTheColumnsFitEveryWidthAndComeBackWhole() throws {
        let page = try open()
        defer { page.cleanup() }
        for width in [1120.0, 1280, 1700, 1120, 1500] {
            page.window.setContentSize(NSSize(width: width, height: 760)); wait(0.6)
            let room = try XCTUnwrap(page.table.enclosingScrollView).contentSize.width
            XCTAssertLessThanOrEqual(page.table.frame.width, room + 1, "\(Int(width)): the table scrolls sideways")
            XCTAssertTrue(page.table.owner?.rowsAreWhole == true, "\(Int(width)): a column came back without its cells")
            // The drawn columns, not only their widths: narrowed past its limit, the latency column
            // was still drawn at its wide form's width, half of it outside the page.
            let latency = page.table.column(withIdentifier: NSUserInterfaceItemIdentifier("latency"))
            XCTAssertLessThanOrEqual(page.table.rect(ofColumn: latency).maxX, room + 1, "\(Int(width)): the latency column is cut")
            XCTAssertEqual(page.table.rect(ofColumn: latency).width, page.table.tableColumns[latency].width, accuracy: 0.5)
        }
        // Away: the page is kept, but hidden for good, and lets the keyboard go; a key pressed on
        // another page must not reach a node nobody sees.
        page.table.selectRowIndexes([3], byExtendingSelection: false)
        page.window.makeFirstResponder(page.table)
        page.core.requestedPane = .rule; wait(0.6)
        XCTAssertTrue(page.table.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(page.window.firstResponder === page.table)
        // And back: whole again, where it was.
        page.core.requestedPane = .nodes; wait(0.8)
        let again = try XCTUnwrap(find(NodesTableView.self, in: page.window.contentView))
        XCTAssertGreaterThan(again.numberOfRows, 120)
        XCTAssertTrue(again.owner?.rowsAreWhole == true)
    }

    func testTheGaugeAndTheTableShowOneAnother() throws {
        let page = try open()
        defer { page.cleanup() }
        let plot = try XCTUnwrap(find(NodesPlotView.self, in: page.window.contentView))
        // A dot far down the list: picked, its row is selected and brought into view.
        let last = try XCTUnwrap(page.core.catalogNodes.last { (page.core.nodeLatencies[$0.id] ?? -1) >= 0 })
        plot.pick?(last.id); wait(0.8)
        let row = try XCTUnwrap(page.table.selectedRowIndexes.first)
        XCTAssertGreaterThan(row, 80)
        XCTAssertTrue(page.table.visibleRect.intersects(page.table.rect(ofRow: row)))
        XCTAssertEqual(title(page, row), NodeRow.parts(of: last.name).name)
        // The pointer on the chart marks the row, and on a row the chart's reading.
        plot.hover?.id = last.id; wait(0.2)
        XCTAssertTrue((page.table.rowView(atRow: row, makeIfNecessary: false) as? CardRowView)?.hovering == true)
        page.table.owner?.pointer(at: -1); wait(0.1)
        XCTAssertNil(plot.hover?.id)
    }

    // MARK: parts

    func testEveryDotHasAPlaceInsideTheChart() {
        for count in [0, 1, 40, 145, 600, 3000] {
            let dots = (0..<count).map { NodesGaugeFacts.Dot(id: "\($0)", name: "", milliseconds: $0 % 9 == 0 ? nil : 20 + ($0 * 37) % 700, current: false, testing: false) }
            let size = CGSize(width: 420, height: 108), layout = NodesPlotLayout(dots, size: size)
            XCTAssertEqual(layout.points.count, count)
            XCTAssertTrue(layout.points.allSatisfy { $0.x >= 0 && $0.x <= size.width && $0.y >= 0 && $0.y <= NodesPlotLayout.base(size) }, "\(count) dots")
        }
        XCTAssertLessThan(LatencyScale.position(30), LatencyScale.position(60))
        XCTAssertEqual(LatencyScale.position(5), 0); XCTAssertEqual(LatencyScale.position(5_000), 1)
    }

    func testTheScalesLastValueStaysClearOfTheFailedOnes() {
        for width in stride(from: CGFloat(240), through: 1200, by: 60) {
            let ticks = NodesPlotView.ticks(width: width)
            for (one, next) in zip(ticks, ticks.dropFirst()) { XCTAssertGreaterThan(next.label, one.label + one.text.size().width, "\(width)") }
            let last = ticks[ticks.count - 1]
            XCTAssertGreaterThanOrEqual(width + NodesPlotLayout.failedGap - (last.label + last.text.size().width), 24, "\(width)")
        }
        XCTAssertEqual(NodesPlotView.ticks(width: 600).first?.text.string, "≤ 20 ms")
    }

    func testANameLosesOnlyTheFlagTheRowDraws() {
        func parts(_ name: String) -> [String] { let p = NodeRow.parts(of: name); return [p.name, p.multiplier] }
        XCTAssertEqual(parts("🇭🇰 香港 01 · IEPL 专线 x2"), ["香港 01 · IEPL 专线", "x2"])
        XCTAssertEqual(parts("香港 02|0.5x"), ["香港 02|", "0.5x"])
        XCTAssertEqual(parts("Linux2"), ["Linux2", ""], "a word's own end is no multiplier")
        XCTAssertEqual(parts("🇺🇸"), ["🇺🇸", ""], "a name that is a flag stays")
        XCTAssertEqual(parts("x2"), ["x2", ""])
    }

    func testTheCoresHoursBecomeTheLastDay() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000), hour = UInt64(1_800_000_000 / 3600) * 3_600_000
        let json = #"{"records":[],"hours":[{"hour_ms":\#(hour),"node":"HK","tests":4,"failures":1,"rtt_count":3,"rtt_total_ms":150},"#
            + #"{"hour_ms":\#(hour - 23 * 3_600_000),"node":"HK","tests":2,"failures":0,"rtt_count":2,"rtt_total_ms":80},"#
            + #"{"hour_ms":\#(hour - 24 * 3_600_000),"node":"JP","tests":2,"failures":0,"rtt_count":0,"rtt_total_ms":0}]}"#
        let span = try JSONDecoder().decode(APIClient.NodeHistorySpan.self, from: Data(json.utf8))
        let days = NodeDay.fold(hours: span.hours, records: span.records, now: now)
        let day = try XCTUnwrap(days["HK"])
        XCTAssertEqual(day.hours.count, 24)
        XCTAssertEqual(day.hours.last, .init(samples: 4, failures: 1, averageMs: 50))
        XCTAssertEqual(day.hours.first?.samples, 2)
        XCTAssertEqual(day.total.samples, 6); XCTAssertEqual(day.total.failures, 1)
        XCTAssertNil(days["JP"], "a day ago is out of the window")
        // A core that lists tests one by one gives the same day.
        let tests = (0..<4).map { NodeTestRecord(timeMs: hour + UInt64($0), node: "HK", ok: $0 > 0, rttMs: $0 > 0 ? 50 : nil) }
        XCTAssertEqual(NodeDay.fold(hours: [], records: tests, now: now)["HK"]?.hours.last, day.hours.last)
    }

    /// `SLUICE_NODES_SHOTS=<folder>`: the page as the window in front draws it, light and dark, to look at.
    func testNodesPictures() throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_NODES_SHOTS"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("set SLUICE_NODES_SHOTS") }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = try open()
        defer { page.cleanup() }
        func shoot(_ name: String) throws {
            wait(0.6)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-o", "-l\(page.window.windowNumber)", folder.appendingPathComponent(name + ".png").path]
            try process.run(); process.waitUntilExit()
        }
        for dark in [false, true] {
            page.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let tail = dark ? "-dark" : ""
            page.table.deselectAll(nil)
            try shoot("nodes" + tail)
            page.table.selectRowIndexes([4], byExtendingSelection: false); page.window.makeFirstResponder(page.table); page.table.owner?.pointer(at: 7)
            try shoot("nodes-selected" + tail)
            page.table.owner?.pointer(at: -1)
            for pane in [Pane.activity, .policy, .egressGuard, .service, .profile] { page.core.requestedPane = pane; try shoot("\(pane.rawValue)\(tail)") }
            page.core.requestedPane = .nodes; wait(0.6)
        }
        page.window.appearance = NSAppearance(named: .aqua)
        page.window.setContentSize(NSSize(width: 1120, height: 700)); try shoot("nodes-1120")
        page.window.setContentSize(NSSize(width: 1700, height: 820)); try shoot("nodes-1700")
    }
}

private extension NodesTableView {
    func isGroupRowForTests(_ row: Int) -> Bool { delegate?.tableView?(self, isGroupRow: row) == true }
}
