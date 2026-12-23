import AppKit
import SwiftUI

/// One column of a `CardTable`.
struct CardColumn<Row> {
    let id: String
    let title: String
    /// The width it is first given; the filling column takes what the others leave, never less.
    let width: CGFloat
    var min: CGFloat = 48
    var max: CGFloat = 400
    var fills = false
    var trailing = false
    /// Gives way when the page is narrow, 1 before 2; nil never does and is not offered in the header menu.
    var hide: Int?
    /// Offered in the header menu but not shown until asked for.
    var optional = false
    var sorts = false
    /// The first click on its title puts the largest at the top (an amount, as Activity Monitor's).
    var largestFirst = false
    /// Its cells hold controls that take the click; elsewhere a click is the row's.
    var interactive = false
    let cell: (Row) -> AnyView

    init<Content: View>(_ id: String, _ title: String, width: CGFloat, min: CGFloat = 48, max: CGFloat = 400, fills: Bool = false, trailing: Bool = false,
                        hide: Int? = nil, optional: Bool = false, sorts: Bool = false, largestFirst: Bool = false, interactive: Bool = false, @ViewBuilder cell: @escaping (Row) -> Content) {
        self.id = id; self.title = title; self.width = width; self.min = min; self.max = max; self.fills = fills; self.trailing = trailing
        self.hide = hide; self.optional = optional; self.sorts = sorts; self.largestFirst = largestFirst; self.interactive = interactive
        self.cell = { AnyView(cell($0)) }
    }
}

/// Moving rows by dragging. The table shows an insertion line only where `accepts` says the rows can go.
struct CardRowMove<ID: Hashable> {
    let canDrag: (ID) -> Bool
    /// The row as text, for a drop outside the table.
    let text: (ID) -> String
    let accepts: (Set<ID>, Int) -> Bool
    let drop: (Set<ID>, Int) -> Void
}

/// The app's table: edge to edge on its page (`tablePage`), the system's stripes down to the bottom,
/// and for the selection a wash of the theme blue, as the nodes page's (`NodesTable`). SwiftUI's
/// `Table` selects in a solid blue under white words, which drowns a flag or a failure's red.
///
/// The cells are the pages' own SwiftUI views; everything a row can do is handed in as closures.
struct CardTable<Row: Identifiable>: NSViewRepresentable where Row.ID: Sendable {
    /// Its columns' widths are remembered under this name.
    let name: String
    /// What VoiceOver calls it.
    let label: String
    let rows: [Row]
    let columns: [CardColumn<Row>]
    @Binding var selection: Set<Row.ID>
    @Binding var savedColumns: Data
    /// The page is on screen: behind another its table is hidden, so no key or help reaches it.
    var active = true
    var multiple = true
    /// The rows' height; a page with a second line in its rows asks for more.
    var rowHeight = DS.cardRowHeight
    /// A column's id, "-desc" after it for the other direction; nil when the order is the rows' meaning.
    var sortKey: Binding<String>?
    var scrollTarget: Binding<Row.ID?> = .constant(nil)
    /// A row that heads the ones after it, as a source's on the nodes page: taller, one line across
    /// the columns (`head`), never selected; the stripes start again under it.
    var isGroup: (Row) -> Bool = { _ in false }
    var head: (Row) -> AnyView = { _ in AnyView(EmptyView()) }
    var move: CardRowMove<Row.ID>?
    var typeSelect: (Row) -> String = { _ in "" }
    var menu: (Set<Row.ID>) -> (entries: [CommandEntry], actions: CommandSet)? = { _ in nil }
    var open: (Set<Row.ID>) -> Void = { _ in }
    /// ← and →: whether the row took the key (a group closing or opening).
    var arrow: (Row.ID, Bool) -> Bool = { _, _ in false }
    var delete: () -> Void = {}
    var copy: () -> String? = { nil }

    func makeCoordinator() -> CardTableCoordinator<Row> { CardTableCoordinator() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.make(self, context.environment) }
    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(self, context.environment) }
}

/// What the AppKit table asks of whoever fills it.
@MainActor protocol CardTableOwner: AnyObject {
    var fitted: Bool { get }
    func fitColumns()
    func pointer(at row: Int)
    func openSelected()
    func deleteSelected()
    func copySelected()
    func clearSelection()
    func arrow(opens: Bool) -> Bool
    func canDrag(_ rows: IndexSet) -> Bool
    func refreshVisible()
    func released()
}

