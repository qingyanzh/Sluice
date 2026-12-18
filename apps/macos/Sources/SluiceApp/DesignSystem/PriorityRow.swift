import SwiftUI

/// A one-line row whose pieces stay by rank, not by place: the highest ranks keep their room,
/// a piece that does not fit is left out whole (never cut to “2” or a lone “·”), and the one
/// piece marked `Shrinks` (a name) gives way down to `nameMinimum` but never vanishes. Pieces
/// are drawn in their written order. The nodes page's source rows use it (VM rounds 13–15).
struct PriorityRow: Layout {
    var spacing: CGFloat = 8
    /// The least a shrinking piece (the name) keeps, or its whole width when that is less.
    static let nameMinimum: CGFloat = 120

    /// Higher stays first.
    struct Rank: LayoutValueKey { static let defaultValue = 0 }
    /// Cut (in the middle) rather than left out.
    struct Shrinks: LayoutValueKey { static let defaultValue = false }

    /// The rank at which a shrinking piece takes back its whole width (`Rank` order): above the
    /// figures, below the health word and the expiry, so a name is cut only for those.
    struct Grows: LayoutValueKey { static let defaultValue = 0 }

    /// The width each piece gets, nil for one left out. `ideals` in written order; `width` nil
    /// places every piece at its ideal width. A shrinking piece first gets `nameMinimum`, then the
    /// rest of its width at `grows`.
    static func plan(ideals: [CGFloat], ranks: [Int], shrinks: [Bool], grows: [Int]? = nil, width: CGFloat?, spacing: CGFloat) -> [CGFloat?] {
        guard let width else { return ideals.map { $0 } }
        let grows = grows ?? ranks.map { _ in Int.min }
        var widths = [CGFloat?](repeating: nil, count: ideals.count)
        var used: CGFloat = 0
        // Each piece, and each shrinking piece's growth, in rank order.
        enum Step { case place(Int), grow(Int) }
        var steps: [(rank: Int, order: Int, step: Step)] = ideals.indices.map { (ranks[$0], $0, .place($0)) }
        steps += ideals.indices.filter { shrinks[$0] }.map { (grows[$0], $0, .grow($0)) }
        steps.sort { $0.rank != $1.rank ? $0.rank > $1.rank : $0.order < $1.order }
        var dropping = false
        for (_, _, step) in steps {
            switch step {
            case .place(let index):
                let need = shrinks[index] ? min(ideals[index], nameMinimum) : ideals[index]
                let gap = used > 0 ? spacing : 0
                // The shrinking piece is always kept, at its minimum if need be; once one piece is
                // left out, every lower one is too (a later figure never stands without the earlier).
                guard shrinks[index] || (!dropping && used + gap + need <= width + 0.5) else { dropping = true; continue }
                widths[index] = need
                used += gap + need
            case .grow(let index):
                guard let given = widths[index] else { continue }
                let extra = max(0, min(ideals[index] - given, width - used))
                widths[index] = given + extra
                used += extra
            }
        }
        return widths
    }

    private func plan(_ proposal: ProposedViewSize, _ subviews: Subviews) -> [CGFloat?] {
        Self.plan(ideals: subviews.map { $0.sizeThatFits(.unspecified).width.rounded(.up) },
                  ranks: subviews.map { $0[Rank.self] }, shrinks: subviews.map { $0[Shrinks.self] }, grows: subviews.map { $0[Grows.self] },
                  width: proposal.width, spacing: spacing)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let widths = plan(proposal, subviews)
        let shown = zip(subviews, widths).compactMap { view, width in width.map { (view, $0) } }
        let natural = shown.reduce(0) { $0 + $1.1 } + spacing * CGFloat(max(0, shown.count - 1))
        let height = shown.map { $0.0.sizeThatFits(ProposedViewSize(width: $0.1, height: proposal.height)).height }.max() ?? 0
        return CGSize(width: proposal.width ?? natural, height: proposal.height ?? height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = plan(ProposedViewSize(width: bounds.width, height: bounds.height), subviews)
        var x = bounds.minX
        for (view, width) in zip(subviews, widths) {
            guard let width else {
                // Left out: placed outside the row, which clips it.
                view.place(at: CGPoint(x: bounds.maxX + 10_000, y: bounds.midY), anchor: .leading, proposal: .zero)
                continue
            }
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

extension PriorityRow {
    /// A figure after another, “· 2027年1月到期”: the dot with the row's own spacing on both
    /// sides (VM round 16: a space after the dot and the row's 8 pt before it read “3 个节点 ·2027…”),
    /// dot and words one piece, so neither is shown without the other.
    struct Piece: View {
        let text: String
        var separated = true
        var body: some View {
            HStack(spacing: DS.inline) {
                if separated { Text(verbatim: "·") }
                Text(verbatim: text)
            }
            .font(DS.body).monospacedDigit().cellForeground(DS.ink2)
            .lineLimit(1).fixedSize()
        }
    }
}
