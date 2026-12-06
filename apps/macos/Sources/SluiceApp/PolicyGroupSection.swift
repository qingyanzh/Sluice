import AppKit
import Charts
import ServiceManagement
import SwiftUI

/// A policy group with every option laid out, so the current choice, latency and
/// availability compare at a glance. Manual groups switch by clicking an option.
struct GroupSection: View {
    @Environment(Core.self) var core
    let group: PolicyGroup
    var expanded: Binding<Bool> = .constant(true)
    var filter = ""
    var interactive = true
    var usage: String? = nil
    var onEdit: (() -> Void)? = nil
    var onCopy: (() -> Void)? = nil
    var onOverride: (() -> Void)? = nil
    var onDefault: (() -> Void)? = nil
    var onRule: (() -> Void)? = nil
    var onReferences: (() -> Void)? = nil
    /// Inside a popover (a card's members): no collapse arrow and no card of its own.
    var embedded = false

    /// What the order of a group's members means for its type, as a short hint.
    static func orderHint(_ type: String) -> String {
        switch type.lowercased() {
        case "fallback": "按顺序选用首个可用成员"
        case "url-test": "定时测速，选用延迟最低的成员"
        case "load-balance": "分摊到各成员"
        case "smart": "按测速与稳定性自动选择"
        default: "在策略页手动选择"
        }
    }

    static func kindLabel(_ type: String) -> String {
        switch type {
        case "select": "手动选择"
        case "url-test": "自动测试"
        case "fallback": "故障转移"
        case "load-balance": "负载均衡"
        case "smart": "智能策略"
        case "subnet", "ssid": "网络环境"
        default: type
        }
    }

    private var kindIcon: String { Self.kindIcon(group.type) }
    static func kindIcon(_ type: String) -> String {
        switch type {
        case "select": "checklist"
        case "url-test": "speedometer"
        case "fallback": "list.number"
        case "load-balance": "scale.3d"
        case "smart": "cpu"
        case "subnet", "ssid": "network"
        default: "square.stack"
        }
    }

    /// How the group chooses, as a category hue: by hand, by measurement, by spreading
    /// load, or by learning.
    private var kindTint: Color { Self.kindTint(group.type) }
    static func kindTint(_ type: String) -> Color {
        switch type {
        case "url-test", "fallback": DS.teal
        case "load-balance": DS.magenta
        case "smart": DS.violet
        default: DS.accent
        }
    }

