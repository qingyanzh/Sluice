import SwiftUI
import XCTest
@testable import SluiceApp

/// The guard page's services answer the keyboard after a click, as a table's rows do.
@MainActor final class GuardListKeysTests: XCTestCase {
    @Observable @MainActor final class Page { var selected: String?; var edited: [String] = []; var removed: [String] = [] }
    private struct List: View {
        let core: Core
        @Bindable var page: Page
        var body: some View {
            WideForm {
                Section {
                    GuardServicesList(core: core, entries: core.guardSettings.entries, selected: $page.selected,
                                      edit: { page.edited.append($0.name) }, remove: { page.removed.append($0.name) })
                }
            }
        }
    }

    func testAClickedServiceTakesTheKeys() throws {
        let (core, cleanup) = try BusyPagesTests.core()
        defer { cleanup() }
        core.findCore = { nil }
        let page = Page()
        let window = FrontWindow(contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.front = true
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: List(core: core, page: page).environment(core).defaultAppStorage(core.preferences))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        func wait(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        wait(0.6)
        /// The press alone: SwiftUI takes no tap from a window behind others. What the tap adds, the
        /// selection, is set by hand.
        func press(at y: CGFloat) throws {
            let point = NSPoint(x: 120, y: host.bounds.height - y)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            host.hitTest(point)?.mouseDown(with: event)
            wait(0.3)
        }
        func press(_ characters: String, _ code: UInt16) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                                                isARepeat: false, keyCode: code)))
            }
            wait(0.3)
        }
        let names = core.guardSettings.entries.map(\.name)
        try press(at: 86)
        XCTAssertFalse(window.firstResponder === window, "the press gave the row no keyboard")
        XCTAssertNil(page.selected, "the press alone chooses nothing")
        try press("\u{7F}", 51)
        XCTAssertEqual(page.removed, [], "a service that is not chosen is not removed")
        page.selected = names[0]
        wait(0.2)
        try press("\u{F701}", 125)
        XCTAssertEqual(page.selected, names[1], "↓")
        try press("\u{F700}", 126)
        XCTAssertEqual(page.selected, names[0], "↑")
        try press("\r", 36)
        XCTAssertEqual(page.edited, [names[0]], "↩")
        try press("\u{7F}", 51)
        XCTAssertEqual(page.removed, [names[0]], "⌫")
    }
}
