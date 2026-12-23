import SluiceMenuKit
import SwiftUI

struct AppInspector: View {
    @Environment(Core.self) private var core
    @AppStorage("activity.flow.pinned") private var pinnedRaw = ""
    @AppStorage("activity.flow.hidden") private var hiddenRaw = ""
    let id: String
    let model: ExitFlowModel
    let connections: [ActiveConnection]
    @Binding var pane: Pane?

    var body: some View {
        // Its exits from the tracker (every exit it used lately, folded on the page or not, short
        // connections included, at the rates the diagram draws); the open connections only for
        // what they alone know (rules, targets, path).
        let mine = connections.filter { ($0.process ?? ExitFlowModel.unknownApp) == id && !Outbound.isReject($0.outbound) }
        let tracked = Self.trackedShares(id, in: model)
        let shares = tracked.isEmpty ? ActivityInspectorContent.byExit(mine) : tracked
        header(mine, shares)
        exitsSection(shares)
        rulesSection(mine)
        targetsSection(mine)
        appSection(mine)
    }

    @ViewBuilder private func header(_ mine: [ActiveConnection], _ shares: [ActivityInspectorContent.ExitShare]) -> some View {
        // The rates the diagram draws (the tracker's, smoothed), so the two never disagree; the
        // connections' own sum only for an app the tracker does not know.
        let tracked = model.rates[id]
        let down = tracked?.rateDown ?? shares.reduce(UInt64(0)) { $0 &+ $1.down }
        let up = tracked?.rateUp ?? shares.reduce(UInt64(0)) { $0 &+ $1.up }
        Section {
            HStack(spacing: 12) {
                Image(nsImage: AppNames.icon(id == ExitFlowModel.unknownApp ? nil : id)).resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    let name = id == ExitFlowModel.unknownApp ? L("未知应用") : AppNames.display(id)
                    Text(verbatim: name).font(DS.toolbarTitle).lineLimit(2).truncationMode(.middle).appHelp(name)
                    Text(verbatim: readingLine([ActivityInspectorContent.rates(down, up), Localization.count("%lld 个连接", mine.count)]))
                        .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder private func appSection(_ mine: [ActiveConnection]) -> some View {
        let executable = mine.lazy.compactMap { RequestFacts($0).executableName }.first
        Section {
            if let path = mine.first?.processPath {
                LabeledContent(L("路径")) {
                    Text(verbatim: path).font(DS.code).lineLimit(2).truncationMode(.head).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
            }
            if id != ExitFlowModel.unknownApp {
                let choices = [L("自动"), L("始终显示"), L("不再显示")]
                ThemePicker(title: L("在出口列表中"), label: true, selection: display,
                            choices: choices.indices.map { ThemeChoice(value: $0, title: choices[$0]) }, placeholder: choices[0])
            }
        } header: {
            // Its actions beside its title (buttons stacked at the inspector's foot).
            InspectorSectionHeader(title: L("应用")) {
                HStack(spacing: 12) {
                    Button(L("查看连接")) { core.showPanel(.active) }
                    if let executable {
                        Menu(L("新建规则")) {
                            ForEach(core.policyGroups.map(\.group), id: \.self) { policy in
                                Button(subscriptionNodeLabel(policy)) { addRule(executable, policy) }
                            }
                            Divider()
                            Button(L("直接连接")) { addRule(executable, "DIRECT") }
                            Button(L("拒绝")) { addRule(executable, "REJECT") }
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .disabled(!core.canChangeProfile)
                        .appHelp(String(format: L("新建 PROCESS-NAME,%@ 规则，添加到规则开头"), executable))
                    }
                }
            }
        }
    }

    private func addRule(_ executable: String, _ policy: String) {
        Task {
            if let error = await core.addRequestRule(type: "PROCESS-NAME", value: executable, policy: policy) {
                core.fail(L("新建规则"), message: error)
            }
        }
    }

    /// 0 automatic, 1 always shown (pinned), 2 never shown (hidden): the flow's own two lists.
    private var display: Binding<Int> {
        Binding(get: {
            ActivityExitFlowSection.set(pinnedRaw).contains(id) ? 1 : ActivityExitFlowSection.set(hiddenRaw).contains(id) ? 2 : 0
        }, set: { value in
            var pinned = ActivityExitFlowSection.set(pinnedRaw), hidden = ActivityExitFlowSection.set(hiddenRaw)
            pinned.remove(id); hidden.remove(id)
            if value == 1 { pinned.insert(id) } else if value == 2 { hidden.insert(id) }
            pinnedRaw = pinned.sorted().joined(separator: "\n"); hiddenRaw = hidden.sorted().joined(separator: "\n")
        })
    }

    @ViewBuilder private func exitsSection(_ shares: [ActivityInspectorContent.ExitShare]) -> some View {
        let total = shares.reduce(UInt64(0)) { $0 &+ $1.rate }
        let refused = model.flows.filter { $0.app == id && $0.blocked }
        Section(L("出口")) {
            if shares.isEmpty && refused.isEmpty { Text(L("已无连接")).foregroundStyle(DS.ink2) }
            ForEach(shares, id: \.exit) { share in
                AppExitShareRow(share: share, total: total, guarded: Self.isGuarded(share.exit, in: model),
                                name: core.catalogNodes.first { $0.id == share.exit }?.name)
            }
            ForEach(refused) { flow in
                LabeledContent {
                    Text(L("已拦截")).foregroundStyle(Verdict.problem.color)
                } label: {
                    let name = ExitInspector.withoutFlag(core.catalogNodes.first { $0.id == flow.exit }?.name ?? subscriptionShortLabel(flow.exit))
                    Text(verbatim: name).lineLimit(2).truncationMode(.middle).appHelp(name)
                }
            }
        }
    }

    /// The app's exits as the tracker knows them, busiest first.
    static func trackedShares(_ app: String, in model: ExitFlowModel) -> [ActivityInspectorContent.ExitShare] {
        var out: [ActivityInspectorContent.ExitShare] = []
        for (exit, uses) in model.uses where exit != ExitFlowModel.foldedExitsID {
            if let use = uses.first(where: { $0.app == app }) {
                out.append(ActivityInspectorContent.ExitShare(exit: exit, down: use.rateDown, up: use.rateUp))
            }
        }
        return out.sorted { $0.rate != $1.rate ? $0.rate > $1.rate : $0.exit < $1.exit }
    }

    static func isGuarded(_ exit: String, in model: ExitFlowModel) -> Bool {
        if case .guarded? = model.exits.first(where: { $0.id == exit })?.kind { return true }
        return false
    }

    @ViewBuilder private func rulesSection(_ mine: [ActiveConnection]) -> some View {
        // Which rules sent it where: the decision behind each line.
        let rules = ActivityInspectorContent.rules(mine)
        if !rules.isEmpty {
            Section(L("命中的规则")) {
                ForEach(rules.prefix(5), id: \.rule) { item in
                    // What it matches first, its kind under it; the rule's text on hover.
                    let reading = RuleReading(rule: item.rule, position: nil, guardTitles: RuleReading.guardTitles(core))
                    // What it matches and its kind on the left; where it sent them and how many on the right.
                    LabeledContent {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(verbatim: "→ " + subscriptionShortLabel(item.policy)).foregroundStyle(DS.ink2).lineLimit(1)
                            Text(verbatim: Localization.count("%lld 个连接", item.count)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                        }
                    } label: {
                        Text(verbatim: reading.title).lineLimit(1).truncationMode(.middle)
                        if let detail = reading.detail {
                            Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2)
                        }
                    }
                    .appHelp(item.rule)
                }
            }
        }
    }

    @ViewBuilder private func targetsSection(_ mine: [ActiveConnection]) -> some View {
        let targets = Array(mine.sorted { ($0.rateDown &+ $0.rateUp) > ($1.rateDown &+ $1.rateUp) }.prefix(5))
        if !targets.isEmpty {
            Section(L("流量最大的目标")) {
                ForEach(targets) { connection in
                    LabeledContent {
                        Text(verbatim: flowReading(connection.rateDown, connection.rateUp)).monospacedDigit()
                    } label: {
                        Text(verbatim: RequestFacts.split(connection.target).host).font(DS.code).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
        }
    }
}

/// One exit an app takes: its name, 守护 when guarded, its share as a bar.
struct AppExitShareRow: View {
    let share: ActivityInspectorContent.ExitShare
    let total: UInt64
    let guarded: Bool
    /// The node's own name (the catalog's), where the exit is a subscription's node.
    var name: String?
    var body: some View {
        // Name and what goes through it now, as a list row: an empty bar and a dash under a
        // single exit said nothing.
        LabeledContent {
            Text(verbatim: share.rate > 0 ? ActivityInspectorContent.rates(share.down, share.up) : L("无流量"))
                .monospacedDigit().foregroundStyle(DS.ink2).fixedSize()
        } label: {
            HStack(spacing: 8) {
                let title = share.exit == ExitFlowModel.directID ? L("直连") : ExitInspector.withoutFlag(name ?? subscriptionShortLabel(share.exit))
                Text(verbatim: title).lineLimit(2).truncationMode(.middle).appHelp(title)
                if guarded { Text(L("守护")).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize() }
            }
        }
    }
}