    var body: some View {
        let failed = group.options.filter { ($0.latencyMs ?? 0) < 0 }.count
        let tested = group.options.filter { $0.latencyMs != nil }.count
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    withAnimation(DS.spring) { expanded.wrappedValue.toggle() }
                } label: {
                    HStack(spacing: 12) {
                        if !embedded {
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                                .font(DS.footnote).foregroundStyle(DS.ink2)
                        }
                        IconTile(symbol: kindIcon, size: 28, tint: kindTint)
                        // Two lines: the name, then how it chooses and where it is used.
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(subscriptionShortLabel(group.group)).font(DS.heading).lineLimit(1)
                                if let source = PolicyOrganization.importedSource(of: group.group) {
                                    Text(source).font(DS.footnote).foregroundStyle(DS.ink2)
                                        .padding(.horizontal, 8).frame(height: 18)
                                        .quietPanel(in: Capsule())
                                }
                                if let usage, usage.contains("默认出口") {
                                    Text(L("默认出口")).font(DS.footnote.weight(.medium)).foregroundStyle(DS.accent)
                                }
                            }
                            Text(subline).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
                                .appHelp(subline)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .allowsHitTesting(!embedded)
                .accessibilityLabel("\(expanded.wrappedValue ? "折叠" : "展开")策略组 \(subscriptionNodeLabel(group.group))")
                .appHelp(expanded.wrappedValue ? "折叠成员列表" : "展开成员列表")
                Spacer(minLength: 8)
                if onEdit != nil || onCopy != nil || onOverride != nil || onDefault != nil || onRule != nil || onReferences != nil {
                    Menu {
                        PolicyGroupMenuItems(onEdit: onEdit, onCopy: onCopy, onOverride: onOverride, onDefault: onDefault,
                                             onRule: onRule, onReferences: onReferences)
                    } label: { Image(systemName: "ellipsis") }
                    .roundMenu()
                    .actionHelp("策略组操作", detail: "编辑、复制策略组，或查看引用与执行链")
                    .accessibilityLabel("\(subscriptionNodeLabel(group.group)) 的操作")
                }
                if tested > 0 {
                    Text(failed == 0 ? "\(tested) 个可用" : "\(tested - failed) 个可用 · \(failed) 个失败")
                        .font(DS.footnote).monospacedDigit().foregroundStyle(failed == 0 ? DS.ink2 : failed == tested ? DS.fail : DS.warn)
                }
                if interactive && core.testingGroups.contains(group.group) { ProgressView().controlSize(.small).accessibilityLabel("正在测试") }
                Button(interactive && core.testingGroups.contains(group.group) ? "正在测试…" : "测试") { core.test(group: group.group) }.glassButton()
                    .disabled(!interactive || !core.canTestNodes || !core.testingNodes.isEmpty || core.testingGroups.contains(group.group))
                    .appHelp("测试这个策略组里每个选项的延迟")
            }
            if let note = group.noteText {
                Label { Text(note).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true) }
                    icon: { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(DS.warn) }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.warn.opacity(0.06), in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            }
            if expanded.wrappedValue {
                // Columns of one width, so tiles line up from row to row.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.tileWidth(for: group)), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(group.options.filter { filter.isEmpty || subscriptionNodeLabel(group.group).localizedCaseInsensitiveContains(filter) || subscriptionNodeLabel($0.name).localizedCaseInsensitiveContains(filter) }, id: \.name) {
                        OptionChip(group: group, option: $0, interactive: interactive)
                    }
                }
            }
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .modifier(GroupCardSurface(embedded: embedded))
    }

    /// One width for a group's tiles, from its longest (shortened) name: names fit on one line
    /// and are never cut where they differ; tiles line up in columns.
    static func tileWidth(for group: PolicyGroup) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold) // TODO(type): system text style
        let names = group.options.map { NodeNames.compact($0.name, among: group.options.map(\.name)) }
        let text = names.map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        // Padding, the check mark and the latency badge around the name.
        return min(340, max(150, text + 22 + 16 + 6 + 70))
    }

    /// How the group chooses, what clicking does or what it picked, where it is used, and
    /// (collapsed) the current choice, as one caption line.
    private var subline: String {
        var parts = [L(Self.kindLabel(group.type))]
        parts.append(group.isSelectable ? L(!interactive ? "只读预览" : core.state == .running ? "点击选项切换" : "点击选项测速") : group.selectionDescription)
        if group.isSelectable && !expanded.wrappedValue {
            parts.append(L("当前：\(subscriptionShortLabel(group.selected))"))
            parts.append(L("\(group.options.count) 个选项"))
        }
        if let usage, !usage.contains("默认出口") { parts.append(usage) }
        return parts.joined(separator: " · ")
    }
}

/// A node's latency and current selection; automatic groups remain read-only.
struct OptionChip: View {
    @Environment(Core.self) var core
    let group: PolicyGroup
    let option: GroupOption
    var interactive = true
    @State private var hovering = false

    var body: some View {
        optionContent.contextMenu { ContextCommands([.command(.testLatency)], core.nodeCommands(option.name, enabled: interactive)) }
        .appHelp(help)
    }

    private var help: String {
        let name = subscriptionNodeLabel(option.name)
        let hint: String
        if !interactive { return [name, option.error].compactMap { $0 }.joined(separator: "\n") }
        if core.state != .running { hint = "点击测试节点，启动代理后可切换选择" }
        else if group.isSelectable { hint = group.selected == option.name ? "当前选择" : "切换到 \(name)" }
        else { hint = "自动选择 · 当前：\(subscriptionNodeLabel(group.selected))" }
        return [name, option.error ?? hint].joined(separator: "\n")
    }

    @ViewBuilder private var optionContent: some View {
        if !interactive { content }
        else if core.state != .running {
            Button { core.test(node: option.name) } label: { content }
                .buttonStyle(PressableStyle()).disabled(!core.canTestNodes || core.isTesting(node: option.name))
        } else if group.isSelectable {
            Button {
                if group.selected != option.name { core.select(group: group.group, option: option.name) }
            } label: { content }
            .buttonStyle(PressableStyle())
            .disabled(core.reloading || core.restarting)
        } else {
            content
        }
    }

