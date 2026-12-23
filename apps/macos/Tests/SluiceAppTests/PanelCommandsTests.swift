import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// What the panel's toolbar items act on: the list on screen when they are clicked.
@MainActor final class PanelCommandsTests: XCTestCase {
    private func wait(_ seconds: TimeInterval = 0.5) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func host(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil); wait()
        return window
    }
    private func table(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        return view as? NSTableView ?? view.subviews.lazy.compactMap { self.table(in: $0) }.first
    }
    private func connections(_ ids: ClosedRange<Int>, http: Bool) throws -> [Connection] {
        let rows = ids.map { id in
            #"{"id":\#(id),"time_ms":\#(1_800_000_000_000 + id),"end_ms":1800000060000,"network":"tcp","target":"h\#(id).test:443","policy":"DIRECT","rule":"FINAL","outbound":"DIRECT","process":"curl","up":1,"down":1"#
                + (http ? #","http":true"# : "") + "}"
        }
        return try JSONDecoder().decode([Connection].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
    }

    func testTheRequestItemsFollowTheList() throws {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        core.findCore = { nil }
        core.connections = try connections(1...3, http: false); core.connectionsLoaded = true
        let commands = PanelCommands()
        let window = host(DashboardRequestsView(active: false).environment(\.panelCommands, commands).environment(core).defaultAppStorage(defaults))
        defer { window.close() }
        func export() -> PanelCommands.Entry? { commands.more.first { $0.title == "导出 HAR…" } }
        XCTAssertEqual(export()?.enabled, false)
        core.connections = try connections(1...6, http: true); wait()
        XCTAssertEqual(export()?.enabled, true, "an HTTP request came and nothing else changed")

        commands.runToggle(); wait()
        XCTAssertEqual(table(in: window.contentView)?.numberOfRows, 6, "pausing brought an older list back")
        core.connections = try connections(1...9, http: true); wait()
        XCTAssertEqual(table(in: window.contentView)?.numberOfRows, 6)
        commands.runToggle(); wait()
        XCTAssertEqual(table(in: window.contentView)?.numberOfRows, 9)
    }

    /// Requests that came since the panel opened stay when it is paused for the first time, from the
    /// button and from the menu: nothing the items show had changed with them.
    func testTheFirstPauseKeepsWhatCameSinceOpening() throws {
        for menu in [false, true] {
            let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
            defer { cleanup() }
            core.findCore = { nil }
            core.connections = try connections(1...3, http: true); core.connectionsLoaded = true
            let commands = PanelCommands()
            final class Seen { var first: RequestMenuContext? }
            let seen = Seen()
            struct Root: View {
                let seen: Seen, commands: PanelCommands
                @FocusedValue(\.requestCommands) private var requests
                var body: some View {
                    if seen.first == nil, let requests { seen.first = requests }
                    return DashboardRequestsView(active: false).environment(\.panelCommands, commands)
                }
            }
            let window = host(Root(seen: seen, commands: commands).environment(core).defaultAppStorage(defaults))
            defer { window.close() }
            let opened = commands.toggle
            core.connections = try connections(1...14, http: true); wait()
            XCTAssertEqual(table(in: window.contentView)?.numberOfRows, 14)
            if menu { opened?.run() } else { commands.runToggle() }
            wait()
            XCTAssertEqual(table(in: window.contentView)?.numberOfRows, 14, "paused by \(menu ? "an item made as the panel opened" : "the button")")
        }
    }

    @Observable final class Model { var rows = [1, 2, 3]; @ObservationIgnored var exported: [Int] = [] }

    func testAnItemActsOnTheRowsDrawnLast() {
        struct List: View {
            let model: Model
            var body: some View {
                let rows = model.rows
                Text(verbatim: "\(rows)").panelCommands(.recent, more: [.init(title: "Export", symbol: "x") { model.exported = rows }])
            }
        }
        let model = Model(), commands = PanelCommands()
        let window = host(List(model: model).environment(\.panelCommands, commands))
        defer { window.close() }
        let onScreen = commands.more[0]
        // A search narrows the list: nothing the item shows is different.
        model.rows = [2]; wait()
        commands.run(onScreen)
        XCTAssertEqual(model.exported, [2])
    }
}
