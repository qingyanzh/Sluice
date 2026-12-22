import AppKit
import SluiceMenuKit
import SwiftUI

/// The 最近 and 活动 views' table: the system's `NSTableView`, as Console and Activity Monitor
/// show a live list, and as the log view already does (`NativeLogTable`).
///
/// Why not SwiftUI's `Table`: on every update it compares the whole row list with the last and
/// measures each changed row, so 2,000 requests arriving or a re-sort held every window
/// (`TableBatch` then rebuilt the table instead), and a view coming back after a few seconds behind
/// another paid that at once (350 ms with a live feed). Here rows have one fixed height, the
/// table asks only for the rows in view, and an update reloads what is on screen: its cost does
/// not grow with the number of requests.
struct NativeRequestTable: NSViewRepresentable {
    let rows: [DashboardRequest]
    /// The app titles for the client column (`ApplicationRequestFilter.titles`).
    let titles: [String: String]
    /// The guard page's names for guarded services, for the rule column (`RuleReading`).
    let guardTitles: [String: String]
    /// Which columns give way first as the table narrows (the 活动 view keeps its rates).
    let fit: TableColumnFit
    @Binding var selection: DashboardRequest.ID?
    @Binding var sortOrder: [KeyPathComparator<DashboardRequest>]
    /// A row another page asked to show; cleared once scrolled to.
    @Binding var scrollTarget: DashboardRequest.ID?
    /// People's column choices from the header menu, kept as the SwiftUI table kept them
    /// (`TableColumnCustomization`, same stored key), so nothing chosen before is lost.
    @Binding var savedColumns: Data
    /// The widths and order of the columns, kept by the table itself.
    let autosaveName: String
    /// The row's menu: the same entries as the inspector's and the main menu's 请求.
    let entries: (DashboardRequest) -> [RequestMenuEntry]
    let perform: (RequestIntent) -> Void

