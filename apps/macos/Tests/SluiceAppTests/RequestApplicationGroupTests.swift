import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class RequestApplicationGroupTests: XCTestCase {
    func testHelpersShareOneApplicationAndKeepRequestOrder() {
        struct Row { let id: Int; let process: String? }
        let rows = [Row(id: 9, process: "Browser Helper"), Row(id: 8, process: "Mail"),
                    Row(id: 7, process: "Browser"), Row(id: 6, process: nil)]
        let groups = RequestApplicationGroup.group(rows, process: { $0.process }, key: {
            $0?.hasPrefix("Browser") == true ? "Browser" : $0 ?? "Unknown"
        })
        XCTAssertEqual(groups.map(\.id), ["Browser", "Mail", "Unknown"])
        XCTAssertEqual(groups[0].rows.map(\.id), [9, 7])
        XCTAssertEqual(groups.flatMap(\.rows).count, rows.count)
        XCTAssertEqual(RequestApplicationGroup<Row>.group([], process: { $0.process }).count, 0)
    }

    func testNestedHelperBundleUsesOuterApplicationIdentity() {
        XCTAssertEqual(AppNames.containingApplicationURL(URL(fileURLWithPath: "/Applications/Browser.app/Contents/Frameworks/Browser Helper.app")).path,
                       "/Applications/Browser.app")
        XCTAssertEqual(AppNames.containingApplicationURL(URL(fileURLWithPath: "/Applications/Mail.app")).path, "/Applications/Mail.app")
    }

    func testWarningsUseSystemYellowAndCriticalLevelsUseSystemRed() {
        for level in ["warn", "WARNING"] {
            XCTAssertEqual(LogSeverity(level: level).tint, NSColor.systemYellow)
        }
        for level in ["ERROR", "FATAL", "CRITICAL", "ALERT", "EMERG", "PANIC"] {
            XCTAssertEqual(LogSeverity(level: level).tint, NSColor.systemRed)
        }
        XCTAssertNil(LogSeverity(level: "INFO").tint)
    }

    @MainActor func testRequestAndSettingsContentFitsNarrowAndWidePanes() throws {
        let connection = try JSONDecoder().decode(Connection.self, from: Data(#"{"id":1,"time_ms":1800000000000,"network":"tcp","target":"api.example.com:443","policy":"Proxy","rule":"DOMAIN-SUFFIX,example.com","outbound":"@Airport/Hong Kong 01","process":"Browser","up":1024,"down":4096}"#.utf8))
        let content = VStack(spacing: 24) {
            SettingsGroup(title: "网络接管") {
                FeatureCard(icon: "network", title: "系统代理", detail: "接管遵循系统代理设置的应用，适合日常使用",
                            isOn: .constant(true), status: "系统代理正在接管", statusOn: true)
                FeatureCard(icon: "shield", title: "增强模式", detail: "同时接管不遵循系统代理的应用，需要管理员授权",
                            isOn: .constant(false), status: "未启用", statusOn: false)
            }
            VStack(spacing: 0) {
                RequestApplicationHeader(name: "Browser", process: "Browser", count: 2, collapsed: false, action: {})
                RequestRow(connection: connection, selected: false, action: {})
                RequestRow(connection: connection, selected: true, action: {})
            }.glass()
        }.padding(28).background(DS.page)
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
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("requests-settings-\(Int(width)).png"))
            }
        }
    }
}
