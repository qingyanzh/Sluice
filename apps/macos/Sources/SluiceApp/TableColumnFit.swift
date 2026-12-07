import SwiftUI

/// Which of a table's columns fit its width (`docs/design-system.md` 6.3, table pages).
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
    struct Column: Equatable {
        let id: String
        /// The width the table first gives the column.
        var ideal: CGFloat
        /// Hidden first when space runs out (1 before 2); nil never hides.
        var hide: Int? = nil
    }

    var columns: [Column]

    /// What the table adds to each column (its intercell spacing, 17) and once around the rows
    /// (a 10 pt inset each side, read from the table on macOS 27, plus room for a legacy scroller).
    static let spacing: CGFloat = 17
    static let margins: CGFloat = 40

    /// The columns to hide at `width`, given each column's visibility as people left it.
    func hidden(width: CGFloat, visibility: (String) -> Visibility) -> Set<String> {
        var total = columns.filter { visibility($0.id) != .hidden }.reduce(Self.margins) { $0 + $1.ideal + Self.spacing }
        var out: Set<String> = []
        let order = columns.filter { $0.hide != nil && visibility($0.id) == .automatic }.sorted { $0.hide! < $1.hide! }
        for column in order where total > width {
            total -= column.ideal + Self.spacing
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

    /// What the table shows: people's customization, the unfitted columns hidden.
    var shown: TableColumnCustomization<Row> {
        var value = stored
        for id in fitted { value[visibility: id] = .hidden }
        return value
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
    /// Reports the width a table has, for `TableColumnFit`.
    func onTableWidthChange(_ action: @escaping (CGFloat) -> Void) -> some View {
        onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { action($0) }
    }
}
