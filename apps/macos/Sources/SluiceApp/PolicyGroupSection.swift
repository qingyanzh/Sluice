import AppKit
import Charts
import ServiceManagement
import SwiftUI

/// A policy group with every option laid out, so the current choice, latency and
/// availability compare at a glance. Manual groups switch by clicking an option.
struct GroupSection: View {
    @EnvironmentObject var core: Core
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
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(DS.spring) { expanded.wrappedValue.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        if !embedded {
                            Image(systemName: "chevron.right")
                                .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                                .font(DS.caption).foregroundStyle(DS.ink2)
                        }
                        IconTile(symbol: kindIcon, size: 28, tint: kindTint)
                        // Two lines: the name, then how it chooses and where it is used.
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(subscriptionShortLabel(group.group)).font(DS.heading).lineLimit(1)
                                if let source = PolicyOrganization.importedSource(of: group.group) {
                                    Text(source).font(DS.caption).foregroundStyle(DS.ink2)
                                        .padding(.horizontal, 7).frame(height: 18)
                                        .quietPanel(in: Capsule())
                                }
                                if let usage, usage.contains("默认出口") {
                                    Text(L("默认出口")).font(DS.caption.weight(.medium)).foregroundStyle(DS.accent)
                                }
                            }
                            Text(subline).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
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
                        if let onEdit { Button("编辑策略组", action: onEdit) }
                        if let onCopy { Button("复制为本地策略组…", action: onCopy) }
                        if let onOverride { Button("在本机修改此组…", action: onOverride) }
                        if let onDefault { Button("设为默认出口", action: onDefault) }
                        if let onRule { Button("关联专用规则…", action: onRule) }
                        if let onReferences { Divider(); Button("查看引用与执行链", action: onReferences) }
                    } label: { Image(systemName: "ellipsis") }
                    .roundMenu()
                    .actionHelp("策略组操作", detail: "编辑、复制策略组，或查看引用与执行链")
                    .accessibilityLabel("\(subscriptionNodeLabel(group.group)) 的操作")
                }
                if tested > 0 {
                    Text(failed == 0 ? "\(tested) 个可用" : "\(tested - failed) 个可用 · \(failed) 个失败")
                        .font(DS.caption).monospacedDigit().foregroundStyle(failed == 0 ? DS.ink2 : failed == tested ? DS.fail : DS.warn)
                }
                if interactive && core.testingGroups.contains(group.group) { ProgressView().controlSize(.small).accessibilityLabel("正在测试") }
                Button(interactive && core.testingGroups.contains(group.group) ? "测试中…" : "测试") { core.test(group: group.group) }.glassButton()
                    .disabled(!interactive || !core.canTestNodes || !core.testingNodes.isEmpty || core.testingGroups.contains(group.group))
                    .appHelp("测试这个策略组里每个选项的延迟")
            }
            if let note = group.noteText {
                Label { Text(note).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true) }
                    icon: { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(DS.warn) }
                    .padding(10)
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
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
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
    @EnvironmentObject var core: Core
    let group: PolicyGroup
    let option: GroupOption
    var interactive = true
    @State private var hovering = false

    var body: some View {
        optionContent.contextMenu {
            Button(core.testingNodes.contains(option.name) ? "测试中…" : "测试节点") { core.test(node: option.name) }
                .disabled(!interactive || !core.canTestNodes || core.testingNodes.contains(option.name))
        }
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
        return HStack(spacing: 6) {
            if chosen { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(DS.accent) }
            ViewThatFits(in: .horizontal) {
                Text(subscriptionShortLabel(option.name)).lineLimit(1).fixedSize()
                Text(NodeNames.compact(option.name, among: group.options.map(\.name)))
                    .lineLimit(1).truncationMode(.middle)
            }
            .font(chosen ? DS.labelStrong : DS.label)
            .foregroundStyle(chosen ? DS.ink : DS.ink2)
            Spacer(minLength: 6)
            LatencyBadge(latency: option.latencyMs, testing: interactive && (core.testingGroups.contains(group.group) || core.testingNodes.contains(option.name)), compact: true)
                .fixedSize()
        }
        .padding(.horizontal, 11).padding(.vertical, 7).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .rowHighlight(selected: chosen, hovering: hovering && group.isSelectable, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .overlay {
            if chosen {
                RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.accent.opacity(0.35), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(DS.spring, value: chosen)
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
    @EnvironmentObject var core: Core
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
            HStack(spacing: 10) {
                IconTile(symbol: GroupSection.kindIcon(group.type), size: 28, tint: GroupSection.kindTint(group.type))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(subscriptionShortLabel(group.group)).font(DS.heading).lineLimit(1).truncationMode(.middle)
                        if usage?.contains("默认出口") == true {
                            Text(L("默认出口")).font(DS.caption.weight(.medium)).foregroundStyle(DS.accent).fixedSize()
                        }
                    }
                    Text(subline).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 4)
                if onEdit != nil || onCopy != nil || onOverride != nil || onDefault != nil || onRule != nil || onReferences != nil {
                    Menu {
                        Button("查看节点") { showingMembers = true }
                        Divider()
                        if let onEdit { Button("编辑策略组", action: onEdit) }
                        if let onCopy { Button("复制为本地策略组…", action: onCopy) }
                        if let onOverride { Button("在本机修改此组…", action: onOverride) }
                        if let onDefault { Button("设为默认出口", action: onDefault) }
                        if let onRule { Button("关联专用规则…", action: onRule) }
                        if let onReferences { Divider(); Button("查看引用与执行链", action: onReferences) }
                        if let onDelete {
                            Divider()
                            Button(deleteBlocked ? "删除策略组（仍被使用）" : "删除策略组", role: .destructive, action: onDelete).disabled(deleteBlocked)
                        }
                    } label: { Image(systemName: "ellipsis") }
                    .roundMenu()
                    .actionHelp("策略组操作", detail: "查看节点、编辑、复制或删除策略组，或查看引用与执行链")
                    .accessibilityLabel("\(subscriptionNodeLabel(group.group)) 的操作")
                }
            }
            Spacer(minLength: 10)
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
            memberPreview.padding(.top, 6)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                Text(counts(tested: tested, failed: failed)).font(DS.caption.monospacedDigit())
                    .foregroundStyle(failed == 0 ? DS.ink2 : failed == tested ? DS.fail : DS.warn)
                Spacer(minLength: 6)
                Button(testing ? "测试中…" : "测试") { core.test(group: group.group) }
                    .buttonStyle(SecondaryCapsuleStyle()).controlSize(.small)
                    .disabled(!core.canTestNodes || !core.testingNodes.isEmpty || testing)
                    .appHelp("测试这个策略组里每个选项的延迟")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: Self.cardHeight, maxHeight: Self.cardHeight, alignment: .topLeading)
        .glass(highlighted: hovering)
        .contentShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
        .onHover { hovering = $0 }
        .onTapGesture { showingMembers = true }
        .appHelp(L("点击查看全部节点"))
        .accessibilityAction(named: L("查看节点")) { showingMembers = true }
        .solidPopover(isPresented: $showingMembers, arrowEdge: .trailing) {
            ScrollView {
                GroupSection(group: group, filter: filter, interactive: true, usage: usage, embedded: true)
                    .environment(\.onCard, true)
            }
            .nestedScroll()
            .frame(width: 560).frame(maxHeight: 560)
            .fixedSize(horizontal: false, vertical: true)
            .padding(4)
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
                        .font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    LatencyBadge(latency: option.latencyMs, testing: core.testingGroups.contains(group.group) || core.testingNodes.contains(option.name), compact: true).fixedSize()
                }
                .padding(.horizontal, 10).frame(height: Self.previewRowHeight)
                .contentShape(Rectangle())
                if canSwitch {
                    Button { core.select(group: group.group, option: option.name) } label: { row }
                        .buttonStyle(PressableStyle()).disabled(core.reloading || core.restarting)
                        .appHelp(L("切换到 \(subscriptionNodeLabel(option.name))"))
                } else { row.appHelp(subscriptionNodeLabel(option.name)) }
            }
            if others.count > shown.count {
                Button(L("还有 \(others.count - shown.count) 个…")) { showingMembers = true }
                    .inlineLink().padding(.horizontal, 10).frame(height: Self.previewRowHeight - 6)
            }
            Spacer(minLength: 0)
        }
        .frame(height: CGFloat(Self.previewCount) * Self.previewRowHeight, alignment: .top)
        .clipped()
    }

    /// A manual group of a running core switches from the card itself.
    private var canSwitch: Bool { group.isSelectable && core.state == .running && !group.options.isEmpty }

    private func currentRow(current: GroupOption?, testing: Bool, menu: Bool) -> some View {
        HStack(spacing: 8) {
            Text(L("当前")).font(DS.caption).foregroundStyle(DS.ink3)
            Text(group.selected.isEmpty ? L("未选择") : NodeNames.distinct(group.selected, among: group.options.map(\.name)))
                .font(DS.labelStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                .appHelp(subscriptionNodeLabel(group.selected))
            Spacer(minLength: 6)
            LatencyBadge(latency: current?.latencyMs, testing: testing || core.testingNodes.contains(group.selected), compact: true).fixedSize()
            if menu {
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(DS.ink3)
            }
        }
        .padding(.horizontal, 10).frame(height: 32)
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


/// The group's own card on a page; none inside a popover, which is the surface there.
private struct GroupCardSurface: ViewModifier {
    let embedded: Bool
    func body(content: Content) -> some View {
        if embedded { content } else { content.glass() }
    }
}
