import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor
final class FittedSheetTests: XCTestCase {
    private final class Model: ObservableObject { @Published var lines = 2 }
    private struct Form: View {
        @ObservedObject var model: Model
        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(0..<model.lines, id: \.self) { Text("Line \($0)").frame(height: 30) }
            }.fittedSheet(width: 420)
        }
    }

    /// A check that finishes after the sheet opened adds rows: the window must grow with them
    /// instead of cutting off the header and the buttons until an edge is dragged.
    func testTheWindowFollowsContentThatGrowsAfterItOpened() {
        let model = Model()
        let host = NSHostingView(rootView: Form(model: model))
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 420, height: 100), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        func settle() { for _ in 0..<10 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) } }
        settle()
        let small = window.contentLayoutRect.height
        XCTAssertEqual(small, 2 * 30 + 8 + 2 * DS.sheetInset, accuracy: 2, "fits two rows")
        model.lines = 6
        settle()
        XCTAssertEqual(window.contentLayoutRect.height, 6 * 30 + 5 * 8 + 2 * DS.sheetInset, accuracy: 2, "grew with the content")
        model.lines = 3
        settle()
        XCTAssertEqual(window.contentLayoutRect.height, 3 * 30 + 2 * 8 + 2 * DS.sheetInset, accuracy: 2, "and shrinks back")
        window.contentView = nil
    }
}

extension FittedSheetTests {
    func testScreenCappedFormCanScrollToItsFinalControl() throws {
        let model = Model(); model.lines = 100
        let host = NSHostingView(rootView: Form(model: model))
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 420, height: 100), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        for _ in 0..<12 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        func scrolls(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        let scroll = try XCTUnwrap(scrolls(host).first)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.maxY - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertEqual(scroll.contentView.bounds.maxY, document.bounds.maxY, accuracy: 2)
        XCTAssertLessThanOrEqual(window.contentLayoutRect.height, (NSScreen.main?.visibleFrame.height ?? 900) - 40 + 2)
    }
}
