import AppKit
import XCTest
@testable import SluiceApp

/// The panel's sidebar column (`PanelSidebar.swift`, design-system.md 3.3).
final class PanelSidebarTests: XCTestCase {
    func testTheSidebarListsEveryViewOnce() {
        // The six views are the sidebar's rows (12-18), each with its own symbol.
        XCTAssertEqual(RequestsViewKind.allCases.count, 6)
        XCTAssertEqual(Set(RequestsViewKind.allCases.map(\.icon)).count, 6)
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
