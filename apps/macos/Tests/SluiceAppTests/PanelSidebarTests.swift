import AppKit
import XCTest
@testable import SluiceApp

/// The panel's sidebar column (`PanelSidebar.swift`, design-system.md 3.3).
final class PanelSidebarTests: XCTestCase {
    func testTheSidebarFoldsWhereTheTableWouldBeSqueezed() {
        // Beside the inspector it needs sidebar + readable table + inspector; without, less.
        let withInspector = DS.sidebarWidth + PanelSidebarRoom.table + DS.inspectorWidth
        XCTAssertTrue(PanelSidebarRoom.fits(windowWidth: withInspector, inspector: true))
        XCTAssertFalse(PanelSidebarRoom.fits(windowWidth: withInspector - 1, inspector: true))
        XCTAssertTrue(PanelSidebarRoom.fits(windowWidth: 1000, inspector: true), "1000 pt keeps it beside the inspector")
        XCTAssertFalse(PanelSidebarRoom.fits(windowWidth: 900, inspector: true))
        XCTAssertTrue(PanelSidebarRoom.fits(windowWidth: 680, inspector: false),
                      "the panel's minimum width keeps the sidebar while the inspector is hidden")
        XCTAssertFalse(PanelSidebarRoom.fits(windowWidth: 680, inspector: true),
                       "at 680 pt the sidebar beside the inspector pushed the inspector past the window's edge (VM 12-17)")
    }

    func testShowingTheSidebarInANarrowWindowWidensItOnTheScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let needed = PanelSidebarRoom.needed(inspector: true)
        // Room to the right: the window grows rightwards, its left edge stays.
        let left = PanelSidebarRoom.widened(NSRect(x: 100, y: 50, width: 680, height: 700), windowWidth: 680, inspector: true, screen: screen)
        XCTAssertEqual(left.minX, 100)
        XCTAssertEqual(left.width, needed)
        // At the right edge: it moves left to stay on the screen.
        let right = PanelSidebarRoom.widened(NSRect(x: 1440 - 680, y: 50, width: 680, height: 700), windowWidth: 680, inspector: true, screen: screen)
        XCTAssertEqual(right.width, needed)
        XCTAssertEqual(right.maxX, screen.maxX)
        // Wide enough already: unchanged.
        let wide = NSRect(x: 0, y: 0, width: 1200, height: 700)
        XCTAssertEqual(PanelSidebarRoom.widened(wide, windowWidth: 1200, inspector: true, screen: screen), wide)
        // Never wider than the screen.
        let small = NSRect(x: 0, y: 0, width: 800, height: 600)
        XCTAssertEqual(PanelSidebarRoom.widened(NSRect(x: 0, y: 0, width: 680, height: 500), windowWidth: 680, inspector: true, screen: small).width, 800)
    }

    @MainActor func testTheListOnlyRedrawsWhenWhatItShowsChanged() {
        let sources = RequestSources()
        var state = RequestSources.State()
        state.entries = [.init(id: "Browser", title: "Browser", process: "Browser", count: 3, failing: true)]
        state.total = 3
        sources.update(state)
        XCTAssertEqual(sources.state, state)
        var changes: [String] = []
        sources.change = { change in
            switch change {
            case .grouping(let grouping): changes.append("grouping \(grouping)")
            case .select(let key): changes.append("select \(key ?? "all")")
            case .kind(let kind): changes.append("kind \(kind)")
            }
        }
        sources.change(.select("Browser"))
        sources.change(.grouping(.host))
        XCTAssertEqual(changes, ["select Browser", "grouping host"], "the list asks; the view's filters decide")
    }
}
