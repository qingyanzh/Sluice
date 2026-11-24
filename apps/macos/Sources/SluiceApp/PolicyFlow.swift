import SwiftUI

/// The reference graph as a flow, left to right: rules (grouped by the policy they choose),
/// the policies they choose, the groups those reach, and the nodes traffic finally leaves by.
/// Every link is drawn; choosing a box keeps its whole path lit and dims the rest.
struct PolicyFlowWindow: View {
    @EnvironmentObject var core: Core
    @State private var rules: [RuleRow] = []
    @State private var error: String?
    @State private var focus: String?
    @State private var loading = true

    var body: some View {
        let layout = PolicyFlowLayout(groups: core.policyGroups.map { ($0.group, $0.type, $0.options.map(\.name)) },
                                      rules: rules.map { ($0.id, $0.type.uppercased(), $0.policy) })
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                legend(color: DS.violet, text: "规则")
                legend(color: DS.accent, text: "策略组")
                legend(color: DS.teal, text: "节点")
                legend(color: DS.ok, text: "直连")
                Spacer()
                if focus != nil {
                    Button("显示全部") { withAnimation(DS.spring) { focus = nil } }.glassButton()
                }
                Text("点按一个方块，只显示它的上下游").font(DS.caption).foregroundStyle(DS.ink3)
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
            Divider().opacity(0.5)
            if let error { ErrorText(raw: error).padding(24) }
            ScrollView([.horizontal, .vertical]) {
                PolicyFlowCanvas(layout: layout, focus: $focus).padding(32)
            }
            .overlay { if loading { ProgressView() } }
        }
        .frame(minWidth: 900, minHeight: 560)
        .background(DS.page)
        .task(id: core.configPath) {
            do { rules = try await core.loadedRules(path: core.configPath) } catch { self.error = error.localizedDescription }
            loading = false
        }
    }

    private func legend(color: Color, text: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 3, style: .continuous).fill(color).frame(width: 10, height: 10)
            Text(L(text)).font(DS.caption).foregroundStyle(DS.ink2)
        }
    }
}

/// Boxes in columns and the links between them, worked out once from groups and rules.
struct PolicyFlowLayout {
    enum Kind { case rules, group, node, direct, reject }
    struct Box: Identifiable, Hashable {
        let id: String
        let title: String
        let detail: String
        let kind: Kind
        let column: Int
    }
    struct Link: Hashable { let from: String; let to: String }

    private(set) var columns: [[Box]] = []
    private(set) var links: [Link] = []

    /// More nodes than this under one group are one "+N 个节点" box.
    static let nodeLimit = 4