    /// The columns in order, with their titles; time, client and URL never hide.
    static let titlesByID: [(id: String, title: String)] = [
        ("time", "时间"), ("client", "客户端"), ("method", "方法"), ("status", "状态"), ("url", "URL"), ("type", "类型"), ("size", "大小"), ("wait", "响应耗时"), ("rule", "规则"), ("policy", "策略"), ("protocol", "协议"),
        ("up", "上传"), ("upRate", "上传速率"), ("down", "下载"), ("downRate", "下载速率"), ("duration", "时长"),
    ]
    static let fixed: Set<String> = ["time", "client", "url"]
    static let figures: Set<String> = ["size", "wait", "up", "upRate", "down", "downRate", "duration"]
    static let minimum: [String: CGFloat] = ["time": 76, "client": 80, "method": 52, "status": 44, "url": 120, "type": 48, "size": 56, "wait": 60, "rule": 96, "policy": 72, "protocol": 48,
                                             "up": 48, "upRate": 60, "down": 48, "downRate": 60, "duration": 52]
    static let bodyFont = DS.appKitFont(.body)
    static let figureFont = DS.appKitFont(.body, monospacedDigits: true)
    static let tagFont = NSFont.monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .medium)
    /// What header and cells add to the table's own room between a column's edge and its text:
    /// none, as SwiftUI's table (its text started 9 pt from the column's separator).
    static let inset: CGFloat = 0
    /// The failure dot before the time and the room after it (`RequestStatusDot`: 6 pt and 8).
    static let dot = NSAttributedString(string: "●", attributes: [.font: NSFont.systemFont(ofSize: NativeLogTable.dotSize)])
    /// The time column fits a whole time and the dot before it; it never cuts the time.
    static var timeWidth: CGFloat {
        ceil(NSAttributedString(string: "00:00:00", attributes: [.font: figureFont]).size().width + dot.size().width) + 8 + inset * 2 + 2
    }
    /// Truncated with an ellipsis, in the column's alignment: set on the text itself, which
    /// otherwise overrides the field's own truncation and was clipped mid-letter.
    static func paragraph(_ alignment: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        return style
    }

    /// The comparator a column sorts by; the same keys the SwiftUI table sorted by.
    static func comparator(_ id: String, ascending: Bool) -> KeyPathComparator<DashboardRequest>? {
        let order: SortOrder = ascending ? .forward : .reverse
        switch id {
        case "time": return KeyPathComparator(\.number, order: order)
        case "client": return KeyPathComparator(\.applicationSort, order: order)
        case "url": return KeyPathComparator(\.target, order: order)
        case "method": return KeyPathComparator(\.methodSort, order: order)
        case "status": return KeyPathComparator(\.statusSort, order: order)
        case "type": return KeyPathComparator(\.typeSort, order: order)
        case "size": return KeyPathComparator(\.sizeSort, order: order)
        case "wait": return KeyPathComparator(\.waitSort, order: order)
        case "rule": return KeyPathComparator(\.rule, order: order)
        case "policy": return KeyPathComparator(\.outbound, order: order)
        case "protocol": return KeyPathComparator(\.network, order: order)
        case "up": return KeyPathComparator(\.up, order: order)
        case "upRate": return KeyPathComparator(\.rateUpSort, order: order)
        case "down": return KeyPathComparator(\.down, order: order)
        case "downRate": return KeyPathComparator(\.rateDownSort, order: order)
        case "duration": return KeyPathComparator(\.durationSort, order: order)
        default: return nil
        }
    }
    /// The column a comparator sorts by, for the header's indicator.
    static func column(of comparator: KeyPathComparator<DashboardRequest>) -> String? {
        titlesByID.map(\.id).first { id in Self.comparator(id, ascending: true)?.keyPath == comparator.keyPath }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        let table = RequestTableView()
        // The system's table as the log view draws it: header, inset rows, alternating rows and
        // the selection, which turns grey when the window is not key.
        table.headerView = NSTableHeaderView()
        table.rowHeight = DS.panelRowHeight
        // The rows as every table's in the app (`CardRowView`): stripes to the last row, a wash of
        // the theme blue for the selection, so a status keeps its colour on it.
        table.style = .inset
        table.backgroundColor = .clear
        scroll.drawsBackground = false
        table.intercellSpacing = NSSize(width: TableColumnFit.spacing, height: 0)
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        // Only the URL column takes up the room left (`resizingMask` below).
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.autoresizingMask = [.width]
        for (id, title) in Self.titlesByID {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            let header = RequestHeaderCell(textCell: L(title))
            // The titles in the body face, as the panel's other tables (SwiftUI's) set them; set on
            // the title itself, which this header style otherwise draws in its own smaller face.
            header.attributedStringValue = NSAttributedString(string: L(title), attributes: [
                .font: Self.bodyFont, .foregroundColor: NSColor.headerTextColor,
                .paragraphStyle: Self.paragraph(Self.figures.contains(id) ? .right : .left)])
            column.headerCell = header
            let ideal = fit.columns.first { $0.id == id }?.ideal ?? 60
            // The time column as SwiftUI's table had it, wider only if a whole time would not fit.
            column.width = id == "time" ? max(ideal, Self.timeWidth) : ideal
            column.minWidth = id == "time" ? max(Self.minimum[id] ?? 76, Self.timeWidth) : Self.minimum[id] ?? 48
            column.maxWidth = id == "url" ? .greatestFiniteMagnitude : 1000
            column.resizingMask = id == "url" ? [.userResizingMask, .autoresizingMask] : [.userResizingMask]
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id != "time" && !Self.figures.contains(id))
            table.addTableColumn(column)
        }
        table.autosaveName = autosaveName
        table.autosaveTableColumns = true
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let chooser = NSMenu()
        chooser.delegate = context.coordinator
        for (id, title) in Self.titlesByID where !Self.fixed.contains(id) {
            let item = NSMenuItem(title: L(title), action: #selector(Coordinator.toggleColumn(_:)), keyEquivalent: "")
            item.target = context.coordinator
            item.representedObject = id
            chooser.addItem(item)
        }
        table.headerView?.menu = chooser
        let menu = NSMenu()
        menu.delegate = context.coordinator
        // Items carry their own enabled state (`RequestMenu.shown`).
        menu.autoenablesItems = false
        table.menu = menu
        scroll.documentView = table
        context.coordinator.attach(table: table, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.applyColumns()
        coordinator.update(rows: rows)
        coordinator.applySort()
        coordinator.select(selection)
        if let target = scrollTarget, coordinator.scroll(to: target) {
            DispatchQueue.main.async { scrollTarget = nil }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: NativeRequestTable?
        weak var table: RequestTableView?
        weak var scroll: NSScrollView?
        private(set) var rows: [DashboardRequest] = []
        private var index: [String: Int] = [:]
        /// Rows given while the table was hidden behind another view, shown when it returns.
        private var pending: [DashboardRequest]?
        private var applying = false

        func attach(table: RequestTableView, scroll: NSScrollView) {
            self.table = table
            self.scroll = scroll
            table.copyAction = { [weak self] in self?.copySelected() }
            table.cancelAction = { [weak self] in self?.setSelection(nil) }
            table.unhidden = { [weak self] in self?.showPending() }
            table.widthChanged = { [weak self] in self?.applyColumns() }
        }

        // MARK: Rows

        func update(rows next: [DashboardRequest]) {
            guard let table else { return }
            // Behind another view: keep the rows, draw them when it shows (`showPending`).
            if table.isHiddenOrHasHiddenAncestor { pending = next; return }
            pending = nil
            apply(next)
        }
        private func showPending() {
            guard let next = pending else { return }
            pending = nil
            apply(next)
        }
        private func apply(_ next: [DashboardRequest]) {
            guard let table, let scroll else { return }
            let sameRows = next.count == rows.count && zip(next, rows).allSatisfy { $0.id == $1.id }
            if sameRows {
                // The same rows, figures moving: only what is on screen is drawn again.
                let changed = zip(next, rows).enumerated().filter { $0.element.0 !== $0.element.1 && $0.element.0 != $0.element.1 }.map(\.offset)
                rows = next
                let visible = table.rows(in: scroll.documentVisibleRect)
                let shown = IndexSet(changed.filter { visible.contains($0) })
                if !shown.isEmpty { table.reloadData(forRowIndexes: shown, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns)) }
                return
            }
            // New or fewer rows: the table reloads (only the rows in view are built), the row at
            // the top of the view stays where it was unless the view is at the very top, where
            // new requests come in as in Activity Monitor; the selection follows its request.
            let visible = table.rows(in: scroll.documentVisibleRect)
            let atTop = visible.location == 0 || visible.location == NSNotFound
            let anchor = !atTop && rows.indices.contains(visible.location) ? rows[visible.location].id : nil
            let anchorOffset = anchor != nil ? scroll.documentVisibleRect.minY - table.rect(ofRow: visible.location).minY : 0
            let selected = table.selectedRow >= 0 && rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
            rows = next
            index = Dictionary(next.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            applying = true
            table.reloadData()
            if let selected, let row = index[selected] { table.selectRowIndexes([row], byExtendingSelection: false) } else { table.deselectAll(nil) }
            applying = false
            if let anchor, let row = index[anchor] {
                scroll.contentView.scroll(to: NSPoint(x: scroll.documentVisibleRect.minX, y: table.rect(ofRow: row).minY + anchorOffset))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = CardRowView()
            view.striped = row % 2 == 1
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let parent, rows.indices.contains(row), let id = tableColumn?.identifier else { return nil }
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? RequestCell) ?? RequestCell(identifier: id, icon: id.rawValue == "client")
            let request = rows[row]
            let ink = NSColor(DS.ink), quiet = NSColor(DS.ink2), faint = NSColor(DS.inkFaint)
            func plain(_ text: String, _ color: NSColor, figure: Bool = false) -> NSAttributedString {
                NSAttributedString(string: text, attributes: [.font: figure ? NativeRequestTable.figureFont : NativeRequestTable.bodyFont,
                                                              .foregroundColor: color, .paragraphStyle: paragraph])
            }
            let alignment: NSTextAlignment = NativeRequestTable.figures.contains(id.rawValue) ? .right : .left
            let paragraph = NativeRequestTable.paragraph(alignment)
            cell.alignment = alignment
            switch id.rawValue {
            case "time":
                // A failed connection's dot leads the time (`RequestStatusDot`); room is kept for
                // it on every row so the times line up.
                let failed = DashboardRequestsView.isFailure(request)
                let text = NSMutableAttributedString(string: "●", attributes: [.font: NSFont.systemFont(ofSize: NativeLogTable.dotSize),
                                                                              .foregroundColor: failed ? NSColor(Verdict.problem.fill) : NSColor.clear,
                                                                              .baselineOffset: 1.5, .kern: 8, .paragraphStyle: paragraph])
                text.append(plain(request.time, quiet, figure: true))
                cell.set(text: text, help: failed ? L("连接失败") + " · " + L("请求 #\(request.number)") : L("请求 #\(request.number)"))
            case "client":
                cell.set(text: plain(parent.titles[request.application] ?? request.owner.name, ink),
                         help: AppNames.path(request.clientIdentity) ?? AppNames.explanation(request.clientIdentity) ?? request.clientIdentity ?? "",
                         icon: AppNames.icon(request.clientIdentity))
            case "url":
                let parts = URLText.split(request.displayURL)
                let text = NSMutableAttributedString(attributedString: plain(parts.0, quiet))
                text.append(plain(parts.1, ink))
                text.append(plain(parts.2, quiet))
                cell.set(text: text, help: request.displayURL)
            case "rule":
                let reading = RuleReading(rule: request.rule, position: nil, guardTitles: parent.guardTitles)
                let text = NSMutableAttributedString()
                // The type tag only where the column is wide enough for every row (`RuleCell`).
                if let tag = reading.tag, (tableColumn?.width ?? 0) >= RuleCell.tagColumnWidth {
                    text.append(NSAttributedString(string: tag.uppercased() + "  ", attributes: [.font: NativeRequestTable.tagFont, .foregroundColor: quiet, .kern: 0.3, .paragraphStyle: paragraph]))
                }
                text.append(plain(reading.title, ink))
                cell.set(text: text, help: reading.raw)
            case "policy":
                cell.set(text: plain(Outbound.title(request.outbound), ink), help: request.policy)
            case "protocol":
                cell.set(text: plain(request.protocolTag, quiet), help: "")
            case "method":
                cell.set(text: plain(request.exchange?.method ?? DisplayFormat.none, request.exchange == nil ? faint : ink), help: "")
            case "status":
                // Only a failure takes a colour: success is the normal case.
                let (words, colour): (String, NSColor) = switch request.exchange {
                case nil: (DisplayFormat.none, faint)
                case let http? where http.failed && http.status == nil: (L("失败"), NSColor(Verdict.problem.color))
                case let http?: (http.status.map(String.init) ?? "…", (http.status ?? 0) >= 500 ? NSColor(Verdict.problem.color) : (http.status ?? 0) >= 400 ? NSColor(Verdict.attention.color) : ink)
                }
                cell.set(text: plain(words, colour), help: "")
            case "type":
                cell.set(text: plain(request.exchange?.kind?.title ?? DisplayFormat.none, request.exchange?.kind == nil ? faint : quiet), help: request.exchange?.type ?? "")
            case "size":
                cell.set(text: plain(request.exchange.map { DisplayFormat.bytes(unsigned: $0.responseBytes, precision: .list) } ?? DisplayFormat.none, request.exchange == nil ? faint : quiet, figure: true),
                         help: request.exchange.map { String(format: L("请求 %@，响应 %@"), DisplayFormat.bytes(unsigned: $0.requestBytes, precision: .detail), DisplayFormat.bytes(unsigned: $0.responseBytes, precision: .detail)) } ?? "")
            case "wait":
                cell.set(text: plain(request.exchange?.durationMs.map { DisplayFormat.elapsed(milliseconds: Int64($0)) } ?? DisplayFormat.none, request.exchange?.durationMs == nil ? faint : quiet, figure: true), help: "")
            case "up":
                cell.set(text: plain(DashboardRequest.bytesText(request.up, of: request), quiet, figure: true), help: "")
            case "upRate":
                cell.set(text: plain(DashboardRequest.rateText(request.rateUp, open: request.open), quiet, figure: true), help: "")
            case "down":
                cell.set(text: plain(DashboardRequest.bytesText(request.down, of: request), quiet, figure: true), help: "")
            case "downRate":
                cell.set(text: plain(DashboardRequest.rateText(request.rateDown, open: request.open), quiet, figure: true), help: "")
            default:
                cell.set(text: plain(DashboardRequest.durationText(request.duration()), quiet, figure: true), help: "")
            }
            return cell
        }

        // MARK: Selection

        func select(_ id: DashboardRequest.ID?) {
            guard let table, !applying else { return }
            let current = table.selectedRow >= 0 && rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
            guard current != id else { return }
            applying = true
            if let id, let row = index[id] { table.selectRowIndexes([row], byExtendingSelection: false) } else { table.deselectAll(nil) }
            applying = false
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying, let table else { return }
            let id = table.selectedRow >= 0 && rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
            setSelection(id)
        }
        private func setSelection(_ id: DashboardRequest.ID?) {
            if id == nil { table?.deselectAll(nil) }
            // After the table's own update: the selection is SwiftUI state.
            DispatchQueue.main.async { [weak self] in
                guard let parent = self?.parent, parent.selection != id else { return }
                parent.selection = id
            }
        }
        /// Scrolls a row asked for into the middle of the view; false while it has not arrived.
        func scroll(to id: DashboardRequest.ID) -> Bool {
            guard let table, let scroll, let row = index[id] else { return false }
            let rect = table.rect(ofRow: row)
            let y = max(0, rect.midY - scroll.documentVisibleRect.height / 2)
            scroll.contentView.scroll(to: NSPoint(x: scroll.documentVisibleRect.minX, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            return true
        }

        // MARK: Sorting

        func applySort() {
            guard let table, let parent, let first = parent.sortOrder.first, let id = NativeRequestTable.column(of: first) else { return }
            let descriptor = NSSortDescriptor(key: id, ascending: first.order == .forward)
            guard table.sortDescriptors.first.map({ $0.key == descriptor.key && $0.ascending == descriptor.ascending }) != true else { return }
            applying = true
            table.sortDescriptors = [descriptor]
            applying = false
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applying, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let comparator = NativeRequestTable.comparator(key, ascending: descriptor.ascending) else { return }
            DispatchQueue.main.async { [weak self] in self?.parent?.sortOrder = [comparator] }
        }

        // MARK: Columns

        private var customization: TableColumnCustomization<DashboardRequest> {
            FittedColumns<DashboardRequest>.decode(parent?.savedColumns ?? Data())
        }
        /// Shows the columns people chose that fit the table's width (`TableColumnFit`): people's
        /// choice wins, and only columns left automatic give way, least important first.
        /// Set while `applyColumns` runs: resizing and tiling the table can post the clip view's
        /// frame change again, and a nested pass would change the columns under the first one.
        private var applyingColumns = false
        func applyColumns() {
            guard !applyingColumns, let table, let scroll, let parent else { return }
            applyingColumns = true
            defer { applyingColumns = false }
            let stored = customization
            let width = scroll.contentView.bounds.width - scroll.contentInsets.left - scroll.contentInsets.right
            guard width > 0 else { return }
            let fitted = parent.fit.hidden(width: width) { stored[visibility: $0] }
            var changed = false
            for column in table.tableColumns {
                let id = column.identifier.rawValue
                // Time, client and URL are never hidden by people; the fit may still let one give
                // way (the 活动 view's start time at the narrowest, for its download rate).
                let hide = fitted.contains(id) || (!NativeRequestTable.fixed.contains(id) && stored[visibility: id] == .hidden)
                if column.isHidden != hide { column.isHidden = hide; changed = true }
            }
            // The URL column takes up what is left, the client column a quarter of the room beyond
            // their ideal widths (at most 60 pt more, so app names are less often cut, as in
            // SwiftUI's table); never wider than the view (no sideways scroll).
            let spacing = table.intercellSpacing.width * CGFloat(max(0, table.tableColumns.filter { !$0.isHidden }.count))
            let inset: CGFloat = table.style == .inset ? 20 : 0
            if let url = table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("url")),
               let client = table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("client")) {
                let ideal = { (id: String) in parent.fit.columns.first { $0.id == id }?.ideal ?? 0 }
                let others = table.tableColumns.filter { !$0.isHidden && !["url", "client"].contains($0.identifier.rawValue) }
                let room = (width - others.reduce(0) { $0 + $1.width } - spacing - inset).rounded(.down)
                let extra = max(0, room - ideal("url") - ideal("client"))
                let clientWidth = max(client.minWidth, ideal("client") + min(60, (extra / 4).rounded(.down)))
                let urlWidth = max(url.minWidth, room - clientWidth)
                if abs(client.width - clientWidth) > 0.5 { client.width = clientWidth; changed = true }
                if abs(url.width - urlWidth) > 0.5 { url.width = urlWidth; changed = true }
            }
            if changed { table.tile() }
            if abs(table.frame.width - width) > 0.5 { table.sizeLastColumnToFit() }
        }
        @objc func toggleColumn(_ sender: NSMenuItem) {
            guard let id = sender.representedObject as? String, let column = table?.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(id)) else { return }
            var stored = customization
            // Hidden now (by people or by the fit): asked for by name, it stays at any width.
            stored[visibility: id] = column.isHidden ? .visible : .hidden
            parent?.savedColumns = FittedColumns.encode(stored)
            DispatchQueue.main.async { [weak self] in self?.applyColumns() }
        }

        // MARK: Menus

        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let table else { return }
            if menu === table.headerView?.menu {
                for item in menu.items {
                    guard let id = item.representedObject as? String, let column = table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(id)) else { continue }
                    item.state = column.isHidden ? .off : .on
                }
                return
            }
            menu.removeAllItems()
            let row = table.clickedRow
            guard let parent, rows.indices.contains(row) else { return }
            if table.selectedRow != row { table.selectRowIndexes([row], byExtendingSelection: false) }
            add(RequestMenu.shown(parent.entries(rows[row]), hidesDisabled: true), to: menu)
        }
        private func add(_ entries: [RequestMenuEntry], to menu: NSMenu) {
            for entry in entries {
                switch entry {
                case .action(let title, let enabled, let intent):
                    let item = ClosureMenuItem(title: L(title)) { [weak self] in self?.parent?.perform(intent) }
                    item.isEnabled = enabled
                    menu.addItem(item)
                case .submenu(let title, let children):
                    let item = NSMenuItem(title: L(title), action: nil, keyEquivalent: "")
                    let sub = NSMenu(title: L(title))
                    add(RequestMenu.shown(children, hidesDisabled: true), to: sub)
                    item.submenu = sub
                    menu.addItem(item)
                case .separator:
                    menu.addItem(.separator())
                }
            }
        }

        /// 编辑 → 拷贝 (⌘C): the selected request's target, as the row menu's 拷贝 › 目标.
        private func copySelected() {
            guard let table, rows.indices.contains(table.selectedRow) else { return }
            copyText(RequestFacts(dashboard: rows[table.selectedRow]).target)
        }
    }
}

