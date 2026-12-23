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
}