    private var content: some View {
        let chosen = group.selected == option.name
        return HStack(spacing: 8) {
            if chosen { Image(systemName: "checkmark").font(DS.footnote).fontWeight(.bold).foregroundStyle(DS.accent) }
            ViewThatFits(in: .horizontal) {
                Text(subscriptionShortLabel(option.name)).lineLimit(1).fixedSize()
                Text(NodeNames.compact(option.name, among: group.options.map(\.name)))
                    .lineLimit(1).truncationMode(.middle)
            }
            .font(chosen ? DS.bodyStrong : DS.body)
            .foregroundStyle(chosen ? DS.ink : DS.ink2)
            Spacer(minLength: 6)
            LatencyBadge(latency: option.latencyMs, testing: interactive && (core.testingGroups.contains(group.group) || core.testingNodes.contains(option.name)), compact: true)
                .fixedSize()
        }
        .padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .rowHighlight(selected: chosen, hovering: hovering && group.isSelectable, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

// MARK: nodes


/// Node names in a group, shortened where they repeat. Subscription nodes often share a long
/// prefix (“美国 Verizon 203.0.115.164 · 主线 AnyTLS”, “… · 备用 AnyTLS”): the shared part is
/// abbreviated and the part that tells them apart is kept in full. The full name is in the
/// tile's help.
enum NodeNames {
    static func compact(_ name: String, among names: [String]) -> String {
        let label = subscriptionShortLabel(name)
        let segments = parts(label)
        guard segments.count > 1 else { return label }
        // The longest run of leading segments this name shares with another node.
        let shared = names.filter { $0 != name }.map { other -> Int in
            let theirs = parts(subscriptionShortLabel(other))
            return zip(segments, theirs).prefix { $0 == $1 }.count
        }.max() ?? 0
        guard shared > 0, shared < segments.count else { return label }
        let lead = abbreviated(segments[0])
        return ([lead + "…"] + segments[shared...]).joined(separator: " · ")
    }

    /// Only the part that tells a node from its siblings (“主线 AnyTLS”), for narrow places;
    /// the name itself when nothing is shared.
    static func distinct(_ name: String, among names: [String]) -> String {
        let label = subscriptionShortLabel(name)
        let segments = parts(label)
        guard segments.count > 1 else { return label }
        let shared = names.filter { $0 != name }.map { other in
            zip(segments, parts(subscriptionShortLabel(other))).prefix { $0 == $1 }.count
        }.max() ?? 0
        guard shared > 0, shared < segments.count else { return label }
        return segments[shared...].joined(separator: " · ")
    }

    private static func parts(_ label: String) -> [String] {
        label.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The first words of a shared segment, enough to say where the nodes are (“美国 Verizon”).
    private static func abbreviated(_ segment: String) -> String {
        var out = ""
        for word in segment.split(separator: " ") {
            let next = out.isEmpty ? String(word) : out + " " + word
            if next.count > 12 && !out.isEmpty { break }
            out = next
            if out.count >= 8 { break }
        }
        return out
    }
}


/// A policy group as a card of one size in the page's grid: what it is, what it uses now and how
/// its members are doing. A double click opens every member (`GroupSection`) to switch or test.
struct PolicyGroupCard: View {
    @Environment(Core.self) var core
    let group: PolicyGroup
    var filter = ""
    var usage: String? = nil
    var onEdit: (() -> Void)? = nil
    var onCopy: (() -> Void)? = nil
    var onOverride: (() -> Void)? = nil
    var onDefault: (() -> Void)? = nil
    var onRule: (() -> Void)? = nil
    var onReferences: (() -> Void)? = nil
    /// Deletes the group; `nil` when the profile does not own it. Disabled while something
    /// still uses it (the card's usage line says what).
    var onDelete: (() -> Void)? = nil
    var deleteBlocked = false
    @State private var showingMembers = false
    @State private var hovering = false

    static let height: CGFloat = 148
    /// Members listed on the card under the current choice; the rest open with the card.
    static let previewCount = 3
    static let previewRowHeight: CGFloat = 26
    static var cardHeight: CGFloat { height + CGFloat(previewCount) * previewRowHeight + 8 }

    var body: some View {
        let current = group.options.first { $0.name == group.selected }
        let failed = group.options.filter { ($0.latencyMs ?? 0) < 0 }.count
        let tested = group.options.filter { $0.latencyMs != nil }.count
        let testing = core.testingGroups.contains(group.group)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                IconTile(symbol: GroupSection.kindIcon(group.type), size: 28, tint: GroupSection.kindTint(group.type))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(subscriptionShortLabel(group.group)).font(DS.heading).lineLimit(1).truncationMode(.middle)
                        if usage?.contains("默认出口") == true {
                            Text(L("默认出口")).font(DS.footnote.weight(.medium)).foregroundStyle(DS.accent).fixedSize()
                        }
                    }
                    Text(subline).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 4)
                // The group's test sits with its other actions in the header, as an icon.
                // A bare symbol like the "…" beside it, glass only under the pointer: a round
                // button in every card header was heavy. Testing shows progress in its place.
                Button { core.test(group: group.group) } label: {
                    if testing { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "speedometer") }
                }
                .buttonStyle(MoreIconStyle())
                .disabled(!core.canTestNodes || !core.testingNodes.isEmpty || testing)
                .actionHelp(testing ? "正在测试…" : "测试", detail: "测试这个策略组里每个选项的延迟")
                if onEdit != nil || onCopy != nil || onOverride != nil || onDefault != nil || onRule != nil || onReferences != nil {
                    Menu {
                        PolicyGroupMenuItems(members: { showingMembers = true }, onEdit: onEdit, onCopy: onCopy, onOverride: onOverride,
                                             onDefault: onDefault, onRule: onRule, onReferences: onReferences,
                                             onDelete: onDelete, deleteBlocked: deleteBlocked)
                    } label: { Image(systemName: "ellipsis") }
                    .roundMenu()
                    .actionHelp("策略组操作", detail: "查看节点、编辑、复制或删除策略组，或查看引用与执行链")
                    .accessibilityLabel("\(subscriptionNodeLabel(group.group)) 的操作")
                }
            }
            Color.clear.frame(height: 12)
            // What the group uses now, the figure people look for. A manual group switches
            // right here: the row is a menu of its members.
            if canSwitch {
                Menu {
                    ForEach(group.options, id: \.name) { option in
                        Button {
                            if group.selected != option.name { core.select(group: group.group, option: option.name) }
                        } label: {
                            let name = NodeNames.compact(option.name, among: group.options.map(\.name))
                            let latency = option.latencyMs.map { " · " + latencyText($0) } ?? ""
                            if option.name == group.selected { Label(name + latency, systemImage: "checkmark") }
                            else { Text(name + latency) }
                        }
                    }
                    Divider()
                    Button(L("查看全部节点…")) { showingMembers = true }
                } label: { currentRow(current: current, testing: testing, menu: true) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .disabled(core.reloading || core.restarting)
                .appHelp(L("切换这个策略组使用的节点"))
            } else {
                currentRow(current: current, testing: testing, menu: false)
            }
            memberPreview.padding(.top, 8)
            Spacer(minLength: 10)
            Text(counts(tested: tested, failed: failed)).font(DS.footnote.monospacedDigit())
                .foregroundStyle(failed == 0 ? DS.ink3 : failed == tested ? DS.fail : DS.warn)
                .padding(.horizontal, 12)
        }
        .padding(12)
        // As tall as its content; `EqualRowGrid` makes the cards of one row the same height.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glass(highlighted: hovering)
        .contentShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
        .onHover { hovering = $0 }
        .onTapGesture { showingMembers = true }
        .appHelp(L("点击查看全部节点"))
        .accessibilityAction(named: L(AppCommand.groupMembers.shortTitle)) { showingMembers = true }
        // Every member in a sheet of its own: a list, not tiles floating over the next cards.
        .contextMenu {
            PolicyGroupContextMenu(group: group, items: PolicyGroupMenuItems(members: { showingMembers = true }, onEdit: onEdit, onCopy: onCopy,
                                   onOverride: onOverride, onDefault: onDefault, onRule: onRule, onReferences: onReferences,
                                   onDelete: onDelete, deleteBlocked: deleteBlocked, context: true))
        }
        .sheet(isPresented: $showingMembers) {
            GroupMembersSheet(group: group, usage: usage).environment(core)
        }
    }

