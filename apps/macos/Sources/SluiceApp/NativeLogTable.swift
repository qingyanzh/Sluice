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
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let table = LogTableView()
        let header = NSTableHeaderView()
        header.frame.size.height = 32
        table.headerView = header
        table.autosaveName = "SluiceLogs.Columns.v2"
        table.autosaveTableColumns = true
        table.rowHeight = 28
        // Plain style: the inset style redraws the rows beside a new selection in pieces,
        // which left their text half drawn over itself on the transparent table.
        table.style = .plain
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.backgroundColor = .clear
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        for (name, width) in [("time", CGFloat(84)), ("level", 64), ("message", 300)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
            column.headerCell = LogHeaderCell(textCell: name == "time" ? "时间" : name == "level" ? "级别" : "内容")
            column.width = width
            column.minWidth = name == "message" ? 120 : 54
            column.maxWidth = name == "message" ? .greatestFiniteMagnitude : 4000
            column.resizingMask = [.userResizingMask, .autoresizingMask]
            table.addTableColumn(column)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.copyAction = { [weak coordinator = context.coordinator] in coordinator?.copy(clicked: false) }
        let menu = NSMenu()
        let copy = NSMenuItem(title: "复制完整日志", action: #selector(Coordinator.copyClicked(_:)), keyEquivalent: "")
        copy.target = context.coordinator
        menu.addItem(copy)
        table.menu = menu
        scroll.documentView = table
        context.coordinator.table = table
        context.coordinator.scroll = scroll
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.setWrap(wrap)
        context.coordinator.update(lines: lines, follow: follow)
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var table: NSTableView?
        weak var scroll: NSScrollView?
        private(set) var lines: [LogLine] = []
        private var following = false
        private var messageWidths: [Int: (line: LogLine, width: CGFloat)] = [:]
        private(set) var wrap = false
        /// Wrapped row heights by line id, for the message column width they were measured at.
        private var heights: [Int: CGFloat] = [:]
        private var measuredWidth: CGFloat = 0

        func setWrap(_ value: Bool) {
            guard value != wrap, let table, let column = table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("message")) else { wrap = value; return }
            wrap = value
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
                  let column = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier("message")) else { return 28 }
            let width = max(40, column.width - LogHeaderCell.inset - 4)
            if width != measuredWidth { heights = [:]; measuredWidth = width }
            let line = lines[row]
            if let cached = heights[line.id] { return cached }
            let rect = messageText(line).boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin, .usesFontLeading])
            let height = max(28, ceil(rect.height) + 12)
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
            // values keep their place inside it (design-system.md 6.2).
            return NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 13), // TODO(type): system text style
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
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor(DS.ink2)]))
                cell.textField?.alignment = .left
            case "level":
                // Every line names its level in quiet grey; only a warning or an error carries a
                // colour, as a dot and its word: colour means a state (design-system.md 6.4).
                let severity = LogSeverity(level: line.level)
                let text = NSMutableAttributedString()
                if let tint = severity.tint {
                    text.append(NSAttributedString(string: "●  ", attributes: [.font: NSFont.systemFont(ofSize: 7), // TODO(type): system text style
                        .foregroundColor: tint, .baselineOffset: 2]))
                }
                text.append(NSAttributedString(string: level.label, attributes: [
                    .font: NSFont.systemFont(ofSize: 13), // TODO(type): system text style
                    .foregroundColor: severity.tint ?? NSColor(DS.ink2)]))
                cell.setText(text)
                cell.textField?.alignment = .left
            default:
                cell.setText(messageText(line))
                cell.textField?.alignment = .left
                cell.textField?.usesSingleLineMode = !wrap
                cell.textField?.maximumNumberOfLines = wrap ? 0 : 1
                cell.textField?.lineBreakMode = wrap ? .byCharWrapping : .byTruncatingTail
                cell.textField?.cell?.wraps = wrap
            }
            cell.setHelp(readableNodeReferences(in: line.message))
            return cell
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = LogRowView()
            view.shaded = row % 2 == 1
            return view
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
            // Every column's text starts the same distance in, the header's too (`LogHeaderCell`).
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: LogHeaderCell.inset),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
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
                messageWidths = Dictionary(uniqueKeysWithValues: next.map { line in
                    let width: CGFloat
                    if let cached = messageWidths[line.id], cached.line == line { width = cached.width }
                    else { width = ceil(messageText(line).size().width) }
                    return (line.id, (line: line, width: width))
                })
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
}

/// A column title in the app's caption style, starting where the column's text starts and
/// centred in the header's height; no column lines, one hairline under the row.
final class LogHeaderCell: NSTableHeaderCell {
    /// From a column's edge to its text, in cells and header alike.
    static let inset: CGFloat = 12
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        // Opaque in the page's own colour: rows scrolling under it never show through.
        NSColor(DS.page).setFill(); cellFrame.fill()
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let title = NSAttributedString(string: stringValue, attributes: [
            .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor(DS.ink2)]) // TODO(type): system text style
        let size = title.size()
        // The table's half cell spacing (5) plus the cell inset.
        title.draw(at: NSPoint(x: cellFrame.minX + 5 + Self.inset, y: cellFrame.midY - size.height / 2))
    }
    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        draw(withFrame: cellFrame, in: controlView)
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
        case .warning: DS.warningColor
        case .error: .systemRed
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
    /// The line as coloured for an unselected row; a selected row shows it all in white.
    private var text = NSAttributedString()
    func setText(_ value: NSAttributedString) { text = value; apply() }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { if backgroundStyle != oldValue { apply(); needsDisplay = true } } }
    private func apply() {
        guard backgroundStyle == .emphasized else { textField?.attributedStringValue = text; return }
        let white = NSMutableAttributedString(attributedString: text)
        white.addAttribute(.foregroundColor, value: NSColor.white, range: NSRange(location: 0, length: white.length))
        textField?.attributedStringValue = white
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let tone, backgroundStyle != .emphasized, let field = textField else { return }
        let width = field.attributedStringValue.size().width
        let pill = NSRect(x: field.frame.minX - 6, y: bounds.midY - 9, width: width + 12, height: 18)
        tone.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
    }
}

private final class LogRowView: NSTableRowView {
    /// Every other row a shade darker, so long lines are easy to follow across.
    var shaded = false
    /// Always the strong selection, so the cells switch to white text (`LogCell`).
    override var isEmphasized: Bool { get { true } set {} }
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        // The same blue selection as the requests table, with white text on it.
        NSColor.selectedContentBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 6, yRadius: 6).fill()
    }
    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if shaded { NSColor(DS.zebra).setFill(); bounds.fill() }
    }
}
