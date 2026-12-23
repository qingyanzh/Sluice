import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class ExchangePaneTests: XCTestCase {
    private func wait(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private func host(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil); wait(0.4)
        return window
    }
    private func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    // MARK: a body that arrives

    private func body(_ text: String, size: Int? = nil) -> HTTPExchange.Body { .init(size: size ?? text.utf8.count, truncated: size != nil, data: Data(text.utf8)) }

    func testTheSameBytesAreNotReadAgain() {
        XCTAssertEqual(ReadBody.Source(body: body("abc", size: 10)), ReadBody.Source(body: body("abc", size: 20)), "only the count went on")
        XCTAssertNotEqual(ReadBody.Source(body: body("abc", size: 10)), ReadBody.Source(body: body("abcd", size: 10)))
        XCTAssertNotEqual(ReadBody.Source(body: body("abc", size: 10)), ReadBody.Source(body: body("abc")), "it ended")
        XCTAssertNotEqual(ReadBody.Source(body: nil), ReadBody.Source(body: body("")))
        let read = ReadBody(.init(body: body("abc")), headers: [])
        XCTAssertTrue(read.grows(into: .init(body: body("abcd")))); XCTAssertFalse(read.grows(into: .init(body: body("xabc")))); XCTAssertFalse(read.grows(into: .init(body: nil)))
    }

    @Observable final class Model { var exchange: HTTPExchange; init(_ exchange: HTTPExchange) { self.exchange = exchange } }
    private struct Host: View { let model: Model; var body: some View { MessagePane(side: .response, exchange: model.exchange) } }

    /// The pane is redrawn twice a second while a request is open: reading megabytes of JSON for it held
    /// the window each time.
    func testALongBodyIsReadBesideTheWindow() throws {
        let (core, _, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        let whole = "[" + (0..<20_000).map { #"{"id":\#($0),"name":"item \#($0)"}"# }.joined(separator: ",") + "]"
        var exchange = HTTPExchange(method: "GET", url: "https://a.test/", requestHeaders: [], status: 200, responseHeaders: [("Content-Type", "application/json")])
        exchange.responseBody = body("[1,2]")
        let model = Model(exchange)
        let window = host(Host(model: model).environment(core))
        defer { window.close() }
        let source = ReadBody.Source(body: body(whole))
        var began = Date()
        _ = ReadBody(source, headers: exchange.responseHeaders)
        let once = Date().timeIntervalSince(began)
        began = Date()
        model.exchange.responseBody = body(whole); wait(0.01)
        XCTAssertLessThan(Date().timeIntervalSince(began), once / 2, "the window waited for the body")
        let end = Date().addingTimeInterval(15)
        func height() -> CGFloat { views(NSScrollView.self, in: window.contentView).compactMap { $0.documentView?.frame.height }.max() ?? 0 }
        while height() < 10_000, Date() < end { wait(0.05) }
        XCTAssertGreaterThan(height(), 10_000, "and then shows it")
    }

    // MARK: sheets opened from a request

    private struct Sheets: View {
        let model: RequestInspection
        var body: some View { RequestInspectorPane(model: model).frame(width: 380, height: 600).modifier(RequestSheets(model: model)) }
    }

    /// The request ends, rolls out or is filtered away, or the core starts again, while it is edited.
    func testAnEditedRequestOutlivesItsRow() throws {
        let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
        defer { cleanup() }
        core.findCore = { nil }
        let json = #"{"id":1,"time_ms":1800000000000,"network":"tcp","target":"a.test:443","policy":"DIRECT","rule":"FINAL","outbound":"DIRECT","process":"curl","up":1,"down":1,"http":true}"#
        let row = DashboardRequest(try JSONDecoder().decode(Connection.self, from: Data(json.utf8)))
        let model = RequestInspection()
        model.row = row
        let window = host(Sheets(model: model).environment(core).defaultAppStorage(defaults))
        defer { window.close() }
        model.sheet = .edit(RequestDraft(HTTPExchange(method: "GET", url: "https://a.test/first", requestHeaders: [], status: 200)))
        wait(1)
        let sheet = try XCTUnwrap(window.attachedSheet)
        func address() -> NSTextField? { views(NSTextField.self, in: sheet.contentView).first { $0.stringValue.hasPrefix("https://a.test/") } }
        let field = try XCTUnwrap(address())
        XCTAssertTrue(sheet.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("https://a.test/typed", replacementRange: NSRange(location: 0, length: (field.stringValue as NSString).length))
        wait(0.2)
        XCTAssertEqual(address()?.stringValue, "https://a.test/typed")
        var ended = row; ended.httpID = nil
        for next in [ended, nil, row] as [DashboardRequest?] {
            model.row = next; core.state = core.state == .running ? .stopped : .running
            wait(0.5)
            XCTAssertTrue(window.attachedSheet === sheet, "the sheet went with its row")
            XCTAssertEqual(address()?.stringValue, "https://a.test/typed")
        }
        model.sheet = nil; wait(0.6)
        XCTAssertNil(window.attachedSheet)
    }

    /// At the panel's narrowest, beside its inspector, the pane under the list has room for one side:
    /// it takes what it is given, and shows both where there is room.
    func testTheRequestAndAnswerFitTheRoomThereIs() throws {
        let exchange = try JSONDecoder().decode(HTTPExchange.self, from: Data(#"{"method":"GET","url":"http://a.test/","status":200,"type":null,"request_bytes":0,"response_bytes":0,"duration_ms":1,"failed":false,"request_headers":[],"response_headers":[]}"#.utf8))
        let cleanup = try RichPageSnapshotTests.fixture()
        defer { cleanup.2() }
        for (width, sides) in [(CGFloat(368), 1), (700, 2)] {
            let host = NSHostingView(rootView: ExchangePane(exchange: exchange).environment(cleanup.0).frame(maxWidth: .infinity, maxHeight: .infinity))
            host.sizingOptions = [.minSize]
            let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = host
            window.orderFrontRegardless()
            host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.3)); host.layoutSubtreeIfNeeded()
            func searches(_ view: NSView) -> [NSView] { (view is NSSearchField ? [view] : []) + view.subviews.flatMap(searches) }
            let found = searches(host).map { $0.convert($0.bounds, to: host) }
            XCTAssertEqual(found.count, sides, "\(width)")
            for field in found { XCTAssertTrue(field.minX >= 0 && field.maxX <= width, "\(width): \(field)") }
        }
    }
}