    /// The first members other than the current one, each with its latency; a manual group
    /// switches by clicking one. "+N" opens every member.
    private var memberPreview: some View {
        let others = group.options.filter { $0.name != group.selected }
        // With more than fit, the last line says how many more instead of one more member.
        let shown = others.prefix(others.count > Self.previewCount ? Self.previewCount - 1 : Self.previewCount)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown), id: \.name) { option in
                let row = HStack(spacing: 8) {
                    Text(NodeNames.compact(option.name, among: group.options.map(\.name)))
                        .font(DS.body).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    LatencyBadge(latency: option.latencyMs, testing: core.testingGroups.contains(group.group) || core.testingNodes.contains(option.name), compact: true).fixedSize()
                }
                .padding(.horizontal, 12).frame(height: Self.previewRowHeight)
                .contentShape(Rectangle())
                if canSwitch {
                    Button { core.select(group: group.group, option: option.name) } label: { row }
                        .buttonStyle(PressableStyle()).disabled(core.reloading || core.restarting)
                        .appHelp(L("切换到 \(subscriptionNodeLabel(option.name))"))
                } else { row.appHelp(subscriptionNodeLabel(option.name)) }
            }
            if others.count > shown.count {
                Button(L("还有 \(others.count - shown.count) 个…")) { showingMembers = true }
                    .inlineLink().padding(.horizontal, 12).frame(height: Self.previewRowHeight - 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// A manual group of a running core switches from the card itself.
    private var canSwitch: Bool { group.isSelectable && core.state == .running && !group.options.isEmpty }

    private func currentRow(current: GroupOption?, testing: Bool, menu: Bool) -> some View {
        HStack(spacing: 8) {
            Text(L("当前")).font(DS.footnote).foregroundStyle(DS.ink3)
            Text(group.selected.isEmpty ? L("未选择") : NodeNames.distinct(group.selected, among: group.options.map(\.name)))
                .font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                .appHelp(subscriptionNodeLabel(group.selected))
            Spacer(minLength: 6)
            LatencyBadge(latency: current?.latencyMs, testing: testing || core.testingNodes.contains(group.selected), compact: true).fixedSize()
            if menu {
                Image(systemName: "chevron.up.chevron.down").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
            }
        }
        .padding(.horizontal, 12).frame(height: 32)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .contentShape(Rectangle())
    }

    /// How it chooses and where it is used.
    private var subline: String {
        var parts = [L(GroupSection.kindLabel(group.type))]
        if let usage, !usage.contains("默认出口") { parts.append(usage) }
        return parts.joined(separator: " · ")
    }

    private func counts(tested: Int, failed: Int) -> String {
        let options = L("\(group.options.count) 个选项")
        guard tested > 0 else { return options }
        return options + " · " + (failed == 0 ? L("\(tested) 个可用") : L("\(tested - failed) 个可用 · \(failed) 个失败"))
    }
}


/// A group's actions, the same in its card and its list row.
struct PolicyGroupMenuItems: View {
    var members: (() -> Void)?
    var onEdit: (() -> Void)?
    var onCopy: (() -> Void)?
    var onOverride: (() -> Void)?
    var onDefault: (() -> Void)?
    var onRule: (() -> Void)?
    var onReferences: (() -> Void)?
    var onDelete: (() -> Void)?
    var deleteBlocked = false
    /// The card's right-click menu: what cannot run is left out (HIG); the “…” menu disables it.
    var context = false

    static let entries: [CommandEntry] = [
        .command(.groupMembers), .separator,
        .command(.edit), .command(.duplicateGroup), .command(.overrideGroup), .command(.setDefaultExit), .command(.relatedRule), .separator,
        .command(.groupReferences), .separator,
        .command(.delete),
    ]

    var commands: CommandSet {
        var set = CommandSet()
        if let members { set.set(.groupMembers, members) }
        if let onEdit { set.set(.edit, onEdit) }
        if let onCopy { set.set(.duplicateGroup, onCopy) }
        if let onOverride { set.set(.overrideGroup, onOverride) }
        if let onDefault { set.set(.setDefaultExit, onDefault) }
        if let onRule { set.set(.relatedRule, onRule) }
        if let onReferences { set.set(.groupReferences, onReferences) }
        if let onDelete {
            set.set(.delete, enabled: !deleteBlocked, title: L(deleteBlocked ? "删除策略组（仍被使用）" : "删除策略组"), destructive: true, onDelete)
        }
        return set
    }

    var body: some View {
        if context { ContextCommands(Self.entries, commands) } else { PullDownCommands(Self.entries, commands) }
    }
}

/// A group's right-click menu: choose its node (a manual group of a running core), test it,
/// then the same actions as its “…” menu (design-system.md 3.4).
struct PolicyGroupContextMenu: View {
    @Environment(Core.self) private var core
    let group: PolicyGroup
    let items: PolicyGroupMenuItems

    var body: some View {
        if group.isSelectable, core.state == .running, !group.options.isEmpty, !core.reloading, !core.restarting {
            Menu(L(AppCommand.selectNode.title)) { // submenu
                ForEach(group.options, id: \.name) { option in
                    Toggle(subscriptionNodeLabel(option.name), isOn: Binding(get: { group.selected == option.name }, set: { on in
                        if on, group.selected != option.name { core.select(group: group.group, option: option.name) }
                    }))
                }
            }
        }
        ContextCommands([.command(.testLatency)], core.groupCommands(group.group))
        Divider()
        items
    }
}

/// A group as a section of the policy page's list (template C, docs/design-system.md 5, 9.3):
/// one line answers "who does it use now, and is it fast" — the name and how it chooses, the
/// current member with its latency (a menu to switch a manual group), how many members work;
/// the disclosure shows every member as a row, a manual group switching by clicking one.
struct PolicyGroupRow: View {
    @Environment(Core.self) var core
    let group: PolicyGroup
    var usage: String? = nil
    @Binding var expanded: Bool
    var onEdit: (() -> Void)? = nil
    var onCopy: (() -> Void)? = nil
    var onOverride: (() -> Void)? = nil
    var onDefault: (() -> Void)? = nil
    var onRule: (() -> Void)? = nil
    var onReferences: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var deleteBlocked = false
    @State private var showingMembers = false
    @State private var hovering = false

    private var canSwitch: Bool { group.isSelectable && core.state == .running && !group.options.isEmpty }
    private var testing: Bool { core.testingGroups.contains(group.group) }
    private var names: [String] { group.options.map(\.name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if expanded {
                VStack(spacing: 0) {
                    ForEach(group.options, id: \.name) { option in member(option) }
                }
                .padding(.bottom, 8)
                .transition(.opacity)
            }
        }
        .sheet(isPresented: $showingMembers) { GroupMembersSheet(group: group, usage: usage).environment(core) }
    }

    private var header: some View {
        headerContent.contextMenu {
            PolicyGroupContextMenu(group: group, items: PolicyGroupMenuItems(members: { showingMembers = true }, onEdit: onEdit, onCopy: onCopy,
                                   onOverride: onOverride, onDefault: onDefault, onRule: onRule, onReferences: onReferences,
                                   onDelete: onDelete, deleteBlocked: deleteBlocked, context: true))
        }
    }

    private var headerContent: some View {
        let current = group.options.first { $0.name == group.selected }
        return HStack(spacing: 12) {
            Button { withAnimation(DS.spring) { expanded.toggle() } } label: {
                HStack(spacing: 12) {
                    Image(systemName: "chevron.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
                        .rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 12)
                    IconTile(symbol: GroupSection.kindIcon(group.type), size: 24, tint: GroupSection.kindTint(group.type))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(subscriptionShortLabel(group.group)).font(DS.bodyStrong).foregroundStyle(DS.ink)
                                .lineLimit(1).truncationMode(.middle)
                            if usage?.contains("默认出口") == true {
                                Text(L("默认出口")).font(DS.footnote).foregroundStyle(DS.accent).fixedSize()
                            }
                        }
                        Text(subline).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(subscriptionNodeLabel(group.group))
            .accessibilityValue(expanded ? L("已展开") : L("已收起"))
            currentChoice(current)
                .frame(minWidth: 160, idealWidth: 220, maxWidth: 260, alignment: .leading)
            Text(counts).font(DS.footnote.monospacedDigit()).foregroundStyle(countsTone)
                .frame(width: 112, alignment: .trailing).lineLimit(1)
            Button { core.test(group: group.group) } label: {
                if testing { ProgressView().controlSize(.mini) } else { Image(systemName: "speedometer") }
            }
            .buttonStyle(MoreIconStyle())
            .disabled(!core.canTestNodes || !core.testingNodes.isEmpty || testing)
            .actionHelp(testing ? "正在测试…" : "测试", detail: "测试这个策略组里每个选项的延迟")
            Menu {
                PolicyGroupMenuItems(members: { showingMembers = true }, onEdit: onEdit, onCopy: onCopy, onOverride: onOverride,
                                     onDefault: onDefault, onRule: onRule, onReferences: onReferences,
                                     onDelete: onDelete, deleteBlocked: deleteBlocked)
            } label: { Image(systemName: "ellipsis") }
            .roundMenu()
            .actionHelp("策略组操作", detail: "查看节点、编辑、复制或删除策略组，或查看引用与执行链")
            .accessibilityLabel("\(subscriptionNodeLabel(group.group)) 的操作")
        }
        .padding(.horizontal, 8).frame(minHeight: 48)
        .rowHighlight(selected: false, hovering: hovering, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .onHover { hovering = $0 }
    }

    /// What the group uses now and how fast it is; a manual group switches from here.
    @ViewBuilder private func currentChoice(_ current: GroupOption?) -> some View {
        let label = HStack(spacing: 8) {
            Text(group.selected.isEmpty ? L("未选择") : NodeNames.distinct(group.selected, among: names))
                .font(DS.body).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                .appHelp(subscriptionNodeLabel(group.selected))
            LatencyBadge(latency: current?.latencyMs, testing: testing || core.testingNodes.contains(group.selected), compact: true).fixedSize()
            if canSwitch {
                Image(systemName: "chevron.up.chevron.down").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
            }
            Spacer(minLength: 0)
        }
        if canSwitch {
            Menu {
                ForEach(group.options, id: \.name) { option in
                    Button {
                        if group.selected != option.name { core.select(group: group.group, option: option.name) }
                    } label: {
                        let name = NodeNames.compact(option.name, among: names)
                        let latency = option.latencyMs.map { " · " + latencyText($0) } ?? ""
                        if option.name == group.selected { Label(name + latency, systemImage: "checkmark") } else { Text(name + latency) }
                    }
                }
            } label: { label }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .disabled(core.reloading || core.restarting)
            .appHelp(L("切换这个策略组使用的节点"))
        } else {
            label
        }
    }

    /// One member: its name, its latency, a check on the current one.
    @ViewBuilder private func member(_ option: GroupOption) -> some View {
        let chosen = option.name == group.selected
        let row = HStack(spacing: 8) {
            Image(systemName: "checkmark").font(DS.footnote).fontWeight(.semibold)
                .foregroundStyle(DS.accent).opacity(chosen ? 1 : 0).frame(width: 14)
            Text(NodeNames.compact(option.name, among: names))
                .font(DS.body).foregroundStyle(chosen ? DS.ink : DS.ink2).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            LatencyBadge(latency: option.latencyMs, testing: testing || core.testingNodes.contains(option.name), compact: true).fixedSize()
        }
        .padding(.leading, 32).padding(.trailing, 16).frame(height: 28)
        .contentShape(Rectangle())
        if canSwitch && !chosen {
            Button { core.select(group: group.group, option: option.name) } label: { row }
                .buttonStyle(PressableStyle()).disabled(core.reloading || core.restarting)
                .appHelp(L("切换到 \(subscriptionNodeLabel(option.name))"))
        } else {
            row.appHelp(subscriptionNodeLabel(option.name))
        }
    }

    /// How it chooses and where it is used.
    private var subline: String {
        var parts = [L(GroupSection.kindLabel(group.type))]
        if let usage, !usage.contains("默认出口") { parts.append(usage) }
        return parts.joined(separator: " · ")
    }

    private var tested: Int { group.options.filter { $0.latencyMs != nil }.count }
    private var failed: Int { group.options.filter { ($0.latencyMs ?? 0) < 0 }.count }
    /// The members, then the verdict once tested (docs/design-system.md 4.2, 4.3).
    private var counts: String {
        let options = L("\(group.options.count) 个选项")
        guard tested > 0 else { return options }
        return failed == 0 ? L("\(tested) 个可用") : L("\(tested - failed) 可用 · \(failed) 失败")
    }
    private var countsTone: Color { tested == 0 || failed == 0 ? DS.ink2 : failed == tested ? DS.fail : DS.warn }
}

/// A group's members as a sheet, opened from its card: a header saying how the group chooses,
/// a search field, one row per member (the current one checked, each with its latency; a
/// manual group of a running core switches by clicking a row) and the group's test.
struct GroupMembersSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let group: PolicyGroup
    var usage: String? = nil
    @State private var filter = ""

    private var canSwitch: Bool { group.isSelectable && core.state == .running }
    private var testing: Bool { core.testingGroups.contains(group.group) }

    private var shown: [GroupOption] {
        guard !filter.isEmpty else { return group.options }
        return group.options.filter { subscriptionNodeLabel($0.name).localizedCaseInsensitiveContains(filter) }
    }

    private var detail: String {
        var parts = [L(GroupSection.kindLabel(group.type))]
        parts.append(group.isSelectable
            ? L(core.state == .running ? "点击节点切换" : "启动代理后可切换")
            : L(GroupSection.orderHint(group.type)))
        if let usage { parts.append(usage) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                IconTile(symbol: GroupSection.kindIcon(group.type), size: 36, tint: GroupSection.kindTint(group.type))
                VStack(alignment: .leading, spacing: 4) {
                    Text(subscriptionShortLabel(group.group)).font(DS.toolbarTitle).lineLimit(1).truncationMode(.middle)
                    Text(detail).font(DS.body).foregroundStyle(DS.ink2).lineLimit(2)
                }
                Spacer(minLength: 12)
                Text(L("\(group.options.count) 个选项")).font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2).padding(.top, 4)
            }
            if group.options.count > 6 { SearchField(prompt: "搜索节点", text: $filter, width: nil) }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(shown, id: \.name) { option in row(option) }
                    if shown.isEmpty {
                        Text(L("没有匹配的节点")).font(DS.body).foregroundStyle(DS.ink3)
                            .frame(maxWidth: .infinity).padding(.vertical, 20)
                    }
                }
                .padding(4)
            }
            .frame(minHeight: 120, maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            HStack(spacing: 8) {
                if testing { ProgressView().controlSize(.small) }
                Button(testing ? "正在测试…" : "测试延迟") { core.test(group: group.group) }
                    .glassButton()
                    .disabled(!core.canTestNodes || !core.testingNodes.isEmpty || testing)
                    .appHelp("测试这个策略组里每个选项的延迟")
                Spacer()
                Button("完成") { dismiss() }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
            }
        }
        // The shared sheet shell: the sheet surface and `onCard`, so the chosen row takes the
        // card's white like every dialog's (it drew the page's warm tone without it).
        .fittedSheet(width: 520)
    }

    private func row(_ option: GroupOption) -> some View {
        GroupMemberRow(group: group, option: option, canSwitch: canSwitch,
                       testing: testing || core.testingNodes.contains(option.name))
    }
}

