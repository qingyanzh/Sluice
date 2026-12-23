import SluiceMenuKit
import SwiftUI

/// The columns of the activity page's exits for a card's width: every row and the header read the
/// same measures, so they line up without a table's own chrome.
struct ExitColumns: Equatable {
    /// Latency, this run's traffic and the header line show; under it they are the inspector's.
    let full: Bool
    /// The apps' names beside their icons.
    let named: Bool
    let line: CGFloat
    let apps: CGFloat
    let share: CGFloat

    static let gap: CGFloat = 12
    static let flag: CGFloat = 28
    static let latency: CGFloat = 56
    static let total: CGFloat = 64
    static let speed: CGFloat = 92
    /// Three icons and the room between them.
    static let icons: CGFloat = 68
    static let fullWidth: CGFloat = 700
    static let namedWidth: CGFloat = 820

    init(card width: CGFloat) {
        let inner = width - DS.cardPadding * 2
        full = width >= Self.fullWidth
        named = width >= Self.namedWidth
        guard full else {
            share = 64; apps = Self.icons
            line = max(0, inner - Self.flag - apps - share - Self.speed - Self.gap * 4)
            return
        }
        let room = inner - Self.flag - Self.latency - Self.total - Self.speed - Self.gap * 6
        share = max(104, (room * 0.24).rounded(.down))
        if named {
            // “United States” and its tag.
            line = max(150, (room * 0.27).rounded(.down))
            apps = room - line - share
        } else {
            apps = Self.icons
            line = room - apps - share
        }
    }

    /// What a row takes: the card's width less its padding.
    var width: CGFloat {
        Self.flag + line + apps + share + Self.speed + (full ? Self.latency + Self.total + Self.gap * 6 : Self.gap * 4)
    }
}

/// The activity page's exits, one line each: where it is and its route, the apps leaving through
/// it, its latency, what it carried this run, its share of the download and its rates. The
/// address, the rules and the records are the inspector's.
struct ExitList: View {
    let model: ExitFlowModel
    let stats: TrafficStats?
    @Binding var selection: ActivitySelection?
    /// Only what matches is listed (the page's search); empty lists everything.
    var filter = ""
    let showConnections: () -> Void
    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    @AppStorage("activity.flow.pinned") private var pinnedRaw = ""
    @AppStorage("activity.flow.hidden") private var hiddenRaw = ""
    @Environment(\.activityCardWidth) private var width

    static let rowHeight: CGFloat = 56

