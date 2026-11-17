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

    func testHoverShowsCompleteHelpImmediatelyAndCancelsOnExit() async throws {
        let window = ownerWindow()
        let anchor = try XCTUnwrap(window.contentView)
        let presenter = ActionHelpPresenter()
        defer { presenter.hide() }
        presenter.show(from: anchor, title: "刷新列表", detail: "重新读取节点和订阅")
        XCTAssertEqual(presenter.visibleTitle, "刷新列表")
        XCTAssertEqual(presenter.visibleDetail, "重新读取节点和订阅")
        try snapshot(window.childWindows?.first?.contentView, name: "hover-description")
        presenter.hide(from: anchor)
        XCTAssertNil(presenter.visibleTitle)
        XCTAssertNil(presenter.visibleDetail)
    }

    func testMovingToAnotherActionReplacesCompleteHelpAndIgnoresOldExit() async throws {
        let window = ownerWindow()
        let first = try XCTUnwrap(window.contentView)
        let second = NSView(frame: first.bounds)
        first.addSubview(second)
        let presenter = ActionHelpPresenter()
        defer { presenter.hide() }
        presenter.show(from: first, title: "刷新", detail: "旧说明")
        presenter.show(from: second, title: "测速", detail: "新说明")
        presenter.hide(from: first)
        XCTAssertEqual(presenter.visibleTitle, "测速")
        XCTAssertEqual(presenter.visibleDetail, "新说明")
        presenter.hide(from: second)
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

    func testInactivePagesAndPointerOutsideTheActionDismissItsHint() throws {
        let window = ownerWindow()
        let anchor = ActionHelpAnchorView(frame: NSRect(x: 0, y: 0, width: 34, height: 34))
        window.contentView?.addSubview(anchor)
        anchor.update(title: "新建链路", detail: "串联节点")
        anchor.beginHover()
        XCTAssertEqual(ActionHelpPresenter.shared.visibleTitle, "新建链路")
        anchor.update(title: "新建链路", detail: "串联节点", active: false)
        XCTAssertNil(ActionHelpPresenter.shared.visibleTitle)
        anchor.beginHover()
        XCTAssertNil(ActionHelpPresenter.shared.visibleTitle, "a kept-alive hidden page cannot show its hints")
        anchor.update(title: "新建链路", detail: "串联节点")
        anchor.beginHover()
        let outside = window.convertPoint(toScreen: anchor.convert(NSPoint(x: anchor.bounds.maxX + 100, y: 10), to: nil))
        ActionHelpPresenter.shared.dismissIfOutside(screenPoint: outside)
        XCTAssertNil(ActionHelpPresenter.shared.visibleTitle, "moving to an unrelated badge clears the old action")
        anchor.isHidden = true
        anchor.beginHover()
        XCTAssertNil(ActionHelpPresenter.shared.visibleTitle)
    }

    func testMultilineHelpFitsItsWindowInBothAppearances() throws {
        let window = ownerWindow()
        let anchor = try XCTUnwrap(window.contentView)
        let presenter = ActionHelpPresenter()
        defer { presenter.hide() }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            let description = "增强模式以 root 运行内核以接管不遵循系统代理的应用（首次需批准辅助程序）"
            presenter.show(from: anchor, title: "增强模式", detail: description)
            let panel = try XCTUnwrap(window.childWindows?.first)
            XCTAssertGreaterThanOrEqual(panel.frame.height, 70, "both wrapped lines and the title need their full height")
            XCTAssertLessThanOrEqual(panel.frame.width, 380)
            XCTAssertEqual(presenter.visibleDetail, description)
            try snapshot(panel.contentView, name: "hover-\(appearance.rawValue)")

            let lines = (0..<18).map { "应用 \($0) · service\($0).example.com" }.joined(separator: "\n")
            presenter.show(from: anchor, title: "", detail: lines)
            XCTAssertNil(presenter.visibleTitle)
            XCTAssertEqual(presenter.visibleDetail, lines)
            let listPanel = try XCTUnwrap(window.childWindows?.first)
            XCTAssertGreaterThan(listPanel.frame.height, 260, "informational lists retain all eighteen lines")
            try snapshot(listPanel.contentView, name: "hover-list-\(appearance.rawValue)")
        }
        presenter.show(from: anchor, title: "", detail: "  \n ")
        XCTAssertNil(presenter.visibleTitle)
        XCTAssertNil(presenter.visibleDetail)
        XCTAssertTrue(window.childWindows?.isEmpty ?? true)
    }

    func testInformationalHelpUsesTheSharedPresenterOnDisabledControls() throws {
        let hosting = NSHostingView(rootView: Button("检测") {}.disabled(true).appHelp("需先开启代理"))
        let window = ownerWindow()
        window.contentView = hosting
        defer { window.contentView = nil; ActionHelpPresenter.shared.hide() }
        settle(hosting)
        let anchor = try XCTUnwrap(helpAnchors(in: hosting).first)
        anchor.beginHover()
        XCTAssertEqual(ActionHelpPresenter.shared.visibleDetail, "需先开启代理")
        XCTAssertNil(anchor.hitTest(NSPoint(x: 1, y: 1)))
        anchor.update(title: "", detail: "")
        XCTAssertNil(ActionHelpPresenter.shared.visibleDetail)
    }

    func testNestedRowsKeepTheSpecificControlsHelp() throws {
        let window = ownerWindow()
        let row = try XCTUnwrap(window.contentView)
        let button = NSView(frame: NSRect(x: 8, y: 8, width: 20, height: 20))
        row.addSubview(button)
        let presenter = ActionHelpPresenter()
        defer { presenter.hide() }
        presenter.show(from: row, title: "", detail: "覆盖的服务")
        presenter.show(from: button, title: "检测", detail: "检测此服务")
        presenter.show(from: row, title: "", detail: "覆盖的服务")
        XCTAssertEqual(presenter.visibleTitle, "检测")
        XCTAssertEqual(presenter.visibleDetail, "检测此服务")
        presenter.hide(from: button)
        presenter.show(from: row, title: "", detail: "覆盖的服务")
        XCTAssertEqual(presenter.visibleDetail, "覆盖的服务")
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