@MainActor final class CardTableCoordinator<Row: Identifiable>: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, CardTableOwner where Row.ID: Sendable {
    private var parent: CardTable<Row>!
    private var environment = EnvironmentValues()
    let table = CardTableView(), scroll = NSScrollView()
    private var rows: [Row] = [] { didSet { countStripes() } }
    private var striped: [Bool] = []
    /// Counts the updates; a cell knows the one it was filled for.
    private var round = 0, refreshed = 0
    private var place: [Row.ID: Int] = [:]
    private var hovered: Row.ID?
    private var carried: Set<Row.ID> = []
    /// Set while the table is changed from here: what it then reports is not people's doing.
    private var applying = false
    private let pasteboard = NSPasteboard.PasteboardType("dev.sluice.card-row")

    // MARK: building

    func make(_ parent: CardTable<Row>, _ environment: EnvironmentValues) -> NSScrollView {
        self.parent = parent; self.environment = environment
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.rowHeight = parent.rowHeight
        table.headerView = CardHeaderView(frame: NSRect(x: 0, y: 0, width: 0, height: (table.headerView?.frame.height ?? DS.tableFooter) + DS.tableLead))
        table.focusRingType = .none
        table.allowsMultipleSelection = parent.multiple
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.setAccessibilityLabel(L(parent.label))
        needs = Dictionary(parent.columns.map { ($0.id, CardHeaderCell.width(of: $0.title, sorts: $0.sorts && parent.sortKey != nil) + CardCell.inset + ($0.trailing ? CardCell.edge : CardCell.inset)) }, uniquingKeysWith: { $1 })
        for (index, column) in parent.columns.enumerated() {
            let made = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
            let header = CardHeaderCell.titled(column.title, trailing: column.trailing)
            header.lead = (index == 0 ? CardCell.edge : CardCell.inset) - CardHeaderCell.own
            header.trail = column.trailing ? CardCell.inset - CardHeaderCell.own : 0
            made.headerCell = header
            made.width = max(column.width, least(column))
            made.minWidth = least(column)
            made.maxWidth = column.fills ? .greatestFiniteMagnitude : max(column.max, least(column))
            made.resizingMask = column.fills ? [] : .userResizingMask
            if column.sorts, parent.sortKey != nil { made.sortDescriptorPrototype = NSSortDescriptor(key: column.id, ascending: !column.largestFirst) }
            table.addTableColumn(made)
        }
        // The columns are part of the name: AppKit puts one it has no saved place for at the far end.
        table.autosaveName = (["card", parent.name] + parent.columns.map(\.id)).joined(separator: ".")
        table.autosaveTableColumns = true
        // Widths saved in another language, or before a column asked for more.
        for column in table.tableColumns where column.width < column.minWidth { column.width = column.minWidth }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.registerForDraggedTypes([pasteboard])
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.draggingDestinationFeedbackStyle = .gap
        let menu = NSMenu(), chooser = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self; chooser.delegate = self
        table.menu = menu
        for column in parent.columns where column.hide != nil {
            let item = NSMenuItem(title: L(column.title), action: #selector(toggleColumn(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = column.id
            chooser.addItem(item)
        }
        if !chooser.items.isEmpty { table.headerView?.menu = chooser }
        table.owner = self
        return scroll
    }

    // MARK: rows

    func update(_ parent: CardTable<Row>, _ environment: EnvironmentValues) {
        self.parent = parent; self.environment = environment
        stale()
        if parent.active { if scroll.isHidden { scroll.isHidden = false } }
        // Never within this update: hiding the view that holds the keyboard asks the graph being
        // updated for the next one, and the two go round without end (`NodesTable`).
        else if !scroll.isHidden { DispatchQueue.main.async { [weak self] in self?.leave() } }
        fitColumns()
        if carried.isEmpty { bringBack() }
        if parent.rows.map(\.id) == rows.map(\.id) { rows = parent.rows } else { reload(parent.rows) }
        applySort()
        select(parent.selection)
        if let target = parent.scrollTarget.wrappedValue, let row = place[target] {
            let binding = parent.scrollTarget
            DispatchQueue.main.async { [weak self] in self?.reveal(row); binding.wrappedValue = nil }
        }
    }

    private func leave() {
        guard !parent.active, !scroll.isHidden else { return }
        mark(nil)
        if let window = table.window, let held = window.firstResponder as? NSView, held.isDescendant(of: scroll) { window.makeFirstResponder(nil) }
        scroll.isHidden = true
    }

    /// Other rows, or another order. The row at the top of the view stays there unless the view is at
    /// its very top; a few rows added, gone or moved slide.
    private func reload(_ next: [Row]) {
        // Rows in the air are hidden by their place, which is about to be another row's.
        let flying = !table.hiddenRowIndexes.isEmpty
        bringBack()
        let old = rows.map(\.id), new = next.map(\.id)
        let visible = table.rows(in: scroll.documentVisibleRect), first = visible.location
        let anchor = first > 0 && rows.indices.contains(first) ? rows[first].id : nil
        let offset = anchor == nil ? 0 : scroll.documentVisibleRect.minY - table.rect(ofRow: first).minY
        // Only a few rows are worth telling apart; comparing thousands that all changed is slow.
        let slides = !flying && !old.isEmpty && !new.isEmpty && table.window != nil && parent.active && RowInk.fade > 0 && !TableBatch.isMany(from: old, to: new)
        let change = slides ? new.difference(from: old).inferringMoves() : nil
        applying = true
        rows = next
        place = Dictionary(new.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        if let change, change.count <= 24 {
            table.beginUpdates()
            for step in change {
                switch step {
                case .remove(let offset, _, _): table.removeRows(at: [offset], withAnimation: [.effectFade])
                case .insert(let offset, _, _): table.insertRows(at: [offset], withAnimation: [.effectFade, .slideDown])
                }
            }
            table.endUpdates()
        } else {
            table.reloadData()
            if flying { table.hideRows(at: IndexSet(carried.compactMap { place[$0] }), withAnimation: []) }
        }
        applying = false
        if let anchor, let row = place[anchor] {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY + offset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func countStripes() {
        var odd = true
        striped = rows.map { row in
            odd = parent.isGroup(row) ? true : !odd
            return odd && !parent.isGroup(row)
        }
    }

    /// The cells' contents are from before the last update. SwiftUI updates the table several times
    /// while a page opens; each cell is filled once, by the layout before the page is drawn.
    private func stale() { round &+= 1; table.needsLayout = true }
    func refreshVisible() {
        guard refreshed != round else { return }
        refreshed = round
        // Every row there is, not those in view: a head held at the top and the rows AppKit makes
        // ready outside the view are not among the visible ones.
        table.enumerateAvailableRowViews { view, row in
            guard rows.indices.contains(row) else { return }
            (view as? CardRowView)?.striped = striped[row]
            if parent.isGroup(rows[row]) {
                // The head's one cell spans the table: it is in no column.
                (view.subviews.first { $0 is CardCell } as? CardCell).map { fillHead($0, row) }
                return
            }
            for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
                if let cell = view.view(atColumn: index) as? CardCell { fill(cell, row, column.identifier.rawValue) }
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rows.indices.contains(row) && parent.isGroup(rows[row]) ? DS.cardGroupHeight : parent.rowHeight
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = CardRowView()
        view.striped = rows.indices.contains(row) && striped[row]
        return view
    }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { rows.indices.contains(row) && parent.isGroup(rows[row]) }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { rows.indices.contains(row) && !parent.isGroup(rows[row]) }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        // The system asks once for the whole of a head's row, with no column.
        let isHead = parent.isGroup(rows[row])
        guard isHead == (column == nil) else { return nil }
        let id = column?.identifier.rawValue ?? "head"
        let key = NSUserInterfaceItemIdentifier("cell." + id)
        let cell = tableView.makeView(withIdentifier: key, owner: nil) as? CardCell ?? CardCell()
        cell.identifier = key
        cell.spans = isHead
        if isHead { fillHead(cell, row) } else { fill(cell, row, id) }
        return cell
    }
    private func fillHead(_ cell: CardCell, _ row: Int) {
        guard cell.isStale(round, row) else { return }
        cell.show(AnyView(parent.head(rows[row])
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, CardCell.edge)
            .environment(\.self, environment)))
    }
    private func fill(_ cell: CardCell, _ row: Int, _ id: String) {
        guard cell.isStale(round, row), let index = parent.columns.firstIndex(where: { $0.id == id }) else { return }
        let column = parent.columns[index]
        cell.interactive = column.interactive
        cell.show(AnyView(column.cell(rows[row])
            .font(DS.body)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: column.trailing ? .trailing : .leading)
            .padding(.leading, index == 0 ? CardCell.edge : CardCell.inset).padding(.trailing, id == last ? CardCell.edge : CardCell.inset)
            // The page's environment is the outer one: it replaces whatever is set outside it.
            .environment(\.rowChosen, table.isRowSelected(row))
            .environment(\.self, environment)))
    }

    // MARK: the pointer

    func pointer(at row: Int) { mark(rows.indices.contains(row) && !parent.isGroup(rows[row]) ? rows[row].id : nil) }
    private func mark(_ id: Row.ID?) {
        guard id != hovered else { return }
        func view(_ id: Row.ID?) -> CardRowView? { id.flatMap { place[$0] }.flatMap { $0 < table.numberOfRows ? table.rowView(atRow: $0, makeIfNecessary: false) as? CardRowView : nil } }
        view(hovered)?.hover(false)
        hovered = id
        view(id)?.hover(true)
    }

    // MARK: selection, keys, commands

    private var chosen: Set<Row.ID>?
    private func select(_ ids: Set<Row.ID>) {
        // Nor within a click: AppKit tells of the row it chose only as the button goes up, and an
        // update before that (taking the keyboard makes one) would take the row back.
        guard chosen == nil, !table.tracking else { return }
        let wanted = IndexSet(ids.compactMap { place[$0] })
        guard wanted != table.selectedRowIndexes else { return }
        applying = true
        table.selectRowIndexes(wanted, byExtendingSelection: false)
        applying = false
        stale()
    }
    /// The press is over: a selection the page asked for meanwhile, unless the press chose.
    func released() { select(parent.selection) }
    private var selected: Set<Row.ID> { Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil }) }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        // Handed over on the next turn; until then an update may still carry the selection before
        // it, which would undo a second click made right after the first.
        let first = chosen == nil
        chosen = selected
        guard first else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let ids = chosen else { return }
            chosen = nil
            if parent.selection != ids { parent.selection = ids }
        }
    }
    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        guard tableColumn === tableView.tableColumns.first, rows.indices.contains(row) else { return nil }
        let text = parent.typeSelect(rows[row])
        return text.isEmpty ? nil : text
    }
    @objc private func openClicked() {
        guard rows.indices.contains(table.clickedRow) else { return }
        parent.open([rows[table.clickedRow].id])
    }
    func openSelected() { if !selected.isEmpty { parent.open(selected) } }
    func deleteSelected() { if parent.active { parent.delete() } }
    func copySelected() { if let text = parent.copy() { copyText(text) } }
    func clearSelection() { table.deselectAll(nil) }
    func arrow(opens: Bool) -> Bool {
        guard table.selectedRowIndexes.count == 1, let row = table.selectedRowIndexes.first, rows.indices.contains(row) else { return false }
        return parent.arrow(rows[row].id, opens)
    }

    // MARK: sorting

    private func applySort() {
        guard let key = parent.sortKey?.wrappedValue else { return }
        let descending = key.hasSuffix("-desc"), column = descending ? String(key.dropLast(5)) : key
        let next = parent.columns.contains { $0.id == column && $0.sorts } ? [NSSortDescriptor(key: column, ascending: !descending)] : []
        guard table.sortDescriptors.first?.key != next.first?.key || table.sortDescriptors.first?.ascending != next.first?.ascending else { return }
        applying = true
        table.sortDescriptors = next
        applying = false
    }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !applying, let first = tableView.sortDescriptors.first, let key = first.key else { return }
        DispatchQueue.main.async { [weak self] in self?.parent.sortKey?.wrappedValue = first.ascending ? key : key + "-desc" }
    }

    // MARK: columns

    /// What each column's title takes in the interface's language, a trailing one at the card's edge:
    /// no column is narrower.
    private var needs: [String: CGFloat] = [:]
    private func least(_ column: CardColumn<Row>) -> CGFloat { max(column.min, needs[column.id] ?? 0) }
    private var choices: TableColumnCustomization<Row> { FittedColumns.decode(parent.savedColumns) }
    private var fitting = false
    private(set) var fitted = false
    /// The column at the card's right edge now: its words keep the same distance from it as the
    /// first column's from the left.
    private var last = ""
    func fitColumns() {
        let width = scroll.contentSize.width - scroll.contentInsets.left - scroll.contentInsets.right
        // Not yet in a window, or between two layouts: not a narrow page.
        guard !fitting, width > 200 else { return }
        fitting = true
        defer { fitting = false; fitted = true }
        let chosen = choices
        func shown(_ column: CardColumn<Row>) -> Bool { chosen[visibility: column.id] != .hidden && (!column.optional || chosen[visibility: column.id] == .visible) }
        func made(_ id: String) -> NSTableColumn? { table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(id)) }
        let offered = parent.columns.filter(shown)
        let fit = TableColumnFit(columns: offered.map { .init(id: $0.id, ideal: $0.fills ? $0.width : made($0.id)?.width ?? $0.width, hide: $0.hide) }, between: 0, ends: 0)
        let hidden = fit.hidden(width: width) { chosen[visibility: $0] }
        var shownAgain = false
        for column in parent.columns {
            guard let view = made(column.id) else { continue }
            let hide = !shown(column) || hidden.contains(column.id)
            guard view.isHidden != hide else { continue }
            view.isHidden = hide
            if !hide { shownAgain = true }
        }
        guard let filling = parent.columns.first(where: \.fills), let column = made(filling.id) else { return }
        // The page may ask for another width than it did (a policy's name grew).
        for other in parent.columns where !other.fills {
            let least = least(other)
            guard let view = made(other.id), view.minWidth != least else { continue }
            view.minWidth = least
            if view.width < least { view.width = least }
        }
        let others = table.tableColumns.filter { !$0.isHidden && $0 !== column }
        var rest = (width - others.reduce(0) { $0 + $1.width }).rounded(.down)
        // Too narrow for the widths people gave: the others go back towards their minimums.
        let filled = least(filling)
        if rest < filled {
            for other in others.reversed() where rest < filled {
                let give = min(other.width - other.minWidth, filled - rest)
                if give > 0 { other.width -= give; rest += give }
            }
        }
        rest = max(filled, rest)
        if abs(column.width - rest) > 0.5 { column.width = rest }
        let end = table.tableColumns.last { !$0.isHidden }?.identifier.rawValue ?? ""
        let moved = end != last
        last = end
        for column in table.tableColumns {
            guard let header = column.headerCell as? CardHeaderCell, parent.columns.first(where: { $0.id == column.identifier.rawValue })?.trailing == true else { continue }
            header.trail = (column.identifier.rawValue == end ? CardCell.edge : CardCell.inset) - CardHeaderCell.own
        }
        table.tile()
        // Rows built while a column was hidden have no cell in it.
        if shownAgain || moved, !rows.isEmpty {
            let kept = table.selectedRowIndexes
            applying = true
            table.reloadData()
            table.selectRowIndexes(kept, byExtendingSelection: false)
            applying = false
        }
    }
    func tableViewColumnDidResize(_ notification: Notification) {
        guard !fitting, fitted else { return }
        DispatchQueue.main.async { [weak self] in self?.fitColumns() }
    }
    @objc private func toggleColumn(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let column = table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(id)) else { return }
        var next = choices
        // Asked for by name, it stays at any width.
        next[visibility: id] = column.isHidden ? .visible : .hidden
        parent.savedColumns = FittedColumns.encode(next)
    }

    // MARK: menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === table.headerView?.menu {
            for item in menu.items {
                let column = (item.representedObject as? String).flatMap { table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier($0)) }
                item.state = column?.isHidden == false ? .on : .off
            }
            return
        }
        menu.removeAllItems()
        // The selection when the row clicked is in it, else that row alone, as in Finder.
        let clicked = rows.indices.contains(table.clickedRow) ? rows[table.clickedRow].id : nil
        let targets = clicked.map { selected.contains($0) ? selected : [$0] } ?? []
        if let content = parent.menu(targets) { ContextCommands.fill(menu, content.entries, content.actions) }
    }

    // MARK: dragging

    /// Asked before a drag begins. With the gap style AppKit hides the rows as soon as the pointer pulls
    /// at them, and only the end of a drag shows them again: left to a missing pasteboard writer, no
    /// drag began and the rows stayed hidden (macOS 27.3).
    func canDrag(_ rows: IndexSet) -> Bool {
        guard let move = parent.move else { return false }
        return rows.contains { self.rows.indices.contains($0) && move.canDrag(self.rows[$0].id) }
    }
    /// Rows a drag hid and did not show again: the list was read anew while they were in the air, and
    /// AppKit keeps the hidden by their place. Nothing else hides a row here.
    private func bringBack() {
        let hidden = table.hiddenRowIndexes
        guard !hidden.isEmpty else { return }
        table.unhideRows(at: hidden, withAnimation: [])
        measure()
    }
    /// The rows' heights read again. AppKit gives back a row it hid at the wrong place among rows of
    /// two heights: the head after it was left with none (macOS 27.3).
    private func measure() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<table.numberOfRows))
        }
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard let move = parent.move, rows.indices.contains(row), move.canDrag(rows[row].id) else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(row), forType: pasteboard)
        item.setString(move.text(rows[row].id), forType: .string)
        return item
    }
    /// The rows as the drag took them: the list may be read again while they are in the air.
    private func dragged(_ info: any NSDraggingInfo) -> Set<Row.ID> { info.draggingSource as? NSTableView === table ? carried : [] }
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        carried = Set(rowIndexes.compactMap { rows.indices.contains($0) && parent.move?.canDrag(rows[$0].id) == true ? rows[$0].id : nil })
    }
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        carried = []
        // After AppKit has put back what it knows of.
        DispatchQueue.main.async { [weak self] in if let self, carried.isEmpty { bringBack(); measure() } }
    }
    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        let ids = dragged(info)
        guard let move = parent.move, !ids.isEmpty else { return [] }
        if operation == .on { tableView.setDropRow(row, dropOperation: .above) }
        return move.accepts(ids, row) ? .move : []
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let ids = dragged(info)
        guard let move = parent.move, !ids.isEmpty, move.accepts(ids, row) else { return false }
        move.drop(ids, row)
        return true
    }

    // MARK: scrolling

    private func reveal(_ row: Int) {
        guard row < table.numberOfRows else { return }
        let rect = table.rect(ofRow: row), clip = scroll.contentView, view = scroll.documentVisibleRect
        let header = clip.contentInsets.top
        if rect.minY >= view.minY + header, rect.maxY <= view.maxY { return }
        let top = max(-header, min(rect.midY - view.height / 2, table.frame.height - view.height))
        NSAnimationContext.runAnimationGroup { context in
            context.duration = clip.window == nil ? 0 : DS.moveTime
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clip.animator().setBoundsOrigin(NSPoint(x: 0, y: top))
        }
        scroll.reflectScrolledClipView(clip)
    }

    /// For tests: every column of every row in view has its cell.
    var rowsAreWhole: Bool {
        let range = table.rows(in: table.visibleRect)
        return (range.location..<(range.location + range.length)).allSatisfy { row in
            if tableView(table, isGroupRow: row) { return table.rowView(atRow: row, makeIfNecessary: false)?.subviews.contains { $0 is CardCell } == true }
            return table.tableColumns.enumerated().allSatisfy { $1.isHidden || table.view(atColumn: $0, row: row, makeIfNecessary: false) != nil }
        }
    }
}

