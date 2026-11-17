import AppKit
import Charts
import ServiceManagement
import SwiftUI

struct RequestsView: View {
    @EnvironmentObject var core: Core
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
    /// table, the app and host sidebar, the detail panel and every action in both windows.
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
        HStack(spacing: 6) {
            Circle().fill(selected ? Color.white : Semantic.outbound(name).opacity(0.85))
                .frame(width: 6, height: 6)
            Text(subscriptionShortLabel(name)).font(DS.small)
                .foregroundStyle(selected ? .white : DS.ink)
                .lineLimit(1).truncationMode(.middle)
        }
        .appHelp(subscriptionNodeLabel(name))
    }
}

/// Compact destination and transfer summary beneath an application section.
struct RequestRow: View {
    let connection: Connection
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                RequestDestinationIcon(outbound: connection.outbound)
                VStack(alignment: .leading, spacing: 6) {
                    // Line 1: where it went (host strong, port quiet) and through what.
                    HStack(spacing: 8) {
                        let parts = RequestFacts.split(connection.target)
                        (Text(parts.host).font(DS.labelStrong).foregroundStyle(DS.ink)
                         + Text(parts.port.map { ":\($0)" } ?? "").font(DS.label).foregroundStyle(DS.ink3))
                            .lineLimit(1).truncationMode(.middle).appHelp(connection.target)
                        Spacer(minLength: 4)
                        OutboundTag(name: connection.outbound)
                    }
                    // Line 2: why (protocol and the rule that matched), then what it carried and when.
                    HStack(spacing: 8) {
                        ProtocolBadge(text: connection.proto)
                        RuleCell(type: connection.rule.split(separator: ",", maxSplits: 1).first.map(String.init) ?? connection.rule,
                                 value: connection.rule.split(separator: ",", maxSplits: 1).dropFirst().first.map(String.init) ?? "")
                            .font(DS.caption).foregroundStyle(DS.ink3)
                            .appHelp("匹配的规则：\(connection.rule)")
                        Spacer(minLength: 4)
                        // Fixed, right-aligned columns: figures line up row after row.
                        if let up = connection.up {
                            Label(formatBytes(Double(up)), systemImage: "arrow.up").labelStyle(TightLabelStyle())
                                .font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink2).lineLimit(1)
                                .frame(width: 74, alignment: .trailing)
                        }
                        if let down = connection.down {
                            Label(formatBytes(Double(down)), systemImage: "arrow.down").labelStyle(TightLabelStyle())
                                .font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink2).lineLimit(1)
                                .frame(width: 74, alignment: .trailing)
                        }
                        Text(connection.time).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                            .lineLimit(1).frame(width: 58, alignment: .trailing)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .rowHighlight(selected: selected, hovering: hovering, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.accent.opacity(0.3), lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .onHover { hovering = $0 }
    }
}

/// A symbol and its text 3 pt apart: the transfer figures in request rows.
struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) { configuration.icon.imageScale(.small); configuration.title }
    }
}

/// A network destination; colour follows the outbound, without IP-derived initials.
struct RequestDestinationIcon: View {
    var outbound = "DIRECT"
    var body: some View {
        let tone: Color? = outbound.uppercased().hasPrefix("REJECT") ? DS.fail : nil
        Image(systemName: "network")
            .font(DS.labelStrong)
            .foregroundStyle(tone ?? DS.ink2)
            .frame(width: 28, height: 28)
            .background((tone ?? .primary).opacity(tone == nil ? 0.07 : 0.12), in: RoundedRectangle(cornerRadius: 8.4, style: .continuous))
            .accessibilityLabel("网络目标")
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
        padding(.vertical, 12).padding(.leading, 16).padding(.trailing, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(AlertSurface(tone: tone))
    }
}





// MARK: rule
