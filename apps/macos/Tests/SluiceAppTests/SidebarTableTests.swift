import AppKit
import SwiftUI
import XCTest
@testable import SluiceApp

/// The sidebars sit on the system sidebar list with its table's selection highlight turned off
/// (`SidebarTableHighlight`, docs/design-system.md 3.1 and the 6.3 register). That relies on
/// SwiftUI drawing a sidebar `List` with an `NSTableView`; when a new SDK stops doing so, the
/// system's grey selection would show around Sluice's own, so this fails first. Run it after
/// each Xcode or macOS major upgrade.
@MainActor
final class SidebarTableTests: XCTestCase {
    private var core: Core!
    private var root: URL!
    private var suite = ""

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SidebarTableTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "SidebarTableTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: "autoStart")
        core = Core(defaults: defaults, profilesDirectory: root.appendingPathComponent("profiles"), discoverExisting: false)
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// Hosts `view` in a window and lets SwiftUI build its list.
    private func host(_ view: some View, width: CGFloat = 240, height: CGFloat = 620) async -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.environment(core).frame(width: width, height: height))
        window.orderFront(nil)
        for _ in 0..<10 {
            window.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(100))
        }
        return window
    }

    private func tables(in view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables(in:))
    }

    /// A page's table runs on under the floating sidebar (macOS 26 and later): only the sidebar's
    /// own table loses the highlight, never the page's (the rules table's selection was invisible).
    func testAPageTableUnderTheSidebarKeepsTheSystemHighlight() async throws {
        let rows = (1...30).map { RuleRow(id: $0, type: "DOMAIN", value: "d\($0).test", policy: "DIRECT", options: "") }
        let page = ZStack(alignment: .topLeading) {
            Table(rows) { TableColumn("目标", value: \.value) }
            List(selection: .constant(1 as Int?)) {
                ForEach(1...5, id: \.self) { Text("\($0)").tag($0) }
            }
            .listStyle(.sidebar).background(SidebarTableHighlight()).frame(width: 220)
        }
        let window = await host(page, width: 900)
        defer { window.close() }
        let found = tables(in: try XCTUnwrap(window.contentView))
        XCTAssertEqual(found.count, 2)
        let sorted = found.sorted { $0.enclosingScrollView!.frame.width < $1.enclosingScrollView!.frame.width }
        XCTAssertEqual(sorted[0].selectionHighlightStyle, .none, "the sidebar's own table")
        XCTAssertNotEqual(sorted[1].selectionHighlightStyle, .none, "the page's table keeps the system selection")
    }

    func testTheMainSidebarListIsATableWithoutTheSystemHighlight() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite + ".sidebar"))
        defer { defaults.removePersistentDomain(forName: suite + ".sidebar") }
        let window = await host(Sidebar(pane: .constant(.activity), draft: nil).defaultAppStorage(defaults))
        defer { window.close() }
        let found = tables(in: try XCTUnwrap(window.contentView))
        XCTAssertEqual(found.count, 1, "the sidebar List is no longer drawn by an NSTableView: see design-system.md 3.1 and 6.3")
        let table = try XCTUnwrap(found.first)
        XCTAssertEqual(table.selectionHighlightStyle, .none, "the system's selection would show around Sluice's own")
        XCTAssertGreaterThanOrEqual(table.selectedRow, 0, "the list holds the selected page")
    }

    /// A jump into the collapsed 高级 group (⌘K, a link, another page) opens the group, and the
    /// table selects the row, so the arrow keys go on from there.
    func testJumpingIntoTheCollapsedGroupOpensItAndSelectsTheRow() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite + ".jump"))
        defer { defaults.removePersistentDomain(forName: suite + ".jump") }
        defaults.set(false, forKey: Sidebar.advancedExpandedKey)
        // A short window, so the DNS row starts out of view.
        let window = await host(Sidebar(pane: .constant(.dns), draft: nil).defaultAppStorage(defaults), height: 360)
        defer { window.close() }
        XCTAssertTrue(defaults.bool(forKey: Sidebar.advancedExpandedKey), "the group a chosen page is in opens and stays open")
        let table = try XCTUnwrap(tables(in: try XCTUnwrap(window.contentView)).first)
        XCTAssertGreaterThanOrEqual(table.selectedRow, 0, "the table has no selected row: arrows would start from the top")
    }

    /// A first launch shows the 高级 group open: the system shows a group's disclosure button only
    /// while the pointer is over its title, so a group that started closed read as an empty title.
    func testTheAdvancedGroupStartsOpen() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite + ".fresh"))
        defer { defaults.removePersistentDomain(forName: suite + ".fresh") }
        let window = await host(Sidebar(pane: .constant(.activity), draft: nil).defaultAppStorage(defaults), height: 900)
        defer { window.close() }
        let outline = try XCTUnwrap(tables(in: try XCTUnwrap(window.contentView)).first as? NSOutlineView)
        // 高级 is the last group: its header is the last expandable row.
        let header = try XCTUnwrap((0..<outline.numberOfRows).reversed().compactMap { outline.item(atRow: $0) }.first { outline.isExpandable($0) })
        XCTAssertTrue(outline.isItemExpanded(header), "the 高级 group starts closed: its pages look missing")
        XCTAssertEqual(outline.numberOfRows - 1 - outline.row(forItem: header), Pane.advanced.count, "every 高级 page has a row")
    }

    func testTheSettingsSidebarIsTheSameList() async throws {
        let window = await host(SettingsWindow().defaultAppStorage(try XCTUnwrap(UserDefaults(suiteName: suite))), width: 900, height: 620)
        defer { window.close() }
        let found = tables(in: try XCTUnwrap(window.contentView))
        XCTAssertFalse(found.isEmpty, "the settings sidebar List is no longer drawn by an NSTableView")
        XCTAssertTrue(found.allSatisfy { $0.selectionHighlightStyle == .none })
    }
}