/// The chevron before a row that heads others; a member keeps the room, one step in.
struct RowDisclosure: View {
    /// Nil where there is nothing to open.
    let open: Bool?
    let member: Bool
    let toggle: () -> Void

    var body: some View {
        if let open {
            Button(action: toggle) {
                Image(systemName: "chevron.right").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink2)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .motion(DS.highlight, value: open)
                    .frame(width: 16, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L(open ? "收起" : "展开"))
        } else {
            Color.clear.frame(width: member ? 28 : 16, height: 1)
        }
    }
}

extension CardHeaderCell {
    /// The room a title takes in the interface's language, with the sign of a sorted column beside it.
    @MainActor static func width(of title: String, sorts: Bool) -> CGFloat {
        ceil(NSAttributedString(string: L(title), attributes: [.font: RowInk.note]).size().width) + own * 2 + (sorts ? 18 : 0)
    }
}

/// A cell that shows one of the page's SwiftUI views.
final class CardCell: NSTableCellView {
    /// From the card's edge to the first column's words, past the row's own inset; and between columns.
    static let edge: CGFloat = 20, inset: CGFloat = 8
    private var host: NSHostingView<AnyView>?
    private var filled: (round: Int, row: Int)?
    var interactive = false
    /// A head's: it takes its whole row (`CardRowView.layout`).
    var spans = false

