import SluiceMenuKit
import AppKit
import XCTest
@testable import SluiceApp

/// The status menu's rows (design-system.md 9.5): quantities are system badges (C1, E1, G2);
/// the outbound mode, a group's choice and the network reading stand at the right in the one
/// shared value row (`MenuColumnView`), which reads its edges from the system rows.
final class MenuColumnLayoutTests: XCTestCase {
    /// The value ends where a system badge would: at the arrow's image box, left of it when the
    /// row has a submenu, at its right edge otherwise; the title starts at the system rows' edge.
    /// Off screen there is nothing to read, so the fallback geometry is what is checked here;
    /// the reading itself is checked in the VM.
    @MainActor func testValueRowEndsWhereASystemBadgeWould() throws {
        let group = MenuRowItem(title: "Proxy", action: nil, keyEquivalent: "")
        group.submenu = NSMenu(title: "Proxy")
        let row = MenuColumnView(item: group, name: "Proxy", detail: "🇭🇰 香港 01", color: .secondaryLabelColor)
        group.view = row
        row.setFrameSize(NSSize(width: 300, height: 24)); row.layout()
        XCTAssertNil(row.metrics)
        XCTAssertEqual(row.titleX, MenuColumnView.leadingInset)
        XCTAssertLessThan(row.valueMaxX, row.arrowRect.minX, "with a submenu the value ends before the arrow, as a badge's text does")
        XCTAssertEqual(row.detailRect.maxX, row.valueMaxX, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(row.detailRect.minX - row.nameRect.maxX, MenuColumnView.columnGap - 0.5)
        XCTAssertEqual(group.accessibilityLabel(), "Proxy，🇭🇰 香港 01")

        let quality = MenuRowItem(title: "网络质量", action: nil, keyEquivalent: "")
        let reading = MenuColumnView(item: quality, name: "网络质量", detail: "162 ms", color: .secondaryLabelColor)
        reading.setFrameSize(NSSize(width: 300, height: 24))
        XCTAssertGreaterThan(reading.valueMaxX, reading.arrowRect.maxX, "without a submenu the value reaches past the arrow's place, as a shortcut does")
        reading.update(name: "网络质量", detail: "失败", color: .systemRed)
        XCTAssertEqual(reading.detail, "失败")
        XCTAssertEqual(reading.frame.size, NSSize(width: 300, height: 24), "an update keeps the row's place and size")
    }

    /// A value written into the title at a tab stop is measured from the left: once the longest
    /// row widens the menu it ends far from the arrow (design-system.md 9.5,
    /// 2026-12-07). The status menu's code writes no tab stops.
    func testStatusMenuWritesNoValueIntoTitles() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        for file in ["SluiceApp/MenuBar.swift", "SluiceApp/MenuBarBridge.swift", "SluiceMenuKit/MenuBar.swift", "SluiceMenuBar/main.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for banned in ["tabStops", "NSTextTab"] {
                XCTAssertFalse(text.contains(banned), "\(file) writes a value at a tab stop (\(banned)); use a system badge")
            }
        }
    }

    /// The shared value row lines up with the system rows within 1 pt: its title with their
    /// titles, a value on a row with a submenu with a system badge's text (the arrow field's left
    /// edge), a value on a row without one with a system shortcut's text. The system rows are
    /// built here as macOS 27 lays them out (VM, a 216 pt menu: title field at 28, arrow field
    /// 184–201 holding a 9 pt image, shortcut key field 186–203); the real menu is checked in the
    /// VM.
    @MainActor func testValueRowLinesUpWithTheSystemRowsWithinOnePoint() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 216, height: 120), styleMask: [.borderless], backing: .buffered, defer: true)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 216, height: 120))
        window.contentView = content
        func systemRow(y: CGFloat, title: String, right: NSTextField?) {
            let row = NSView(frame: NSRect(x: 0, y: y, width: 216, height: 24))
            let label = NSTextField(labelWithString: title); label.frame = NSRect(x: 28, y: 4, width: 94, height: 16)
            row.addSubview(label)
            if let right { row.addSubview(right) }
            content.addSubview(row)
        }
        let attachment = NSTextAttachment(); attachment.image = NSImage(size: NSSize(width: 9, height: 12))
        let arrow = NSTextField(labelWithAttributedString: NSAttributedString(attachment: attachment))
        arrow.alignment = .right; arrow.frame = NSRect(x: 184, y: 4, width: 17, height: 16)
        let key = NSTextField(labelWithString: "R"); key.alignment = .right; key.frame = NSRect(x: 186, y: 4, width: 17, height: 16)
        systemRow(y: 96, title: "订阅", right: arrow)
        systemRow(y: 72, title: "重载配置", right: key)

        let group = MenuRowItem(title: "Proxy", action: nil, keyEquivalent: ""); group.submenu = NSMenu(title: "Proxy")
        let quality = MenuRowItem(title: "网络质量", action: nil, keyEquivalent: "")
        var rows: [MenuColumnView] = []
        for (item, y) in [(group, CGFloat(48)), (quality, 24)] {
            let holder = NSView(frame: NSRect(x: 0, y: y, width: 216, height: 24))
            let row = MenuColumnView(item: item, name: item.title, detail: "失败", color: .secondaryLabelColor)
            row.frame = holder.bounds
            holder.addSubview(row); content.addSubview(holder)
            rows.append(row)
        }
        for row in rows { row.viewDidMoveToWindow(); row.viewWillDraw() }
        let metrics = try XCTUnwrap(rows[0].metrics, "the system rows were not read")
        XCTAssertEqual(metrics.titleX, 28, accuracy: 1)
        for row in rows {
            XCTAssertEqual(row.titleX, 28, accuracy: 1, "left edge: the system title's")
            XCTAssertEqual(row.frame.height, 24, accuracy: 1, "row height: the system row's")
        }
        XCTAssertEqual(rows[0].valueMaxX, 184, accuracy: 1, "with a submenu: where a system badge's text ends")
        XCTAssertEqual(rows[0].detailRect.maxX, rows[0].valueMaxX, accuracy: 1)
        let keyTextEnd = 203 - MenuSystemRowMetrics.trailingPadding(key)
        XCTAssertEqual(rows[1].valueMaxX, keyTextEnd, accuracy: 1, "without a submenu: where a system shortcut's text ends")
        XCTAssertEqual(rows[1].detailRect.maxX, keyTextEnd, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(metrics.arrow).maxX, 201 - MenuSystemRowMetrics.trailingPadding(arrow), accuracy: 1, "the arrow in the system's place")
    }

    /// 网络质量's badge ends at the chevron's tip, not at the right edge of the arrow's image box,
    /// which keeps transparent margins (VM round 13: 2 pt past the tip at 2×).
    @MainActor func testTheLatencyBadgeEndsAtTheArrowsInk() throws {
        // A 9 pt box whose ink stops 2 pt short of its right edge, like the system chevron.
        let image = NSImage(size: NSSize(width: 9, height: 12), flipped: false) { _ in
            NSColor.black.setFill(); NSRect(x: 3, y: 2, width: 4, height: 8).fill(); return true
        }
        let span = try XCTUnwrap(MenuColumnView.inkSpan(of: image))
        XCTAssertEqual(span.lowerBound * 9, 3, accuracy: 0.3)
        XCTAssertEqual(span.upperBound * 9, 7, accuracy: 0.3)
        XCTAssertNil(MenuColumnView.inkSpan(of: NSImage(size: NSSize(width: 9, height: 12), flipped: false) { _ in true }), "no ink, no span")

        // Without the system image the measured inset stands in.
        let quality = MenuRowItem(title: "网络质量", action: nil, keyEquivalent: "")
        let row = MenuColumnView(item: quality, name: "网络质量", latency: .latency("162 ms", 162))
        row.setFrameSize(NSSize(width: 300, height: 24)); row.layout()
        let badge = try XCTUnwrap(row.badgeRect)
        XCTAssertEqual(row.arrowInkRect.maxX, row.arrowRect.maxX - MenuColumnView.measuredArrowInset, accuracy: 0.01)
        XCTAssertEqual(badge.maxX, row.arrowInkRect.maxX, accuracy: 0.01, "the pill ends at the chevron's tip")
    }

    @MainActor func testRatesAreWrittenOneWay() {
        XCTAssertEqual(DisplayFormat.rate(3.1 * 1024 * 1024), "3.1 MB/s")
        XCTAssertEqual(DisplayFormat.rate(86 * 1024), "86 KB/s")
        XCTAssertEqual(DisplayFormat.rate(0), "0 KB/s")
    }

    @MainActor func testLatencyBadgesAndTheNetworkReadingFollowTheShortRules() {
        XCTAssertEqual(MenuBarStatusItem.latencyBadge(120, testing: false), .latency("120 ms", 120))
        XCTAssertEqual(MenuBarStatusItem.latencyBadge(-1, testing: false), .latency("失败", -1))
        XCTAssertEqual(MenuBarStatusItem.latencyBadge(nil, testing: false), .latency("—", nil), "no reading is a dash, not 未测试 or 0 ms")
        XCTAssertEqual(MenuBarStatusItem.latencyBadge(120, testing: true), .latency("正在测试…", nil))
        // 网络质量 is a node reading like the others: the same badge (12-12).
        XCTAssertEqual(MenuBarStatusItem.latencyBadge(LatencyValue.noRoundTrip, testing: false), .latency("• —", LatencyValue.noRoundTrip))
    }

    @MainActor func testBadgesAndImageVisibilityAreTheSystems() throws {
        let node = MenuRowItem(title: "香港 01", action: nil, keyEquivalent: "")
        node.rowBadge = .text("120 ms")
        XCTAssertEqual(node.badge?.stringValue, "120 ms")
        node.rowBadge = .newItems(2)
        XCTAssertEqual(node.badge?.itemCount, 2)
        node.rowBadge = nil
        XCTAssertNil(node.badge)
        let process = MenuRowItem(title: "Safari", action: nil, keyEquivalent: "")
        process.showsImageAlways = true
        if #available(macOS 27, *) { XCTAssertEqual(process.preferredImageVisibility, .visible) }
        let command = MenuRowItem(title: "打开面板", action: nil, keyEquivalent: "")
        command.symbolName = "rectangle.split.3x1"
        XCTAssertNotNil(command.image)
        if #available(macOS 27, *) { XCTAssertEqual(command.preferredImageVisibility, .automatic, "command symbols follow the system") }
    }

    @MainActor func testCommandRowsStayWithTheSystem() throws {
        let show = MenuBarAction(title: "显示主窗口", action: {})
        let proxy = MenuBarAction(title: "系统代理", keyEquivalent: "s", modifiers: [.command, .option], action: {})
        XCTAssertNil(show.view)
        XCTAssertNil(proxy.view)
        XCTAssertEqual(proxy.title, proxy.menuTitle)
        XCTAssertEqual([show.keyEquivalent, proxy.keyEquivalent], ["", "s"])
        XCTAssertEqual(proxy.keyEquivalentModifierMask, [.command, .option])
    }

    @MainActor func testLeafActionDispatchesOnce() throws {
        var calls = 0
        let leaf = MenuBarAction(title: "选择节点", action: { calls += 1 })
        leaf.run(); XCTAssertEqual(calls, 1)
    }

    /// The menu's left-right jump (user, 12-17, after many patches): a value row placed its text
    /// at a guessed or remembered edge and moved it once the system rows were read. It now draws
    /// no text until it has read them, reads them before the frame is drawn (`viewWillDraw`, after
    /// AppKit's layout), and never carries an edge over from another opening.
    @MainActor func testValueRowIsPlacedBeforeItsFirstFrameAndNeverFromAnotherOpening() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 216, height: 72), styleMask: [.borderless], backing: .buffered, defer: true)
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 216, height: 72))
        window.contentView = content
        let item = MenuRowItem(title: "出站模式", action: nil, keyEquivalent: "")
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 216, height: 24))
        let row = MenuColumnView(item: item, name: item.title, detail: "规则", color: .secondaryLabelColor)
        row.frame = holder.bounds
        holder.addSubview(row); content.addSubview(holder)
        row.viewWillDraw()
        XCTAssertFalse(row.placed, "no system row yet: nothing drawn at a guessed edge")

        func systemRow(titleX: CGFloat) -> NSView {
            let view = NSView(frame: NSRect(x: 0, y: 48, width: 216, height: 24))
            let label = NSTextField(labelWithString: "重载配置"); label.frame = NSRect(x: titleX, y: 4, width: 94, height: 16)
            view.addSubview(label); content.addSubview(view)
            return view
        }
        let withChecks = systemRow(titleX: 28)
        row.viewWillDraw()
        XCTAssertTrue(row.placed)
        XCTAssertEqual(row.titleX, 28, accuracy: 0.5, "placed in the same pass, before the frame is drawn")

        // The next opening has no check-mark column: its titles start at 14, not at last time's 28.
        holder.removeFromSuperview(); withChecks.removeFromSuperview()
        _ = systemRow(titleX: 14)
        content.addSubview(holder)
        row.viewDidMoveToWindow()
        XCTAssertFalse(row.placed, "a new opening reads its own rows")
        row.viewWillDraw()
        XCTAssertEqual(row.titleX, 14, accuracy: 0.5)
    }

}
