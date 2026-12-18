import AppKit
import Observation
import SwiftUI
import XCTest
@testable import SluiceApp

/// Sidebars keep the system list's selection and keyboard behavior. Navigation from menus
/// and links must still select the page and reveal a collapsed 高级 group.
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
        window.contentView = NSHostingView(rootView: view.environment(core).defaultAppStorage(core.preferences).frame(width: width, height: height))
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

    /// Both the sidebar and a page extending behind it keep AppKit's selection. No sidebar
    /// styling may reach into either table and turn its highlight off.
    func testAPageTableUnderTheSidebarKeepsTheSystemHighlight() async throws {
        let rows = (1...30).map { RuleRow(id: $0, type: "DOMAIN", value: "d\($0).test", policy: "DIRECT", options: "") }
        let page = ZStack(alignment: .topLeading) {
            Table(rows) { TableColumn("目标", value: \.value) }
            SidebarList(selection: .constant(1 as Int?)) {
                ForEach(1...5, id: \.self) { Text("\($0)").sidebarListRow($0) }
            }
            .frame(width: 220)
        }
        let window = await host(page, width: 900)
        defer { window.close() }
        let found = tables(in: try XCTUnwrap(window.contentView))
        XCTAssertEqual(found.count, 2)
        let sorted = found.sorted { $0.enclosingScrollView!.frame.width < $1.enclosingScrollView!.frame.width }
        XCTAssertNotEqual(sorted[0].selectionHighlightStyle, .none, "the sidebar keeps the system selection")
        XCTAssertNotEqual(sorted[1].selectionHighlightStyle, .none, "the page's table keeps the system selection")
    }

    func testTheMainSidebarListKeepsTheSystemHighlightAndSelection() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite + ".sidebar"))
        defer { defaults.removePersistentDomain(forName: suite + ".sidebar") }
        let window = await host(Sidebar(pane: .constant(.activity), draft: nil).defaultAppStorage(defaults))
        defer { window.close() }
        let found = tables(in: try XCTUnwrap(window.contentView))
        XCTAssertEqual(found.count, 1, "the main sidebar should contain one system list")
        let table = try XCTUnwrap(found.first)
        XCTAssertNotEqual(table.selectionHighlightStyle, .none, "selection and inactive-window appearance belong to the system")
        XCTAssertGreaterThanOrEqual(table.selectedRow, 0, "the list holds the selected page")
    }

    /// A jump into the collapsed 高级 group (⌘K, a link, another page) opens it and selects
    /// that page's row, including when it started below the visible portion of the list.
    func testJumpingIntoTheCollapsedGroupOpensItAndSelectsTheRow() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite + ".jump"))
        defer { defaults.removePersistentDomain(forName: suite + ".jump") }
        defaults.set(false, forKey: Sidebar.advancedExpandedKey)
        let selection = Selection()
        let window = await host(Sidebar(pane: selection.binding, draft: nil).defaultAppStorage(defaults), height: 360)
        defer { window.close() }
        XCTAssertFalse(defaults.bool(forKey: Sidebar.advancedExpandedKey), "a chosen non-advanced page respects the closed group")
        selection.pane = .dns
        for _ in 0..<10 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(defaults.bool(forKey: Sidebar.advancedExpandedKey), "the chosen page's group opens and stays open")
        let outline = try XCTUnwrap(tables(in: try XCTUnwrap(window.contentView)).first as? NSOutlineView)
        let header = try XCTUnwrap((0..<outline.numberOfRows).reversed().compactMap { outline.item(atRow: $0) }.first { outline.isExpandable($0) })
        let expected = outline.row(forItem: header) + 1 + (try XCTUnwrap(Pane.advanced.firstIndex(of: .dns)))
        XCTAssertEqual(outline.selectedRow, expected, "the selected row must be DNS, not merely any visible row")
    }

    /// AppKit's arrow navigation changes the same binding as a menu/link jump. The system
    /// list also owns focus and accessibility, without a second custom row tap target.
    func testSystemKeyboardNavigationUpdatesTheSelectedPage() async throws {
        let selection = Selection()
        let list = SidebarList(selection: selection.binding) {
            SidebarRow(icon: Pane.activity.icon, title: Pane.activity.title).sidebarListRow(Pane.activity)
            SidebarRow(icon: Pane.nodes.icon, title: Pane.nodes.title).sidebarListRow(Pane.nodes)
        }
        let window = await host(list)
        defer { window.close() }
        let table = try XCTUnwrap(tables(in: try XCTUnwrap(window.contentView)).first)
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertTrue(window.makeFirstResponder(table))
        let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                 timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}",
                                                 isARepeat: false, keyCode: 125))
        table.keyDown(with: down)
        for _ in 0..<3 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(selection.pane, .nodes)
        XCTAssertEqual(table.selectedRow, 1)
        XCTAssertNotEqual(table.selectionHighlightStyle, .none)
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

    @MainActor @Observable fileprivate final class Selection {
        var pane: Pane? = .activity
        var binding: Binding<Pane?> { Binding(get: { self.pane }, set: { self.pane = $0 }) }
    }

    func testTheSettingsSidebarIsTheSameList() async throws {
        let window = await host(SettingsWindow().defaultAppStorage(try XCTUnwrap(UserDefaults(suiteName: suite))), width: 900, height: 620)
        defer { window.close() }
        let found = tables(in: try XCTUnwrap(window.contentView))
        XCTAssertFalse(found.isEmpty, "the settings sidebar List is no longer drawn by an NSTableView")
        XCTAssertTrue(found.allSatisfy { $0.selectionHighlightStyle != .none }, "settings keeps the system selected and inactive appearances")
    }
}
