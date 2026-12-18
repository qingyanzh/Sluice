import SluiceMenuKit
import SwiftUI

/// The activity page's exits: one row per exit in use, the apps
/// leaving through it under it. It replaced the curve diagram: with few apps the curves were one
/// line and an empty half card, with many they tangled; they carried one fact (connected or not)
/// and could not line up with the page. People look here for the exception (a guarded app on the
/// wrong exit, an exit that fails), which a list shows at a glance; an app split across two exits
/// is under both. `ExitFlowTracker` still decides what is listed and keeps the order stable.
///
/// Four columns every row shares, so the card reads as one table: where (flag, name, role), the
/// route (“组 › 节点”, and the exit address only where it was checked), the state (only when it
/// says something), the rate at the trailing edge.
struct ExitTable: View {
    let model: ExitFlowModel
    @Binding var selection: ActivitySelection?
    let showConnections: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive
    @PrivacySetting private var privacy
    /// One layout for the whole table, by its width: decided row by row, a row with a long route
    /// stacked while its neighbours did not (900 pt, 12-18).
    @State private var stacked = false
    /// Below this the four columns do not fit: the route, state and rate need their room.
    nonisolated static let stackBelow: CGFloat = 600

    /// The name column: a region and its role (“美国 · 守护”) whole at 13 pt.
    static let nameWidth: CGFloat = 128
    static let stateWidth: CGFloat = 172
    static let rateWidth: CGFloat = 96
    static let barWidth: CGFloat = 88
    static let markWidth: CGFloat = 20
    /// Apps named on an exit's second line before “另 N 个”.
    static let namedApps = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(model.exits.enumerated()), id: \.element.id) { index, exit in
                if index > 0 { Rectangle().fill(DS.hairline).frame(height: 1).padding(.horizontal, 12) }
                row(exit)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < Self.stackBelow } action: { stacked = $0 }
    }

    private func row(_ exit: ExitFlowModel.Exit) -> some View {
        let selected = selection == .exit(exit.id)
        return VStack(alignment: .leading, spacing: 4) {
            Button { pick(.exit(exit.id)) } label: {
                Group {
                    if stacked { narrowLines(exit) } else { wideLine(exit) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ExitFlowCard.help(exit))
            appsLine(exit).padding(.leading, Self.markWidth + 12)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .background(selected ? SystemMark.selection(activeWindow: false) : .clear,
                    in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: lines

    private func wideLine(_ exit: ExitFlowModel.Exit) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            mark(exit).frame(width: Self.markWidth, alignment: .leading)
            name(exit).frame(width: Self.nameWidth, alignment: .leading)
            // The route gives way first (cut in the middle): measured at its full length it sent
            // every row with a long route to the narrow layout.
            // Each column holds its place with or without content: a row without a route put its
            // rate where the route goes (直连, 12-18).
            // The route, then what is out of the ordinary after it on the same line: a column of its
            // own for the state stood empty on most rows and left a hole across the card (review 12-18).
            cell {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    route(exit).layoutPriority(1)
                    if Self.hasState(exit) {
                        // The separator goes with the state, whole: alone it was squeezed onto a line of its own.
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            Text(verbatim: " · ").font(DS.body).foregroundStyle(DS.ink2)
                            state(exit)
                        }
                        .fixedSize()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Its share as a length, as Claude's usage rows (name | thin bar | value): which exit
            // carries the traffic reads at a glance, not by comparing figures (user 12-18: “一般”).
            ShareBar(fraction: share(exit)).frame(width: Self.barWidth).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            rate(exit).frame(width: Self.rateWidth, alignment: .trailing)
        }
    }

    /// A narrow page: the route and the state each a line under the name, the rate kept at the
    /// trailing edge of the first.
    private func narrowLines(_ exit: ExitFlowModel.Exit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                mark(exit).frame(width: Self.markWidth, alignment: .leading)
                name(exit)
                Spacer(minLength: 8)
                ShareBar(fraction: share(exit)).frame(width: 64).alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                rate(exit).frame(width: Self.rateWidth, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 2) {
                route(exit)
                state(exit)
            }
            .padding(.leading, Self.markWidth + 12)
        }
    }

    // MARK: cells

    /// The exit's rate against the busiest exit's: the longest bar is the one carrying most now.
    private func share(_ exit: ExitFlowModel.Exit) -> Double {
        let peak = model.exits.map(\.rate).max() ?? 0
        return peak > 0 ? Double(exit.rate) / Double(peak) : 0
    }

    /// A column's cell that keeps its room when empty.
    private func cell<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        ZStack(alignment: .leading) { Text(verbatim: " ").font(DS.body).hidden(); content() }
    }

    @ViewBuilder private func mark(_ exit: ExitFlowModel.Exit) -> some View {
        if let flag = ExitFlowCard.flag(exit) {
            Text(verbatim: flag).font(DS.body)
        } else if let symbol = ExitFlowCard.symbol(exit) {
            Image(systemName: symbol).font(DS.body).foregroundStyle(DS.ink2).accessibilityHidden(true)
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }

    private func name(_ exit: ExitFlowModel.Exit) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: ExitFlowCard.title(exit)).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1)
            if let role = ExitFlowCard.role(exit) {
                Text(verbatim: role).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).fixedSize()
            }
        }
    }

    static func hasState(_ exit: ExitFlowModel.Exit) -> Bool {
        !ExitFlowCard.exceptions(exit).isEmpty || exit.guardWord != nil
    }

    /// “组 › 节点 · 出口 IP”; a route named as the exit (默认) is not said twice.
    @ViewBuilder private func route(_ exit: ExitFlowModel.Exit) -> some View {
        if let place = Self.route(exit, privacy: privacy) {
            Text(verbatim: place).font(DS.body).foregroundStyle(DS.ink2).monospacedDigit()
                .lineLimit(1).truncationMode(.middle).help(place)
        }
    }

    static func route(_ exit: ExitFlowModel.Exit, privacy: PrivacyDisplay) -> String? {
        guard var place = ExitFlowCard.place(exit, privacy: privacy) else { return nil }
        let title = ExitFlowCard.title(exit)
        if place.hasPrefix(title + " · ") { place.removeFirst(title.count + 3) }
        return place == title ? nil : place
    }

    /// What is out of the ordinary, coloured by its verdict; a guarded exit that checked out says
    /// so in the second ink; anything else says nothing.
    @ViewBuilder private func state(_ exit: ExitFlowModel.Exit) -> some View {
        // The worst first (a refusal before “检测中”), at most two said, all of them in the help.
        let exceptions = ExitFlowCard.exceptions(exit).enumerated()
            .sorted { (Self.weight($0.element.1), $0.offset) < (Self.weight($1.element.1), $1.offset) }.map(\.element)
        if !exceptions.isEmpty {
            // Each in its own colour: a neutral “检测中” after a refusal is not red.
            HStack(spacing: 0) {
                ForEach(Array(exceptions.prefix(2).enumerated()), id: \.offset) { index, item in
                    if index > 0 { Text(verbatim: " · ").foregroundStyle(DS.ink2) }
                    Text(verbatim: item.0).foregroundStyle(item.1 == .neutral || item.1 == .ok ? DS.ink2 : item.1.color)
                }
            }
            .font(DS.body).lineLimit(1)
            .help(exceptions.map(\.0).joined(separator: "\n"))
        } else if let word = exit.guardWord {
            Text(verbatim: word.word).font(DS.body).foregroundStyle(DS.ink2).lineLimit(1)
        }
    }

    private static func weight(_ verdict: Verdict) -> Int {
        switch verdict {
        case .problem: 0
        case .attention: 1
        default: 2
        }
    }

    private func rate(_ exit: ExitFlowModel.Exit) -> some View {
        let reading = flowReading(exit.rateDown, exit.rateUp)
        return Text(verbatim: reading).font(DS.body).monospacedDigit()
            .foregroundStyle(reading == DisplayFormat.none ? DS.inkFaint : DS.ink).lineLimit(1)
    }

    /// The apps leaving through the exit: the first few by name (each opens its own inspector),
    /// then “另 N 个” to the panel's live connections.
    @ViewBuilder private func appsLine(_ exit: ExitFlowModel.Exit) -> some View {
        let apps = apps(of: exit)
        let named = apps.filter { $0.app.folded == 0 }
        let foldedCount = apps.contains { $0.app.folded > 0 } ? max(1, exit.foldedApps) : 0
        let more = max(0, named.count - Self.namedApps) + foldedCount
        if !apps.isEmpty {
            HStack(spacing: 0) {
                ForEach(Array(named.prefix(Self.namedApps).enumerated()), id: \.element.app.id) { index, item in
                    if index > 0 { Text(verbatim: L("、")).foregroundStyle(DS.ink2) }
                    appButton(item.app, blockedOnly: item.blockedOnly)
                }
                if more > 0 { moreButton(more, lead: !named.isEmpty) }
                Spacer(minLength: 0)
            }
            .font(DS.footnote).lineLimit(1)
        }
    }

    private func appButton(_ app: ExitFlowModel.App, blockedOnly: Bool) -> some View {
        let chosen = selection == .app(app.id)
        let ink: Color = blockedOnly ? Verdict.problem.color : chosen ? DS.ink : DS.ink2
        return Button { pick(.app(app.id)) } label: {
            Text(verbatim: ExitFlowAppRow.fullName(app)).foregroundStyle(ink).underline(chosen)
        }
        .buttonStyle(.plain)
        .help(blockedOnly ? L("已被出口守护拦截") : L("在检查器中查看此应用"))
    }

    private func moreButton(_ count: Int, lead: Bool) -> some View {
        Button { showConnections() } label: {
            Text(verbatim: (lead ? " " : "") + Localization.count("另 %lld 个", count)).foregroundStyle(DS.ink2)
        }
        .buttonStyle(.plain)
        .help(L("在面板中查看全部活动连接"))
    }

    private func apps(of exit: ExitFlowModel.Exit) -> [(app: ExitFlowModel.App, blockedOnly: Bool)] {
        let flows = model.flows.filter { $0.exit == exit.id }
        return model.apps.compactMap { app in
            let mine = flows.filter { $0.app == app.id }
            return mine.isEmpty ? nil : (app, mine.allSatisfy(\.blocked))
        }
    }

    private func pick(_ item: ActivitySelection) {
        withAnimation(reduceMotion ? nil : DS.spring) { selection = selection == item ? nil : item }
    }
}

