import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

final class RulesLogsPageTests: XCTestCase {
    @MainActor func testRulePageFitsNarrowAndWideWindowsWithLargeData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("base.conf")
        try ("[Rule]\n" + (0..<10000).map { "DOMAIN,d\($0).test,REJECT" }.joined(separator: "\n"))
            .write(to: config, atomically: true, encoding: .utf8)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(config.path, forKey: "configPath")
        defer { defaults.removePersistentDomain(forName: suite) }
        let core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
        let controller = NSHostingController(rootView: RuleView().environment(core))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        for size in [NSSize(width: 720, height: 600), NSSize(width: 1800, height: 900)] {
            panel.setContentSize(size)
            controller.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            controller.view.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(controller.view.fittingSize.width, size.width)
            XCTAssertLessThanOrEqual(controller.view.fittingSize.height, size.height)
        }
    }

    func testRuleLoaderCachesAndInvalidatesLargeFilesAndPreservesLogicalRules() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("rules.conf")
        let text = "[Rule]\n" + (0..<10000).map { "DOMAIN,d\($0).test,REJECT" }.joined(separator: "\n")
            + "\nAND,((DOMAIN,a.test),(DST-PORT,443)),Proxy,no-resolve\nFINAL,DIRECT\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let loader = RulePageLoader()
        let start = Date()
        let rows = try await loader.load(path: file.path)
        let first = Date().timeIntervalSince(start)
        let cachedStart = Date()
        let cached = try await loader.load(path: file.path)
        let cachedTime = Date().timeIntervalSince(cachedStart)
        XCTAssertEqual(rows.count, 10002)
        XCTAssertEqual(cached, rows)
        XCTAssertEqual(rows[10000].value, "((DOMAIN,a.test),(DST-PORT,443))")
        XCTAssertEqual(rows[10000].policy, "Proxy")
        XCTAssertEqual(rows[10000].options, "no-resolve")
        try "[Rule]\nFINAL,REJECT\n".write(to: file, atomically: true, encoding: .utf8)
        let fresh = try await loader.load(path: file.path)
        XCTAssertEqual(fresh.count, 1)
        XCTAssertEqual(fresh[0].policy, "REJECT")
        try FileManager.default.removeItem(at: file)
        do { _ = try await loader.load(path: file.path); XCTFail("Deleted files must not return cached rules") } catch {}
        print(String(format: "RULE_PAGE: 10,002 rows first parse %.2f ms, cached revisit %.2f ms (background actor)", first * 1000, cachedTime * 1000))
    }

    /// The level column is as wide as its widest word in the interface's language, so a word
    /// such as "Warning" is never cut ("Warnir" at a fixed 64 pt).
    func testTheLevelColumnFitsItsWidestWord() {
        let long = NSAttributedString(string: "Warning", attributes: [.font: NSFont.systemFont(ofSize: 13)]) // TODO(type): system text style
        let short = NSAttributedString(string: "Info", attributes: [.font: NSFont.systemFont(ofSize: 13)]) // TODO(type): system text style
        XCTAssertEqual(TableColumnFit.width(fitting: [short, long], extra: 20), ceil(long.size().width) + 20)
        XCTAssertGreaterThan(TableColumnFit.width(fitting: [short, long], extra: 0), ceil(short.size().width), "the widest word decides")
    }

    func testTheLogShowsARepeatedStepOnceAndKeepsTheRest() {
        XCTAssertEqual(NativeLogTable.condensed("download failed: connect to 127.0.0.1:8099: connect to 127.0.0.1:8099: Connection refused"),
                       "download failed: connect to 127.0.0.1:8099: Connection refused")
        for whole in ["a: b: a: b", "[HK] connected x.com:443 in 20 ms", "key: : value", ""] { XCTAssertEqual(NativeLogTable.condensed(whole), whole) }
    }

    /// However long, a line takes two rows of text at most; what is copied is the whole message.
    @MainActor func testALongLogLineTakesTwoLinesAndIsCopiedWhole() async throws {
        let message = "fetch: " + String(repeating: "a long reason ", count: 60)
        let controller = NSHostingController(rootView: NativeLogTable(lines: [LogLine(id: 1, time: "12:00:00", level: "WARN", message: message), LogLine(id: 2, time: "12:00:01", level: "INFO", message: "short")],
                                                                      follow: false, autosaveName: nil))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        controller.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        func table(in view: NSView) -> NSTableView? { (view as? NSTableView) ?? view.subviews.lazy.compactMap { table(in: $0) }.first }
        let log = try XCTUnwrap(table(in: controller.view))
        XCTAssertEqual(log.rect(ofRow: 0).height, NativeLogTable.twoLines + 10)
        XCTAssertEqual(log.rect(ofRow: 1).height, DS.panelRowHeight)
        log.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertTrue(try XCTUnwrap(log.dataSource as? NativeLogTable.Coordinator).selectedText(clicked: false).contains(message))
    }

    /// A column hidden from the header's menu stays hidden when the table is built again (the
    /// saved columns were applied before the columns existed).
    @MainActor func testAHiddenLogColumnStaysHiddenWhenTheTableIsRebuilt() async throws {
        let name = "SluiceLogsTest.\(UUID().uuidString)"
        defer {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("NSTableView ") && key.hasSuffix(name) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        func build() async throws -> (NSTableView, NSPanel) {
            let controller = NSHostingController(rootView: NativeLogTable(lines: [], follow: false, autosaveName: name))
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
            panel.isReleasedWhenClosed = false
            panel.contentView = controller.view
            controller.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            func table(in view: NSView) -> NSTableView? {
                if let table = view as? NSTableView { return table }
                for child in view.subviews { if let found = table(in: child) { return found } }
                return nil
            }
            return (try XCTUnwrap(table(in: controller.view)), panel)
        }
        let (first, firstPanel) = try await build()
        let level = try XCTUnwrap(first.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("level")))
        XCTAssertFalse(level.isHidden)
        for word in LogLevel.allCases {
            XCTAssertGreaterThanOrEqual(level.width, NativeLogTable.levelText(word, tint: nil, dot: true).size().width + CardCell.inset, word.label)
        }
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.representedObject = "level"
        try XCTUnwrap(first.dataSource as? NativeLogTable.Coordinator).toggleColumn(item)
        XCTAssertTrue(level.isHidden)
        firstPanel.close()

        let (second, secondPanel) = try await build()
        defer { secondPanel.close() }
        XCTAssertEqual(second.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("level"))?.isHidden, true,
                       "the hidden column is still hidden after the table is built again")
    }

    @MainActor func testNativeLogsReuseVisibleCellsAndKeepSelectionAndCompleteCopy() async throws {
        let lines = (0..<2000).map { LogLine(id: $0, time: "12:00:00", level: "INFO", message: "Record \($0) " + String(repeating: "x", count: 200)) }
        let controller = NSHostingController(rootView: NativeLogTable(lines: lines, follow: true, wrap: false, autosaveName: nil))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = controller.view
        controller.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews { if let found = table(in: child) { return found } }
            return nil
        }
        let tableView = try XCTUnwrap(table(in: controller.view))
        let coordinator = try XCTUnwrap(tableView.dataSource as? NativeLogTable.Coordinator)
        let scroll = try XCTUnwrap(tableView.enclosingScrollView)
        XCTAssertTrue(scroll.hasHorizontalScroller)
        XCTAssertGreaterThan(tableView.bounds.width, scroll.contentSize.width + 400,
                             "Long messages must create scrollable content beyond the viewport")
        scroll.contentView.scroll(to: NSPoint(x: 400, y: scroll.documentVisibleRect.minY))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertEqual(scroll.documentVisibleRect.minX, 400, accuracy: 1)
        XCTAssertEqual(tableView.numberOfRows, 2000)
        XCTAssertGreaterThan(tableView.bounds.width, 900, "The native table must expand with its window")
        XCTAssertNotNil(tableView.headerView, "Column dividers must be visible for dragging")
        let timeColumn = tableView.tableColumns[0]
        XCTAssertTrue(timeColumn.resizingMask.contains(.userResizingMask))
        timeColumn.width = 140
        XCTAssertNil(tableView.view(atColumn: 2, row: 1000, makeIfNecessary: false), "Following the last row must not instantiate middle rows")
        tableView.selectRowIndexes(IndexSet(integer: 1999), byExtendingSelection: false)
        XCTAssertTrue(coordinator.selectedText(clicked: false).contains(lines[1999].message))
        let next = Array(lines.dropFirst()) + [LogLine(id: 2000, time: "12:00:01", level: "WARN", message: "latest\ncomplete message")]
        coordinator.update(lines: next, follow: false)
        XCTAssertEqual(timeColumn.width, 140, accuracy: 1, "Log refresh must preserve a user's column width")
        XCTAssertEqual(tableView.selectedRowIndexes, IndexSet(integer: 1998), "Selection follows ID after trimming old logs")
        coordinator.update(lines: next, follow: true)
        XCTAssertEqual(scroll.documentVisibleRect.minX, 400, accuracy: 1,
                       "Following new logs must preserve horizontal browsing")
        tableView.selectRowIndexes(IndexSet(integer: 1999), byExtendingSelection: false)
        XCTAssertTrue(coordinator.selectedText(clicked: false).contains("latest\ncomplete message"))
        let level = try XCTUnwrap(coordinator.tableView(tableView, viewFor: tableView.tableColumns[1], row: 1999) as? NSTableCellView)
        let message = try XCTUnwrap(coordinator.tableView(tableView, viewFor: tableView.tableColumns[2], row: 1999) as? NSTableCellView)
        // Warnings stand out by a dot and their word in the warning colour; colour means a
        // state and nothing else.
        let levelText = try XCTUnwrap(level.textField?.attributedStringValue)
        var coloured = false
        levelText.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: levelText.length)) { value, _, _ in
            if let colour = value as? NSColor, colour == NSColor(Verdict.attention.color) { coloured = true }
        }
        XCTAssertTrue(coloured, "Warnings are marked even in the unfiltered table")
        XCTAssertEqual(message.textField?.textColor, NSColor.labelColor, "Long message text stays neutral")
        let longLine = LogLine(id: 2001, time: "12:00:02", level: "INFO", message: String(repeating: "长日志 example ", count: 100))
        coordinator.update(lines: Array(next.dropFirst()) + [longLine], follow: true)
        let messageColumn = try XCTUnwrap(tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("message")))
        let longCell = try XCTUnwrap(coordinator.tableView(tableView, viewFor: messageColumn, row: 1999) as? NSTableCellView)
        let textWidth = try XCTUnwrap(longCell.textField?.attributedStringValue.size().width)
        XCTAssertGreaterThan(textWidth, 4000, "Messages may exceed the former column width limit")
        XCTAssertGreaterThanOrEqual(messageColumn.width, textWidth + CardCell.inset + CardCell.edge)
        XCTAssertEqual(scroll.documentVisibleRect.minX, 400, accuracy: 1,
                       "New longer logs must not reset horizontal browsing while following")
        panel.setContentSize(NSSize(width: 720, height: 600))
        controller.view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(messageColumn.width, textWidth + CardCell.inset + CardCell.edge,
                                    "Resizing the window must not squeeze away the scrollable message")
        coordinator.update(lines: [], follow: true)
        XCTAssertEqual(tableView.numberOfRows, 0)
    }
}
