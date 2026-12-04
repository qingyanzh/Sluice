import AppKit
import SwiftUI

/// Keeps a SwiftUI `Table`'s columns inside the width it has.
///
/// `Table` lays its columns out at their ideal widths once and never shrinks them, so a table
/// narrower than the sum is wider than its view: a horizontal scroller that flashes while the
/// window is resized and last columns cut off. Here the columns follow the width: between
/// minimum and ideal while it is short, the extra to the flexible ones when there is room, and
/// the least important columns hidden when even the minimums do not fit.
struct TableColumnFit: Equatable {
    struct Column: Equatable {
        var min: CGFloat
        var ideal: CGFloat
        /// Share of the spare width; 0 keeps the column at its ideal.
        var grow: CGFloat = 0
        /// Hidden first when space runs out (1 before 2); nil never hides.
        var hide: Int? = nil
    }

    var columns: [Column]

    /// The width of each column, nil for a hidden one. `padding` is the spacing the table
    /// adds around each column.
    func widths(available: CGFloat, padding: [CGFloat]) -> [CGFloat?] {
        var shown = Set(columns.indices)
        func space(_ i: Int) -> CGFloat { i < padding.count ? padding[i] : 0 }
        func total(_ value: (Column) -> CGFloat) -> CGFloat { shown.reduce(0) { $0 + value(columns[$1]) + space($1) } }
        let order = columns.indices.filter { columns[$0].hide != nil }.sorted { columns[$0].hide! < columns[$1].hide! }
        for index in order where total(\.min) > available { shown.remove(index) }

        let least = total(\.min), ideal = total(\.ideal)
        let spare = available - ideal
        let grow = shown.reduce(0) { $0 + columns[$1].grow }
        let ratio = ideal > least ? max(0, min(1, (available - least) / (ideal - least))) : 1
        return columns.indices.map { i in
            guard shown.contains(i) else { return nil }
            let column = columns[i]
            if spare >= 0 { return (column.ideal + (grow > 0 ? spare * column.grow / grow : 0)).rounded(.down) }
            return (column.min + (column.ideal - column.min) * ratio).rounded(.down)
        }
    }
}

extension View {
    /// Fits the columns of the `Table` this modifies to its width. Which columns show is the
    /// table's own (`TableColumnCustomization`): `hide` is told the column indices that do not
    /// fit, and the fit sets the widths of the columns the table shows.
    func fittingColumns(_ fit: TableColumnFit, hide: @escaping (Set<Int>) -> Void) -> some View {
        background(TableColumnFitter(fit: fit, hide: hide))
    }
}

private struct TableColumnFitter: NSViewRepresentable {
    let fit: TableColumnFit
    let hide: (Set<Int>) -> Void

    func makeNSView(context: Context) -> Probe { Probe(fit: fit) }
    func updateNSView(_ view: Probe, context: Context) {
        if view.fit != fit { view.fit = fit }
        view.hide = hide
        view.schedule()
    }

    /// Sits behind the table, the same size: its own frame changes are the table's.
    final class Probe: NSView {
        var fit: TableColumnFit
        private weak var table: NSTableView?
        private var pending = false
        private var columnWatch: [NSKeyValueObservation] = []
        var hide: ((Set<Int>) -> Void)?
        private var reported: Set<Int>?

        init(fit: TableColumnFit) {
            self.fit = fit
            super.init(frame: .zero)
            NotificationCenter.default.addObserver(self, selector: #selector(contentResized),
                name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        }
        required init?(coder: NSCoder) { nil }

        override func setFrameSize(_ size: NSSize) {
            super.setFrameSize(size)
            schedule()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            schedule()
        }

        /// After the current layout pass, so the table has its new size.
        func schedule() {
            guard !pending, window != nil else { return }
            pending = true
            DispatchQueue.main.async { [weak self] in
                self?.pending = false
                self?.apply()
            }
        }

        private func apply() {
            guard let table = table ?? find(), let scroll = table.enclosingScrollView else { return }
            if self.table !== table {
                self.table = table
                reported = nil
                // Rows arriving can bring the vertical scroller, which narrows the content.
                scroll.contentView.postsFrameChangedNotifications = true
                scroll.contentView.postsBoundsChangedNotifications = true
                for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(contentResized), name: name, object: scroll.contentView)
                }
                // SwiftUI resets a column's width on its own updates without a notification.
                columnWatch = table.tableColumns.map { column in
                    column.observe(\.width) { [weak self] _, _ in MainActor.assumeIsolated { self?.schedule() } }
                }
            }
            let insets = scroll.contentView.contentInsets
            // Keep a scrollbar lane for a tall table, also with overlay scrollbars: they
            // must not cover the final value. The first SwiftUI layout can still report the
            // overlay geometry before AppKit switches to a legacy scroller, without sending
            // a resize notification. Reserving its width already handles either geometry.
            let needsScroller = table.numberOfRows > 0 && table.rect(ofRow: table.numberOfRows - 1).maxY > scroll.contentView.bounds.height
            let lane = needsScroller
                ? NSScroller.scrollerWidth(for: scroll.verticalScroller?.controlSize ?? .regular, scrollerStyle: .legacy) : 0
            let scrollInsets = scroll.contentInsets
            let available = min(scroll.contentView.bounds.width - insets.left - insets.right,
                                scroll.bounds.width - lane - scrollInsets.left - scrollInsets.right)
            guard available > 0 else { return }
            // The table adds the intercell spacing to every column, and the rounded style
            // insets the first one; the same inset stands on the other side.
            let first = table.tableColumns.firstIndex { !$0.isHidden } ?? 0
            let inset = max(0, table.rect(ofColumn: first).minX)
            // Which columns fit is reported to the table, which owns visibility (its column
            // customization); the widths of the columns it shows are set here. A table whose
            // visible set changes is rebuilt by its view (`.id`), so no cell outlives a layout.
            let widths = fit.widths(available: available - inset * 2,
                                    padding: Array(repeating: table.intercellSpacing.width, count: fit.columns.count))
            let hidden = Set(widths.indices.filter { widths[$0] == nil })
            if hidden != reported {
                reported = hidden
                hide?(hidden)
            }
            // SwiftUI puts its own widths back when it updates the table, so the shown columns
            // are compared each time; when they match this ends, which also stops the resize
            // notifications the fit itself causes.
            table.columnAutoresizingStyle = .noColumnAutoresizing
            guard table.tableColumns.count == widths.count else { return }
            var changed = false
            for (column, width) in zip(table.tableColumns, widths) where !column.isHidden {
                if let width, abs(column.width - width) >= 0.5 { column.width = width; changed = true }
            }
            guard changed else { return }
            table.tile()
            schedule()
        }

        @objc private func contentResized() { schedule() }

        /// The table with as many columns as the fit describes, nearest to this view.
        private func find() -> NSTableView? {
            let mine = convert(bounds, to: nil)
            var ancestor = superview
            while let view = ancestor {
                if let found = tables(in: view).first(where: { table in
                    guard let scroll = table.enclosingScrollView else { return false }
                    return scroll.convert(scroll.bounds, to: nil).intersects(mine)
                }) { return found }
                ancestor = view.superview
            }
            return nil
        }

        private func tables(in view: NSView) -> [NSTableView] {
            if let table = view as? NSTableView { return table.numberOfColumns == fit.columns.count ? [table] : [] }
            return view.subviews.flatMap { tables(in: $0) }
        }
    }
}
