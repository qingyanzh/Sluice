import SluiceMenuKit
import SwiftUI

// The activity page's cards (docs/design/activity/README.md): the settings pages' white card on
// the grey page, its rows running to its edges.

extension View {
    /// A card whose rows reach its edges: a selected first or last row keeps the card's corners.
    /// It asks for no width of its own (`minWidth: 0`): the exits' columns are fixed for the width
    /// the page last had, and as the card's minimum they held the window's page column at that
    /// width when the next page opened the inspector, its content under the sidebar.
    func activityCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .background { GeometryReader { Color.clear.preference(key: ActivityCardWidth.self, value: $0.size.width) } }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
            .formCardSurface()
    }
}

extension EnvironmentValues {
    /// What the page gives each card, measured on the page itself: a card measured on its own
    /// content kept the columns of a wider page, and they kept every card wide.
    @Entry var activityCardWidth: CGFloat = 0
}

/// What the content of the page's widest card takes: more than the page gives is cut at the card's
/// edge (`ActivityTrafficTests` holds it to the page's narrowest).
struct ActivityCardWidth: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A card's first line: its title, what the title counts, then the controls that act on the card
/// alone and the page or panel view that holds the rest.
struct ActivityCardHead<Controls: View>: View {
    let title: String
    var note = ""
    var link: (title: String, open: () -> Void)?
    @ViewBuilder var controls: Controls

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: title).font(DS.heading).foregroundStyle(DS.ink).lineLimit(1).fixedSize()
            Text(verbatim: note).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit().lineLimit(1)
            Spacer(minLength: 8)
            controls
            if let link {
                Button(action: link.open) { Text(verbatim: link.title + " ›") }.inlineLink().fixedSize()
            }
        }
        .padding(.horizontal, DS.cardPadding).padding(.top, 12).padding(.bottom, 8)
    }
}

extension ActivityCardHead where Controls == EmptyView {
    init(title: String, note: String = "", link: (title: String, open: () -> Void)? = nil) {
        self.init(title: title, note: note, link: link) { EmptyView() }
    }
}

/// The hairline between a card's rows.
struct CardLine: View {
    var body: some View { Rectangle().fill(DS.hairline).frame(height: 1) }
}

/// An app's icon in a row.
struct ActivityAppIcon: View {
    let app: String?
    static let size: CGFloat = 20
    var body: some View {
        let icon = AppNames.icon(app == ExitFlowModel.unknownApp ? nil : app)
        Group {
            // Here an icon stands alone (its name is on hover, or in a column of names): one the Mac
            // does not know is an outline, not an empty place.
            if icon === AppNames.unknownIcon {
                Image(systemName: "app.dashed").resizable().scaledToFit().foregroundStyle(DS.ink2).padding(2)
            } else {
                Image(nsImage: icon).resizable().interpolation(.high)
            }
        }
        .frame(width: Self.size, height: Self.size)
    }
}
