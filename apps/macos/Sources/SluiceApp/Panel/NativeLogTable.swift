import AppKit
import SwiftUI

/// Fixed-height native rows avoid measuring every multiline SwiftUI row when
/// entering the page or following the end of a busy log. Full messages remain
/// selectable, available in tooltips, and copied through the table's menu/⌘C.
struct NativeLogTable: NSViewRepresentable {
    let lines: [LogLine]
    let follow: Bool
    /// Long messages wrap onto more lines (default) instead of scrolling sideways.
    var wrap = true
    /// Where the columns' widths and shown columns are kept; nil keeps none (a test gives its
    /// own, snapshots none: `savedColumns`).
    var autosaveName: String? = NativeLogTable.savedColumns
    /// The line chosen (the last of a selection), for the panel's inspector; nil with none.
    var onSelect: ((LogLine?) -> Void)? = nil
    /// The app's name for them. v3: the time column is sized to its text now; widths saved
    /// before cut it off. Snapshots set it to nil, so no width saved by an earlier test is drawn.
    nonisolated(unsafe) static var savedColumns: String? = "SluiceLogs.Columns.v3"
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let table = LogTableView()
        // The rows as every table's in the app (`CardRowView`), drawn from strings: two thousand
        // lines are read again several times a second.
        table.headerView = NSTableHeaderView()
        table.rowHeight = DS.panelRowHeight
        table.style = .plain
        table.backgroundColor = .clear
        scroll.drawsBackground = false
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        // The time column fits a whole time with its milliseconds ("21:11:40.481"); it never cuts it.
        let time = ceil(NSAttributedString(string: "00:00:00.000", attributes: [.font: Self.timeFont]).size().width) + CardCell.edge + CardCell.inset
        // The level column fits its widest word and its title in this language (`TableColumnFit`).
        let level = TableColumnFit.width(fitting: LogLevel.allCases.map { Self.levelText($0, tint: nil, dot: true) }
                                         + [NSAttributedString(string: L(Self.titles["level"] ?? ""), attributes: [.font: RowInk.note])],
                                         extra: CardCell.edge + CardCell.inset)
        for (name, width) in [("time", time), ("level", level), ("message", 300)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
            column.headerCell = CardHeaderCell.titled(Self.titles[name] ?? name)
            column.width = width
            column.minWidth = name == "message" ? 120 : name == "time" ? time : name == "level" ? level : 54
            column.maxWidth = name == "message" ? .greatestFiniteMagnitude : 4000
            column.resizingMask = [.userResizingMask, .autoresizingMask]
            table.addTableColumn(column)
        }
        // After the columns exist: the saved widths and hidden columns are applied to the columns
        // the table has when the name is set, so set before, a hidden column came back.
        if let autosaveName {
            table.autosaveName = autosaveName
            table.autosaveTableColumns = true
            // A width saved when the columns needed less would cut a time.
            for column in table.tableColumns where column.width < column.minWidth { column.width = column.minWidth }
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        // People choose the columns from the header's menu, as in every other table; the message stays, as each table's main column does. The choice is kept with
        // the widths (`autosaveTableColumns`).
        let chooser = NSMenu()
        chooser.delegate = context.coordinator
        for name in Self.optional {
            let item = NSMenuItem(title: L(Self.titles[name] ?? name), action: #selector(Coordinator.toggleColumn(_:)), keyEquivalent: "")
            item.target = context.coordinator
            item.representedObject = name
            chooser.addItem(item)
        }
        table.headerView?.menu = chooser
        table.copyAction = { [weak coordinator = context.coordinator] in coordinator?.copy(clicked: false) }
        table.cancelAction = { [weak table] in table?.deselectAll(nil) }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = context.coordinator
        table.menu = menu
        scroll.documentView = table
        context.coordinator.table = table
        context.coordinator.scroll = scroll
        context.coordinator.alignHeaders()
        return scroll
    }
    /// A level as its column draws it: the coloured dot for a warning or an error, then its word.
    static func levelText(_ level: LogLevel, tint: NSColor?, dot: Bool) -> NSAttributedString {
        let text = NSMutableAttributedString()
        if dot {
            text.append(NSAttributedString(string: "●  ", attributes: [.font: NSFont.systemFont(ofSize: Self.dotSize), // a glyph, sized from the text beside it
                .foregroundColor: tint ?? NSColor(DS.ink2), .baselineOffset: 2]))
        }
        text.append(NSAttributedString(string: level.label, attributes: [
            .font: DS.appKitFont(.body),
            .foregroundColor: tint ?? NSColor(DS.ink2)]))
        return text
    }

    /// A message as the table shows it: one paragraph, and a step of an error's chain once where each
    /// layer repeated it (“connect to 127.0.0.1:8099: connect to 127.0.0.1:8099: refused”). The
    /// inspector, the copy and the export keep the core's own words.
    static func condensed(_ message: String) -> String {
        message.replacingOccurrences(of: "\n", with: "  ").components(separatedBy: ": ")
            .reduce(into: [String]()) { steps, step in if steps.last != step || step.isEmpty { steps.append(step) } }
            .joined(separator: ": ")
    }
    static let twoLines = 2 * ceil(NSLayoutManager().defaultLineHeight(for: DS.appKitFont(.body)))

    /// The columns' titles, by identifier.
    static let titles = ["time": "时间", "level": "级别", "message": "内容"]
    /// The columns people may hide.
    static let optional = ["time", "level"]
    static let timeFont = DS.appKitFont(.body, monospacedDigits: true)
    /// The level's dot: about half the text's height (7 pt beside 13 pt body).
    static var dotSize: CGFloat { (DS.appKitFont(.body).pointSize * 0.54).rounded() }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.setWrap(wrap)
        context.coordinator.onSelect = onSelect
        context.coordinator.update(lines: lines, follow: follow)
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        weak var table: NSTableView?
        weak var scroll: NSScrollView?
        private(set) var lines: [LogLine] = []
        var onSelect: ((LogLine?) -> Void)?
        private var following = false
        private var messageWidths: [Int: (line: LogLine, width: CGFloat)] = [:]
        private(set) var wrap = false
        /// Wrapped row heights by line id, for the message column width they were measured at.
        private var heights: [Int: CGFloat] = [:]
        private var measuredWidth: CGFloat = 0

        func setWrap(_ value: Bool) {
            guard value != wrap, let table, let column = table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("message")) else { wrap = value; return }
            wrap = value
            (table as? LogTableView)?.fillsLastColumn = value
            heights = [:]
            scroll?.hasHorizontalScroller = !value
            if value {
                column.minWidth = 120
                table.sizeLastColumnToFit()
            } else {
                column.minWidth = max(120, (messageWidths.values.map(\.width).max() ?? 0) + lead(column) + CardCell.edge)
                column.width = max(column.width, column.minWidth)
            }
            table.tile()
            table.reloadData()
        }