    /// Whether it still has to be filled for this update and row; asked once, it counts as filled.
    func isStale(_ round: Int, _ row: Int) -> Bool {
        if let filled, filled == (round, row) { return false }
        filled = (round, row)
        return true
    }
    func show(_ content: AnyView) {
        if let host { host.rootView = content; return }
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        self.host = host
    }
    /// A click on words is the row's: the hosted view would otherwise keep it from the table.
    override func hitTest(_ point: NSPoint) -> NSView? { interactive ? super.hitTest(point) : nil }
}

/// The titles, with a little room under them before the first row: in the header, which the rows
/// pass under, never between the two.
final class CardHeaderView: NSTableHeaderView {
    override func headerRect(ofColumn column: Int) -> NSRect {
        var rect = super.headerRect(ofColumn: column)
        rect.size.height -= DS.tableLead
        return rect
    }
    /// The titles draw the line under them; the header's own, at its lower edge, would be a second.
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - DS.tableLead).clip()
        super.draw(dirtyRect)
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// The AppKit table under `CardTable`: keys, the pointer and the page's width, told to its owner.
final class CardTableView: NSTableView {
    override func drawBackground(inClipRect clipRect: NSRect) { super.drawBackground(inClipRect: clipRect); drawStripes(below: clipRect) }
    override func layout() { super.layout(); owner?.refreshVisible() }
    weak var owner: (any CardTableOwner)?
    /// A press is under way: the selection is the pointer's until it is let go.
    private(set) var tracking = false
    private var pointerArea: NSTrackingArea?
    private var clipObservers: [NSObjectProtocol] = []

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerArea { removeTrackingArea(pointerArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        pointerArea = area
    }
    override func mouseMoved(with event: NSEvent) { super.mouseMoved(with: event); point(event.locationInWindow) }
    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); point(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); owner?.pointer(at: -1) }
    private func point(_ location: NSPoint) {
        let place = convert(location, from: nil)
        owner?.pointer(at: visibleRect.contains(place) ? row(at: place) : -1)
    }

    override func canDragRows(with rowIndexes: IndexSet, at mouseDownPoint: NSPoint) -> Bool {
        owner?.canDrag(rowIndexes) == true && super.canDragRows(with: rowIndexes, at: mouseDownPoint)
    }
    /// The keyboard at once: AppKit gives it when the click ends, and a drag never ends one, so ⌘Z
    /// after a move still went to the search typed before it.
    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        tracking = true
        LostRelease.watch(event) { super.mouseDown(with: event) }
        tracking = false
        owner?.released()
    }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.isDisjoint(with: [.command, .option, .control])
        switch event.specialKey {
        case .carriageReturn?, .enter?: if plain { owner?.openSelected(); return }
        case .delete?, .deleteForward?, .backspace?: if plain { owner?.deleteSelected(); return }
        case .leftArrow?: if plain, owner?.arrow(opens: false) == true { return }
        case .rightArrow?: if plain, owner?.arrow(opens: true) == true { return }
        default: break
        }
        super.keyDown(with: event)
    }
    override func cancelOperation(_ sender: Any?) {
        if selectedRowIndexes.isEmpty { super.cancelOperation(sender) } else { owner?.clearSelection() }
    }
    @objc func copy(_ sender: Any?) { owner?.copySelected() }
    @objc func delete(_ sender: Any?) { owner?.deleteSelected() }
    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(delete(_:)): !selectedRowIndexes.isEmpty
        default: super.validateUserInterfaceItem(item)
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        clipObservers.forEach(NotificationCenter.default.removeObserver)
        clipObservers = []
        guard let clip = superview as? NSClipView else { return }
        clip.postsFrameChangedNotifications = true
        // Taken after the layout that changed it (`RequestTableView` says why); the first at once, or
        // the page would show every column for a moment.
        clipObservers = [NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.owner?.fitted == false { self?.owner?.fitColumns() }
                else { DispatchQueue.main.async { self?.owner?.fitColumns() } }
            }
        }]
    }
    isolated deinit { clipObservers.forEach(NotificationCenter.default.removeObserver) }
}

