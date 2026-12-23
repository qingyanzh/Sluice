import SluiceMenuKit
import SwiftUI

/// A reading people come for: its name over it, the number large, its unit smaller beside it.
/// One drawing for every page (the current rates, the tokens by kind, a quota left), so a figure
/// is never set at the size of the words around it.
struct StatFigure: View {
    /// `lead`: the activity page's one large figure; `reading`: the lesser ones beside it.
    enum Size {
        case hero, regular, lead, reading
        var number: Font {
            switch self {
            case .hero: DS.heroFigure
            case .regular: DS.statFigure
            case .lead: DS.leadFigure
            case .reading: DS.figure
            }
        }
        var unit: Font {
            switch self {
            case .hero: DS.usageLead
            case .regular: DS.statLabel.weight(.medium)
            case .lead: DS.usageLead
            case .reading: DS.statLabel
            }
        }
    }
    let label: String
    let value: String
    var size = Size.regular
    var tone: Color = DS.ink
    var alignment: HorizontalAlignment = .leading
    /// The larger figure it stands beside: this one takes that line's height and baseline, so the
    /// labels line up as well as the numbers.
    var beside: Size?

    var body: some View {
        VStack(alignment: alignment, spacing: size == .reading ? 0 : 4) {
            Text(verbatim: label).font(DS.statLabel).foregroundStyle(DS.ink2).lineLimit(1)
            ZStack(alignment: Alignment(horizontal: alignment, vertical: .lastTextBaseline)) {
                if let beside { Text(verbatim: "0").font(beside.number).hidden().accessibilityHidden(true) }
                FigureWithUnit(value: value, size: size, tone: tone)
            }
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
        let number = Text(verbatim: parts.number).font(size.number).foregroundStyle(empty ? DS.inkFaint : tone)
        let unit = Text(verbatim: parts.unit.isEmpty ? "" : "\u{2009}" + parts.unit)
            .font(size.unit).foregroundStyle(DS.ink2)
        Text("\(number)\(unit)" as LocalizedStringKey).lineLimit(1).fixedSize()
            .liveFigure(Double(parts.number.filter { $0.isNumber || $0 == "." }) ?? 0)
    }
}