    var body: some View {
        let columns = ExitColumns(card: width)
        let shown = model.exits.filter { ExitReading.matches($0, apps: leaving($0).named.map(\.app), filter: filter) }
        let down = model.exits.reduce(UInt64(0)) { $0 &+ $1.rateDown }
        let latencies = core.latencyLookup
        VStack(alignment: .leading, spacing: 0) {
            if columns.full, !shown.isEmpty { header(columns) }
            ForEach(shown) { exit in
                CardLine().padding(.horizontal, DS.cardPadding)
                row(exit, columns: columns, down: down, latencies: latencies)
            }
            if shown.isEmpty {
                Text(verbatim: String(format: L("没有与“%@”匹配的出口"), filter)).font(DS.body).foregroundStyle(DS.ink2)
                    .frame(maxWidth: .infinity, minHeight: Self.rowHeight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func header(_ columns: ExitColumns) -> some View {
        HStack(spacing: ExitColumns.gap) {
            Color.clear.frame(width: ExitColumns.flag, height: 1)
            Text("线路").frame(width: columns.line, alignment: .leading)
            Text(verbatim: Localization.isEnglish ? "Apps" : "应用").frame(width: columns.apps, alignment: .leading)
            Text("延迟").frame(width: ExitColumns.latency, alignment: .trailing)
            Text("本次").frame(width: ExitColumns.total, alignment: .trailing)
            Text("下载占比").frame(width: columns.share, alignment: .leading)
            Text("速度").frame(width: ExitColumns.speed, alignment: .trailing)
        }
        .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
        .padding(.horizontal, DS.cardPadding).padding(.bottom, 4)
        .accessibilityHidden(true)
    }

    /// An exit nothing goes through and nothing is wrong with: kept in its place, its figures and
    /// bar faded (its name is still what one looks for), so the
    /// list does not jump as traffic comes and goes (leaving it out moved the rest).
    private func idle(_ exit: ExitFlowModel.Exit) -> Bool {
        let apps = leaving(exit)
        return exit.rate == 0 && apps.named.isEmpty && apps.folded == 0 && exit.blocked == 0
            && ExitReading.exceptions(exit).isEmpty && selection != .exit(exit.id)
    }

    private func row(_ exit: ExitFlowModel.Exit, columns: ExitColumns, down: UInt64, latencies: PolicyLatencyLookup) -> some View {
        let selected = selection == .exit(exit.id)
        let share = down > 0 ? Double(exit.rateDown) / Double(down) : 0
        // Another exit is chosen: its share alone is in the accent, as its part of the chart is.
        let tint = if case .exit(let id)? = selection, id != exit.id { DS.chartRest } else { AccentRole.progress.color }
        return HStack(spacing: ExitColumns.gap) {
            mark(exit).frame(width: ExitColumns.flag).allowsHitTesting(false)
            name(exit).frame(width: columns.line, alignment: .leading).allowsHitTesting(false)
            apps(exit, columns: columns).frame(width: columns.apps, alignment: columns.full ? .leading : .trailing)
            Group {
                if columns.full {
                    Text(verbatim: latency(exit, latencies)).frame(width: ExitColumns.latency, alignment: .trailing)
                    Text(verbatim: total(exit)).frame(width: ExitColumns.total, alignment: .trailing)
                    HStack(spacing: 8) {
                        ThemeBar(fraction: share, fill: tint, height: DS.meterHeight)
                        Text(verbatim: DisplayFormat.percent(share, rounding: .down)).frame(width: 32, alignment: .trailing)
                    }
                    .frame(width: columns.share)
                } else {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(verbatim: DisplayFormat.percent(share, rounding: .down))
                        ThemeBar(fraction: share, fill: tint, height: DS.meterHeight)
                    }
                    .frame(width: columns.share)
                }
                speed(exit).frame(width: ExitColumns.speed, alignment: .trailing)
            }
            .font(DS.body).foregroundStyle(DS.ink).monospacedDigit().lineLimit(1)
            .opacity(idle(exit) ? 0.5 : 1)
            .allowsHitTesting(false)
        }
        .padding(.horizontal, DS.cardPadding)
        .frame(maxWidth: .infinity, minHeight: Self.rowHeight, maxHeight: Self.rowHeight, alignment: .leading)
        // The whole row chooses the exit; the apps in front of it choose themselves.
        .background {
            Button { pick(.exit(exit.id)) } label: {
                Rectangle().fill(selected ? SystemMark.selection(activeWindow: false) : .clear).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .appHelp(ExitReading.help(exit))
            .accessibilityLabel(ExitReading.spoken(exit, privacy: privacy))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .contextMenu(exit.id == ExitFlowModel.foldedExitsID ? nil : ContextMenu { exitMenu(exit) })
    }

    /// Where it is with its part, then its route. What is out of the ordinary is a word beside the
    /// name, the worst first; its whole sentence is in the row's help and the inspector.
    private func name(_ exit: ExitFlowModel.Exit) -> some View {
        let flags = ExitReading.flags(exit)
        return VStack(alignment: .leading, spacing: 0) {
            // The name whole before its tag: beside the inspector a long word (“Due for a check”)
            // gives way to its dot, and a part (默认) to nothing.
            let title = Text(verbatim: ExitReading.title(exit)).font(DS.heading).foregroundStyle(DS.ink).lineLimit(1)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    title.fixedSize()
                    if let worst = flags.first {
                        HStack(spacing: 4) {
                            dot(worst.verdict)
                            Text(verbatim: worst.short + (flags.count > 1 ? " +\(flags.count - 1)" : ""))
                        }
                        .modifier(ExitTag(ink: DS.ink))
                    } else if let role = ExitReading.role(exit) {
                        Text(verbatim: role).modifier(ExitTag(ink: DS.ink2))
                    }
                }
                HStack(spacing: 4) {
                    title.fixedSize()
                    if let worst = flags.first { dot(worst.verdict) }
                }
                title.truncationMode(.middle)
            }
            if let line = ExitReading.subtitle(exit) {
                Text(verbatim: line).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    private func dot(_ verdict: Verdict) -> some View { Circle().fill(verdict.fill).frame(width: 7, height: 7) }

    private func latency(_ exit: ExitFlowModel.Exit, _ lookup: PolicyLatencyLookup) -> String {
        switch exit.kind {
        case .direct, .folded: DisplayFormat.none
        default: LatencyReading(milliseconds: lookup.latency(exit.node)).text
        }
    }

    private func total(_ exit: ExitFlowModel.Exit) -> String {
        let bytes = RunTraffic.bytes(ExitReading.nodes(exit), in: stats)
        return bytes == 0 ? DisplayFormat.none : DisplayFormat.bytes(unsigned: bytes, precision: .detail)
    }

    @ViewBuilder private func speed(_ exit: ExitFlowModel.Exit) -> some View {
        if exit.rate == 0 {
            Text(verbatim: DisplayFormat.none).foregroundStyle(DS.inkFaint)
        } else {
            VStack(alignment: .trailing, spacing: 0) {
                Text(verbatim: DisplayFormat.rate(Double(exit.rateDown))).font(DS.groupTitle)
                Text(verbatim: "↑ " + DisplayFormat.rate(Double(exit.rateUp))).font(DS.footnote).foregroundStyle(DS.ink2)
            }
        }
    }

    @ViewBuilder private func mark(_ exit: ExitFlowModel.Exit) -> some View {
        if let flag = ExitReading.flag(exit) {
            Text(verbatim: flag).font(DS.heroFigure).fixedSize()
        } else {
            Image(systemName: ExitReading.symbol(exit) ?? Symbols.group).font(DS.usageLead).foregroundStyle(DS.ink2).accessibilityHidden(true)
        }
    }

    // MARK: menus

    private func exitMenu(_ exit: ExitFlowModel.Exit) -> some View {
        var set = CommandSet()
        if exit.isDefault { set.set(.checkGuard) { Task { await core.refreshIPInfo(force: true) } } }
        set.set(.showConnections) { showConnections() }
        if case .guarded = exit.kind { set.set(.openGuard) { core.requestedPane = .egressGuard } }
        if exit.id != ExitFlowModel.directID { set.set(.openPolicy) { core.requestedPane = .policy } }
        if let ip = exit.ip {
            // One copy rule (`PrivacyDisplay`): a hidden kind is not copied, the item says why.
            let hidden = privacy.isHidden(.exitIP)
            set.set(.copyExit, enabled: !hidden, title: hidden ? "拷贝出口 IP（出口 IP 已隐藏）" : nil) { copyText(ip) }
        }
        return ContextCommands([.command(.checkGuard), .separator, .command(.showConnections), .command(.openGuard), .command(.openPolicy), .separator, .command(.copyExit)], set)
    }

    private func appMenu(_ app: ExitFlowModel.App) -> some View {
        var set = CommandSet()
        set.set(.showConnections) { showConnections() }
        if app.guarded {
            set.set(.openGuard) { core.requestedPane = .egressGuard }
        } else if app.id != ExitFlowModel.unknownApp {
            let pinned = ActivityExitFlowSection.set(pinnedRaw).contains(app.id)
            set.set(.pinApp, title: pinned ? "取消始终显示" : nil) {
                ActivityExitFlowSection.toggle(app.id, in: &pinnedRaw)
                var hidden = ActivityExitFlowSection.set(hiddenRaw); hidden.remove(app.id)
                hiddenRaw = hidden.sorted().joined(separator: "\n")
            }
            set.set(.hideApp) {
                var hidden = ActivityExitFlowSection.set(hiddenRaw); hidden.insert(app.id)
                hiddenRaw = hidden.sorted().joined(separator: "\n")
                var pinned = ActivityExitFlowSection.set(pinnedRaw); pinned.remove(app.id)
                pinnedRaw = pinned.sorted().joined(separator: "\n")
            }
        }
        return ContextCommands([.command(.showConnections), .command(.openGuard), .separator, .command(.pinApp), .command(.hideApp)], set)
    }

    // MARK: apps

    /// The apps' icons, at most three places, their names where the card has the room, then how
    /// many are left out, which opens the panel. The count is in words; only between two icons and
    /// the column's edge, where no words fit, is it “+3”.
    @ViewBuilder private func apps(_ exit: ExitFlowModel.Exit, columns: ExitColumns) -> some View {
        let all = leaving(exit)
        let count = all.named.count + all.folded
        let shown = count > 3 ? min(2, all.named.count) : all.named.count
        let more = count - shown
        HStack(spacing: 4) {
            ForEach(all.named.prefix(shown), id: \.app.id) { item in chip(item.app, blocked: item.blocked) }
            if columns.named, !all.named.isEmpty {
                Text(verbatim: all.named.prefix(shown).map { ExitApp.name($0.app) }.joined(separator: L("、")))
                    .font(DS.body).foregroundStyle(DS.ink2).lineLimit(1).padding(.leading, 4).allowsHitTesting(false)
            }
            if more > 0 {
                let words = shown > 0 ? Localization.count("其他 %lld 个应用", more) : Localization.count("%lld 个应用", more)
                Button { showConnections() } label: {
                    Text(verbatim: shown > 0 && !columns.named ? "+\(more)" : words)
                        .font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit().lineLimit(1).fixedSize()
                }
                .buttonStyle(.plain).padding(.leading, columns.named && shown > 0 ? 4 : 0).accessibilityLabel(Text(verbatim: words))
                .appHelp(words + "\n" + L("在面板中查看全部活动连接"))
            }
        }
    }

    private func chip(_ app: ExitFlowModel.App, blocked: Bool) -> some View {
        Button { pick(.app(app.id)) } label: {
            ActivityAppIcon(app: app.id)
                .opacity(blocked ? 0.4 : 1)
                .overlay {
                    if selection == .app(app.id) {
                        RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous).inset(by: -2).strokeBorder(SystemMark.focus, lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .appHelp(ExitApp.name(app) + "\n" + (blocked ? L("已被出口守护拦截") : L("在检查器中查看此应用")))
        .accessibilityLabel(Text(verbatim: ExitApp.name(app)))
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
        withMotion(DS.spring) { selection = selection == item ? nil : item }
    }
}

/// A word beside an exit's name: its part (默认, 守护), or what is wrong with a dot.
private struct ExitTag: ViewModifier {
    let ink: Color
    func body(content: Content) -> some View {
        content.font(DS.footnote).foregroundStyle(ink).lineLimit(1).fixedSize()
            .padding(.horizontal, 4)
            .background(DS.control, in: RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous))
    }
}
