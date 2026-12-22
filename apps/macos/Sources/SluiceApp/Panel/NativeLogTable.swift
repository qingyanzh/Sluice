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
        // The system's table as the request tables draw it: its
        // header, background, inset rows, alternating rows and selection, which turns grey when
        // the window is not key. Rows scroll under the translucent header and the toolbar.
        table.headerView = NSTableHeaderView()
        table.rowHeight = Self.rowHeight
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        // The time column fits a whole time with its milliseconds ("21:11:40.481"); it never cuts it.
        let time = ceil(NSAttributedString(string: "00:00:00.000", attributes: [.font: Self.timeFont]).size().width) + LogHeaderCell.inset + 8
        // The level column fits its widest word and its title in this language (`TableColumnFit`).
        let level = TableColumnFit.width(fitting: LogLevel.allCases.map { Self.levelText($0, tint: nil, dot: true) }
                                         + [NSAttributedString(string: L(Self.titles["level"] ?? ""), attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)])],
                                         extra: LogHeaderCell.inset + 8)
        for (name, width) in [("time", time), ("level", level), ("message", 300)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
            column.headerCell = LogHeaderCell(textCell: L(Self.titles[name] ?? name))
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
        let menu = NSMenu()
        let copy = NSMenuItem(title: L("拷贝完整日志"), action: #selector(Coordinator.copyClicked(_:)), keyEquivalent: "")
        copy.target = context.coordinator
        menu.addItem(copy)
        table.menu = menu
        scroll.documentView = table
        context.coordinator.table = table
        context.coordinator.scroll = scroll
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

    /// The columns' titles, by identifier.
    static let titles = ["time": "时间", "level": "级别", "message": "内容"]
    /// The columns people may hide.
    static let optional = ["time", "level"]
    /// The request tables' row height (SwiftUI's `Table` at the body size), so the panel's tables match.
    static let rowHeight: CGFloat = 24
    static let timeFont = DS.appKitFont(.body, monospacedDigits: true)
    /// The level's dot: about half the text's height (7 pt beside 13 pt body).
    static var dotSize: CGFloat { (DS.appKitFont(.body).pointSize * 0.54).rounded() }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.setWrap(wrap)
        // Stripes are for reading along rows: with none they ran through the empty state's words.
        let stripes = !lines.isEmpty
        if context.coordinator.table?.usesAlternatingRowBackgroundColors != stripes { context.coordinator.table?.usesAlternatingRowBackgroundColors = stripes }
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
                column.minWidth = max(120, (messageWidths.values.map(\.width).max() ?? 0) + LogHeaderCell.inset + 4)
                column.width = max(column.width, column.minWidth)
            }
            table.tile()
            table.reloadData()
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard wrap, lines.indices.contains(row),
                  let column = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("message")) else { return NativeLogTable.rowHeight }
            let width = max(40, column.width - LogHeaderCell.inset - 4)
            if width != measuredWidth { heights = [:]; measuredWidth = width }
            let line = lines[row]
            if let cached = heights[line.id] { return cached }
            let rect = messageText(line).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin, .usesFontLeading])
            let height = max(NativeLogTable.rowHeight, ceil(rect.height) + 8)
            heights[line.id] = height
            return height
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard wrap, let table, (notification.userInfo?["NSTableColumn"] as? NSTableColumn)?.identifier.rawValue == "message" else { return }
            heights = [:]
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<lines.count))
        }

        private func messageText(_ line: LogLine) -> NSAttributedString {
            if let routing = RoutingLog(line.message) { return routing.attributed(plain: true) }
            let text = readableNodeReferences(in: line.message).replacingOccurrences(of: "\n", with: "  ")
            let level = LogLevel(line.level)
            // Prose in the system's proportional face, as Finder and Claude set text; machine
            // values keep their place inside it.
            return NSAttributedString(string: text, attributes: [
                .font: DS.appKitFont(.body),
                .foregroundColor: NSColor(level == .debug ? DS.ink2 : DS.ink)])
        }
        func numberOfRows(in tableView: NSTableView) -> Int { lines.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard lines.indices.contains(row), let column = tableColumn else { return nil }
            let cell = (tableView.makeView(withIdentifier: column.identifier, owner: nil) as? LogCell) ?? makeCell(column.identifier)
            let line = lines[row]
            let level = LogLevel(line.level)
            cell.tone = nil
            switch column.identifier.rawValue {
            case "time":
                cell.setText(NSAttributedString(string: line.time, attributes: [
                    .font: NativeLogTable.timeFont, .foregroundColor: NSColor(DS.ink2)]))
                cell.textField?.alignment = .left
            case "level":
                // Every line names its level in quiet grey; only a warning or an error carries a
                // colour, as a dot and its word: colour means a state.
                let severity = LogSeverity(level: line.level)
                cell.setText(NativeLogTable.levelText(level, tint: severity.tint, dot: severity.tint != nil))
                cell.textField?.alignment = .left
            default:
                cell.setText(messageText(line))
                cell.textField?.alignment = .left
                cell.textField?.usesSingleLineMode = !wrap
                cell.textField?.maximumNumberOfLines = wrap ? 0 : 1
                cell.textField?.lineBreakMode = wrap ? .byCharWrapping : .byTruncatingTail
                cell.textField?.cell?.wraps = wrap
                // Wraps at the width the row's height was measured at (`heightOfRow`). Left to
                // Auto Layout, the field kept the width of its first layout: in the panel's split
                // view the content is first laid out at no width, so lines with mixed faces drew a
                // line lower than their row and were cut (snapshot and VM, 12-17).
                cell.textField?.preferredMaxLayoutWidth = max(40, column.width - LogHeaderCell.inset - 4)
            }
            cell.setHelp(readableNodeReferences(in: line.message))
            return cell
        }
        private func makeCell(_ identifier: NSUserInterfaceItemIdentifier) -> LogCell {
            let cell = LogCell()
            cell.identifier = identifier
            let field = NSTextField(labelWithString: "")
            // Not selectable: a selectable label takes a field editor on click and redraws
            // on its own. Rows copy through ⌘C and the menu; the tooltip shows the full line.
            field.isSelectable = false
            field.usesSingleLineMode = true
            field.lineBreakMode = .byTruncatingTail
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            // Every column's text starts under its title in the header (`LogHeaderCell.inset`).
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: LogHeaderCell.inset),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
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
                    column.minWidth = max(120, (messageWidths.values.map(\.width).max() ?? 0) + LogHeaderCell.inset + 4)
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
        @objc func copyClicked(_ sender: Any?) { copy(clicked: true) }

        /// Shows or hides the column a header menu item names.
        @objc func toggleColumn(_ sender: NSMenuItem) {
            guard let name = sender.representedObject as? String,
                  let column = table?.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(name)) else { return }
            column.isHidden.toggle()
            table?.sizeLastColumnToFit()
        }

        /// Ticks the columns that are shown.
        func menuNeedsUpdate(_ menu: NSMenu) {
            for item in menu.items {
                guard let name = item.representedObject as? String,
                      let column = table?.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(name)) else { continue }
                item.state = column.isHidden ? .off : .on
            }
        }
        func copy(clicked: Bool) {
            let text = selectedText(clicked: clicked)
            guard !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}

