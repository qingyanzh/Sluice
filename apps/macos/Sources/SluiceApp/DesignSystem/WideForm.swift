import SwiftUI

/// A settings-style page: the same `Section`s as `Form { … }.formStyle(.grouped)` (header, rows,
/// footer), each a white card on the grey page, in one column, centred and never past a readable
/// width (`DS.formMaxWidth`). A section with only a footer is a line of text on the page (the
/// page's one line at the top). Rows are the system's controls laid out as
/// a grouped form's: the title (and its description) at the left, the value or control at the right.
struct WideForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.wideGap) {
                ForEach(sections: content) { section in
                    WideSectionCard(section: section)
                }
            }
            .padding(.horizontal, DS.pageMargin).padding(.top, DS.cardPadding).padding(.bottom, DS.wideGap)
            .frame(maxWidth: DS.formMaxWidth)
            .frame(maxWidth: .infinity)
        }
        // A bare ScrollView gets no scroll edge under the toolbar (the activity page):
        // the system's own hard edge, as on the activity page and the grouped forms.
        .scrollEdgeEffectStyle(.hard, for: .top)
        .background(PageSurface())
        .pageScroll()
        .environment(\.onFormCard, true)
        .environment(\.formRows, true)
        .textFieldStyle(FormCardFieldStyle())
        .labeledContentStyle(WideRowLabeledContent())
        .toggleStyle(WideRowToggle())
        .themeButtons()
    }
}

/// The page's one line at the top: what is in effect now, then whose
/// settings these are, in the body face and the secondary ink, on the page, not in a card.
struct PageLead: View {
    let text: String
    var body: some View { Section {} footer: { Text(text).font(DS.body) } }
}

extension Core {
    /// The current profile's name as the pages say it.
    var profileTitle: String {
        activeProfileName ?? URL(fileURLWithPath: configPath).deletingPathExtension().lastPathComponent
    }

    /// The sentence every profile page ends its lead with.
    var profileScope: String { String(format: L("这些设置属于配置「%@」，切换配置时随之切换。"), profileTitle) }
}

extension DS {
    /// The space between a form's groups, and above the first.
    static let wideGap: CGFloat = 20
    /// Above and below a row's content in a form's card.
    static let formRowInset: CGFloat = 12
    /// From a page's card to its rows' words.
    static let formCardInset: CGFloat = 16
}

/// One group: its header, its rows in one white card with separators between them, its footer.
private struct WideSectionCard: View {
    let section: SectionConfiguration
    /// The inspector's and sheets' narrower cards (`CardFormStyle`).
    var compact = false

    var body: some View {
        let inset: CGFloat = compact ? 12 : DS.formCardInset
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            if !section.header.isEmpty {
                section.header
                    .font(DS.bodyStrong).foregroundStyle(DS.ink)
                    .padding(.horizontal, 4)
            }
            if !section.content.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(subviews: section.content) { row in
                        if row.id != section.content.first?.id {
                            // The rows' rule as faint as the card's edge (the system divider was
                            // darker than both).
                            Rectangle().fill(DS.hairline).frame(height: 1).padding(.horizontal, inset)
                        }
                        row
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, inset).padding(.vertical, compact ? 10 : DS.formRowInset)
                    }
                }
                .formCardSurface()
            }
            if !section.footer.isEmpty {
                section.footer
                    .font(DS.footnote).foregroundStyle(DS.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// `Form { … }.formStyle(.cards)`: the grouped form drawn as the settings pages are, white cards on
/// the light grey (`WideSectionCard`), for the inspector column and sheets. The system's grouped
/// form drew grey groups on white, the reverse of the pages beside it, so the window had both.
struct CardFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(sections: configuration.content) { section in
                    WideSectionCard(section: section, compact: true)
                }
            }
            .padding(12)
        }
        .scrollEdgeEffectStyle(.hard, for: .top)
        .background(CardFormBackground())
        .environment(\.onFormCard, true)
        .textFieldStyle(FormCardFieldStyle())
        .toggleStyle(WideRowToggle())
    }
}

extension EnvironmentValues {
    /// The form is in the window's inspector column, which draws its own background.
    @Entry var inInspectorColumn = false
}

/// Under a card form: the sheet's grey, or nothing in the inspector column, whose own background
/// (`InspectorSurface`) a grey here would cover.
private struct CardFormBackground: View {
    @Environment(\.inInspectorColumn) private var inColumn
    var body: some View { if !inColumn { DS.formPage } }
}

extension FormStyle where Self == CardFormStyle {
    /// White cards on the light grey, as `WideForm` (`CardFormStyle`).
    static var cards: CardFormStyle { CardFormStyle() }
}

/// A row as a grouped form lays it out: the title (and a description under it, the system's
/// second text) at the left, the value at the right in the secondary ink.
struct WideRowLabeledContent: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        // The value centred on the whole row, as the switches (`WideRowToggle`): on the title's
        // line a field and its copy button sat high beside a title with a description.
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                configuration.label.wideRowDescriptions()
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            // Values sit at the trailing edge by the row's layout; a text field's own words
            // (and its prompt) start at the leading edge, so a prompt never reads as a value.
            configuration.content.foregroundStyle(DS.ink2).multilineTextAlignment(.leading)
        }
    }
}

/// A switch as a grouped form lays it out: the title and description at the left, the switch at
/// the right.
struct WideRowToggle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    /// A switch that cannot be used says so in its words too, not only by its washed-out track
    /// (the guard's options read as broken with nothing guarded yet).
    private struct Row: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                configuration.label.wideRowDescriptions(enabled: enabled)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: configuration.$isOn).labelsHidden().sluiceSwitch()
        }
        }
    }
}

private extension View {
    /// The first text of a label is its title, in the title ink; the second and later are its
    /// description: footnote, ink2 (a row that cannot be used says so by its title in ink2; the
    /// system's tertiary label colour left its description unreadable). Each part gets
    /// its own colour here: a colour on the whole label sits nearer the texts than the one given
    /// to a part, and the descriptions read as black as the titles (Duet comparison).
    func wideRowDescriptions(enabled: Bool = true) -> some View {
        Group(subviews: self) { parts in
            ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                // Two inks, as Duet's rows (measured #262626 over #6B6B6B): the title's, and
                // ink2 under it. The system's secondary label colour (#929292 on the card) blurs at
                // the footnote size.
                if index == 0 { part.foregroundStyle(enabled ? DS.ink : DS.ink2) } else {
                    part.font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
        }
    }
}