        /// From a column's edge to its words: the first one shown keeps clear of the row's own inset.
        private func lead(_ column: NSTableColumn) -> CGFloat {
            table?.tableColumns.first { !$0.isHidden } === column ? CardCell.edge : CardCell.inset
        }
        func alignHeaders() {
            for column in table?.tableColumns ?? [] { (column.headerCell as? CardHeaderCell)?.lead = lead(column) - CardHeaderCell.own }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = CardRowView()
            view.striped = row % 2 == 1
            return view
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard wrap, lines.indices.contains(row),
                  let column = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("message")) else { return DS.panelRowHeight }
            let width = max(40, column.width - lead(column) - CardCell.edge)
            if width != measuredWidth { heights = [:]; measuredWidth = width }
            let line = lines[row]
            if let cached = heights[line.id] { return cached }
            let rect = messageText(line).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin, .usesFontLeading])
            // Two lines at most: one long failure pushed the rest of the log out of a narrow panel.
            // The inspector has the whole line.
            let height = max(DS.panelRowHeight, min(ceil(rect.height), NativeLogTable.twoLines) + 10)
            heights[line.id] = height
            return height
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard wrap, let table, (notification.userInfo?["NSTableColumn"] as? NSTableColumn)?.identifier.rawValue == "message" else { return }
            heights = [:]
            // At once: the table otherwise grows each row over a quarter of a second, its second
            // line missing meanwhile, for every width a drag passes through.
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<lines.count))
            NSAnimationContext.endGrouping()
        }

        /// The words of a line, broken where its row was measured to break (`heightOfRow`): the
        /// break is the text's own, or the field drew it with another.
        private func messageText(_ line: LogLine) -> NSAttributedString {
            let level = LogLevel(line.level)
            // Prose in the system's proportional face, as Finder and Claude set text; machine
            // values keep their place inside it.
            let text = RoutingLog(line.message).map { NSMutableAttributedString(attributedString: $0.attributed(plain: true)) }
                ?? NSMutableAttributedString(string: NativeLogTable.condensed(readableNodeReferences(in: line.message)), attributes: [
                    .font: DS.appKitFont(.body), .foregroundColor: NSColor(level == .debug ? DS.ink2 : DS.ink)])
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = wrap ? .byWordWrapping : .byTruncatingTail
            text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
            return text
        }
        func numberOfRows(in tableView: NSTableView) -> Int { lines.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard lines.indices.contains(row), let column = tableColumn else { return nil }
            let cell = (tableView.makeView(withIdentifier: column.identifier, owner: nil) as? LogCell) ?? LogCell(identifier: column.identifier)
            let line = lines[row]
            let last = column.identifier.rawValue == "message"
            cell.place(lead: lead(column), trail: last ? CardCell.edge : 0, wraps: last && wrap)
            switch column.identifier.rawValue {
            case "time":
                cell.show(NSAttributedString(string: line.time, attributes: [
                    .font: NativeLogTable.timeFont, .foregroundColor: NSColor(DS.ink2)]))
            case "level":
                // Every line names its level in quiet grey; only a warning or an error carries a
                // colour, as a dot and its word: colour means a state.
                let severity = LogSeverity(level: line.level)
                cell.show(NativeLogTable.levelText(LogLevel(line.level), tint: severity.tint, dot: severity.tint != nil))
            default:
                cell.show(messageText(line))
            }
            cell.setHelp(readableNodeReferences(in: line.message))
            return cell
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table else { return }
            let row = table.selectedRowIndexes.last
            let line = row.flatMap { lines.indices.contains($0) ? lines[$0] : nil }
            // After the table's own update: the inspector's state is SwiftUI's.
            DispatchQueue.main.async { [onSelect] in onSelect?(line) }
        }

        func update(lines next: [LogLine], follow: Bool) {
            guard let table, let scroll else { return }
            let changed = lines != next
            guard changed || following != follow else { return }
            let visible = table.rows(in: scroll.documentVisibleRect)
            let anchor = visible.location != NSNotFound && lines.indices.contains(visible.location) ? lines[visible.location].id : nil
            let origin = scroll.documentVisibleRect.origin
            let anchorOffset = anchor != nil ? origin.y - table.rect(ofRow: visible.location).minY : 0
            let selected = Set(table.selectedRowIndexes.compactMap { lines.indices.contains($0) ? lines[$0].id : nil })
            lines = next
            if changed {
                // Measure only new/changed messages, without creating offscreen cells.
                // The minimum keeps the last column from squeezing long lines back
                // into the viewport when AppKit resizes the table.
                // Not `uniqueKeysWithValues`: a repeated line id must not trap the app.
                messageWidths = Dictionary(next.map { line in
                    let width: CGFloat
                    if let cached = messageWidths[line.id], cached.line == line { width = cached.width }
                    else { width = ceil(messageText(line).size().width) }
                    return (line.id, (line: line, width: width))
                }, uniquingKeysWith: { _, latest in latest })
                if !wrap, let column = table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("message")) {
                    column.minWidth = max(120, (messageWidths.values.map(\.width).max() ?? 0) + lead(column) + CardCell.edge)
                    column.width = max(column.width, column.minWidth)
                    table.tile()
                }
                table.reloadData()
                let indexes = IndexSet(lines.indices.filter { selected.contains(lines[$0].id) })
                table.selectRowIndexes(indexes, byExtendingSelection: false)
            }
            following = follow
            if follow, !lines.isEmpty {
                table.scrollRowToVisible(lines.count - 1)
                scroll.contentView.scroll(to: NSPoint(x: origin.x, y: scroll.documentVisibleRect.minY))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            else if let anchor, let row = lines.firstIndex(where: { $0.id == anchor }) {
                scroll.contentView.scroll(to: NSPoint(x: origin.x, y: table.rect(ofRow: row).minY + anchorOffset))
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        func selectedText(clicked: Bool) -> String {
            guard let table else { return "" }
            let clickedRow = table.clickedRow
            let indexes = clicked && clickedRow >= 0 && !table.selectedRowIndexes.contains(clickedRow) ? IndexSet(integer: clickedRow) : table.selectedRowIndexes
            return indexes.compactMap { index in
                guard lines.indices.contains(index) else { return nil }
                let line = lines[index]
                return "\(line.time) \(line.level) \(line.message)"
            }.joined(separator: "\n")
        }
        /// Shows or hides the column a header menu item names.
        @objc func toggleColumn(_ sender: NSMenuItem) {
            guard let name = sender.representedObject as? String,
                  let column = table?.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(name)) else { return }
            column.isHidden.toggle()
            alignHeaders()
            table?.sizeLastColumnToFit()
            table?.reloadData()
        }

        /// A row's commands; in the header's menu, ticks the columns that are shown.
        func menuNeedsUpdate(_ menu: NSMenu) {
            guard menu === table?.headerView?.menu else {
                menu.removeAllItems()
                guard let row = table?.clickedRow, lines.indices.contains(row) else { return }
                ContextCommands.fill(menu, [.command(.copyLog)], .one(.copyLog) { [weak self] in self?.copy(clicked: true) })
                return
            }
            for item in menu.items {
                guard let name = item.representedObject as? String,
                      let column = table?.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(name)) else { continue }
                item.state = column.isHidden ? .off : .on
            }
        }
        func copy(clicked: Bool) {
            let text = selectedText(clicked: clicked)
            guard !text.isEmpty else { return }
            copyText(text)
        }
    }
}