private final class LogTableView: NSTableView {
    var copyAction: (() -> Void)?
    @objc func copy(_ sender: Any?) { copyAction?() }
    /// While lines wrap, the table follows what its scroll view shows, its message column filling
    /// it, and measures its rows again whenever that column's width changes. In the panel's split
    /// view the table is laid out at several widths before it settles; rows measured at an early
    /// one kept its line breaks (snapshot, 12-17).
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
        // 462 pt and shown at 606 pt, lines stayed broken in two (snapshot, 12-17).
        if tableColumns.last?.width != before { reloadData() }
    }
    isolated deinit { if let clipObserver { NotificationCenter.default.removeObserver(clipObserver) } }
}

/// The system's column title, moved in to where the column's text starts. It draws nothing of
/// its own: background, translucency, separators and the title's font are the system's, so rows
/// scroll under the header as in Finder's list.
final class LogHeaderCell: NSTableHeaderCell {
    /// From a column's edge to its text, in cells and header alike.
    static let inset: CGFloat = 12
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var rect = super.drawingRect(forBounds: rect)
        rect.origin.x += Self.inset
        rect.size.width -= Self.inset
        return rect
    }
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
/// A log cell; the level cell draws its colour wash itself, so no cell needs its own layer.
final class LogCell: NSTableCellView {
    private let helpAnchor = ActionHelpAnchorView()
    func setHelp(_ text: String) {
        if helpAnchor.superview == nil {
            helpAnchor.frame = bounds
            helpAnchor.autoresizingMask = [.width, .height]
            addSubview(helpAnchor)
        }
        helpAnchor.update(title: "", detail: text)
    }
    var tone: NSColor? { didSet { if tone != oldValue { needsDisplay = true } } }
    /// The line as coloured for an unselected row; a row in the key window's (blue) selection
    /// shows it all in white, a selection in a window that is not key keeps the colours.
    private var text = NSAttributedString()
    func setText(_ value: NSAttributedString) { text = value; apply() }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { apply(); needsDisplay = true } } }
    private func apply() {
        guard backgroundStyle == .emphasized else { textField?.attributedStringValue = text; return }
        let selected = NSMutableAttributedString(attributedString: text)
        selected.addAttribute(.foregroundColor, value: NSColor.alternateSelectedControlTextColor, range: NSRange(location: 0, length: selected.length))
        textField?.attributedStringValue = selected
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let tone, backgroundStyle != .emphasized, let field = textField else { return }
        let width = field.attributedStringValue.size().width
        let pill = NSRect(x: field.frame.minX - 6, y: bounds.midY - 9, width: width + 12, height: 18)
        tone.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
    }
}