    init(groups: [(name: String, type: String, members: [String])], rules: [(number: Int, type: String, policy: String)]) {
        let byName = Dictionary(groups.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        var depth: [String: Int] = [:]
        var order: [String] = []
        // Rules, one box per policy they choose, in the order the rules first choose it.
        var policies: [String] = []
        var counts: [String: (Int, [String], Bool)] = [:]
        for rule in rules {
            if counts[rule.policy] == nil { policies.append(rule.policy); counts[rule.policy] = (0, [], false) }
            counts[rule.policy]!.0 += 1
            if rule.type == "FINAL" { counts[rule.policy]!.2 = true }
            else if !counts[rule.policy]!.1.contains(rule.type) { counts[rule.policy]!.1.append(rule.type) }
        }
        var boxes: [Box] = []
        for policy in policies {
            let (count, types, final) = counts[policy]!
            let id = "rules:" + policy
            let shown = types.prefix(2).joined(separator: "、") + (types.count > 2 ? L(" 等") : "")
            let detail = final && count == 1 ? L("其余全部流量") : String(format: L("%lld 条"), count) + (shown.isEmpty ? "" : " · " + shown)
            boxes.append(Box(id: id, title: final && count == 1 ? L("兜底规则") : L("规则"), detail: detail, kind: .rules, column: 0))
            if byName[policy] == nil {
                // A rule that chooses DIRECT, REJECT or a node itself: its target stands in the
                // policy column, apart from the same target listed as a group member.
                let upper = policy.uppercased()
                let kind: Kind = upper == "DIRECT" ? .direct : upper.hasPrefix("REJECT") ? .reject : .node
                boxes.append(Box(id: "policy:" + policy, title: kind == .direct ? L("直连") : kind == .reject ? L("拒绝") : subscriptionNodeLabel(policy),
                                 detail: kind == .node ? L("节点") : upper, kind: kind, column: 1))
                links.append(Link(from: id, to: "policy:" + policy))
            } else {
                links.append(Link(from: id, to: policy))
            }
        }
        // Policies and everything they reach, each at the deepest column a path puts it in.
        func visit(_ name: String, _ level: Int, _ path: Set<String>) {
            guard !path.contains(name), level < 12 else { return }
            if depth[name] == nil { order.append(name) }
            depth[name] = max(depth[name] ?? 0, level)
            guard let group = byName[name] else { return }
            for member in group.members where byName[member] != nil { visit(member, level + 1, path.union([name])) }
        }
        for policy in policies { visit(policy, 1, []) }
        for name in order {
            let level = depth[name]!
            if let group = byName[name] {
                let nodes = group.members.filter { byName[$0] == nil }
                boxes.append(Box(id: name, title: name, detail: GroupSection.kindLabel(group.type) + (nodes.isEmpty ? "" : " · " + String(format: L("%lld 个节点"), nodes.count)),
                                 kind: .group, column: level))
                for member in group.members where byName[member] != nil { links.append(Link(from: name, to: member)) }
                let direct = nodes.filter { ["DIRECT", "REJECT"].contains($0.uppercased()) }
                for target in direct {
                    links.append(Link(from: name, to: target.uppercased()))
                    if !boxes.contains(where: { $0.id == target.uppercased() }) {
                        boxes.append(Box(id: target.uppercased(), title: target.uppercased() == "DIRECT" ? L("直连") : L("拒绝"), detail: target.uppercased(),
                                         kind: target.uppercased() == "DIRECT" ? .direct : .reject, column: -1))
                    }
                }
                let leaves = nodes.filter { !["DIRECT", "REJECT"].contains($0.uppercased()) }
                if leaves.count > Self.nodeLimit {
                    let id = "nodes:" + name
                    boxes.append(Box(id: id, title: String(format: L("%lld 个节点"), leaves.count), detail: leaves.prefix(2).map(subscriptionNodeLabel).joined(separator: "、") + L(" 等"), kind: .node, column: -1))
                    links.append(Link(from: name, to: id))
                } else {
                    for leaf in leaves {
                        links.append(Link(from: name, to: leaf))
                        if !boxes.contains(where: { $0.id == leaf }) { boxes.append(Box(id: leaf, title: subscriptionNodeLabel(leaf), detail: L("节点"), kind: .node, column: -1)) }
                    }
                }
            } else if false {
                let upper = name.uppercased()
                let kind: Kind = upper == "DIRECT" ? .direct : upper.hasPrefix("REJECT") ? .reject : .node
                boxes.append(Box(id: name, title: kind == .direct ? L("直连") : kind == .reject ? L("拒绝") : subscriptionNodeLabel(name),
                                 detail: kind == .node ? L("节点") : upper, kind: kind, column: -1))
            }
        }
        // An exit (node, direct, reject) sits one column after the deepest group that lists
        // it, so its links stay short; one a rule chooses directly sits beside the policies.
        let ids = Set(boxes.map(\.id))
        links = links.map { ids.contains($0.to) ? $0 : Link(from: $0.from, to: $0.to.uppercased()) }.filter { ids.contains($0.to) }
        let column = Dictionary(boxes.map { ($0.id, $0.column) }, uniquingKeysWith: { a, _ in a })
        boxes = boxes.map { box in
            guard box.column == -1 else { return box }
            let parents = links.filter { $0.to == box.id }.compactMap { column[$0.from] }.filter { $0 >= 0 }
            return Box(id: box.id, title: box.title, detail: box.detail, kind: box.kind, column: (parents.max() ?? 0) + 1)
        }
        let last = boxes.map(\.column).max() ?? 0
        columns = (0...last).map { column in boxes.filter { $0.column == column } }.filter { !$0.isEmpty }
    }

    /// Every box on a path through `id`, upstream and downstream.
    func path(through id: String) -> Set<String> {
        var lit: Set<String> = [id]
        var down = [id], up = [id]
        while let next = down.popLast() { for link in links where link.from == next && lit.insert(link.to).inserted { down.append(link.to) } }
        while let next = up.popLast() { for link in links where link.to == next && lit.insert(link.from).inserted { up.append(link.from) } }
        return lit
    }
}

private struct BoxFrames: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct PolicyFlowCanvas: View {
    let layout: PolicyFlowLayout
    @Binding var focus: String?

