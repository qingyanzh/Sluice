import SwiftUI

/// A settings-style page that uses the window's width (12-12, user: “为什么要限制宽度”): the
/// system's grouped form caps its content at about 630 pt, which left wide windows mostly empty.
/// It takes the same `Section`s (header, rows, footer) as `Form { … }.formStyle(.grouped)` and draws
/// each as a grouped card across the page; on a wide page the groups sit in two columns, in order,
/// each placed under the shorter column; a group marked `.wideSection()` spans both (charts,
/// tables, the page's conclusion). Rows are the system's controls laid out as a grouped form's:
/// the title (and its description) at the left, the value or control at the right.
struct WideForm<Content: View>: View {
    /// Below this content width there is one column.
    var twoColumnsFrom: CGFloat = 900
    @ViewBuilder var content: Content
    @State private var width: CGFloat = 0

    var body: some View {
        ScrollView {
            WideSectionsLayout(columns: width >= twoColumnsFrom ? 2 : 1, spacing: DS.wideGap) {
                ForEach(sections: content) { section in
                    WideSectionCard(section: section)
                }
            }
            .padding(.horizontal, DS.gutter).padding(.vertical, DS.wideGap)
            .onGeometryChange(for: CGFloat.self) { $0.size.width - 2 * DS.gutter } action: { width = $0 }
        }
        // A bare ScrollView gets no scroll edge under the toolbar (VM 12-10, the activity page):
        // the system's own hard edge, as on the activity page and the grouped forms.
        .scrollEdgeEffectStyle(.hard, for: .top)
        .pageScroll()
        .labeledContentStyle(WideRowLabeledContent())
        .toggleStyle(WideRowToggle())
        .themeButtons()
    }
}

extension DS {
    /// The space between a wide form's groups, and above the first.
    static let wideGap: CGFloat = 20
}

private struct WideSpan: LayoutValueKey { static let defaultValue = false }

extension View {
    /// The group spans both columns of a `WideForm` (a chart, a table, the conclusion).
    func wideSection() -> some View { containerValue(\.wideSpan, true) }
}

extension ContainerValues {
    @Entry var wideSpan = false
}

/// One group: its header, its rows in one card with separators between them, its footer.
private struct WideSectionCard: View {
    let section: SectionConfiguration

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !section.header.isEmpty {
                section.header
                    .font(DS.bodyStrong).foregroundStyle(DS.ink)
                    .padding(.horizontal, 4)
            }
            if !section.content.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(subviews: section.content) { row in
                        if row.id != section.content.first?.id {
                            Divider().padding(.leading, 12)
                        }
                        row
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                }
                .background(Color(nsColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
            }
            if !section.footer.isEmpty {
                section.footer
                    .font(DS.footnote).foregroundStyle(DS.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .layoutValue(key: WideSpan.self, value: section.containerValues.wideSpan)
    }
}

/// The groups in one or two columns: each group goes under the shorter column, so the columns
/// stay even and the reading order is kept top to bottom; a spanning group starts below both.
private struct WideSectionsLayout: Layout {
    let columns: Int
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 600
        return CGSize(width: width, height: frames(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placed = frames(width: bounds.width, subviews: subviews)
        for (index, frame) in placed.frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                  proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], height: CGFloat) {
        let count = max(1, columns)
        let column = (width - spacing * CGFloat(count - 1)) / CGFloat(count)
        var tops = Array(repeating: CGFloat(0), count: count)
        var out: [CGRect] = []
        for view in subviews {
            if count == 1 || view[WideSpan.self] {
                let top = tops.max() ?? 0
                let height = view.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
                out.append(CGRect(x: 0, y: top, width: width, height: height))
                tops = Array(repeating: top + height + spacing, count: count)
            } else {
                let index = tops.firstIndex(of: tops.min() ?? 0) ?? 0
                let height = view.sizeThatFits(ProposedViewSize(width: column, height: nil)).height
                out.append(CGRect(x: CGFloat(index) * (column + spacing), y: tops[index], width: column, height: height))
                tops[index] += height + spacing
            }
        }
        return (out, max(0, (tops.max() ?? 0) - spacing))
    }
}

/// A row as a grouped form lays it out: the title (and a description under it, the system's
/// second text) at the left, the value at the right in the secondary ink.
struct WideRowLabeledContent: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                configuration.label
                    .foregroundStyle(DS.ink)
                    .wideRowDescriptions()
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            configuration.content.foregroundStyle(DS.ink2).multilineTextAlignment(.trailing)
        }
    }
}

/// A switch as a grouped form lays it out: the title and description at the left, the switch at
/// the right.
struct WideRowToggle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                configuration.label.foregroundStyle(DS.ink).wideRowDescriptions()
            }
            Spacer(minLength: 8)
            Toggle("", isOn: configuration.$isOn).labelsHidden().toggleStyle(.switch)
        }
    }
}

private extension View {
    /// The second and later texts of a label are its description: footnote, secondary ink.
    func wideRowDescriptions() -> some View {
        Group(subviews: self) { parts in
            ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                if index == 0 { part } else { part.font(DS.footnote).foregroundStyle(DS.ink2) }
            }
        }
    }
}
