import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class RequestPresentationTests: XCTestCase {
    func testNonFinitePaneSizesAndTranslationsStayWithinBounds() {
        var drag = PaneResize()
        XCTAssertEqual(drag.update(current: .nan, translation: 0, range: 100...500), 100)
        XCTAssertEqual(drag.update(current: 100, translation: .infinity, range: 100...500), 100)
        XCTAssertEqual(drag.update(current: 100, translation: .nan, range: 100...500), 100)
        drag.end()
        XCTAssertEqual(drag.update(current: .infinity, translation: 20, range: 100...500), 120)
    }

    func testRepeatedResizeUpdatesFollowPointerDistanceAndResetForTheNextDrag() {
        var resize = PaneResize()
        var height = 300.0
        height = resize.update(current: height, translation: -10, range: 220...600)
        XCTAssertEqual(height, 290)
        height = resize.update(current: height, translation: -20, range: 220...600)
        XCTAssertEqual(height, 280, "Moving 20 points must resize by 20, regardless of intermediate callbacks")
        XCTAssertEqual(resize.update(current: height, translation: -1000, range: 220...600), 220)
        XCTAssertEqual(resize.update(current: height, translation: 1000, range: 220...600), 600)
        resize.end()
        XCTAssertFalse(resize.isDragging)
        XCTAssertEqual(resize.update(current: 400, translation: 10, range: 220...600), 410)
    }

    func testNestedHelperBundleUsesOuterApplicationIdentity() {
        XCTAssertEqual(AppNames.containingApplicationURL(URL(fileURLWithPath: "/Applications/Browser.app/Contents/Frameworks/Browser Helper.app")).path,
                       "/Applications/Browser.app")
        XCTAssertEqual(AppNames.containingApplicationURL(URL(fileURLWithPath: "/Applications/Mail.app")).path, "/Applications/Mail.app")
    }

    func testLogLevelsUseTheSharedVerdictColors() {
        for level in ["warn", "WARNING"] {
            XCTAssertEqual(LogSeverity(level: level).tint, NSColor(Verdict.attention.color))
        }
        for level in ["ERROR", "FATAL", "CRITICAL", "ALERT", "EMERG", "PANIC"] {
            XCTAssertEqual(LogSeverity(level: level).tint, NSColor(Verdict.problem.color))
        }
        XCTAssertNil(LogSeverity(level: "INFO").tint)
    }

    @MainActor func testSettingsContentFitsNarrowAndWidePanes() throws {
        // As the settings window lays them out: groups of a grouped form.
        let content = Form {
            SettingsGroup(title: "网络接管") {
                FeatureCard(icon: "network", title: "系统代理", detail: "接管遵循系统代理设置的应用，适合日常使用",
                            isOn: .constant(true), status: "系统代理正在接管", statusOn: true)
                FeatureCard(icon: "shield", title: "增强模式", detail: "同时接管不遵循系统代理的应用，需要管理员授权",
                            isOn: .constant(false), status: "未启用", statusOn: false)
            }

        }.formStyle(.grouped).padding(28).background(DS.page)
        let controller = NSHostingController(rootView: content)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 660), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        for width: CGFloat in [620, 1200] {
            panel.setContentSize(NSSize(width: width, height: 660))
            controller.view.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(controller.view.fittingSize.width, width)
            XCTAssertLessThanOrEqual(controller.view.fittingSize.height, 660)
            if let directory = ProcessInfo.processInfo.environment["SLUICE_UI_PREVIEW_DIRECTORY"],
               let image = controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) {
                controller.view.cacheDisplay(in: controller.view.bounds, to: image)
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("settings-\(Int(width)).png"))
            }
        }
    }
}