/// A press whose release never arrives. Pressed as a text field gives up the keyboard, a table was now
/// and then left waiting for a button already up: its row blue, nothing chosen, until the next click
/// (the test VM, macOS 27.2; 3.0.5 too, more rarely). The release is then sent for it.
@MainActor enum LostRelease {
    /// Whether the button is down; a test, which has no hand on it, says so itself.
    static var isDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }

    static func watch(_ press: NSEvent, _ track: () -> Void) {
        let place = press.locationInWindow, window = press.windowNumber, number = press.eventNumber, flags = press.modifierFlags, clicks = press.clickCount
        var up = 0
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                up = isDown() ? 0 : up + 1
                // Long enough for the real one to be on its way.
                guard up == 3, let release = NSEvent.mouseEvent(with: .leftMouseUp, location: place, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                                windowNumber: window, context: nil, eventNumber: number, clickCount: clicks, pressure: 0) else { return }
                NSApp.postEvent(release, atStart: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        track()
        timer.invalidate()
    }
}

/// A native table whose rows are `CardRowView`s, for lists drawn without SwiftUI cells (the
/// panel's requests and log): the row under the pointer is marked, the one that moves under it
/// when the list is read again too.
class HoverTableView: NSTableView {
    /// A press is under way (`CardTableView.tracking`).
    private(set) var tracking = false
    /// The press is over: what it chose is the table's to say.
    var released: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        tracking = true
        LostRelease.watch(event) { super.mouseDown(with: event) }
        tracking = false
        released?()
    }
    override func drawBackground(inClipRect clipRect: NSRect) { super.drawBackground(inClipRect: clipRect); drawStripes(below: clipRect) }
    private weak var hovered: CardRowView?
    private var pointerArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerArea { removeTrackingArea(pointerArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        pointerArea = area
    }
    override func mouseMoved(with event: NSEvent) { super.mouseMoved(with: event); hover(event.locationInWindow) }
    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); hover(event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); hover(nil) }
    override func reloadData() {
        super.reloadData()
        guard hovered != nil else { return }
        // Once the new rows are placed.
        DispatchQueue.main.async { [weak self] in self?.hover(self?.window?.mouseLocationOutsideOfEventStream) }
    }
    /// Marks the row at a point of the window; nil marks none.
    func hover(_ location: NSPoint?) {
        let place = location.map { convert($0, from: nil) }
        let index = place.map { visibleRect.contains($0) ? row(at: $0) : -1 } ?? -1
        let view = index < 0 ? nil : rowView(atRow: index, makeIfNecessary: false) as? CardRowView
        guard view !== hovered else { return }
        hovered?.hover(false)
        view?.hover(true)
        hovered = view
    }
}