/// The request table: ⌘C, Esc, and telling its owner when it shows again or changes width.
final class RequestTableView: NSTableView {
    var copyAction: (() -> Void)?
    var cancelAction: (() -> Void)?
    var unhidden: (() -> Void)?
    var widthChanged: (() -> Void)?
    private var clipObserver: NSObjectProtocol?
    @objc func copy(_ sender: Any?) { copyAction?() }
    override func cancelOperation(_ sender: Any?) {
        if selectedRow >= 0 { cancelAction?() } else { super.cancelOperation(sender) }
    }
    override func viewDidUnhide() {
        super.viewDidUnhide()
        unhidden?()
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
        clipObserver = nil
        guard let clip = superview as? NSClipView else { return }
        clip.postsFrameChangedNotifications = true
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleWidthChange() }
        }
    }
    /// The clip view's frame changes while AppKit lays the scroll view out (its content insets
    /// among it). Changing column widths and tiling the table from inside that pass is the
    /// suspected cause of the 3.0.1 crash (an exception from AppKit while it updated the column
    /// constraints), so the change is handled once, on the next turn of the main run loop.
    private var widthChangeScheduled = false
    private func scheduleWidthChange() {
        guard !widthChangeScheduled else { return }
        widthChangeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.widthChangeScheduled = false
            self.widthChanged?()
        }
    }
    isolated deinit { if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) } }
}