private final class LogTableView: HoverTableView {
    var copyAction: (() -> Void)?
    var cancelAction: (() -> Void)?
    override func cancelOperation(_ sender: Any?) {
        if selectedRowIndexes.isEmpty { super.cancelOperation(sender) } else { cancelAction?() }
    }
    @objc func copy(_ sender: Any?) { copyAction?() }
    /// While lines wrap, the table follows what its scroll view shows, its message column filling
    /// it, and measures its rows again whenever that column's width changes. In the panel's split
    /// view the table is laid out at several widths before it settles; rows measured at an early
    /// one kept its line breaks (snapshot).
    var fillsLastColumn = false { didSet { if fillsLastColumn { followClipView() } } }
    private var clipObserver: NSObjectProtocol?
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) }
        clipObserver = nil
        guard let clip = superview as? NSClipView else { return }
        clip.postsFrameChangedNotifications = true
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleFollow() }
        }
        followClipView()
    }
    /// The clip view's frame changes during AppKit's layout of the scroll view; resizing the
    /// table and reloading it from inside that pass is what the 3.0.1 crash points at (see
    /// `RequestTableView.scheduleWidthChange`), so it waits for the next turn of the run loop.
    private var followScheduled = false
    private var following = false
    private func scheduleFollow() {
        guard !followScheduled else { return }
        followScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.followScheduled = false
            self.followClipView()
        }
    }
    private func followClipView() {
        guard !following, fillsLastColumn, let clip = superview as? NSClipView else { return }
        following = true
        defer { following = false }
        let width = clip.bounds.width
        let before = tableColumns.last?.width
        if abs(frame.width - width) > 0.5 { setFrameSize(NSSize(width: width, height: frame.height)) }
        sizeLastColumnToFit()
        // A wider or narrower message column: the rows' heights and the fields' wrapping width
        // were measured at the old one (`heightOfRow`, `preferredMaxLayoutWidth`); measured at
        // 462 pt and shown at 606 pt, lines stayed broken in two (snapshot).
        if tableColumns.last?.width != before { reloadData() }
    }
    isolated deinit { if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) } }
}

