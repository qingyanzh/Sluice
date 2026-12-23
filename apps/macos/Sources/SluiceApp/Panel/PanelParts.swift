import SwiftUI

/// The line under a panel table, as Finder's status bar: what the list is or what is going on at
/// the left, how much it holds at the right.
struct PanelStatusLine<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: DS.gap) {
                HStack(spacing: DS.inline) { leading }
                Spacer(minLength: 0)
                HStack(spacing: DS.gap) { trailing }.layoutPriority(1)
            }
            .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2).lineLimit(1)
            .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
        }
    }
}
