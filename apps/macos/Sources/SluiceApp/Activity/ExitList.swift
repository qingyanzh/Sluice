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
    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    @AppStorage("activity.flow.pinned") private var pinnedRaw = ""
    @AppStorage("activity.flow.hidden") private var hiddenRaw = ""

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

    /// An exit nothing goes through and nothing is wrong with: kept in its place, faded, so the
    /// list does not jump as traffic comes and goes (review 12-19; leaving it out moved the rest).
    private func idle(_ exit: ExitFlowModel.Exit) -> Bool {
        let apps = leaving(exit)
        return exit.rate == 0 && apps.named.isEmpty && apps.folded == 0 && exit.blocked == 0
            && ExitReading.exceptions(exit).isEmpty && selection != .exit(exit.id)
    }

    private func row(_ exit: ExitFlowModel.Exit) -> some View {
        let selected = selection == .exit(exit.id)
        // Two lines an exit (user 12-19: “为什么要叠这么多行”): where it is, its route and its rate;
        // then the apps leaving through it, anything out of the ordinary at the end of that line.
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            mark(exit).frame(width: Self.markWidth, alignment: .center).allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: ExitReading.title(exit)).font(DS.usageLead).foregroundStyle(DS.ink).lineLimit(1).fixedSize()
                    if let role = ExitReading.role(exit) {
                        Text(verbatim: role).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).fixedSize()
                    }
                    // The route with its address where it fits, the route alone where it does not
                    // (cut in the middle, the address read “…8.51.100.24”); the address is the inspector's.
                    if let route = ExitReading.routeAndAddress(exit, privacy: privacy) {
                        ViewThatFits(in: .horizontal) {
                            Text(verbatim: route).lineLimit(1).fixedSize()
                            if let short = ExitReading.route(exit) { Text(verbatim: short).lineLimit(1).truncationMode(.tail) }
                        }
                        .font(DS.body).foregroundStyle(DS.ink2).monospacedDigit()
                    }
                    Spacer(minLength: 12)
                    FigureWithUnit(value: flowReading(exit.rateDown, exit.rateUp)).fixedSize()
                }
                .allowsHitTesting(false)
                HStack(alignment: .center, spacing: 16) {
                    apps(exit)
                    exceptions(exit).allowsHitTesting(false)
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .opacity(idle(exit) ? 0.5 : 1)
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
        .contextMenu(exit.id == ExitFlowModel.foldedExitsID ? nil : ContextMenu { exitMenu(exit) })
    }

    /// The exit's actions, as before 12-19's rework dropped them.
    @ViewBuilder private func exitMenu(_ exit: ExitFlowModel.Exit) -> some View {
        // One copy rule (`PrivacyDisplay`): a hidden kind is not copied, the item says why.
        if let ip = exit.ip {
            if privacy.isHidden(.exitIP) { Button(L("拷贝出口 IP（出口 IP 已隐藏）")) {}.disabled(true) }
            else { Button(L("拷贝出口 IP")) { copyText(ip) } }
        }
        if exit.isDefault {
            Button(L("重新检测出口")) { Task { await core.refreshIPInfo(force: true) } }
        }
        Button(L("在面板中查看连接")) { showConnections() }
        if case .guarded = exit.kind {
            Divider()
            Button(L("打开出口守护")) { core.requestedPane = .egressGuard }
        }
        if exit.id != ExitFlowModel.directID {
            Button(L("在策略页打开")) { core.requestedPane = .policy }
        }
    }

    @ViewBuilder private func appMenu(_ app: ExitFlowModel.App) -> some View {
        Button(L("在面板中查看连接")) { showConnections() }
        if app.guarded {
            Button(L("打开出口守护")) { core.requestedPane = .egressGuard }
        } else if app.id != ExitFlowModel.unknownApp {
            Divider()
            let pinned = ActivityExitFlowSection.set(pinnedRaw).contains(app.id)
            Button(pinned ? L("取消始终显示") : L("始终显示")) {
                ActivityExitFlowSection.toggle(app.id, in: &pinnedRaw)
                var hidden = ActivityExitFlowSection.set(hiddenRaw); hidden.remove(app.id)
                hiddenRaw = hidden.sorted().joined(separator: "\n")
            }
            Button(L("不再显示")) {
                var hidden = ActivityExitFlowSection.set(hiddenRaw); hidden.insert(app.id)
                hiddenRaw = hidden.sorted().joined(separator: "\n")
                var pinned = ActivityExitFlowSection.set(pinnedRaw); pinned.remove(app.id)
                pinnedRaw = pinned.sorted().joined(separator: "\n")
            }
        }
    }

    @ViewBuilder private func mark(_ exit: ExitFlowModel.Exit) -> some View {
        if let flag = ExitReading.flag(exit) {
            Text(verbatim: flag).font(DS.heroFigure)
        } else if let symbol = ExitReading.symbol(exit) {
            Image(systemName: symbol).font(DS.usageLead).foregroundStyle(DS.ink2).accessibilityHidden(true)
        }
    }

    /// The worst first, each with its sign and its words in full.
    @ViewBuilder private func exceptions(_ exit: ExitFlowModel.Exit) -> some View {
        let items = ExitReading.exceptions(exit).enumerated()
            .sorted { ($0.element.1.weight, $0.offset) < ($1.element.1.weight, $1.offset) }.map(\.element)
        if !items.isEmpty {
            HStack(spacing: 12) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 4) {
                        Image(systemName: item.1.mark).font(DS.footnote).foregroundStyle(item.1.fill).accessibilityHidden(true)
                        Text(verbatim: item.0).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                    .fixedSize()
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
        .contextMenu { appMenu(app) }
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