/// A request cell: one line of attributed text, an app icon before it in the client column; on
/// the key window's (blue) selection the text turns white, as the system's table cells do.
final class RequestCell: NSTableCellView {
    private let field = NSTextField(labelWithString: "")
    private let icon: NSImageView?
    private let helpAnchor = ActionHelpAnchorView()
    private var text = NSAttributedString()
    var alignment: NSTextAlignment = .left { didSet { field.alignment = alignment } }

    init(identifier: NSUserInterfaceItemIdentifier, icon withIcon: Bool) {
        icon = withIcon ? NSImageView() : nil
        super.init(frame: .zero)
        self.identifier = identifier
        // Not selectable: rows copy through ⌘C and the menu; the help shows what is cut.
        field.isSelectable = false
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.truncatesLastVisibleLine = true
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(field)
        textField = field
        var leading = field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: NativeRequestTable.inset)
        if let icon {
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            addSubview(icon)
            imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: NativeRequestTable.inset),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 17), icon.heightAnchor.constraint(equalToConstant: 17),
            ])
            leading = field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8)
        }
        NSLayoutConstraint.activate([
            leading,
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -NativeRequestTable.inset),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        helpAnchor.autoresizingMask = [.width, .height]
        addSubview(helpAnchor)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(text value: NSAttributedString, help: String, icon image: NSImage? = nil) {
        text = value
        icon?.image = image
        helpAnchor.frame = bounds
        helpAnchor.update(title: "", detail: help)
        apply()
    }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { apply() } } }
    private func apply() {
        guard backgroundStyle == .emphasized else { field.attributedStringValue = text; return }
        let selected = NSMutableAttributedString(attributedString: text)
        selected.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: selected.length)) { value, range, _ in
            // The failure dot keeps its colour on the selection; the space kept for it stays clear.
            if let color = value as? NSColor, color == NSColor.clear || color == NSColor(Verdict.problem.fill) { return }
            selected.addAttribute(.foregroundColor, value: NSColor.alternateSelectedControlTextColor, range: range)
        }
        field.attributedStringValue = selected
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func run() { handler() }
}

/// The system's column title at the request table's inset (`NativeRequestTable.inset`); the
/// background, separators, font and sort indicator are the system's.
final class RequestHeaderCell: NSTableHeaderCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var rect = super.drawingRect(forBounds: rect)
        rect.origin.x += NativeRequestTable.inset
        rect.size.width -= NativeRequestTable.inset * 2
        return rect
    }
}
