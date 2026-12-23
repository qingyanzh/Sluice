import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// A page's table takes the first click after the page is opened, on every page with one.
@MainActor final class FirstClickTests: XCTestCase {
    private func wait(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
        }
    }
    private func tables(in view: NSView?) -> [CardTableView] {
        guard let view, !view.isHidden else { return [] }
        return ((view as? CardTableView).map { [$0] } ?? []) + view.subviews.flatMap { tables(in: $0) }
    }

    func testTheFirstClickOnAPageSelects() throws {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        core.findCore = { nil }
        core.ipLookup = { _ in throw URLError(.cannotConnectToHost) }
        core.localAddresses = { [] }
        let controller = NSHostingController(rootView: MainView().themeRoot().defaultAppStorage(defaults).environment(core))
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = FrontWindow(contentViewController: controller)
        window.front = true
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]; window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1280, height: 820))
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        defer { window.close() }
        wait(1)
        for pane in [Pane.policy, .rule, .policy, .nodes, .policy] {
            core.requestedPane = pane
            wait(1)
            // It has a table of its own, clicked in `NodesTableTests`.
            guard pane != .nodes else { continue }
            let table = try XCTUnwrap(tables(in: window.contentView).first { $0.window != nil && $0.numberOfRows > 1 && $0.visibleRect.height > 100 }, "\(pane)")
            table.deselectAll(nil); wait(0.2)
            window.makeFirstResponder(nil)
            let rect = table.rect(ofRow: 1), point = table.convert(NSPoint(x: 150, y: rect.midY), to: nil)
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            }
            NSApp.postEvent(try event(.leftMouseUp), atStart: false)
            let down = try event(.leftMouseDown)
            // To the view under the pointer: a window behind others takes no press itself.
            let hit = try XCTUnwrap(window.contentView?.superview?.hitTest(point))
            hit.mouseDown(with: down)
            wait(0.6)
            XCTAssertEqual(table.selectedRowIndexes, [1], "\(pane)")
        }
    }

    /// Requests that come in while the button is held leave the row under it chosen.
    func testAnUpdateDuringAPressLeavesTheRowChosen() throws {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        core.findCore = { nil }
        func rows(_ down: Int) throws -> [Connection] {
            let rows = (1...9).map { #"{"id":\#($0),"time_ms":\#(1_800_000_000_000 + $0),"network":"tcp","target":"h\#($0).test:443","policy":"DIRECT","rule":"FINAL","outbound":"DIRECT","process":"curl","up":1,"down":\#(down)}"# }
            return try JSONDecoder().decode([Connection].self, from: Data("[\(rows.joined(separator: ","))]".utf8))
        }
        core.connections = try rows(1); core.connectionsLoaded = true
        let window = FrontWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.front = true
        window.isReleasedWhenClosed = false
        let slot = PanelSourcesSlot()
        window.contentView = NSHostingView(rootView: DashboardRequestsView(active: false).environment(\.panelSources, slot).environment(core).defaultAppStorage(defaults))
        window.orderFront(nil); wait(0.5)
        defer { window.close() }
        func find(in view: NSView?) -> RequestTableView? { view.flatMap { $0 as? RequestTableView ?? $0.subviews.lazy.compactMap { find(in: $0) }.first } }
        let table = try XCTUnwrap(find(in: window.contentView)), next = try rows(500)
        let point = table.convert(NSPoint(x: 150, y: table.rect(ofRow: 2).midY), to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        let real = LostRelease.isDown
        defer { LostRelease.isDown = real }
        LostRelease.isDown = { true }
        let up = try event(.leftMouseUp)
        // While the table follows the pointer only the modes of tracking run.
        RunLoop.main.add(Timer(timeInterval: 0.1, repeats: false) { _ in MainActor.assumeIsolated { core.connections = next } }, forMode: .common)
        nonisolated(unsafe) let release = up
        RunLoop.main.add(Timer(timeInterval: 0.4, repeats: false) { _ in MainActor.assumeIsolated { NSApp.postEvent(release, atStart: false) } }, forMode: .common)
        table.mouseDown(with: try event(.leftMouseDown))
        wait(0.3)
        XCTAssertEqual(table.selectedRowIndexes, [2])

        // The page missed what a press chose: the row is blue, the page has none. The press's end
        // tells it, so the next update leaves the row alone.
        table.deselectAll(nil); wait(0.3)
        let delegate = table.delegate
        table.delegate = nil
        table.selectRowIndexes([2], byExtendingSelection: false)
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        table.mouseDown(with: try event(.leftMouseDown))
        table.delegate = delegate
        wait(0.4)
        core.connections = try rows(900); wait(0.4)
        XCTAssertEqual(table.selectedRowIndexes, [2], "the page took the row the table shows")

        // A press whose release never comes: the button is up, so the table ends it and the row is chosen.
        LostRelease.isDown = { false }
        table.deselectAll(nil); wait(0.3)
        let began = Date()
        table.mouseDown(with: try event(.leftMouseDown))
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
        wait(0.3)
        XCTAssertEqual(table.selectedRowIndexes, [2], "a lost release does not leave the press hanging")

        // The sidebar says its choice again as the keyboard leaves it: nothing was chosen anew.
        try XCTUnwrap(slot.model).change(.select(nil)); wait(0.4)
        XCTAssertEqual(table.selectedRowIndexes, [2], "the same source keeps the request")
        try XCTUnwrap(slot.model).change(.select("nobody")); wait(0.4)
        XCTAssertEqual(table.selectedRowIndexes, [], "another source lets it go")
    }
}
