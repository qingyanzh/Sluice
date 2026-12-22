import AppKit
import SwiftUI

/// Which of a table's columns fit its width.
///
/// Public interfaces only: the table's width comes from `onGeometryChange`, and the columns that
/// do not fit are hidden through the table's own `TableColumnCustomization`, the same state the
/// header's right-click menu changes. Widths stay the table's (`TableColumn.width(min:ideal:)`,
/// resized by people and remembered in the customization); nothing reaches into the
/// `NSTableView` SwiftUI builds.
///
/// People's choices win: a column hidden from the header menu stays hidden, and a column shown
/// from it stays shown at any width (it is marked `.visible`). Only columns left `.automatic`
/// give way, least important first, while the window is narrow, and come back when it widens.
struct TableColumnFit: Equatable {
    /// The width a column of a few fixed values needs to show the widest of them whole, in the
    /// language the interface is in ("Warning" is wider than "警告"): each value as drawn, plus
    /// what the cell adds around it. A fixed width cut "Warning" to "Warnir".
    static func width(fitting values: [NSAttributedString], extra: CGFloat) -> CGFloat {
        ceil(values.map { $0.size().width }.max() ?? 0) + extra
    }

    struct Column: Equatable {
        let id: String
        /// The width the table first gives the column.
        var ideal: CGFloat
        /// Hidden first when space runs out (1 before 2); nil never hides.
        var hide: Int? = nil
    }

    var columns: [Column]
    /// The table's own room between columns and at its ends; SwiftUI's `Table` by default.
    var between = Self.spacing
    var ends = Self.margins

    /// What the table adds to each column (its intercell spacing, 17) and once around the rows
    /// (a 10 pt inset each side, read from the table on macOS 27, plus room for a legacy scroller).
    static let spacing: CGFloat = 17
    static let margins: CGFloat = 40

    /// The columns to hide at `width`, given each column's visibility as people left it.
    func hidden(width: CGFloat, visibility: (String) -> Visibility) -> Set<String> {
        var total = columns.filter { visibility($0.id) != .hidden }.reduce(ends) { $0 + $1.ideal + between }
        var out: Set<String> = []
        let order = columns.filter { $0.hide != nil && visibility($0.id) == .automatic }.sorted { $0.hide! < $1.hide! }
        for column in order where total > width {
            total -= column.ideal + between
            out.insert(column.id)
        }
        return out
    }
}

/// A table's remembered column customization with the columns that do not fit hidden on top.
/// The table reads and writes `binding`; what people change goes to `stored` (`@AppStorage`).
struct FittedColumns<Row: Identifiable> {
    var stored: TableColumnCustomization<Row>
    var fitted: Set<String>

    /// Decoded from what `@AppStorage` keeps; a fresh customization when there is none.
    static func decode(_ data: Data) -> TableColumnCustomization<Row> {
        (try? JSONDecoder().decode(TableColumnCustomization<Row>.self, from: data)) ?? TableColumnCustomization<Row>()
    }
    static func encode(_ value: TableColumnCustomization<Row>) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }

    /// Whether widths recorded at `recordedAt` (the table's width when it last reported its
    /// columns; 0 when unknown) are stale at `width`, asked once the width has settled. A table
    /// built while its window was still being sized (or restored from widths recorded in a
    /// narrower window) keeps those widths when it widens and leaves an empty band at the right;
    /// built again from the ideal widths, it fills. A table that did widen its own columns has
    /// reported them at the new width, so it is not stale and is left alone.
    /// A change under 24 pt (a scroller appearing, a rounding step) is not one: rebuilding the table
    /// for it would flash the selection.
    static func isStale(recordedAt: Double, width: CGFloat) -> Bool { abs(recordedAt - Double(width)) >= 24 }

    /// What the table shows: people's customization, the unfitted columns hidden.
    var shown: TableColumnCustomization<Row> {
        var value = stored
        for id in fitted { value[visibility: id] = .hidden }
        return value
    }

    /// The ideal width for the one column that takes up the rest (`id`, a column with no maximum:
    /// the name, the target, the URL) so the ideal widths fill a table `width` wide. A table is
    /// built at its ideal widths and does not widen them to its own width (only a live resize
    /// does), so without this a page opened in a wider window leaves an empty band at the right.
    /// Never below the column's own ideal in `fit`.
    func filling(_ id: String, in fit: TableColumnFit, width: CGFloat) -> CGFloat {
        let own = fit.columns.first { $0.id == id }?.ideal ?? 0
        guard width > 0 else { return own }
        let others = fit.columns.filter { $0.id != id && !fitted.contains($0.id) && stored[visibility: $0.id] != .hidden }
        let used = others.reduce(TableColumnFit.margins + TableColumnFit.spacing) { $0 + $1.ideal + TableColumnFit.spacing }
        return max(own, (width - used - 2).rounded(.down))
    }

    /// The customization with people's visibility only: their widths dropped. Used when the
    /// window crosses a fit point. A table keeps the widths it last had (it widens columns to fill
    /// and records that), and with more columns shown those widths no longer fit; started again
    /// from the ideal widths it fills the new width exactly. Order and widths people set are lost
    /// at that moment (no public interface edits one column's width), visibility never is.
    static func visibilityOnly(_ value: TableColumnCustomization<Row>, ids: [String]) -> TableColumnCustomization<Row> {
        var fresh = TableColumnCustomization<Row>()
        for id in ids where value[visibility: id] != .automatic { fresh[visibility: id] = value[visibility: id] }
        return fresh
    }

    /// The table changed `value` (a column dragged, resized, hidden or shown from the header
    /// menu): a column the fit had hidden and that is shown now was asked for by name, so it
    /// stays (`.visible`); one still hidden keeps what people had chosen.
    func receiving(_ value: TableColumnCustomization<Row>) -> TableColumnCustomization<Row> {
        var next = value
        for id in fitted {
            next[visibility: id] = value[visibility: id] == .hidden ? stored[visibility: id] : .visible
        }
        return next
    }
}

