import SwiftUI

/// A notice as a row of a grouped form (the extension pages): the verdict's symbol, a title and
/// what it means, and its actions at the trailing end. The form's own group draws the surface.
struct FormNotice<Actions: View>: View {
    let verdict: Verdict
    let icon: String
    let title: String
    let detail: String
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
            Image(systemName: icon).foregroundStyle(verdict.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(DS.bodyStrong)
                Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink2)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DS.inline)
            actions
        }
        .accessibilityElement(children: .contain)
    }
}