private struct GroupMemberRow: View {
    @Environment(Core.self) var core
    let group: PolicyGroup
    let option: GroupOption
    let canSwitch: Bool
    let testing: Bool
    @State private var hovering = false

    var body: some View {
        let chosen = group.selected == option.name
        let content = HStack(spacing: 12) {
            Image(systemName: "checkmark").font(DS.footnote).fontWeight(.bold).foregroundStyle(DS.accent)
                .opacity(chosen ? 1 : 0).frame(width: 14)
            Text(subscriptionShortLabel(option.name)).font(chosen ? DS.bodyStrong : DS.body)
                .foregroundStyle(chosen ? DS.ink : DS.ink2).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if let error = option.error, (option.latencyMs ?? 0) < 0 {
                Image(systemName: "exclamationmark.circle").font(DS.footnote).foregroundStyle(DS.fail).appHelp(error)
            }
            LatencyBadge(latency: option.latencyMs, testing: testing)
        }
        .padding(.horizontal, 12).frame(height: 30)
        .rowHighlight(selected: chosen, hovering: hovering && canSwitch, in: RoundedRectangle(cornerRadius: DS.smallRadius - 2, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .appHelp(subscriptionNodeLabel(option.name))
        .contextMenu { ContextCommands([.command(.testLatency)], core.nodeCommands(option.name)) }
        if canSwitch {
            Button { if !chosen { core.select(group: group.group, option: option.name) } } label: { content }
                .buttonStyle(PressableStyle()).disabled(core.reloading || core.restarting)
        } else { content }
    }
}

/// The group's own card on a page; none inside a popover, which is the surface there.
private struct GroupCardSurface: ViewModifier {
    let embedded: Bool
    func body(content: Content) -> some View {
        if embedded { content } else { content.glass() }
    }
}


/// Cards in as many columns as fit (each at least `minimum` wide), every card of a row as tall
/// as the tallest one in it: rows of small groups stay short, and cards side by side line up.
struct EqualRowGrid: Layout {
    var minimum: CGFloat = 260
    var spacing: CGFloat = DS.gap

    private func columns(_ width: CGFloat) -> Int {
        guard width.isFinite, width > 0 else { return 1 }
        return max(1, Int((width + spacing) / (minimum + spacing)))
    }

    private func rows(_ subviews: Subviews, width: CGFloat) -> (column: CGFloat, heights: [CGFloat], count: Int) {
        let count = columns(width)
        let column = (width - spacing * CGFloat(count - 1)) / CGFloat(count)
        var heights: [CGFloat] = []
        for start in stride(from: 0, to: subviews.count, by: count) {
            let row = subviews[start..<min(start + count, subviews.count)]
            heights.append(row.map { $0.sizeThatFits(ProposedViewSize(width: column, height: nil)).height }.max() ?? 0)
        }
        return (column, heights, count)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Unbounded or unknown (a scroll view measuring): three columns' worth.
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? (minimum * 3 + spacing * 2)
        let layout = rows(subviews, width: width)
        let height = layout.heights.reduce(0, +) + spacing * CGFloat(max(0, layout.heights.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = rows(subviews, width: bounds.width)
        var y = bounds.minY
        for (rowIndex, height) in layout.heights.enumerated() {
            for column in 0..<layout.count {
                let index = rowIndex * layout.count + column
                guard index < subviews.count else { break }
                let x = bounds.minX + CGFloat(column) * (layout.column + spacing)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: layout.column, height: height))
            }
            y += height + spacing
        }
    }
}

extension Core {
    /// What a node's right-click menu in a group can do: test it.
    func nodeCommands(_ node: String, enabled: Bool = true) -> CommandSet {
        var set = CommandSet()
        set.set(.testLatency, enabled: enabled && canTestNodes && !testingNodes.contains(node)) { [self] in test(node: node) }
        return set
    }
}

extension Core {
    /// Testing a group, from its right-click menu.
    func groupCommands(_ group: String) -> CommandSet {
        var set = CommandSet()
        set.set(.testLatency, enabled: canTestNodes && testingNodes.isEmpty && !testingGroups.contains(group)) { [self] in test(group: group) }
        return set
    }
}