/// The exits as the usage page's rows (12-18, Claude's Settings › Usage by its measures): the
/// exit and its route on two lines, its share of the traffic as a long thin bar with the apps
/// under it, the rate at the right. What is out of the ordinary follows the route in its colour.
struct ExitUsageRows: View {
    let model: ExitFlowModel
    @Binding var selection: ActivitySelection?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @PrivacySetting private var privacy

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.exits) { exit in
                let selected = selection == .exit(exit.id)
                Button { pick(.exit(exit.id)) } label: {
                    UsageRow(title: title(exit), detail: detail(exit), fraction: share(exit), note: note(exit),
                             value: Text(verbatim: flowReading(exit.rateDown, exit.rateUp)))
                        .padding(.horizontal, 8)
                        .background(selected ? SystemMark.selection(activeWindow: false) : .clear,
                                    in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, -8)
                .help(ExitFlowCard.help(exit))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func title(_ exit: ExitFlowModel.Exit) -> Text {
        let mark = ExitFlowCard.flag(exit).map { $0 + " " } ?? ""
        let role = ExitFlowCard.role(exit).map { "  " + $0 } ?? ""
        return Text("\(Text(verbatim: mark + ExitFlowCard.title(exit)))\(Text(verbatim: role).font(DS.footnote).foregroundStyle(DS.ink2))" as LocalizedStringKey)
    }

    private func detail(_ exit: ExitFlowModel.Exit) -> Text? {
        ExitTable.route(exit, privacy: privacy).map { Text(verbatim: $0) }
    }

    /// Under the bar, as the reference's small note: what is out of the ordinary first, in its
    /// colour, then the apps leaving through the exit.
    private func note(_ exit: ExitFlowModel.Exit) -> Text? {
        let exceptions = ExitFlowCard.exceptions(exit).prefix(2)
        let apps = apps(exit)
        guard !exceptions.isEmpty || apps != nil else { return nil }
        var text = Text(verbatim: "")
        for (index, item) in exceptions.enumerated() {
            let part = Text(verbatim: (index > 0 ? " · " : "") + item.0)
                .foregroundStyle(item.1 == .neutral || item.1 == .ok ? DS.ink2 : item.1.color)
            text = Text("\(text)\(part)" as LocalizedStringKey)
        }
        if let apps {
            let appsText = Text(verbatim: (exceptions.isEmpty ? "" : " · ") + apps)
            text = Text("\(text)\(appsText)" as LocalizedStringKey)
        }
        return text
    }

    private func share(_ exit: ExitFlowModel.Exit) -> Double {
        let peak = model.exits.map(\.rate).max() ?? 0
        return peak > 0 ? Double(exit.rate) / Double(peak) : 0
    }

    private func apps(_ exit: ExitFlowModel.Exit) -> String? {
        let flows = model.flows.filter { $0.exit == exit.id }
        let named = model.apps.filter { app in app.folded == 0 && flows.contains { $0.app == app.id } }
        let folded = model.apps.contains { app in app.folded > 0 && flows.contains { $0.app == app.id } } ? max(1, exit.foldedApps) : 0
        let more = max(0, named.count - ExitTable.namedApps) + folded
        guard !named.isEmpty || more > 0 else { return nil }
        let names = named.prefix(ExitTable.namedApps).map { ExitFlowAppRow.fullName($0) }.joined(separator: L("、"))
        return more > 0 ? names + (names.isEmpty ? "" : " ") + Localization.count("另 %lld 个", more) : names
    }

    private func pick(_ item: ActivitySelection) {
        withAnimation(reduceMotion ? nil : DS.spring) { selection = selection == item ? nil : item }
    }
}