/// Low-saturation semantic tones; message text stays neutral for long reading.
enum LogSeverity {
    case normal, warning, error
    init(level: String) {
        switch level.uppercased() { case "WARN", "WARNING": self = .warning; case "ERROR", "FATAL", "CRITICAL", "ALERT", "EMERG", "PANIC": self = .error; default: self = .normal }
    }
    var tint: NSColor? {
        switch self {
        case .normal: nil
        case .warning: NSColor(Verdict.attention.color)
        case .error: NSColor(Verdict.problem.color)
        }
    }
}
/// A log cell: one label, laid out by hand to the width its row was measured at. Left to Auto
/// Layout, it kept the width of its first layout (in the panel's split view, none) and drew lines
/// lower than their row, cut.
final class LogCell: NSTableCellView {
    private let helpAnchor = ActionHelpAnchorView()
    private let field = NSTextField(labelWithString: "")
    private var lead: CGFloat = 0, trail: CGFloat = 0, wraps = false
    override var isFlipped: Bool { true }
    /// What a label keeps on each side of its text.
    private static let bezel: CGFloat = 2

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        // Not selectable: a selectable label takes a field editor on click and redraws
        // on its own. Rows copy through ⌘C and the menu; the tooltip shows the full line.
        field.isSelectable = false
        addSubview(field)
        textField = field
        helpAnchor.autoresizingMask = [.width, .height]
        addSubview(helpAnchor)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setHelp(_ text: String) { helpAnchor.update(title: "", detail: text) }
    func place(lead: CGFloat, trail: CGFloat, wraps: Bool) {
        self.lead = lead; self.trail = trail; self.wraps = wraps
        field.usesSingleLineMode = !wraps
        field.maximumNumberOfLines = wraps ? 2 : 1
        field.cell?.truncatesLastVisibleLine = true
        field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        field.cell?.wraps = wraps
    }
    func show(_ text: NSAttributedString) {
        field.attributedStringValue = text
        arrange()
    }
    // At once: a row measured again resizes its cells after the window's layout pass.
    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); arrange() }
    private func arrange() {
        let width = max(0, bounds.width - lead - trail + Self.bezel * 2)
        let height = min(bounds.height, ceil(field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: wraps ? .greatestFiniteMagnitude : bounds.height)).height ?? 0))
        field.frame = NSRect(x: lead - Self.bezel, y: ((bounds.height - height) / 2).rounded(), width: width, height: height)
        helpAnchor.frame = bounds
    }
}
