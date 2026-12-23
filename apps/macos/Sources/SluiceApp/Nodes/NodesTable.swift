import AppKit
import SwiftUI

/// The row under the pointer, shared by the table and the chart of every node: only those two read
/// it, so moving the pointer never redraws the page.
@Observable @MainActor final class NodesHover { var id: String? }

/// The nodes table: the system's `NSTableView`, as the panel's request table (`NativeRequestTable`
/// says why not SwiftUI's `Table`, which also held each visit of this page for 0.3 s).
/// Sources are rows of their own that stay at the top while their nodes pass; everything a row can
/// do is the page's (`NodesView`), handed in as closures.
struct NodesTable: NSViewRepresentable {
    let sections: [NodeTableSection]
    /// The page is on screen. Behind another it is hidden for AppKit too, not only see-through: no
    /// help or hover comes from it, and it never holds the keyboard (⌫ would delete an unseen node).
    let active: Bool
    /// Why there are no readings while the core does not run (`Core.coreAbsence`).
    let absence: String?
    let coreRunning: Bool
    let canTest: Bool
    let privacy: PrivacyDisplay
    /// The name column's ideal: the longest name, so other columns go before one is cut.
    let nameWidth: CGFloat
    let hover: NodesHover
    @Binding var collapsed: Set<String>
    @Binding var selection: Set<String>
    @Binding var sortKey: String
    @Binding var savedColumns: Data
    /// A row to bring into view; cleared once it is.
    @Binding var scrollTarget: String?
    /// The menu of the rows given; none for blank space.
    let menu: (Set<String>) -> (entries: [CommandEntry], actions: CommandSet)?
    let open: (Set<String>) -> Void
    let delete: () -> Void
    let copy: () -> String?
    let test: (NodeRecord) -> Void

    /// The columns in order; the name and the latency are always there. The region is the flag's
    /// already: its column shows only when asked for from the header's menu.
    static let columns: [(id: String, title: String)] = [("name", "名称"), ("kind", "协议"), ("region", "地区"), ("server", "服务器"),
                                                          ("uptime", "24 小时可用率"), ("latency", "延迟 ms")]
    static let fixed: Set<String> = ["name", "latency"]
    static func width(_ id: String) -> CGFloat {
        switch id {
        case "kind": 100
        case "region": 88
        case "server": 210
        case "uptime": NodesUptimeCell.width
        default: NodesLatencyCell.narrow
        }
    }
    /// The columns that give way at `width`: the server first, then the protocol.
    static func hidden(width: CGFloat, name: CGFloat, visibility: (String) -> Visibility) -> Set<String> {
        let region = visibility("region") == .visible
        let fit = TableColumnFit(columns: columns.filter { $0.id != "region" || region }.map { column in
            .init(id: column.id, ideal: column.id == "name" ? name : Self.width(column.id), hide: ["server": 1, "kind": 2][column.id])
        }, between: 0, ends: 0)
        return fit.hidden(width: width, visibility: visibility).union(region ? [] : ["region"])
    }

    enum Item: Equatable {
        case source(String)
        /// A node and its place within its source: stripes count from the source, so folding
        /// another one does not turn every row below.
        case node(String, Int)
        var id: String { switch self { case .source(let id), .node(let id, _): id } }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView { context.coordinator.make(self) }
    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(self) }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        private var parent: NodesTable!
        let table = NodesTableView(), scroll = NSScrollView()
        private var items: [Item] = []
        private var place: [String: Int] = [:]
        private var nodes: [String: NodeRow] = [:], sources: [String: NodeTableSection] = [:]
        private var parentOf: [String: String] = [:]
        private var collapsed: Set<String> = []
        private var hovered: String?
        /// Set while the coordinator changes the table itself: what the table then reports is not
        /// people's doing.
        private var applying = false

        // MARK: building