    var body: some View {
        let lit = focus.map(layout.path(through:))
        HStack(alignment: .top, spacing: 56) {
            ForEach(Array(layout.columns.enumerated()), id: \.offset) { index, column in
                VStack(alignment: .leading, spacing: 12) {
                    Text(L(title(index, of: layout.columns.count))).font(DS.captionStrong).foregroundStyle(DS.ink3)
                        .padding(.bottom, 2)
                    ForEach(column) { box in
                        boxView(box, dimmed: lit.map { !$0.contains(box.id) } ?? false)
                            .anchorPreference(key: BoxFrames.self, value: .bounds) { [box.id: $0] }
                    }
                }
            }
        }
        .backgroundPreferenceValue(BoxFrames.self) { anchors in
            GeometryReader { proxy in
                ForEach(layout.links, id: \.self) { link in
                    if let from = anchors[link.from], let to = anchors[link.to] {
                        let a = proxy[from], b = proxy[to]
                        let on = lit.map { $0.contains(link.from) && $0.contains(link.to) } ?? true
                        Path { path in
                            let start = CGPoint(x: a.maxX, y: a.midY), end = CGPoint(x: b.minX, y: b.midY)
                            let bend = max(28, (end.x - start.x) / 2)
                            path.move(to: start)
                            path.addCurve(to: end, control1: CGPoint(x: start.x + bend, y: start.y), control2: CGPoint(x: end.x - bend, y: end.y))
                        }
                        .stroke(on ? color(for: link) : DS.hairline, style: StrokeStyle(lineWidth: on ? 1.6 : 1, lineCap: .round))
                    }
                }
            }
        }
        .animation(DS.spring, value: focus)
    }

    private func title(_ index: Int, of count: Int) -> String {
        if index == 0 { return "规则" }
        return index == 1 ? "策略" : index == count - 1 ? "出口" : "成员"
    }

    private func color(for link: PolicyFlowLayout.Link) -> Color {
        if link.from.hasPrefix("rules:") { return DS.violet.opacity(0.55) }
        if link.to == "DIRECT" { return DS.ok.opacity(0.6) }
        if link.to.hasPrefix("REJECT") { return DS.fail.opacity(0.6) }
        return DS.accent.opacity(0.5)
    }

    private func tint(_ kind: PolicyFlowLayout.Kind) -> Color {
        switch kind {
        case .rules: DS.violet
        case .group: DS.accent
        case .node: DS.teal
        case .direct: DS.ok
        case .reject: DS.fail
        }
    }

    private func boxView(_ box: PolicyFlowLayout.Box, dimmed: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let selected = focus == box.id
        return Button { withAnimation(DS.spring) { focus = selected ? nil : box.id } } label: {
            HStack(spacing: 0) {
                Rectangle().fill(tint(box.kind)).frame(width: 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(box.title).font(DS.smallStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                    Text(box.detail).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.tail)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 188, alignment: .leading)
            .background(DS.surface, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? tint(box.kind) : DS.hairline, lineWidth: selected ? 1.5 : 0.75))
            .opacity(dimmed ? 0.3 : 1)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .appHelp(box.title + " · " + box.detail)
    }
}
