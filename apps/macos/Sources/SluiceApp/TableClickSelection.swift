import AppKit

/// SwiftUI's `Table` on macOS 26 clears a multi-selection when one of its selected rows is
/// clicked, where every AppKit table (Activity Monitor, Finder) selects just the clicked row
/// (VM 12-12, todo 30: a bare `Table` with no modifiers does it; `List` does not). One monitor
/// for the whole app restores the system behaviour: a plain click (no modifier, no drag) on a
/// row inside a selection of several selects that row through the `NSTableView` itself, whose
/// change SwiftUI reads like any click, so no page handles it and every table gets it.
@MainActor enum TableClickSelection {
    private static var monitor: Any?
    private weak static var table: NSTableView?
    private static var row = -1

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
            handle(event)
            return event
        }
    }

    private static func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            table = nil; row = -1
            guard event.clickCount == 1, event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                  let found = tableView(at: event) else { return }
            let point = found.convert(event.locationInWindow, from: nil)
            let clicked = found.row(at: point)
            guard clicked >= 0, found.selectedRowIndexes.count > 1, found.selectedRowIndexes.contains(clicked) else { return }
            table = found; row = clicked
        case .leftMouseDragged:
            // A drag of the selection (the rules page reorders by dragging) keeps it.
            table = nil; row = -1
        case .leftMouseUp:
            guard let found = table, row >= 0 else { return }
            let clicked = row
            table = nil; row = -1
            // After SwiftUI has handled the click (and cleared the selection).
            DispatchQueue.main.async {
                guard clicked < found.numberOfRows, found.selectedRowIndexes != IndexSet(integer: clicked) else { return }
                found.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
            }
        default:
            break
        }
    }

    /// The table view under the event, if any.
    private static func tableView(at event: NSEvent) -> NSTableView? {
        guard let content = event.window?.contentView,
              var view = content.hitTest(content.convert(event.locationInWindow, from: nil)) else { return nil }
        while true {
            if let table = view as? NSTableView { return table }
            guard let parent = view.superview else { return nil }
            view = parent
        }
    }
}
