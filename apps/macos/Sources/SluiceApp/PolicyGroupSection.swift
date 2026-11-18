import AppKit
import Charts
import ServiceManagement
import SwiftUI

/// Content-sized columns keep small groups compact instead of stretching their
/// options across the card. Re-measure at the capped width to allow two-line names.
struct PolicyOptionsLayout: Layout {
    var spacing: CGFloat = 8
    var minimumTileWidth: CGFloat = 120
    var maximumTileWidth: CGFloat = 320

    func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let tileWidth = min(width, max(minimumTileWidth, min(maximumTileWidth, ceil(ideal.width))))
            let height = ceil(subview.sizeThatFits(ProposedViewSize(width: tileWidth, height: nil)).height)
            if x > 0 && x + tileWidth > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(x: x, y: y, width: tileWidth, height: height))
            x += tileWidth + spacing
            rowHeight = max(rowHeight, height)
        }
        return frames
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let idealWidth = subviews.reduce(CGFloat.zero) { width, subview in
            width + max(minimumTileWidth, min(maximumTileWidth, ceil(subview.sizeThatFits(.unspecified).width)))
        } + CGFloat(max(0, subviews.count - 1)) * spacing
        let width = max(1, proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? idealWidth)
        let frames = frames(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: max(1, bounds.width), subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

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
    var onDefault: (() -> Void)? = nil
    var onRule: (() -> Void)? = nil
    var onReferences: (() -> Void)? = nil

    /// What the order of a group's members means for its type, as a short hint.
    static func orderHint(_ type: String) -> String {
        switch type.lowercased() {
        case "fallback": "按顺序使用首个可用的"
        case "url-test": "定时测速，使用最快的"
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

    private var kindIcon: String {
        switch group.type {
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
    private var kindTint: Color {
        switch group.type {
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
                        Image(systemName: "chevron.right")
                            .rotationEffect(.degrees(expanded.wrappedValue ? 90 : 0))
                            .font(DS.caption).foregroundStyle(DS.ink2)
                        IconTile(symbol: kindIcon, size: 28, tint: kindTint)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(subscriptionShortLabel(group.group)).font(DS.heading).lineLimit(1)
                                if let source = PolicyOrganization.importedSource(of: group.group) {
                                    Text(source).font(DS.caption).foregroundStyle(DS.ink2)
                                        .padding(.horizontal, 7).frame(height: 18)
                                        .quietPanel(in: Capsule())
                                }
                            }
                            Text(group.isSelectable ? "\(Self.kindLabel(group.type)) · \(!interactive ? "只读预览" : core.state == .running ? "点击选项切换" : "点击选项测速")" : "\(Self.kindLabel(group.type)) · \(group.selectionDescription)")
                                .font(DS.caption).foregroundStyle(DS.ink2)
                            if group.isSelectable && !expanded.wrappedValue {
                                Text("当前：\(subscriptionShortLabel(group.selected)) · \(group.options.count) 个选项")
                                    .font(DS.caption).foregroundStyle(DS.accent).lineLimit(1)
                            }
                            if let usage { Text(usage).font(DS.caption).foregroundStyle(usage.contains("默认出口") ? DS.accent : DS.ink3) }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(expanded.wrappedValue ? "折叠" : "展开")策略组 \(subscriptionNodeLabel(group.group))")
                .appHelp(expanded.wrappedValue ? "折叠成员列表" : "展开成员列表")
                Spacer(minLength: 8)
                if onEdit != nil || onCopy != nil || onDefault != nil || onRule != nil || onReferences != nil {
                    Menu {
                        if let onEdit { Button("编辑策略组", action: onEdit) }
                        if let onCopy { Button("复制为我的组…", action: onCopy) }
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
            if expanded.wrappedValue {
                PolicyOptionsLayout {
                    ForEach(group.options.filter { filter.isEmpty || subscriptionNodeLabel(group.group).localizedCaseInsensitiveContains(filter) || subscriptionNodeLabel($0.name).localizedCaseInsensitiveContains(filter) }, id: \.name) { OptionChip(group: group, option: $0, interactive: interactive) }
                }
            }
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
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
            Text(subscriptionShortLabel(option.name)).font((chosen ? DS.labelStrong : DS.label))
                .foregroundStyle(chosen ? DS.ink : DS.ink2)
                .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            LatencyBadge(latency: option.latencyMs, testing: interactive && (core.testingGroups.contains(group.group) || core.testingNodes.contains(option.name)), compact: true)
                .fixedSize()
        }
        .padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 32)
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
