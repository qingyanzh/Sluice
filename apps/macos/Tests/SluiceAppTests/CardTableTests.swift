import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The pages' table in a real window off every screen.
@MainActor final class CardTableTests: XCTestCase {
    private struct Row: Identifiable { let id: String; var isHead: Bool { id.hasPrefix("#") } }

    /// A head's line starts at the first column's edge and crosses the others; the stripes start
    /// again under it, and it is neither selected nor marked by the pointer.
    func testAHeadSpansItsRowAndStartsTheStripesAgain() throws {
        let rows = ["#a", "a1", "a2", "a3", "#b", "b1", "b2"].map { Row(id: $0) }
        let columns = [CardColumn<Row>("one", "启用", width: 72) { Text($0.id) }, CardColumn<Row>("two", "名称", width: 200, fills: true) { Text($0.id) }]
        let name = "test.\(UUID().uuidString)"
        let table = CardTable(name: name, label: name, rows: rows, columns: columns, selection: .constant([]), savedColumns: .constant(Data()),
                              isGroup: \.isHead, head: { AnyView(Text($0.id)) })
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
            UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.contains("card." + name) }.forEach(UserDefaults.standard.removeObject)
        }
        window.contentView = NSHostingView(rootView: table)
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        let view = try XCTUnwrap(find(in: window.contentView)), owner = try XCTUnwrap(view.delegate as? CardTableCoordinator<Row>)
        let drawn = try rows.indices.map { try XCTUnwrap(view.rowView(atRow: $0, makeIfNecessary: true) as? CardRowView) }
        XCTAssertEqual(drawn.map(\.striped), [false, false, true, false, false, false, true])
        XCTAssertTrue(owner.rowsAreWhole)
        for (row, model) in zip(drawn, rows) {
            let cells = row.subviews.filter { $0 is CardCell }
            if model.isHead { XCTAssertEqual(cells.map(\.frame), [row.bounds], model.id) } else { XCTAssertEqual(cells.count, columns.count, model.id) }
        }
        XCTAssertEqual(view.delegate?.tableView?(view, shouldSelectRow: 4), false)
        XCTAssertEqual(view.delegate?.tableView?(view, shouldSelectRow: 5), true)
        owner.pointer(at: 4); XCTAssertFalse(drawn[4].hovering)
        owner.pointer(at: 5); XCTAssertTrue(drawn[5].hovering)
    }

    @MainActor private final class Seen { var chosen: [String: Bool] = [:], drawn: [String: Int] = [:] }
    private struct Probe: View {
        let id: String, turn: Int, seen: Seen
        @Environment(\.rowChosen) private var chosen
        var body: some View {
            let _ = { seen.chosen[id] = chosen; seen.drawn[id] = turn }()
            Text(verbatim: "\(id) \(turn)")
        }
    }

    /// The cells of the row chosen know it (their quiet ink darkens), and a head held at the top of
    /// a scrolled table shows what the last update gave it.
    func testCellsKnowTheChosenRowAndAHeldHeadIsKeptUpToDate() throws {
        let seen = Seen(), name = "test.\(UUID().uuidString)"
        let rows = [Row(id: "#a")] + (0..<60).map { Row(id: "a\($0)") }
        func table(_ turn: Int, _ selection: Set<String>) -> CardTable<Row> {
            CardTable(name: name, label: name, rows: rows, columns: [CardColumn<Row>("one", "名称", width: 200, fills: true) { Probe(id: $0.id, turn: turn, seen: seen) }],
                      selection: .constant(selection), savedColumns: .constant(Data()), isGroup: \.isHead, head: { AnyView(Probe(id: $0.id, turn: turn, seen: seen)) })
        }
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
            UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.contains("card." + name) }.forEach(UserDefaults.standard.removeObject)
        }
        let host = NSHostingView(rootView: table(0, ["a1"]))
        window.contentView = host
        window.orderFrontRegardless()
        func settle() { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.2)); host.layoutSubtreeIfNeeded() }
        settle()
        XCTAssertEqual(seen.chosen["a1"], true)
        XCTAssertEqual(seen.chosen["a2"], false)
        let view = try XCTUnwrap(find(in: host))
        view.scroll(NSPoint(x: 0, y: 600)); settle()
        host.rootView = table(1, ["a1"]); settle()
        XCTAssertEqual(seen.drawn["#a"], 1, "the head held at the top")
        XCTAssertEqual(seen.drawn["a20"], 1)
    }

    // MARK: dragging

    @MainActor private final class Drags { static var begun: [Int] = [], keyboard: NSResponder? }
    /// In place of a drag, which would follow this Mac's own pointer: how many rows it was to carry.
    private func withoutDragging(_ run: () throws -> Void) throws {
        let real = try XCTUnwrap(class_getInstanceMethod(NSView.self, #selector(NSView.beginDraggingSession(with:event:source:))))
        let block: @convention(block) (NSView, [NSDraggingItem], NSEvent, AnyObject) -> NSDraggingSession? = { view, items, _, _ in
            MainActor.assumeIsolated { Drags.begun.append(items.count); Drags.keyboard = view.window?.firstResponder }
            return nil
        }
        let old = method_setImplementation(real, imp_implementationWithBlock(block))
        defer { method_setImplementation(real, old); Drags.begun = []; Drags.keyboard = nil }
        try run()
    }
    private func pull(_ row: Int, of view: NSTableView) throws {
        let window = try XCTUnwrap(view.window), rect = view.rect(ofRow: row), from = view.convert(NSPoint(x: 100, y: rect.midY), to: nil)
        func event(_ type: NSEvent.EventType, _ by: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: from.x + by / 3, y: from.y - by), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        for by in [6, 12, 20, 30] as [CGFloat] { NSApp.postEvent(try event(.leftMouseDragged, by), atStart: false) }
        NSApp.postEvent(try event(.leftMouseUp, 30), atStart: false)
        view.mouseDown(with: try event(.leftMouseDown, 0))
        while let left = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { _ = left }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }
    private func dragged(_ rows: [String], name: String, can: ((String) -> Bool)?) -> CardTable<Row> {
        CardTable(name: name, label: name, rows: rows.map { Row(id: $0) }, columns: [CardColumn<Row>("one", "名称", width: 200, fills: true) { Text($0.id) }],
                  selection: .constant([]), savedColumns: .constant(Data()), isGroup: \.isHead, head: { AnyView(Text($0.id)) },
                  move: can.map { can in CardRowMove(canDrag: can, text: { $0 }, accepts: { _, _ in true }, drop: { _, _ in }) })
    }
    private func whole(_ view: CardTableView, _ rows: [String], _ why: String, line: UInt = #line) {
        XCTAssertEqual(Array(view.hiddenRowIndexes), [], why, line: line)
        XCTAssertEqual((0..<view.numberOfRows).map { view.rect(ofRow: $0).height }, rows.map { $0.hasPrefix("#") ? DS.cardGroupHeight : DS.cardRowHeight }, why, line: line)
    }

    /// AppKit hid a row that was pulled at though it could not be dragged, and never showed it again:
    /// a head, any row of a searched list, a row of a table without an order of its own.
    func testARowThatCannotMoveStaysWhenPulled() throws {
        let rows = ["#a", "a1", "a2", "#b", "b1"], name = "test.\(UUID().uuidString)"
        let host = NSHostingView(rootView: dragged(rows, name: name, can: nil))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
            UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.contains("card." + name) }.forEach(UserDefaults.standard.removeObject)
        }
        window.contentView = host
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let view = try XCTUnwrap(find(in: host)), owner = try XCTUnwrap(view.delegate as? CardTableCoordinator<Row>)
        try withoutDragging {
            for (can, movable) in [(nil, []), ({ _ in false }, []), ({ !$0.hasPrefix("#") }, [1])] as [(((String) -> Bool)?, [Int])] {
                host.rootView = dragged(rows, name: name, can: can)
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                for row in [2, 0, 3] where !movable.contains(1) || row != 2 {
                    Drags.begun = []
                    try pull(row, of: view)
                    XCTAssertEqual(Drags.begun, [], "row \(row)")
                    whole(view, rows, "row \(row)")
                }
            }

            // One that can: hidden while it is in the air, whatever happens to the list meanwhile, and
            // there again when the drag ends, wherever that is.
            let can = { (id: String) in !id.hasPrefix("#") }
            for (operation, during) in [(NSDragOperation(), rows), (.move, rows), ([], ["#a", "a0", "a1", "a2", "#b"]), ([], ["#b", "b1"])] {
                host.rootView = dragged(rows, name: name, can: can)
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                Drags.begun = []
                try pull(2, of: view)
                XCTAssertEqual(Drags.begun, [1])
                XCTAssertFalse(view.hiddenRowIndexes.isEmpty)
                let session = NSDraggingSession()
                owner.tableView(view, draggingSession: session, willBeginAt: .zero, forRowIndexes: [2])
                host.rootView = dragged(during, name: name, can: can)
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                owner.tableView(view, draggingSession: session, endedAt: .zero, operation: operation)
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                whole(view, during, "\(during)")
                XCTAssertTrue(owner.rowsAreWhole)
            }
        }
    }

    /// A search typed, then a row dragged: the keyboard, and ⌘Z with it, is the table's.
    func testAPulledRowTakesTheKeyboardFromTheSearch() throws {
        let name = "test.\(UUID().uuidString)"
        let window = FrontWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.front = true
        window.isReleasedWhenClosed = false
        defer {
            window.close()
            UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.contains("card." + name) }.forEach(UserDefaults.standard.removeObject)
        }
        window.contentView = NSHostingView(rootView: VStack { SystemSearchField(prompt: "搜索", text: .constant("")); dragged(["a1", "a2"], name: name, can: { _ in true }) })
        window.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let view = try XCTUnwrap(find(in: window.contentView)), field = try XCTUnwrap(SearchFieldFinder.first(in: window))
        XCTAssertTrue(window.makeFirstResponder(field))
        XCTAssertNotNil(field.currentEditor())
        // As the drag begins: the click that AppKit makes of one that never did would give it too.
        try withoutDragging { try pull(1, of: view); XCTAssertTrue(Drags.keyboard === view, "\(String(describing: Drags.keyboard))") }
    }

    private func find(in view: NSView?) -> CardTableView? {
        guard let view else { return nil }
        return view as? CardTableView ?? view.subviews.lazy.compactMap { self.find(in: $0) }.first
    }
}
