import SwiftUI

/// A form row laid out in columns, so a list of such rows (and its title row) lines up into a
/// table inside a grouped form: the accounts page's accounts, the guard page's services. Fixed
/// columns keep their width; flexible ones share what is left by weight. A cell spans more than
/// one column with `RowColumnSpan`. Cells are leading-aligned and centred vertically.
struct RowColumns: Layout {
    enum Column: Equatable { case flex(CGFloat), fixed(CGFloat) }
    let columns: [Column]
    var spacing: CGFloat = 20

    private func widths(_ total: CGFloat) -> [CGFloat] {
        var fixed: CGFloat = 0, weights: CGFloat = 0
        for column in columns {
            switch column { case .fixed(let w): fixed += w; case .flex(let w): weights += w }
        }
        let free = max(0, total - fixed - spacing * CGFloat(max(0, columns.count - 1)))
        return columns.map { column in
            switch column { case .fixed(let w): w; case .flex(let w): weights > 0 ? free * w / weights : 0 }
        }
    }

    /// Each cell's leading edge and width: its column (or columns) in order.
    private func frames(_ total: CGFloat, _ subviews: Subviews) -> [(x: CGFloat, width: CGFloat)] {
        let w = widths(total)
        var result: [(CGFloat, CGFloat)] = []
        var column = 0, x: CGFloat = 0
        for subview in subviews {
            guard column < w.count else { result.append((x, 0)); continue }
            let span = max(1, min(subview[RowColumnSpan.self], w.count - column))
            let width = w[column..<(column + span)].reduce(0, +) + spacing * CGFloat(span - 1)
            result.append((x, width))
            x += width + spacing
            column += span
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let total = proposal.width ?? 720
        let height = zip(subviews, frames(total, subviews))
            .map { $0.sizeThatFits(ProposedViewSize(width: $1.width, height: nil)).height }.max() ?? 0
        return CGSize(width: total, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(bounds.width, subviews)) {
            let size = subview.sizeThatFits(ProposedViewSize(width: frame.width, height: nil))
            subview.place(at: CGPoint(x: bounds.minX + frame.x, y: bounds.midY - size.height / 2),
                          proposal: ProposedViewSize(width: frame.width, height: size.height))
        }
    }
}

/// How many columns of `RowColumns` a cell takes (one by default).
struct RowColumnSpan: LayoutValueKey { static let defaultValue = 1 }