extension NSTableView {
    /// The stripes go on below the last row, as the system's; a table with nothing in it has none.
    /// Drawn here because the rows' own stripes are rounded (`CardRowView`).
    func drawStripes(below clip: NSRect) {
        guard numberOfRows > 0 else { return }
        var y = rect(ofRow: numberOfRows - 1).maxY, odd = (rowView(atRow: numberOfRows - 1, makeIfNecessary: false) as? CardRowView)?.striped != true
        NSColor(DS.rowStripe).setFill()
        while y < clip.maxY {
            if odd {
                NSBezierPath(roundedRect: NSRect(x: DS.cardRowInset, y: y, width: bounds.width - 2 * DS.cardRowInset, height: rowHeight),
                             xRadius: DS.controlRadius, yRadius: DS.controlRadius).fill()
            }
            y += rowHeight
            odd.toggle()
        }
    }
}

/// The line under a table: at the left what is going on, at the right what the table holds.
struct TableFooter<Status: View, Count: View>: View {
    @ViewBuilder var status: Status
    @ViewBuilder var count: Count
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: DS.gap) { status }
            Spacer(minLength: 0)
            HStack(spacing: DS.gap) { count }.layoutPriority(1)
        }
        .font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit().lineLimit(1)
        .padding(.horizontal, CardCell.edge)
        .frame(height: DS.tableFooter)
        .overlay(alignment: .top) { DS.hairline.frame(height: 1) }
    }
}

extension View {
    /// A table that is its page: edge to edge, its footer under it.
    func tablePage(@ViewBuilder status: () -> some View = { EmptyView() }, @ViewBuilder count: () -> some View) -> some View {
        // The clip is one steady view round the table: without it SwiftUI took the table out of the
        // window and put it back at every page switch (test VM, macOS 27.2).
        VStack(spacing: 0) { self; TableFooter(status: status, count: count) }.background(DS.tableGround).clipped()
    }
}
