import os
import SwiftUI
import XCTest
@testable import SluiceApp

/// What pages do with more than fits, and with edits not saved yet. The page fixtures were nearly
/// all a stopped core with nothing to list, so a fourth problem dropped without a word and a port
/// lost by visiting another page were never drawn.
@MainActor final class BusyPagesTests: XCTestCase {
    /// A running Mac with more of everything than the activity page lists: six subscriptions, six
    /// sources of traffic, two guarded services. Also the `activity-busy` and `guard-busy` pages.
    static func core() throws -> (core: Core, cleanup: () -> Void) {
        let (core, _, cleanup) = try RichPageSnapshotTests.fixture()
        let names = ["RESIP", "魔戒", "备用", "家庭", "公司", "测试"]
        core.subscriptions = try names.enumerated().map { i, name in
            try JSONDecoder().decode(SubscriptionStatus.self, from: Data(#"{"group":"\#(name)","url":"x","download":\#((i + 1) * 20_000_000_000),"total":200000000000,"node_count":\#(i + 3)}"#.utf8))
        }
        core.catalogNodes = names.enumerated().map { i, name in
            SubscriptionNode(id: "busy\(i)", name: "节点 \(i)", source: name, kind: "Trojan", server: "n\(i).example.net", port: 443)
        }
        let totals = names.indices.map { #"{"name":"busy\#($0)","up":0,"down":\#(($0 + 1) * 1_000_000_000)}"# }.joined(separator: ",")
        core.stats = try JSONDecoder().decode(TrafficStats.self, from: Data(#"{"up":0,"down":21000000000,"active":6,"policies":[],"nodes":[\#(totals)],"history":[]}"#.utf8))
        var settings = EgressGuardSettings(core.readConfig())
        for id in ["chatgpt", "claude"] {
            settings.entries.append(try XCTUnwrap(EgressGuardPreset.builtIn.first { $0.id == id }).entry(policy: "默认", expect: ["203.0.113.0/28"]))
        }
        try settings.applied(to: core.readConfig()).write(toFile: core.configPath, atomically: true, encoding: .utf8)
        return (core, cleanup)
    }

    static func problems(_ count: Int) -> AppEvents {
        let events = AppEvents(journal: nil)
        events.sync(problems: (1...count).map { CoreProblem(code: "fetch.not_found", subject: .init(kind: "subscription", name: "订阅 \($0)")) },
                    now: Date(timeIntervalSince1970: 1_800_000_000))
        return events
    }

    func testTheProxyServiceDraftKeepsEveryEdit() {
        var saved = LanSettings()
        saved.user = "a"; saved.password = "b"; saved.allowLan = true
        var edited = saved
        edited.allowLan = false; edited.user = ""; edited.password = ""; edited.allowedIPs = "192.168.1.0/24"; edited.gatewayMode = true
        XCTAssertEqual(LanSettings(draft: edited.draft(over: saved), over: saved), edited)
        XCTAssertEqual(saved.draft(over: saved), [:], "nothing changed, nothing kept")
    }

    /// The page left with a change not saved, then opened again: the change is still there.
    func testTheProxyServicePageKeepsItsDraftBetweenVisits() async throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        core.setFormDraft(ProxyServicePage.draftPage, ["allow-lan": "true", "lan-allowed-ips": "10.0.0.0/8"])
        for _ in 1...2 {
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ProxyServicePage().environment(core).defaultAppStorage(core.preferences))
            window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(300))
            window.close()
            XCTAssertEqual(core.formDraft(ProxyServicePage.draftPage), ["allow-lan": "true", "lan-allowed-ips": "10.0.0.0/8"])
        }
    }

    /// In a window too short for the page, an unsaved change shows its save button at the foot; with
    /// nothing changed there is no bar.
    func testAnUnsavedPageShowsItsSaveButtonAtAnyHeight() throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        func accented(_ page: some View) throws -> Int {
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 820, height: 380), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            defer { window.close() }
            let host = NSHostingView(rootView: page.environment(core).defaultAppStorage(core.preferences).tint(DS.accent))
            window.contentView = host
            window.orderFront(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let picture = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: picture)
            let scale = picture.pixelsHigh / 380
            var count = 0
            // The last 50 points: the bar, and nothing blue of the page's own.
            for y in stride(from: picture.pixelsHigh - 50 * scale, to: picture.pixelsHigh, by: scale) {
                for x in stride(from: picture.pixelsWide - 180 * scale, to: picture.pixelsWide, by: scale) {
                    guard let colour = picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if colour.blueComponent > colour.redComponent + 0.3 { count += 1 }
                }
            }
            return count
        }
        XCTAssertEqual(try accented(ProxyServicePage()), 0)
        XCTAssertEqual(try accented(DNSSettingsView()), 0)
        core.setFormDraft(ProxyServicePage.draftPage, ["allow-lan": "true"])
        core.setFormDraft("dns", ["dns-server": "1.1.1.1"])
        XCTAssertGreaterThan(try accented(ProxyServicePage()), 200)
        XCTAssertGreaterThan(try accented(DNSSettingsView()), 200)
    }

