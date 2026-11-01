import AppKit
import SwiftUI

/// Fixed-height native rows avoid measuring every multiline SwiftUI row when
/// entering the page or following the end of a busy log. Full messages remain
/// selectable, available in tooltips, and copied through the table's menu/⌘C.
struct NativeLogTable: NSViewRepresentable {
    let lines: [LogLine]
    let follow: Bool
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let table = LogTableView()
        table.headerView = NSTableHeaderView()
        table.autosaveName = "SluiceLogs.Columns.v1"
        table.autosaveTableColumns = true
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.backgroundColor = .clear
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        for (name, width) in [("time", CGFloat(70)), ("level", 64), ("message", 600)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
            column.title = name == "time" ? "时间" : name == "level" ? "级别" : "内容"
            column.width = width
            column.minWidth = name == "message" ? 120 : 54
            column.maxWidth = 4000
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
    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(lines: lines, follow: follow) }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var table: NSTableView?
        weak var scroll: NSScrollView?
        private(set) var lines: [LogLine] = []
        private var following = false
        func numberOfRows(in tableView: NSTableView) -> Int { lines.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard lines.indices.contains(row), let column = tableColumn else { return nil }
            let cell = (tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView) ?? makeCell(column.identifier)
            let line = lines[row]
            let text: String
            switch column.identifier.rawValue {
            case "time": text = line.time
            case "level": text = line.level
            default: text = line.message.replacingOccurrences(of: "\n", with: "  ")
            }
            cell.textField?.stringValue = text
            let severity = LogSeverity(level: line.level)
            cell.textField?.textColor = column.identifier.rawValue == "time" ? .secondaryLabelColor :
                column.identifier.rawValue == "level" ? (severity.tint ?? .secondaryLabelColor) : .labelColor
            cell.textField?.font = .monospacedSystemFont(ofSize: 12, weight: column.identifier.rawValue == "level" && severity != .normal ? .semibold : .regular)
            cell.wantsLayer = true
            cell.layer?.cornerRadius = 5
            cell.layer?.backgroundColor = column.identifier.rawValue == "level" ? severity.tint?.withAlphaComponent(0.12).cgColor : nil
            cell.toolTip = line.message
            return cell
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = LogRowView()
            view.severity = lines.indices.contains(row) ? LogSeverity(level: lines[row].level) : .normal
            return view
        }
        private func makeCell(_ identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = identifier
            let field = NSTextField(labelWithString: "")
            field.isSelectable = true
            field.usesSingleLineMode = true
            field.lineBreakMode = .byTruncatingTail
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(field)
            cell.textField = field
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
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
                table.reloadData()
                let indexes = IndexSet(lines.indices.filter { selected.contains(lines[$0].id) })
                table.selectRowIndexes(indexes, byExtendingSelection: false)
            }
            following = follow
            if follow, !lines.isEmpty { table.scrollRowToVisible(lines.count - 1) }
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

/// Low-saturation semantic tones; message text stays neutral for long reading.
enum LogSeverity {
    case normal, warning, error
    init(level: String) {
        switch level.uppercased() { case "WARN", "WARNING": self = .warning; case "ERROR", "FATAL": self = .error; default: self = .normal }
    }
    var tint: NSColor? {
        switch self {
        case .normal: nil
        case .warning: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.82, green: 0.68, blue: 0.43, alpha: 1)
            : NSColor(srgbRed: 0.55, green: 0.40, blue: 0.20, alpha: 1) }
        case .error: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.87, green: 0.58, blue: 0.60, alpha: 1)
            : NSColor(srgbRed: 0.65, green: 0.30, blue: 0.34, alpha: 1) }
        }
    }
}
private final class LogRowView: NSTableRowView {
    var severity = LogSeverity.normal
    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard let tint = severity.tint else { return }
        tint.withAlphaComponent(0.045).setFill(); bounds.fill()
        tint.withAlphaComponent(0.65).setFill()
        NSRect(x: bounds.minX, y: bounds.minY + 5, width: 3, height: max(0, bounds.height - 10)).fill()
    }
}
