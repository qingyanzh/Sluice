import SluiceMenuKit
import SwiftUI

/// The activity page's exits, one block each: where it is and its part, the route, the apps
/// leaving through it by icon and name, then each thing out of the ordinary on a line of its own,
/// whole; its rate large at the right over its share of the traffic. Before 12-19 the success
/// rate, the setup time, a service's trouble and the apps shared one small line under the bar,
/// cut where it ran out (user: “信息显示残缺混杂 乱”).
struct ExitList: View {
    let model: ExitFlowModel
    @Binding var selection: ActivitySelection?
    let showConnections: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @PrivacySetting private var privacy

    static let markWidth: CGFloat = 32
    static let rateWidth: CGFloat = 128

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.exits.enumerated()), id: \.element.id) { index, exit in
                if index > 0 { Rectangle().fill(DS.hairline).frame(height: 1).padding(.leading, Self.markWidth + 24).padding(.trailing, 12) }
                row(exit)
            }
        }
        // Each block has its own room; the card's is not added to the first and the last.
        .padding(.horizontal, -12).padding(.vertical, -12)
    }

    private func row(_ exit: ExitFlowModel.Exit) -> some View {
        let selected = selection == .exit(exit.id)
        return HStack(alignment: .top, spacing: 12) {
            mark(exit).frame(width: Self.markWidth, height: 24, alignment: .center).allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: ExitReading.title(exit)).font(DS.usageLead).foregroundStyle(DS.ink).lineLimit(1)
                        if let role = ExitReading.role(exit) {
                            Text(verbatim: role).font(DS.statLabel).foregroundStyle(DS.ink2).lineLimit(1).fixedSize()
                        }
                    }
                    if let route = ExitReading.routeAndAddress(exit, privacy: privacy) {
                        Text(verbatim: route).font(DS.body).foregroundStyle(DS.ink2).monospacedDigit()
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .allowsHitTesting(false)
                apps(exit)
                exceptions(exit).allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 8) {
                FigureWithUnit(value: flowReading(exit.rateDown, exit.rateUp))
                ShareBar(fraction: share(exit))
            }
            .frame(width: Self.rateWidth, alignment: .trailing)
            .allowsHitTesting(false)
        }
        .padding(.horizontal, 12).padding(.vertical, 16)
        // The whole block chooses the exit; the apps in front of it choose themselves.
        .background {
            Button { pick(.exit(exit.id)) } label: {
                RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
                    .fill(selected ? SystemMark.selection(activeWindow: false) : .clear)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 4)
            .help(ExitReading.help(exit))
            .accessibilityLabel(ExitReading.spoken(exit, privacy: privacy))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    @ViewBuilder private func mark(_ exit: ExitFlowModel.Exit) -> some View {
        if let flag = ExitReading.flag(exit) {
            Text(verbatim: flag).font(DS.heroFigure)
        } else if let symbol = ExitReading.symbol(exit) {
            Image(systemName: symbol).font(DS.usageLead).foregroundStyle(DS.ink2).accessibilityHidden(true)
        }
    }

    /// The exit's rate against the busiest exit's: the longest bar is the one carrying most now.
    private func share(_ exit: ExitFlowModel.Exit) -> Double {
        let peak = model.exits.map(\.rate).max() ?? 0
        return peak > 0 ? Double(exit.rate) / Double(peak) : 0
    }

    /// The worst first, each with its sign and its words in full.
    @ViewBuilder private func exceptions(_ exit: ExitFlowModel.Exit) -> some View {
        let items = ExitReading.exceptions(exit).enumerated()
            .sorted { ($0.element.1.weight, $0.offset) < ($1.element.1.weight, $1.offset) }.map(\.element)
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: item.1.mark).font(DS.statLabel).foregroundStyle(item.1.color).frame(width: 16).accessibilityHidden(true)
                        Text(verbatim: item.0).font(DS.body).foregroundStyle(DS.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: apps

    /// As many of the apps as fit by icon and name, the rest as a count that opens the panel.
    @ViewBuilder private func apps(_ exit: ExitFlowModel.Exit) -> some View {
        let all = leaving(exit)
        if !all.named.isEmpty || all.folded > 0 {
            ViewThatFits(in: .horizontal) {
                ForEach((0...min(4, all.named.count)).reversed(), id: \.self) { shown in chips(all.named, shown: shown, folded: all.folded) }
            }
        }
    }

    private func chips(_ apps: [(app: ExitFlowModel.App, blocked: Bool)], shown: Int, folded: Int) -> some View {
        let more = apps.count - shown + folded
        return HStack(spacing: 12) {
            ForEach(apps.prefix(shown), id: \.app.id) { item in chip(item.app, blocked: item.blocked) }
            if more > 0 {
                Button { showConnections() } label: {
                    Text(verbatim: Localization.count("另 %lld 个", more)).font(DS.body).foregroundStyle(DS.ink2)
                }
                .buttonStyle(.plain).help(L("在面板中查看全部活动连接"))
            }
        }
        .fixedSize()
    }

    private func chip(_ app: ExitFlowModel.App, blocked: Bool) -> some View {
        let chosen = selection == .app(app.id)
        return Button { pick(.app(app.id)) } label: {
            HStack(spacing: 4) {
                Image(nsImage: AppNames.icon(app.id == ExitFlowModel.unknownApp ? nil : app.id)).resizable().interpolation(.high)
                    .frame(width: 18, height: 18)
                Text(verbatim: ExitApp.name(app)).font(DS.body).foregroundStyle(blocked ? Verdict.problem.color : DS.ink).underline(chosen)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(blocked ? L("已被出口守护拦截") : L("在检查器中查看此应用"))
    }

    private func leaving(_ exit: ExitFlowModel.Exit) -> (named: [(app: ExitFlowModel.App, blocked: Bool)], folded: Int) {
        let flows = model.flows.filter { $0.exit == exit.id }
        var named: [(app: ExitFlowModel.App, blocked: Bool)] = [], folded = 0
        for app in model.apps {
            let mine = flows.filter { $0.app == app.id }
            guard !mine.isEmpty else { continue }
            if app.folded > 0 { folded = max(1, exit.foldedApps) } else { named.append((app, mine.allSatisfy(\.blocked))) }
        }
        return (named, folded)
    }

    private func pick(_ item: ActivitySelection) {
        withAnimation(reduceMotion ? nil : DS.spring) { selection = selection == item ? nil : item }
    }
}