    /// Another route leaves through another address: the inspector asks again by itself.
    func testThePublicExitFollowsTheRoute() async throws {
        let (core, cleanup) = try Self.core()
        defer { cleanup() }
        let asked = OSAllocatedUnfairLock(initialState: 0)
        core.ipLookup = { _ in asked.withLock { $0 += 1 }; throw URLError(.cannotConnectToHost) }
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Form { ThisMacInspector(stats: nil, pane: .constant(.activity)) }
            .environment(core).defaultAppStorage(core.preferences))
        window.orderFront(nil)
        defer { window.close() }
        func waitFor(_ count: Int) async throws {
            for _ in 1...100 where asked.withLock({ $0 }) < count { try await Task.sleep(for: .milliseconds(30)) }
        }
        try await waitFor(1)
        try await Task.sleep(for: .milliseconds(300))
        let shown = asked.withLock { $0 }
        XCTAssertGreaterThan(shown, 0)
        core.mode = core.mode == "direct" ? "global" : "direct"
        try await waitFor(shown + 1)
        XCTAssertGreaterThan(asked.withLock { $0 }, shown, "the route changed and the old exit stayed")
    }

    func testTheCommandPaletteOffersEnhancedMode() {
        var state = CommandPaletteModel.Snapshot()
        XCTAssertFalse(CommandPaletteModel.commands(state).contains { $0.action == .enhancedMode(true) })
        state.canEnhance = true
        XCTAssertEqual(CommandPaletteModel.filter(CommandPaletteModel.commands(state), query: "增强").first?.action, .enhancedMode(true))
        state.enhancedModeOn = true
        XCTAssertTrue(CommandPaletteModel.commands(state).contains { $0.action == .enhancedMode(false) })
    }

    func testArrowsStopAtTheEndsOfTheGuardList() {
        let names = ["a", "b"]
        XCTAssertEqual(GuardServicesList.neighbour(of: "a", step: 1, in: names), "b")
        XCTAssertNil(GuardServicesList.neighbour(of: "b", step: 1, in: names))
        XCTAssertNil(GuardServicesList.neighbour(of: "a", step: -1, in: names))
    }

    /// A click's focus does not select a service (its tap does, once); only Tab does.
    func testOnlyKeyboardFocusSelectsAGuardService() {
        XCTAssertTrue(GuardServicesList.focusFromKeyboard(.keyDown))
        XCTAssertFalse(GuardServicesList.focusFromKeyboard(.leftMouseDown))
        XCTAssertFalse(GuardServicesList.focusFromKeyboard(.leftMouseUp))
        XCTAssertFalse(GuardServicesList.focusFromKeyboard(nil))
    }

    /// One item with undo is deleted without asking; the command still reads as destructive.
    func testADeletionWithUndoDoesNotAsk() {
        let saved = Confirmation.ask
        defer { Confirmation.ask = saved }
        Confirmation.ask = { _, _ in XCTFail("asked") }
        var set = CommandSet(), deleted = 0
        set.set(.delete, confirm: .undoable) { deleted += 1 }
        XCTAssertTrue(set[.delete]?.destructive == true)
        set[.delete]?.perform()
        XCTAssertEqual(deleted, 1)
    }
}

