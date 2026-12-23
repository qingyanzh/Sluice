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

    private func find(in view: NSView?) -> CardTableView? {
        guard let view else { return nil }
        return view as? CardTableView ?? view.subviews.lazy.compactMap { self.find(in: $0) }.first
    }
}
