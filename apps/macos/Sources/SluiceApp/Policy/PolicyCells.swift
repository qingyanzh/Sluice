import SluiceMenuKit
import SwiftUI

/// The check on the member a group uses: the accent (a selection mark) through the
/// system tint, the selected row's text colour on the selection.
struct ChosenMark: View {
    let chosen: Bool
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Image(systemName: "checkmark").font(DS.footnote.weight(.semibold))
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(OnSelection.ink(DS.ink, prominence)) : AnyShapeStyle(.tint))
            .opacity(chosen ? 1 : 0)
            .accessibilityHidden(!chosen)
            .accessibilityLabel(L("当前选择"))
    }
}

/// The chevron before a group; a member keeps the room, one step in.
struct PolicyDisclosure: View {
    /// Nil where there is nothing to open.
    let open: Bool?
    let member: Bool
    let toggle: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let open {
            Button(action: toggle) {
                Image(systemName: "chevron.right").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink2)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .animation(reduceMotion ? nil : DS.highlight, value: open)
                    .frame(width: 16, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L(open ? "收起" : "展开"))
        } else {
            Color.clear.frame(width: member ? 28 : 16, height: 1)
        }
    }
}

/// What a group uses now: for a manual group of a running core a borderless system pop-up of
/// its members (the one in use checked by the system), else the name; a nested group member
/// shows what it uses. A load-balance group spreads each connection.
struct PolicyCurrentCell: View {
    /// Passed in, not read from the environment: the menu's items are hosted outside the window
    /// and have no `Core` there (crashed in the test VM).
    let core: Core
    @Environment(\.backgroundProminence) private var prominence
    let row: PolicyRow

    var body: some View {
        if let nested = row.nested, let facts = row.nestedFacts {
            // A nested member reads as that group's own row does.
            Text(verbatim: facts.compactCurrent).cellForeground(DS.ink2).lineLimit(1).truncationMode(.tail)
                .appHelp(subscriptionNodeLabel(nested.selected))
        } else if let facts = row.facts {
            let group = row.group
            if group.isSelectable, core.state == .running, !group.options.isEmpty {
                Menu {
                    let lookup = core.latencyLookup
                    Picker(selection: Binding(get: { group.selected }, set: { core.select(group: group.group, option: $0) })) {
                        ForEach(group.options, id: \.name) { option in
                            Text(verbatim: PolicyGroupFacts.choice(option.name, lookup: lookup, labels: core.groupLabels)).tag(option.name)
                        }
                    } label: { EmptyView() }
                    .pickerStyle(.inline).labelsHidden()
                } label: {
                    Text(verbatim: facts.compactCurrent).lineLimit(1).truncationMode(.tail)
                }
                .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)
                // A borderless menu, as `SystemGlass`'s: it draws its title in the tint, so the name stays text colour,
                // the selected row's on the selection.
                .tint(OnSelection.ink(DS.ink, prominence))
                .disabled(!core.canChangeRouting || core.reloading || core.restarting)
                .actionHelp(subscriptionNodeLabel(group.selected), detail: "切换此策略组使用的节点")
            } else {
                Text(verbatim: facts.compactCurrent).cellForeground(group.selected.isEmpty ? DS.ink2 : DS.ink).lineLimit(1).truncationMode(.tail)
                    .appHelp(group.isSelectable && core.state != .running ? L("启动 Sluice 后可切换") : subscriptionNodeLabel(group.selected))
            }
        }
    }
}

