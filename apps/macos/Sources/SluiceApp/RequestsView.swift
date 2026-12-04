import AppKit
import SwiftUI

struct RequestsView: View {
    @Environment(Core.self) var core
    @State private var activity = E2ELaunch.current?.destination == "requests-active"

    /// Which outbounds to show.
    enum OutboundKind: Hashable { case all, proxy, direct, reject
        func admits(_ outbound: String) -> Bool {
            switch self {
            case .all: true
            case .proxy: outbound != "DIRECT" && outbound != "REJECT"
            case .direct: outbound == "DIRECT"
            case .reject: outbound == "REJECT"
            }
        }
    }

    /// The panel's request view, with the page's own header: one design for requests, with the
    /// table, the app and host sidebar, the inspector and every action in both windows.
    var body: some View {
        DashboardRequestsView(active: activity, mode: $activity).id(activity)
    }
}

/// The one outbound label, the same on every page (rules, requests, the dashboard, details):
/// a small dot in the route's colour (`Semantic.outbound`: DIRECT teal, REJECT red, proxies
/// sapphire) and the short name in regular 13 pt ink. Never bold: the name is a value in the
/// row, not its title. In a selected row both turn white.
struct OutboundTag: View {
    let name: String
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        let selected = prominence == .increased
        HStack(spacing: 8) {
            Circle().fill(selected ? Color.white : Semantic.outbound(name).opacity(0.85))
                .frame(width: 6, height: 6)
            // Node and group names are not cut in the middle (design-system.md 6.7); a column too
            // narrow for them hides first.
            Text(subscriptionShortLabel(name)).font(DS.body)
                .foregroundStyle(selected ? .white : DS.ink)
                .lineLimit(1).truncationMode(.tail)
        }
        .appHelp(subscriptionNodeLabel(name))
    }
}


extension View {

    /// Reports whether a scroll view is scrolled to (within a few points of) its end (macOS 15+).
    @ViewBuilder func onScrollAtBottomChange(_ action: @escaping (Bool) -> Void) -> some View {
        if #available(macOS 15, *) {
            onScrollGeometryChange(for: Bool.self) { g in
                g.contentSize.height > g.containerSize.height
                    && g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 8
            } action: { _, bottom in action(bottom) }
        } else { self }
    }
}

extension View {
    /// A pop-up or button that fills its row. On macOS 26 system controls keep their intrinsic
    /// width inside a wider frame, so they are asked to size flexibly.
    @ViewBuilder func flexibleWidth() -> some View {
        if #available(macOS 26, *) { buttonSizing(.flexible).frame(maxWidth: .infinity) } else { frame(maxWidth: .infinity) }
    }

    /// A page-level alert: the content on the one alert surface (error, warning or info tone).
    func alertCard(tone: Color) -> some View {
        padding(.vertical, 12).padding(.leading, 12).padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(AlertSurface(tone: tone))
    }
}
