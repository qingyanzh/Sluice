import SluiceMenuKit
import SwiftUI

/// A reading people come for: its name over it, the number large, its unit smaller beside it.
/// One drawing for every page (the current rates, the tokens by kind, a quota left), so a figure
/// is never set at the size of the words around it.
struct StatFigure: View {
    enum Size { case hero, regular }
    let label: String
    let value: String
    var size = Size.regular
    var tone: Color = DS.ink
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: 4) {
            Text(verbatim: label).font(DS.statLabel).foregroundStyle(DS.ink2).lineLimit(1)
            FigureWithUnit(value: value, size: size, tone: tone)
        }
        .accessibilityElement(children: .combine)
    }
}

/// “3.4 MB/s”, “227M”, “88%”: the number at the figure size, the unit after it in the label's.
struct FigureWithUnit: View {
    let value: String
    var size = StatFigure.Size.regular
    var tone: Color = DS.ink

    /// The number and its unit; no unit for a plain count or a “—”.
    static func split(_ value: String) -> (number: String, unit: String) {
        guard let last = value.lastIndex(where: \.isNumber) else { return (value, "") }
        let after = value.index(after: last)
        return (String(value[..<after]), value[after...].trimmingCharacters(in: .whitespaces))
    }

    var body: some View {
        let parts = Self.split(value)
        let empty = value == DisplayFormat.none
        let number = Text(verbatim: parts.number).font(size == .hero ? DS.heroFigure : DS.statFigure).foregroundStyle(empty ? DS.inkFaint : tone)
        let unit = Text(verbatim: parts.unit.isEmpty ? "" : "\u{2009}" + parts.unit)
            .font(size == .hero ? DS.usageLead : DS.statLabel.weight(.medium)).foregroundStyle(DS.ink2)
        Text("\(number)\(unit)" as LocalizedStringKey).lineLimit(1).fixedSize()
            .liveFigure(Double(parts.number.filter { $0.isNumber || $0 == "." }) ?? 0)
    }
}

/// A row's current rates, down and up side by side ("↓ 1.9 KB/s  ↑ 2.1 KB/s"), at the size of the
/// words around them: the number in the text ink, the arrow and unit secondary. Each reading keeps
/// the width of the widest one ("↓ 999.9 KB/s"), so the readings of rows one under another line
/// up and do not move as the figures change (user 12-19: one large bold figure, the larger of the
/// two only, read too heavy). A quiet row is one faint "—".
struct RatePair: View {
    let down: UInt64
    let up: UInt64

    static var readingWidth: CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        return ceil(("↓ 999.9 KB/s" as NSString).size(withAttributes: [.font: font]).width) + 2
    }

    var body: some View {
        if down == 0 && up == 0 {
            Text(verbatim: DisplayFormat.none).font(DS.body).foregroundStyle(DS.inkFaint)
                .accessibilityLabel(Text("无流量"))
        } else {
            HStack(spacing: DS.inline) {
                reading("↓", down)
                reading("↑", up)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func reading(_ arrow: String, _ bytes: UInt64) -> some View {
        let parts = FigureWithUnit.split(DisplayFormat.rate(Double(bytes)))
        let number = Text(verbatim: parts.number).foregroundStyle(DS.ink)
        let rest = Text(verbatim: parts.unit.isEmpty ? "" : "\u{2009}" + parts.unit).foregroundStyle(DS.ink2)
        return Text("\(Text(verbatim: arrow + " ").foregroundStyle(DS.ink2))\(number)\(rest)" as LocalizedStringKey)
            .font(DS.body).monospacedDigit().lineLimit(1)
            .frame(width: Self.readingWidth, alignment: .trailing)
    }
}