/// A group's own row, one line as a source's on the nodes page: its type as a monochrome system
/// symbol (`ObjectSymbol`), its name, and after it in secondary text how it chooses, its members and what is wrong
/// with them ("最低延迟 · 26 个 · 5 个失败"), a group no rule uses saying so last.
/// Everything it shows is passed in: a table builds the rows it inserts (expanding a group,
/// searching) outside the window's environment, where reading `Core` from it crashed the app.
struct PolicyGroupCell: View {
    /// The group's facts (`PolicyGroupFacts`): the row only lays them out.
    let facts: PolicyGroupFacts
    /// A narrow table: every row gives its exceptions as coloured dots (their words in the help
    /// and the inspector), so the names keep the room.
    var compact = false
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        // A group left with nothing is an error; its member count would read as a normal group.
        let details = [facts.kind, facts.isEmpty ? nil : L("\(DisplayFormat.count(facts.total)) 个")].compactMap { $0 }.joined(separator: " · ")
        let parts = facts.exceptions
        let tail = facts.usage?.isDefault == true ? " · " + L("默认出口") : ""
        // One run of text (the selected row's text colour on the selection).
        let full = Text("\(coloured(details, DS.ink2))\(exceptionRun(parts, leading: true))\(coloured(tail, DS.ink2))" as LocalizedStringKey)
        let exceptionsOnly = exceptionRun(parts, leading: false)
        let name = Text(verbatim: facts.title).font(DS.groupTitle).cellForeground(DS.ink).lineLimit(1)
        HStack(spacing: DS.inline) {
            ObjectSymbol(symbol: PolicyGroupKind.icon(facts.type))
            // The description gives way whole; then the exceptions become dots and the name is cut
            // from the middle (the last form ViewThatFits falls back to). The exceptions stay in
            // colour: they are what the row is for when narrow.
            if compact {
                HStack(spacing: DS.inline) {
                    name.truncationMode(.middle)
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        Circle().fill(part.verdict.fill).frame(width: 6, height: 6).accessibilityLabel(Text(verbatim: part.text))
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DS.inline) { name.fixedSize(); full.font(DS.body).monospacedDigit().lineLimit(1).fixedSize() }
                    // The description gives way; the exceptions stay in words, the name cut first.
                    HStack(spacing: DS.inline) {
                        name.truncationMode(.middle)
                        if !parts.isEmpty { exceptionsOnly.font(DS.body).lineLimit(1).fixedSize() }
                    }
                }
            }
        }
        .appHelp([subscriptionNodeLabel(facts.name), details, facts.usage?.sentence, facts.problem?.detail].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }

    private func coloured(_ text: String, _ colour: Color) -> Text {
        Text(verbatim: text).foregroundStyle(OnSelection.ink(colour, prominence))
    }

    /// The exceptions as one run, " · " between them in the secondary ink.
    private func exceptionRun(_ parts: [PolicyGroupFacts.Exception], leading: Bool) -> Text {
        parts.enumerated().reduce(Text(verbatim: "")) { run, item in
            let separator = item.offset > 0 || leading ? coloured(" · ", DS.ink2) : Text(verbatim: "")
            return Text("\(run)\(separator)\(coloured(item.element.text, item.element.verdict.color))" as LocalizedStringKey)
        }
    }
}

/// A member's name cell: the check on the one the group uses and the name (a nested group: its
/// type symbol before it). Its server and protocol are the nodes page's.
struct PolicyMemberCell: View {
    let row: PolicyRow
    let node: NodeRecord?

    var body: some View {
        let name = row.option?.name ?? row.name
        let flag = row.nested == nil ? NodeRegion.flag(for: row.name) : nil
        HStack(spacing: DS.inline) {
            ChosenMark(chosen: row.group.selected == row.option?.name)
            // One mark in a slot of one width before every name, so the names start together
            // (with a flag in some names and nothing before DIRECT, they did not): a nested
            // group's type, a node's flag, direct's and reject's symbols, a globe otherwise.
            Group {
                if let nested = row.nested {
                    Image(systemName: PolicyGroupKind.icon(nested.type)).symbolRenderingMode(.hierarchical).cellForeground(DS.ink2)
                        .accessibilityLabel(L(PolicyGroupKind.label(nested.type)))
                } else if let flag {
                    Text(verbatim: flag).accessibilityHidden(true)
                } else {
                    Image(systemName: Outbound.isDirect(name) ? "arrow.left.and.right" : Outbound.isReject(name) ? "nosign" : "globe")
                        .cellForeground(DS.ink2).accessibilityHidden(true)
                }
            }
            .frame(width: 18)
            Text(verbatim: flag == nil ? row.name : ExitInspector.withoutFlag(row.name)).cellForeground(DS.ink).lineLimit(1).truncationMode(.tail)
        }
        .appHelp(subscriptionNodeLabel(row.option?.name ?? row.name))
    }
}
