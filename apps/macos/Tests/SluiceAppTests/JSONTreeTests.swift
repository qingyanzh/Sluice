import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class JSONTreeTests: XCTestCase {
    /// A lazy stack leaves out, or draws in another's place, the rows that share an id.
    func testRowsOfRepeatedNamesHaveTheirOwnIDs() throws {
        // Field 1 three times, a message each: { 2: n }.
        let message = try XCTUnwrap(Protobuf.read(Data([0x0A, 2, 0x10, 1, 0x0A, 2, 0x10, 2, 0x0A, 2, 0x10, 3])))
        let object = try XCTUnwrap(JSONNode.parse(#"{"a":{"x":1},"a":{"x":2},"a~2":3,"a/b":4,"a":5}"#))
        for (node, count) in [(message, 4), (object, 8)] {
            let rows = JSONTreeRow.rows(of: node, toggled: [])
            XCTAssertGreaterThanOrEqual(rows.count, count)
            XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "\(rows.map(\.id))")
        }
        let rows = JSONTreeRow.rows(of: object, toggled: [])
        XCTAssertEqual(rows[1].id, "/a", "a name that is there once, or first, keeps its way")
        let second = try XCTUnwrap(rows.first { $0.value == .object([("x", .number("2"))]) })
        let closed = JSONTreeRow.rows(of: object, toggled: [second.id])
        XCTAssertEqual(closed.count, rows.count - 1, "one of them closes, not both")
    }

    private func search(_ node: JSONNode, _ query: String) throws -> JSONTreeSearch { try XCTUnwrap(JSONTreeSearch(node, query: query)) }

    func testASearchOpensWhatHoldsAMatch() throws {
        let node = try XCTUnwrap(JSONNode.parse(#"{"a":{"b":{"c":{"d":{"Needle":1}}}},"list":[[],[{"e":{"f":"a needle"}}],"x"],"n":null}"#))
        let rows = JSONTreeRow.rows(of: node, toggled: ["/a"], search: try search(node, "needle"))
        XCTAssertEqual(rows.filter(\.matches).map(\.id), ["/a/b/c/d/Needle", "/list/1/0/e/f"])
        let none = try search(node, "nowhere")
        XCTAssertEqual(none.count, 0)
        XCTAssertEqual(JSONTreeRow.rows(of: node, toggled: ["/a"], search: none), JSONTreeRow.rows(of: node, toggled: ["/a"]))
        XCTAssertEqual(try search(node, "needle").count, 2)
        let many = JSONNode.array(Array(repeating: .string("x"), count: CodeText.limit + 50))
        XCTAssertEqual(try search(many, "x").count, CodeText.limit)
    }

    func testAStoppedSearchGivesNothing() async {
        let node = JSONNode.array(Array(repeating: .string("x"), count: 20_000))
        let work = Task.detached { () -> Bool in
            while !Task.isCancelled { await Task.yield() }
            return JSONTreeSearch(node, query: "x") == nil
        }
        work.cancel()
        let stopped = await work.value
        XCTAssertTrue(stopped)
    }

    @Observable final class Model {
        var query = ""
        var matches = 0
    }
    private struct Host: View {
        @Bindable var model: Model
        let root: JSONNode
        var body: some View { JSONTree(root: root, query: model.query, current: 0, matches: $model.matches) }
    }
    private func scroll(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        return view as? NSScrollView ?? view.subviews.lazy.compactMap { self.scroll(in: $0) }.first
    }

    /// Typed a letter at a time in a long list: the window answers between them, and the first match
    /// comes into view by itself.
    func testTypingDoesNotHoldTheWindowAndShowsTheFirstMatch() throws {
        let node = JSONNode.array((0..<20_000).map { .object([("id", .number(String($0))), ("name", .string($0 == 15_000 ? "the needle" : "item"))]) })
        let model = Model()
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(model: model, root: node))
        window.orderFront(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let view = try XCTUnwrap(scroll(in: window.contentView))
        let top = view.contentView.bounds.minY
        let began = Date()
        _ = try search(node, "needle")
        let once = Date().timeIntervalSince(began)
        var typing: TimeInterval = 0
        for length in 1...6 {
            let start = Date()
            model.query = String("needle".prefix(length))
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            typing = max(typing, Date().timeIntervalSince(start))
        }
        XCTAssertLessThan(typing, once / 2, "a letter waited for a search")
        let end = Date().addingTimeInterval(15)
        while model.matches != 1 || view.contentView.bounds.minY == top, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(model.matches, 1)
        XCTAssertGreaterThan(view.contentView.bounds.minY, top + 1000, "the first match stayed out of view")
    }
}
