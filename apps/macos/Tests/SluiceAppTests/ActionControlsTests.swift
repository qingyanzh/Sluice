import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

@MainActor final class ActionControlsTests: XCTestCase {
    func testActionTitlesReturnWhenToolbarGrowsAndCollapseAgain() throws {
        let toolbar = AdaptiveToolbar {
            Color.clear.frame(width: 180, height: 34)
            Spacer(minLength: 8)
            Button {} label: { Label("刷新节点列表", systemImage: "arrow.clockwise") }
                .adaptiveAction("刷新节点列表", help: "重新读取节点和订阅")
            Button {} label: { Label("测试全部节点", systemImage: "speedometer") }
                .adaptiveAction("测试全部节点", help: "测试节点延迟")
        }.glassButton().padding(8)
        let hosting = NSHostingView(rootView: toolbar)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        defer { window.contentView = nil }

        for (width, compact) in [(CGFloat(600), false), (CGFloat(310), true), (CGFloat(600), false), (CGFloat(310), true)] {
            window.setContentSize(NSSize(width: width, height: 60))
            settle(hosting)
            let anchors = helpAnchors(in: hosting).filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
            XCTAssertEqual(anchors.count, 2)
            for anchor in anchors {
                if compact { XCTAssertLessThan(anchor.bounds.width, 60, "Narrow toolbars must show icons") }
                else { XCTAssertGreaterThan(anchor.bounds.width, 70, "Wide toolbars must restore titles") }
                let rect = anchor.convert(anchor.bounds, to: hosting)
                XCTAssertGreaterThanOrEqual(rect.minX, 0)
                XCTAssertLessThanOrEqual(rect.maxX, width, "Actions must stay inside the offered width")
            }
        }
    }

    func testHoverShowsTitleImmediatelyThenDescriptionAndCancelsOnExit() async throws {
        let window = ownerWindow()
        let anchor = try XCTUnwrap(window.contentView)
        let presenter = ActionHelpPresenter()
        defer { presenter.hide() }
        presenter.show(from: anchor, title: "刷新列表", detail: "重新读取节点和订阅", delay: .milliseconds(20))
        XCTAssertEqual(presenter.visibleTitle, "刷新列表")
        XCTAssertNil(presenter.visibleDetail)
        try snapshot(window.childWindows?.first?.contentView, name: "hover-name")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(presenter.visibleDetail, "重新读取节点和订阅")
        try snapshot(window.childWindows?.first?.contentView, name: "hover-description")
        presenter.hide(from: anchor)
        XCTAssertNil(presenter.visibleTitle)
        XCTAssertNil(presenter.visibleDetail)
    }

    func testMovingToAnotherActionCancelsStaleDescriptionAndOldExit() async throws {
        let window = ownerWindow()
        let first = try XCTUnwrap(window.contentView)
        let second = NSView(frame: first.bounds)
        first.addSubview(second)
        let presenter = ActionHelpPresenter()
        defer { presenter.hide() }
        presenter.show(from: first, title: "刷新", detail: "旧说明", delay: .milliseconds(20))
        presenter.show(from: second, title: "测速", detail: "新说明", delay: .milliseconds(150))
        presenter.hide(from: first)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(presenter.visibleTitle, "测速")
        XCTAssertNil(presenter.visibleDetail)
        presenter.hide(from: second)
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertNil(presenter.visibleTitle)
        XCTAssertNil(presenter.visibleDetail)
    }

    func testHoverAnchorDoesNotInterceptClicksAndUnmountClearsHint() throws {
        let window = ownerWindow()
        let anchor = ActionHelpAnchorView(frame: NSRect(x: 0, y: 0, width: 34, height: 34))
        window.contentView?.addSubview(anchor)
        anchor.update(title: "刷新", detail: "内核未运行")
        XCTAssertNil(anchor.hitTest(NSPoint(x: 10, y: 10)))
        anchor.beginHover()
        XCTAssertEqual(ActionHelpPresenter.shared.visibleTitle, "刷新")
        anchor.update(title: "刷新中…", detail: "正在读取列表")
        XCTAssertEqual(ActionHelpPresenter.shared.visibleTitle, "刷新中…")
        ActionHelpPresenter.shared.hide() // Clicking dismisses the hint before the button state changes.
        anchor.update(title: "刷新完成", detail: "列表已更新")
        XCTAssertNil(ActionHelpPresenter.shared.visibleTitle)
        anchor.beginHover()
        XCTAssertEqual(ActionHelpPresenter.shared.visibleTitle, "刷新完成")
        anchor.removeFromSuperview()
        XCTAssertNil(ActionHelpPresenter.shared.visibleTitle)
    }

    private func ownerWindow() -> NSWindow {
        NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 100, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
    }

    private func settle(_ view: NSView) {
        for _ in 0..<3 {
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func helpAnchors(in view: NSView) -> [ActionHelpAnchorView] {
        (view as? ActionHelpAnchorView).map { [$0] } ?? view.subviews.flatMap { helpAnchors(in: $0) }
    }

    private func snapshot(_ view: NSView?, name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_ACTION_SNAPSHOTS"], let view else { return }
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}
