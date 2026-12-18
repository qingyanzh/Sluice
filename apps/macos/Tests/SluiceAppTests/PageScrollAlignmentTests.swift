import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class PageScrollAlignmentTests: XCTestCase {
    @MainActor func testHeaderTracksActualViewportRatherThanAssumingScrollbarWidth() async throws {
        var measured: CGFloat = 0
        let controller = NSHostingController(rootView: fixture(outer: 1000, viewport: 985) { measured = $0 })
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 120), styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        for (outer, viewport): (CGFloat, CGFloat) in [(1000, 985), (1000, 1000), (700, 683)] {
            controller.rootView = fixture(outer: outer, viewport: viewport) { measured = $0 }
            panel.setContentSize(NSSize(width: outer, height: 120))
            controller.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            controller.view.layoutSubtreeIfNeeded()
            XCTAssertEqual(measured, viewport, accuracy: 1, "Header and card edges must agree with or without a scrollbar")
        }
    }

    private func fixture(outer: CGFloat, viewport: CGFloat, measured: @escaping (CGFloat) -> Void) -> some View {
        VStack(spacing: 0) {
            WidthProbe(measured: measured).frame(height: 20).alignedWithPageScroll()
            Color.clear.frame(height: 40).pageScrollContent().frame(width: viewport)
        }.frame(width: outer, height: 120).alignPageScrollContent()
    }
}

private struct WidthProbe: NSViewRepresentable {
    let measured: (CGFloat) -> Void
    func makeNSView(context: Context) -> ProbeView { ProbeView(measured: measured) }
    func updateNSView(_ view: ProbeView, context: Context) { view.measured = measured }
    final class ProbeView: NSView {
        var measured: (CGFloat) -> Void
        init(measured: @escaping (CGFloat) -> Void) { self.measured = measured; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); measured(size.width) }
    }
}