        func make(_ parent: NodesTable) -> NSScrollView {
            self.parent = parent
            scroll.documentView = table
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            table.style = .plain
            table.backgroundColor = .clear
            table.intercellSpacing = .zero
            table.rowHeight = DS.cardRowHeight
            table.floatsGroupRows = true
            table.focusRingType = .none
            table.allowsMultipleSelection = true
            table.allowsEmptySelection = true
            table.columnAutoresizingStyle = .noColumnAutoresizing
            for (id, title) in NodesTable.columns {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
                let trailing = id == "latency"
                let header = CardHeaderCell.titled(title, trailing: trailing)
                header.lead = (id == "name" ? NodesNameCell.lead : CardCell.inset) - CardHeaderCell.own
                header.trail = trailing ? NodesLatencyCell.trail : 0
                column.headerCell = header
                column.width = id == "name" ? parent.nameWidth : NodesTable.width(id)
                column.minWidth = id == "name" ? 160 : id == "uptime" || trailing ? column.width : 60
                column.maxWidth = id == "uptime" ? column.width : id == "name" ? .greatestFiniteMagnitude : 400
                column.isHidden = id == "region"
                column.resizingMask = ["kind", "region", "server"].contains(id) ? .userResizingMask : []
                column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
                table.addTableColumn(column)
            }
            table.autosaveName = "nodes.native"
            table.autosaveTableColumns = true
            table.dataSource = self
            table.delegate = self
            table.target = self
            table.doubleAction = #selector(openClicked)
            let rows = NSMenu(), chooser = NSMenu()
            rows.autoenablesItems = false
            rows.delegate = self; chooser.delegate = self
            table.menu = rows
            table.headerView?.menu = chooser
            for (id, title) in NodesTable.columns where !NodesTable.fixed.contains(id) {
                let item = NSMenuItem(title: L(title), action: #selector(toggleColumn(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = id
                chooser.addItem(item)
            }
            table.owner = self
            followHover()
            return scroll
        }

        // MARK: rows

        func update(_ parent: NodesTable) {
            self.parent = parent
            if parent.active { if scroll.isHidden { scroll.isHidden = false } }
            // Never within this update: hiding the view that holds the keyboard makes AppKit look for
            // the next one, which asks the SwiftUI graph being updated, and the two went round
            // without end (a click on a node, then another page, held the app for good).
            else if !scroll.isHidden { DispatchQueue.main.async { [weak self] in self?.leave() } }
            var next: [Item] = []
            nodes.removeAll(keepingCapacity: true); parentOf.removeAll(keepingCapacity: true)
            sources = Dictionary(parent.sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for section in parent.sections {
                if !section.title.isEmpty { next.append(.source(section.id)) }
                for (index, row) in section.rows.enumerated() {
                    nodes[row.id] = row
                    if !section.title.isEmpty { parentOf[row.id] = section.id }
                    if section.title.isEmpty || !parent.collapsed.contains(section.id) { next.append(.node(row.id, index)) }
                }
            }
            let folded = collapsed.symmetricDifference(parent.collapsed)
            collapsed = parent.collapsed
            fitColumns()
            if next == items { refreshVisible() } else if folded.count == 1, let id = folded.first, fold(id, to: next) {} else { reload(next) }
            applySort()
            select(parent.selection)
            if let target = parent.scrollTarget, reveal(target) { DispatchQueue.main.async { parent.scrollTarget = nil } }
        }

        /// The page went behind another: the keyboard is given up first, then the table is hidden.
        private func leave() {
            guard !parent.active, !scroll.isHidden else { return }
            setHovered(nil)
            if let window = table.window, let held = window.firstResponder as? NSView, held.isDescendant(of: scroll) { window.makeFirstResponder(nil) }
            scroll.isHidden = true
        }

        private func setItems(_ next: [Item]) {
            items = next
            place = Dictionary(next.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        /// One source opened or closed, nothing else changed: its rows slide, the rest stay.
        private func fold(_ id: String, to next: [Item]) -> Bool {
            guard let row = place[id], let section = sources[id], !section.rows.isEmpty else { return false }
            let range = (row + 1)..<(row + 1 + section.rows.count), opening = next.count > items.count
            var expected = items
            if opening { expected.insert(contentsOf: section.rows.enumerated().map { .node($1.id, $0) }, at: row + 1) }
            else {
                guard range.upperBound <= items.count else { return false }
                expected.removeSubrange(range)
            }
            guard expected == next else { return false }
            applying = true
            setItems(next)
            let still = RowInk.fade == 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = DS.moveTime
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                if opening { table.insertRows(at: IndexSet(integersIn: range), withAnimation: still ? [] : [.effectFade, .slideDown]) }
                else { table.removeRows(at: IndexSet(integersIn: range), withAnimation: still ? [] : [.effectFade, .slideUp]) }
            }
            applying = false
            refreshVisible()
            return true
        }

        /// Other rows, or another order: only those in view are built. The row at the top of the
        /// view stays there unless the view is at its very top.
        private func reload(_ next: [Item]) {
            let visible = table.rows(in: scroll.documentVisibleRect), first = visible.location
            let anchor = first > 0 && items.indices.contains(first) ? items[first].id : nil
            let offset = anchor == nil ? 0 : scroll.documentVisibleRect.minY - table.rect(ofRow: first).minY
            applying = true
            setItems(next)
            table.reloadData()
            applying = false
            if let anchor, let row = place[anchor] {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY + offset))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }

        private func refreshVisible() {
            let range = table.rows(in: table.visibleRect)
            for row in range.location..<(range.location + range.length) where items.indices.contains(row) {
                (table.rowView(atRow: row, makeIfNecessary: false) as? CardRowView)?.striped = striped(row)
                if case .source = items[row] {
                    // A group row's one cell spans the table: it is in no column.
                    (table.rowView(atRow: row, makeIfNecessary: false)?.subviews.first { $0 is NodesSourceCell }).map { fill($0, row, "source") }
                    continue
                }
                for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
                    if let cell = table.view(atColumn: index, row: row, makeIfNecessary: false) { fill(cell, row, column.identifier.rawValue) }
                }
            }
        }

        private func striped(_ row: Int) -> Bool { if case .node(_, let index) = items[row] { index % 2 == 1 } else { false } }
        func numberOfRows(in tableView: NSTableView) -> Int { items.count }
        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .source = items[row] { true } else { false } }
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if case .source = items[row] { DS.cardGroupHeight } else { DS.cardRowHeight }
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = CardRowView()
            view.striped = striped(row)
            return view
        }
        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard items.indices.contains(row) else { return nil }
            let id: String
            if case .source = items[row] {
                // The system asks once for the whole row, with no column.
                guard column == nil else { return nil }
                id = "source"
            } else { id = column?.identifier.rawValue ?? "name" }
            let key = NSUserInterfaceItemIdentifier("cell." + id)
            let cell: NSView = tableView.makeView(withIdentifier: key, owner: nil) ?? {
                let made: NSView = switch id {
                case "source": NodesSourceCell()
                case "name": NodesNameCell()
                case "uptime": NodesUptimeCell()
                case "latency": NodesLatencyCell()
                default: NodesTextCell()
                }
                made.identifier = key
                return made
            }()
            fill(cell, row, id)
            return cell
        }
        private func fill(_ view: NSView, _ row: Int, _ column: String) {
            switch items[row] {
            case .source(let id):
                guard let section = sources[id], let cell = view as? NodesSourceCell else { return }
                cell.onToggle = { [weak self] in self?.toggle(id) }
                cell.show(section, open: !collapsed.contains(id), width: scroll.bounds.width)
            case .node(let id, _):
                guard let node = nodes[id] else { return }
                switch view {
                case let cell as NodesNameCell: cell.show(node)
                case let cell as NodesUptimeCell: cell.show(node.day, coreRunning: parent.coreRunning)
                case let cell as NodesLatencyCell:
                    cell.show(node, absence: parent.absence, canTest: parent.canTest)
                    cell.onTest = { [weak self] in self?.parent.test(node.record) }
                case let cell as NodesTextCell:
                    switch column {
                    case "kind": cell.show(NodeProtocolName.display(node.kind))
                    case "region": cell.show(node.region)
                    // A host keeps its domain; a node without a server of its own reads “—”.
                    default: cell.show(node.server.isEmpty ? "" : node.record.shownEndpoint(parent.privacy), head: true)
                    }
                default: break
                }
            }
        }

        // MARK: the pointer

        func pointer(at row: Int) { setHovered(items.indices.contains(row) ? items[row].id : nil) }
        /// Marks the row; tells the chart, which has nodes only.
        private func setHovered(_ id: String?) {
            mark(id)
            let node = id.flatMap { nodes[$0] == nil ? nil : $0 }
            if parent.hover.id != node { parent.hover.id = node }
        }
        private func mark(_ id: String?) {
            guard id != hovered else { return }
            func view(_ id: String?) -> CardRowView? { id.flatMap { place[$0] }.flatMap { $0 < table.numberOfRows ? table.rowView(atRow: $0, makeIfNecessary: false) as? CardRowView : nil } }
            view(hovered)?.hover(false)
            hovered = id
            view(id)?.hover(true)
        }
        /// The chart's pointer marks its node's row here.
        private func followHover() {
            withObservationTracking { _ = parent.hover.id } onChange: { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if self.parent.hover.id != nil || self.hovered.flatMap({ self.nodes[$0] }) != nil { self.mark(self.parent.hover.id) }
                    self.followHover()
                }
            }
        }

        // MARK: selection, keys, commands

        private var chosen: Set<String>?
        private func select(_ ids: Set<String>) {
            // Nor within a press, as in `CardTable`.
            guard chosen == nil, !table.tracking else { return }
            let rows = IndexSet(ids.compactMap { place[$0] })
            guard rows != table.selectedRowIndexes else { return }
            applying = true
            table.selectRowIndexes(rows, byExtendingSelection: false)
            applying = false
        }
        private var selected: Set<String> { Set(table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0].id : nil }) }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying else { return }
            // (A node folded away with its source stays selected: folding is the table's own change.)
            // As `CardTable`: an update before the next turn may carry the selection from before this.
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
            guard tableColumn?.identifier.rawValue == "name", case .node(let id, _) = items[row] else { return nil }
            return nodes[id].map { NodeRow.parts(of: $0.name).name }
        }
        private func toggle(_ id: String) {
            if parent.collapsed.contains(id) { parent.collapsed.remove(id) } else { parent.collapsed.insert(id) }
        }
        @objc private func openClicked() {
            guard items.indices.contains(table.clickedRow) else { return }
            parent.open([items[table.clickedRow].id])
        }
        func openSelected() { if !selected.isEmpty { parent.open(selected) } }
        func deleteSelected() { if parent.active { parent.delete() } }
        func copySelected() { if let text = parent.copy() { copyText(text) } }
        func clearSelection() { table.deselectAll(nil) }
        /// ← and → as in Finder's list: a source closes and opens; from a node, ← goes to its source.
        func arrow(opens: Bool) -> Bool {
            guard table.selectedRowIndexes.count == 1, let row = table.selectedRowIndexes.first, items.indices.contains(row) else { return false }
            switch items[row] {
            case .source(let id):
                guard sources[id]?.rows.isEmpty == false else { return false }
                if collapsed.contains(id) == opens { toggle(id) }
                return true
            case .node(let id, _):
                guard !opens, let source = parentOf[id], let up = place[source] else { return false }
                table.selectRowIndexes([up], byExtendingSelection: false)
                table.scrollRowToVisible(up)
                return true
            }
        }

        // MARK: sorting

        private func applySort() {
            let key = parent.sortKey, descending = key.hasSuffix("-desc")
            let column = descending ? String(key.dropLast(5)) : key
            let next = NodesTable.columns.contains { $0.id == column } ? [NSSortDescriptor(key: column, ascending: !descending)] : []
            guard table.sortDescriptors.first?.key != next.first?.key || table.sortDescriptors.first?.ascending != next.first?.ascending else { return }
            applying = true
            table.sortDescriptors = next
            applying = false
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applying, let first = tableView.sortDescriptors.first, let key = first.key else { return }
            DispatchQueue.main.async { [weak self] in self?.parent.sortKey = first.ascending ? key : key + "-desc" }
        }

        // MARK: columns

        private var choices: TableColumnCustomization<NodeRow> { FittedColumns.decode(parent.savedColumns) }
        private var fitting = false
        /// The columns were fitted once: before that nothing is on screen to disturb.
        private(set) var fitted = false
        /// The columns that fit, the name taking what they leave; the latency's bars go when the page
        /// is narrow, its figures stay.
        func fitColumns() {
            let width = scroll.contentSize.width
            // Not yet in a window, or between two layouts: not a narrow page.
            guard !fitting, width > 200 else { return }
            fitting = true
            defer { fitting = false; fitted = true }
            let chosen = choices
            let hidden = NodesTable.hidden(width: width, name: parent.nameWidth) { chosen[visibility: $0] }
            var shownAgain = false
            for column in table.tableColumns {
                let id = column.identifier.rawValue
                let hide = hidden.contains(id) || (!NodesTable.fixed.contains(id) && chosen[visibility: id] == .hidden)
                guard column.isHidden != hide else { continue }
                column.isHidden = hide
                if !hide { shownAgain = true }
            }
            func column(_ id: String) -> NSTableColumn? { table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(id)) }
            guard let name = column("name"), let latency = column("latency") else { return }
            let others = table.tableColumns.filter { !$0.isHidden && $0 !== name && $0 !== latency }.reduce(0) { $0 + $1.width }
            let bars = width - others - NodesLatencyCell.wide >= min(parent.nameWidth, 220)
            let wanted = bars ? NodesLatencyCell.wide : NodesLatencyCell.narrow
            let changed = latency.width != wanted
            if changed {
                // The width between the two limits: a limit tightened past the present width changes
                // it without a word to the table, which went on drawing the wide column and pushed
                // it out of the page as the inspector opened.
                latency.minWidth = min(latency.minWidth, wanted); latency.maxWidth = max(latency.maxWidth, wanted)
                latency.width = wanted
                latency.minWidth = wanted; latency.maxWidth = wanted
            }
            let rest = max(name.minWidth, (width - others - wanted).rounded(.down))
            let moved = abs(name.width - rest) > 0.5
            if moved { name.width = rest }
            if changed || moved { table.tile() }
            // Rows built while the column was hidden have no cell in it.
            if shownAgain, !items.isEmpty {
                let rows = table.selectedRowIndexes
                applying = true
                table.reloadData()
                table.selectRowIndexes(rows, byExtendingSelection: false)
                applying = false
            }
        }
        /// A column dragged wider or narrower: the name takes or gives the difference.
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
            let clicked = items.indices.contains(table.clickedRow) ? items[table.clickedRow].id : nil
            let targets = clicked.map { selected.contains($0) ? selected : [$0] } ?? []
            if let content = parent.menu(targets) { ContextCommands.fill(menu, content.entries, content.actions) }
        }

        // MARK: scrolling

        /// Brings a row asked for to the middle of the view, unless it is well in view; false while it
        /// has not arrived.
        private func reveal(_ id: String) -> Bool {
            guard let row = place[id] else { return false }
            let rect = table.rect(ofRow: row), clip = scroll.contentView, view = scroll.documentVisibleRect
            // The header and the source's row cover the top.
            let header = scroll.contentView.contentInsets.top
            if rect.minY >= view.minY + header + DS.cardGroupHeight, rect.maxY <= view.maxY { return true }
            let top = max(-header, min(rect.midY - view.height / 2, table.frame.height - view.height))
            NSAnimationContext.runAnimationGroup { context in
                context.duration = clip.window == nil ? 0 : DS.moveTime
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                clip.animator().setBoundsOrigin(NSPoint(x: 0, y: top))
            }
            scroll.reflectScrolledClipView(clip)
            return true
        }

        /// For tests: every column of every row in view has its cell.
        var rowsAreWhole: Bool {
            let range = table.rows(in: table.visibleRect)
            return (range.location..<(range.location + range.length)).allSatisfy { row in
                guard items.indices.contains(row), case .node = items[row] else { return true }
                return table.tableColumns.indices.allSatisfy { table.tableColumns[$0].isHidden || table.view(atColumn: $0, row: row, makeIfNecessary: false) != nil }
            }
        }
    }
}

