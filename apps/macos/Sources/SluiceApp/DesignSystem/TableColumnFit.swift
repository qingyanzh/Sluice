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

/// People's choice of columns, as `@AppStorage` keeps it.
enum FittedColumns<Row: Identifiable> {
    /// A fresh customization when there is none.
    static func decode(_ data: Data) -> TableColumnCustomization<Row> {
        (try? JSONDecoder().decode(TableColumnCustomization<Row>.self, from: data)) ?? TableColumnCustomization<Row>()
    }
    static func encode(_ value: TableColumnCustomization<Row>) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }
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

/// When many of a table's rows come, go or move at once, it is read again instead of sliding each
/// row: the system applies such a change row by row, holding every window meanwhile (2,000
/// requests arriving, or sorted from a header, took over a minute).
enum TableBatch {
    static let limit = 60

    /// Rows added and removed, or rows that now follow another one: a single row moved, however
    /// far, changes three places, not every place in between.
    static func isMany<ID: Hashable>(from old: [ID], to new: [ID]) -> Bool {
        let before = Set(old), after = Set(new)
        if before.symmetricDifference(after).count > limit { return true }
        let kept = old.filter(after.contains)
        let following = Dictionary(zip(kept, kept.dropFirst()), uniquingKeysWith: { a, _ in a })
        let now = new.filter(before.contains)
        return zip(now, now.dropFirst()).count { following[$0] != $1 } > limit
    }
}