extension View {
    /// Reports the width a table has, for `TableColumnFit`: the first at once, later ones when the
    /// layout that made them is over (see `followsPageWidth`).
    func onTableWidthChange(_ action: @escaping (CGFloat) -> Void) -> some View { modifier(TableWidthReader(action: action)) }
}

private struct TableWidthReader: ViewModifier {
    /// Not observed: only whether a width was reported, and the latest.
    @MainActor final class Last { var width: CGFloat? }
    let action: (CGFloat) -> Void
    @State private var last = Last()
    func body(content: Content) -> some View {
        // Down, never up: a table built half a point wider than its space scrolls sideways.
        content.onGeometryChange(for: CGFloat.self) { $0.size.width.rounded(.down) } action: { now in
            let first = last.width == nil
            last.width = now
            if first { action(now) } else { DispatchQueue.main.async { if last.width == now { action(now) } } }
        }
    }
}

extension View {
    /// Keeps `width` at the width a window's page has, in whole points. A change is taken once the
    /// layout that made it is over: what follows the width (toolbar items, columns) lays the window
    /// out again, and taken within the layout the two went round without end (the sidebar shown
    /// again held the app for five seconds).
    func followsPageWidth(_ width: Binding<CGFloat>) -> some View {
        onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { now in
            // The first width at once: the page is not on screen yet.
            guard width.wrappedValue.isFinite else { width.wrappedValue = now; return }
            DispatchQueue.main.async { if width.wrappedValue != now { width.wrappedValue = now } }
        }
    }
}

/// What a fitted table is built for: a new set of hidden columns, widths rebuilt (`isStale`), or
/// many rows changed at once (`TableBatch`).
struct TableIdentity: Hashable {
    let fitted: Set<String>
    let generation: Int
    var batch = 0
}

/// When many of a table's rows come, go or move at once, a new table is built instead of updating
/// the one on screen. The system's table applies such a change row by row and measures each,
/// holding every window meanwhile (2,000 requests arriving, or sorted from a header, took over a
/// minute); a new one builds only the rows in view. A few rows changing still update in
/// place, keeping the scroll position.
///
/// Read while the view is built, so the new identity arrives with the new rows; kept in `@State`
/// and not observed: asking again with the same rows answers the same.
@MainActor final class TableBatch {
    static let limit = 60
    private var rows: [String] = []
    private var number = 0

    func number(for next: [String]) -> Int {
        guard next != rows else { return number }
        if Self.isMany(from: rows, to: next) { number += 1 }
        rows = next
        return number
    }

    /// Rows added and removed, or rows that now follow another one: a single row moved, however
    /// far, changes three places, not every place in between.
    static func isMany(from old: [String], to new: [String]) -> Bool {
        let before = Set(old), after = Set(new)
        if before.symmetricDifference(after).count > limit { return true }
        let kept = old.filter(after.contains)
        let following = Dictionary(zip(kept, kept.dropFirst()), uniquingKeysWith: { a, _ in a })
        let now = new.filter(before.contains)
        return zip(now, now.dropFirst()).count { following[$0] != $1 } > limit
    }
}
