import SwiftUI

/// A settings-style page (visual direction, `docs/design-system.md`, 12-17): the same `Section`s
/// as `Form { … }.formStyle(.grouped)` (header, rows, footer), each a white card on the grey
/// page, in one column across the window. The window's own width is capped
/// (`DS.windowMaxWidth`), so the column never grows past a readable width; there is no second
/// column (user 12-17: “如果两列乱的话 就限制一列”). A section with only a footer is a line of
/// text on the page (the page's one line at the top). Rows are the system's controls laid out as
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
            .padding(.horizontal, DS.gutter).padding(.vertical, DS.wideGap)
        }
        // A bare ScrollView gets no scroll edge under the toolbar (VM 12-10, the activity page):
        // the system's own hard edge, as on the activity page and the grouped forms.
        .scrollEdgeEffectStyle(.hard, for: .top)
        .background(DS.formPage)
        .pageScroll()
        .environment(\.onFormCard, true)
        .textFieldStyle(FormCardFieldStyle())
        .labeledContentStyle(WideRowLabeledContent())
        .toggleStyle(WideRowToggle())
        .themeButtons()
    }
}

/// The page's one line at the top (visual direction 3): what is in effect now, then whose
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
}

/// One group: its header, its rows in one white card with separators between them, its footer.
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
                            Divider().padding(.horizontal, 16)
                        }
                        row
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.vertical, 12)
                    }
                }
                .background(DS.formCard, in: RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: DS.radius, style: .continuous).strokeBorder(DS.hairline))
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

/// A row as a grouped form lays it out: the title (and a description under it, the system's
/// second text) at the left, the value at the right in the secondary ink.
struct WideRowLabeledContent: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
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
    /// (VM 12-15: the guard's options read as broken with nothing guarded yet).
    private struct Row: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                configuration.label.wideRowDescriptions(enabled: enabled)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: configuration.$isOn).labelsHidden().toggleStyle(.switch)
        }
        }
    }
}

private extension View {
    /// The first text of a label is its title, in the title ink; the second and later are its
    /// description: footnote, ink2 (a row that cannot be used says so by its title in ink2; the
    /// system's tertiary label colour left its description unreadable). Each part gets
    /// its own colour here: a colour on the whole label sits nearer the texts than the one given
    /// to a part, and the descriptions read as black as the titles (Duet comparison, 12-17).
    func wideRowDescriptions(enabled: Bool = true) -> some View {
        Group(subviews: self) { parts in
            ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                // Two inks, as Duet's rows (12-17, measured #262626 over #6B6B6B): the title's, and
                // ink2 under it. The system's secondary label colour (#929292 on the card) blurs at
                // the footnote size.
                if index == 0 { part.foregroundStyle(enabled ? DS.ink : DS.ink2) } else {
                    part.font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
        }
    }
}
