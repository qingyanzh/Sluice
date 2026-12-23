import SluiceMenuKit
import SwiftUI

/// What the policy page's inspector content depends on.
struct PolicyInspectorKey: Equatable {
    let active: Bool
    let selection: String?
    /// The group and the member selected, nil once they are gone from the table.
    let group: PolicyGroup?
    let member: String?
    /// The profile's text the page read last: who refers to the groups comes from it.
    let reading: Int
}

/// What the policy page's inspector shows: the group selected (or the group a nested member is),
/// or the node a member is, with their commands. The page sets it; `PolicyInspectorPane` reads it.
@Observable @MainActor final class PolicyInspection {
    var group: String?
    var member: String?
    /// The group whose row the member was selected in.
    var memberGroup: String?
    /// Who refers to the groups (the profile as the page last read it), for the group's facts.
    var organization: PolicyOrganization?
    /// Asked for when shown: whether they can run changes while the selection stays.
    var groupCommands: (() -> CommandSet)?
    var memberCommands: (() -> CommandSet)?
}

/// The window inspector's content on the policy page, one view for as long as the page shows.
struct PolicyInspectorPane: View {
    @Environment(Core.self) private var core
    let model: PolicyInspection

    var body: some View {
        if let member = model.member, let commands = model.memberCommands?(), let node = core.nodeRecords[member] {
            PolicyMemberInspector(node: node, group: model.memberGroup,
                                  latency: PolicyRows.latency(of: member, lookup: core.latencyLookup),
                                  commands: commands)
        } else if let name = model.group, let group = core.strategyGroups.first(where: { $0.group == name }), let commands = model.groupCommands?() {
            PolicyGroupInspector(group: group, facts: core.groupContext(organization: model.organization).facts(group), commands: commands)
        } else {
            // With no group at all there is nothing to choose: say why (the profile could not be
            // read, or it has none), not "choose one".
            let unreadable = core.strategyGroups.isEmpty && core.catalogError != nil
            EmptyState.noSelection(unreadable ? L("无法读取策略组") : core.strategyGroups.isEmpty ? L("暂无策略组") : L("未选择策略组"),
                                   detail: unreadable ? L("配置无法读取，原因见详情") : core.strategyGroups.isEmpty ? L("新建策略组后，在此处查看其详情") : L("选择策略组或成员以查看详情"))
        }
    }
}

/// A group's details in the window's inspector, in the nodes page's layout: who it is, what it
/// uses now (a manual group's choice as the system's picker), its members by verdict, and where
/// it is used.
struct PolicyGroupInspector: View {
    @Environment(Core.self) private var core
    let group: PolicyGroup
    /// The group's facts (`PolicyGroupFacts`), the same its row and the status menu read.
    let facts: PolicyGroupFacts
    let commands: CommandSet

