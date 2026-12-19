import SluiceMenuKit
import SwiftUI

// The activity page laid out as Claude's Settings › Usage (the owner's reference, 12-18), by its
// measured values, not by impression: a white surface with no cards and no rules between rows;
// one sentence that says what is in effect, a quiet button under it, one hairline; then rows of
// three columns, a name over a grey second line, a long thin bar with a small note under it, the
// value at the right in grey; sections apart by space, their titles bold with one grey line.
// Measured on the reference (2x screenshot, points): rows 46 apart, name and second line 13,
// the note 11, the bar 5 tall and rounded, the name column 143 of a 468 panel, the value column
// right-aligned, sections about 50 apart, the lead 15.

enum UsageMetrics {
    /// The name column (the reference's 143 pt, wider for Chinese routes).
    static let nameWidth: CGFloat = 210
    /// The value column, right-aligned.
    static let valueWidth: CGFloat = 120
    static let barHeight: CGFloat = 5
}

/// One row: the name and its second line, the bar and its note, the value.
struct UsageRow: View {
    let title: Text
    var detail: Text? = nil
    /// The bar's filled share, 0–1; nil draws no bar (a row of facts).
    var fraction: Double? = nil
    var note: Text? = nil
    let value: Text
    /// The row's own width, measured: a narrow page (a 900 pt window beside the inspector) gives
    /// the bar its room from the columns.
    @State private var narrow = false
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                title.font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                if let detail {
                    // Two lines on a narrow page rather than an address cut in its middle.
                    detail.font(DS.body).foregroundStyle(DS.ink2).lineLimit(narrow ? 2 : 1).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(width: narrow ? 140 : UsageMetrics.nameWidth, alignment: .leading)
            // The reference's gap between the names and the bars.
            .padding(.trailing, narrow ? 16 : 24)
            VStack(alignment: .leading, spacing: 4) {
                if let fraction {
                    UsageBar(fraction: fraction)
                }
                if let note {
                    note.font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(narrow ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // The bar level with the middle of the name's line, as the reference's.
            .padding(.top, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            // The value is never cut: it takes the room it needs past its column.
            value.font(DS.body).foregroundStyle(DS.ink2).monospacedDigit().lineLimit(1)
                .fixedSize()
                .padding(.top, 2).padding(.leading, 12)
                .frame(minWidth: UsageMetrics.valueWidth, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onGeometryChange(for: Bool.self) { $0.size.width < 560 } action: { narrow = $0 }
    }
}

/// The reference's bar: 5 pt, fully rounded, a pale track and the theme blue.
struct UsageBar: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geometry in
            Capsule().fill(DS.usageTrack)
                .overlay(alignment: .leading) {
                    let share = min(1, max(0, fraction))
                    if share > 0 {
                        Capsule().fill(AccentRole.progress.color)
                            .frame(width: max(UsageMetrics.barHeight, geometry.size.width * share))
                    }
                }
        }
        .frame(height: UsageMetrics.barHeight)
        .animation(.easeOut(duration: 0.2), value: fraction)
        .accessibilityHidden(true)
    }
}

/// A white card on the grey page, as the settings pages' groups (12-18: the usage page's rows in
/// the cards of the versions before).
struct UsageCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.formCard, in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
    }
}

/// A titled card: bold title, its rows; with nothing to list, why, on the title's own line.
struct UsageSection<Content: View>: View {
    let title: String
    var empty: String? = nil
    var action: (String, () -> Void)? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: title).font(DS.usageLead).foregroundStyle(DS.ink)
                if let empty { Text(verbatim: empty).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true) }
                Spacer(minLength: 8)
                if let action {
                    Button(action.0, action: action.1).buttonStyle(.plain).font(DS.footnote).foregroundStyle(AccentRole.link.color)
                }
            }
            if empty == nil { VStack(alignment: .leading, spacing: 8) { content } }
        }
        .modifier(UsageCard())
    }
}