/// Tables when many rows come or go at once: a core that was just read, a filter taken off, a
/// subscription opened. The system's table inserts them one by one and measures each, holding
/// every window of the app meanwhile (`TableBatch`).
@MainActor final class ManyRowsTests: XCTestCase {
    /// The longest single turn of the run loop: what people feel as a freeze.
    private func longestTurn(_ window: NSWindow, _ seconds: TimeInterval = 3) -> TimeInterval {
        var worst = 0.0
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            let start = Date()
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            window.contentView?.layoutSubtreeIfNeeded()
            worst = max(worst, Date().timeIntervalSince(start))
        }
        return worst
    }
    private func window(_ view: some View, _ core: Core, _ defaults: UserDefaults) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view.environment(core).defaultAppStorage(defaults)))
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1280, height: 760))
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        _ = longestTurn(window, 2)
        return window
    }
    private func check(_ times: KeyValuePairs<String, TimeInterval>) {
        print("ROWS", times.map { "\($0) \(Int($1 * 1000)) ms" }.joined(separator: ", "))
        for (name, time) in times { XCTAssertLessThan(time, 1.5, "\(name): the table held the app") }
    }
    private func table(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if let table = view as? NSTableView, table.numberOfColumns > 3 { return table }
        return view.subviews.lazy.compactMap { self.table(in: $0) }.first
    }

    func testOneRowMovingIsNoBatch() {
        let rows = (1...500).map(String.init)
        XCTAssertFalse(TableBatch.isMany(from: rows, to: ["500"] + rows.dropLast()), "one row to the top")
        XCTAssertFalse(TableBatch.isMany(from: rows, to: ["new"] + rows), "one row arriving")
        XCTAssertTrue(TableBatch.isMany(from: rows, to: rows.sorted()), "the whole list sorted")
        XCTAssertTrue(TableBatch.isMany(from: rows, to: Array(rows.prefix(100))), "a filter put on")
    }

    func testRequests() throws {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        func requests(_ count: Int) throws -> [Connection] {
            let rows = (1...count).map { id in
                #"{"id":\#(id),"time_ms":\#(1_800_000_000_000 + id),"end_ms":\#(1_800_000_001_000 + id),"network":"tcp","target":"host\#(id % 300).example.com:443","policy":"Proxy","rule":"FINAL","outbound":"\#(id % 4 == 0 ? "DIRECT" : "HK")","process":"App\#(id % 12)","up":1024,"down":4096}"#
            }
            return try JSONDecoder().decode([Connection].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
        }
        core.connections = try requests(1)
        core.connectionsLoaded = true
        let window = window(PanelWindow(), core, defaults)
        defer { window.close() }
        core.connections = try requests(2000)
        let arriving = longestTurn(window)
        let table = try XCTUnwrap(table(in: window.contentView))
        XCTAssertEqual(table.numberOfRows, 2000)
        table.sortDescriptors = [try XCTUnwrap(table.tableColumns[2].sortDescriptorPrototype)]
        let sorted = longestTurn(window)
        core.requestFocus = RequestFocus(requestID: nil, host: "host7.example.com", failedOnly: false)
        let narrowed = longestTurn(window)
        core.requestFocus = RequestFocus(requestID: nil, host: "", failedOnly: false)
        check(["arriving": arriving, "sorted": sorted, "narrowed": narrowed, "widened": longestTurn(window)])
    }

    func testNodes() throws {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        func nodes(_ count: Int) -> [SubscriptionNode] {
            (1...count).map { SubscriptionNode(id: "many\($0)", name: "节点 \($0)", source: "Many", kind: "Trojan", server: "n\($0).example.net", port: 443) }
        }
        core.catalogNodes = nodes(1)
        let window = window(NodesPage(intent: .constant(nil)), core, defaults)
        defer { window.close() }
        core.catalogNodes = nodes(2000)
        let arriving = longestTurn(window)
        let table = try XCTUnwrap(table(in: window.contentView) as? NodesTableView)
        XCTAssertGreaterThan(table.numberOfRows, 2000)
        table.sortDescriptors = [NSSortDescriptor(key: "server", ascending: false)]
        let sorted = longestTurn(window)
        // The source of the last of them, folded and opened from the keyboard.
        table.selectRowIndexes([table.numberOfRows - 10], byExtendingSelection: false)
        _ = longestTurn(window, 0.3)
        XCTAssertTrue(table.owner?.arrow(opens: false) == true)
        _ = longestTurn(window, 0.3)
        XCTAssertTrue(table.owner?.arrow(opens: false) == true)
        let closed = longestTurn(window)
        XCTAssertLessThan(table.numberOfRows, 100)
        XCTAssertTrue(table.owner?.arrow(opens: true) == true)
        check(["arriving": arriving, "sorted": sorted, "closed": closed, "opened": longestTurn(window)])
    }

    func testRules() throws {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        let window = window(RuleView(), core, defaults)
        defer { window.close() }
        let text = core.readConfig()
        let many = (1...2000).map { "DOMAIN-SUFFIX,host\($0).example.com,DIRECT" }.joined(separator: "\n")
        try text.replacingOccurrences(of: "[Rule]\n", with: "[Rule]\n" + many + "\n").write(toFile: core.configPath, atomically: true, encoding: .utf8)
        core.configRevision += 1
        let arriving = longestTurn(window)
        XCTAssertGreaterThan(try XCTUnwrap(table(in: window.contentView)).numberOfRows, 2000)
        check(["arriving": arriving])
    }
}