    var body: some View {
        // Testing again: the last reading stays, dimmed, as in the table.
        let reading = LatencyReading(milliseconds: facts.latency, testing: facts.testing)
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    ObjectSymbol(symbol: PolicyGroupKind.icon(facts.type), header: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: facts.title).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                        Text(verbatim: facts.kind).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
                if let problem = facts.problem {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(problem.title, systemImage: problem.verdict.mark)
                            .font(DS.bodyStrong).foregroundStyle(problem.verdict.color)
                        Text(verbatim: problem.detail).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section("当前") {
                if facts.isSelectable, core.state == .running, !group.options.isEmpty {
                    let lookup = core.latencyLookup
                    ThemePicker(title: L("选用"), label: true,
                                selection: Binding(get: { group.selected }, set: { core.select(group: group.group, option: $0) }),
                                choices: group.options.map { ThemeChoice(value: $0.name, title: PolicyGroupFacts.choice($0.name, lookup: lookup, labels: core.groupLabels)) },
                                placeholder: PolicyGroupFacts.choice(group.selected, lookup: lookup, labels: core.groupLabels))
                    .disabled(!core.canChangeRouting || core.reloading || core.restarting)
                } else {
                    LabeledContent("选用", value: facts.current)
                }
                if !facts.spreads {
                    // The chosen node's latest reading, the row both node inspectors use.
                    LatencyReadingRow(reading: reading)
                }
                if let basis = facts.selectionBasis {
                    LabeledContent("选路依据", value: basis)
                        .appHelp(L("最低延迟组按这个读数比较成员，差值不超过容差时不切换"))
                }
            }
            PolicyGroupMembersSection(facts: facts)
            Section("用途") {
                LabeledContent("被引用", value: facts.usage.map { $0.references.isEmpty ? DisplayFormat.none : $0.references } ?? DisplayFormat.none)
                // The user's own group is 本地 (8: 本机 is this Mac's network or host only).
                LabeledContent("来源", value: PolicyOrganization.importedSource(of: facts.name) ?? L("本地"))
            }
            Section {
                HStack {
                    if let edit = commands[.edit] {
                        Button(L("编辑…")) { edit.perform() }.disabled(!edit.enabled)
                    }
                    Spacer()
                    if let test = commands[.testLatency] {
                        Button(L("测试延迟")) { test.perform() }.disabled(!test.enabled)
                    }
                }
            }
        }
        .formStyle(.cards)
    }
}

/// A group's members by verdict (总数, 可用, 失败, 未测试), from its facts: the policy
/// page's group inspector and the activity page's exit inspector show this one section.
struct PolicyGroupMembersSection: View {
    let facts: PolicyGroupFacts

    var body: some View {
        Section("成员") {
            LabeledContent("总数", value: L("\(DisplayFormat.count(facts.total)) 个"))
            if facts.members.available > 0 { NodeCountRow(title: "可用", count: facts.members.available, verdict: nil) }
            if facts.members.failed > 0 { NodeCountRow(title: "失败", count: facts.members.failed, verdict: .problem) }
            if facts.members.untested > 0 { NodeCountRow(title: "未测试", count: facts.members.untested, verdict: nil) }
            // REJECT has no latency: said, so the parts add up to the total.
            if facts.unmeasured > 0 { NodeCountRow(title: "不测试", count: facts.unmeasured, verdict: nil).appHelp(L("拒绝连接的成员没有延迟")) }
        }
    }
}

/// A node member in the window's inspector: what choosing and comparing need, not the node's
/// own details, which are the nodes page's. The reading comes from the one lookup (`PolicyLatencyLookup`), a
/// failure keeps its reason, the groups are the nodes page's own section (each opens the group,
/// “当前” only where the group uses it now), and “在节点页查看” opens its row there.
struct PolicyMemberInspector: View {
    @Environment(Core.self) private var core
    let node: NodeRecord
    /// The group whose row was selected.
    let group: String?
    let latency: Int?
    let commands: CommandSet

    var body: some View {
        let reading = LatencyReading(milliseconds: latency, testing: core.isTesting(node: node.reference))
        Form {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: node.displayName).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                    if let group {
                        Text(verbatim: String(format: L("%@ 的成员"), subscriptionShortLabel(group)))
                            .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("延迟") {
                // The nodes page's own row (“最近一次”), so the two inspectors read alike.
                LatencyReadingRow(reading: reading)
                // A failed test says why, in the test's own terms (the nodes page's row); the
                // rest of the test is on the nodes page.
                NodeFailureReasonRow(reference: node.reference)
                NodeRoundTripReasonRow(reference: node.reference)
            }
            NodePolicyGroupsSection(reference: node.reference)
            Section {
                HStack {
                    if let show = commands[.showInNodes] {
                        Button(L(AppCommand.showInNodes.title)) { show.perform() }.disabled(!show.enabled)
                    }
                    Spacer()
                    if let test = commands[.testLatency] {
                        Button(L("测试延迟")) { test.perform() }.disabled(!test.enabled)
                    }
                }
            }
        }
        .formStyle(.cards)
    }
}