/// The table: where the pointer is, the keys and the Edit menu's commands, and its width.
final class NodesTableView: NSTableView {
    override func drawBackground(inClipRect clipRect: NSRect) { super.drawBackground(inClipRect: clipRect); drawStripes(below: clipRect) }
    weak var owner: NodesTable.Coordinator?
    /// A press is under way (`CardTableView.tracking`).
    private(set) var tracking = false
    override func mouseDown(with event: NSEvent) {
        tracking = true
        LostRelease.watch(event) { super.mouseDown(with: event) }
        tracking = false
    }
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
        clip.postsBoundsChangedNotifications = true
        // The width is taken after the layout that changed it (`RequestTableView` says why); rows
        // that pass under a pointer at rest are told as they do.
        clipObservers = [
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    // The first width at once, or the page would show every column for a moment.
                    if self?.owner?.fitted == false { self?.owner?.fitColumns() }
                    else { DispatchQueue.main.async { self?.owner?.fitColumns() } }
                }
            },
            NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window, window.isKeyWindow else { return }
                    self.point(window.mouseLocationOutsideOfEventStream)
                }
            },
        ]
    }
    isolated deinit { clipObservers.forEach(NotificationCenter.default.removeObserver) }
}

/// The system's column title, level with the cells under it; all else is the system's.
final class CardHeaderCell: NSTableHeaderCell {
    var lead: CGFloat = 0, trail: CGFloat = 0
    /// The system starts a title this far into the rectangle it is given.
    static let own: CGFloat = 2
    /// Every table's titles: small and quiet over the rows, in the main window and the panel.
    @MainActor static func titled(_ title: String, trailing: Bool = false) -> CardHeaderCell {
        let header = CardHeaderCell(textCell: L(title))
        let style = NSMutableParagraphStyle()
        style.alignment = trailing ? .right : .left; style.lineBreakMode = .byTruncatingTail
        header.attributedStringValue = NSAttributedString(string: L(title), attributes: [.font: RowInk.title, .foregroundColor: RowInk.quiet, .paragraphStyle: style])
        return header
    }
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var rect = super.drawingRect(forBounds: rect)
        rect.origin.x += lead
        rect.size.width -= lead + trail
        return rect
    }
}
