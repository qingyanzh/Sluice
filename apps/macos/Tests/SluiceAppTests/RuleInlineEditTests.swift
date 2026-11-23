import XCTest
import AppKit
import SwiftUI
@testable import SluiceApp

final class RuleInlineEditTests: XCTestCase {
    func testLocalRowsMapToTheirProfileLinesInOrderAndSourceRowsStayOut() {
        let text = """
        [General]
        [Rule]
        DOMAIN-SUFFIX,a.com,Proxy
        SUBSCRIPTION-RULES,tpl
        DOMAIN-SUFFIX,a.com,Proxy
        FINAL,Proxy
        """
        let rows = [
            RuleRow(id: 1, type: "DOMAIN-SUFFIX", value: "a.com", policy: "Proxy", options: ""),
            RuleRow(id: 2, type: "DOMAIN", value: "t.com", policy: "DIRECT", options: "", source: "tpl", sourceID: "x"),
            RuleRow(id: 3, type: "DOMAIN-SUFFIX", value: "a.com", policy: "Proxy", options: ""),
            RuleRow(id: 4, type: "FINAL", value: "", policy: "Proxy", options: ""),
        ]
        let map = RuleView.localLines(rows: rows, text: text)
        XCTAssertEqual(map[1]?.line, 2)
        XCTAssertNil(map[2])
        XCTAssertEqual(map[3]?.line, 4)
        XCTAssertEqual(map[4]?.line, 5)
        XCTAssertTrue(map[4]?.isFinal == true)
    }

    func testInsertingBeforeALinePutsTheRuleThere() {
        var document = StructuredConfig("[Rule]\nDOMAIN,a.com,DIRECT\nFINAL,DIRECT\n")
        var rule = StructuredConfig.Rule(); rule.type = "DOMAIN"; rule.value = "b.com"; rule.policy = "DIRECT"
        document.insertRule(rule, before: 1)
        XCTAssertEqual(document.serialise(), "[Rule]\nDOMAIN,b.com,DIRECT\nDOMAIN,a.com,DIRECT\nFINAL,DIRECT\n")
    }
}

final class StatusTitleTests: XCTestCase {
    func testEnglishAppMessagesGetChineseTitles() {
        XCTAssertEqual(AppEvents.statusTitle("network changed; checking egress guard exits again"), "网络已变化，正在重新检查出口守护")
        XCTAssertEqual(AppEvents.statusTitle("core exited with status 0"), "代理内核已停止")
        XCTAssertEqual(AppEvents.statusTitle("core exited with status 9"), "代理内核意外退出")
        XCTAssertEqual(AppEvents.statusTitle("started core as root (pid 3) with /x"), "增强模式内核已启动")
        XCTAssertEqual(AppEvents.statusTitle("已新建规则：DOMAIN,a,DIRECT"), "已新建规则：DOMAIN,a,DIRECT")
    }
}

final class WrappedLogTests: XCTestCase {
    @MainActor func testWrappedLogsGrowLongRowsAndDoNotScrollSideways() async throws {
        let lines = [LogLine(id: 0, time: "12:00:00", level: "INFO", message: "short"),
                     LogLine(id: 1, time: "12:00:01", level: "INFO", message: String(repeating: "long message ", count: 60))]
        let controller = NSHostingController(rootView: NativeLogTable(lines: lines, follow: false, wrap: true))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        for _ in 0..<4 { controller.view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
        func find(_ view: NSView) -> NSTableView? { (view as? NSTableView) ?? view.subviews.lazy.compactMap(find).first }
        let table = try XCTUnwrap(find(controller.view))
        XCTAssertEqual(table.rect(ofRow: 0).height, 28)
        XCTAssertGreaterThan(table.rect(ofRow: 1).height, 40, "a long message wraps onto more lines")
        XCTAssertLessThanOrEqual(table.frame.width, controller.view.bounds.width + 1, "wrapped logs fit the width")
    }
}
