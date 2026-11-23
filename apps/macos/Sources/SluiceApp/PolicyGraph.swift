import SwiftUI

/// How rules, policy groups and nodes refer to each other, as loaded: rules pick a policy,
/// a group lists members, members are groups or nodes. Pure, so it can be tested.
struct PolicyGraph {
    struct Node: Identifiable, Hashable {
        let name: String
        /// `select`, `url-test`… for a group; nil for a node or built-in.
        let groupType: String?
        /// Rule numbers (matching order, from 1) that send traffic here directly.
        var rules: [Int] = []
        /// Groups that list it as a member.
        var parents: [String] = []
        var members: [String] = []
        var id: String { name }
        var isGroup: Bool { groupType != nil }
    }

    private(set) var nodes: [String: Node] = [:]
    /// Policies rules use, in the order rules first use them.
    private(set) var roots: [String] = []
    /// The `FINAL` rule's policy: where everything else goes.
    private(set) var finalPolicy: String?
    /// Groups no rule and no other group uses: they carry no traffic.
    private(set) var unused: [String] = []
    /// Groups that, through their members, contain themselves.
    private(set) var cycles: Set<String> = []

    init(groups: [(name: String, type: String, members: [String])], rules: [(number: Int, policy: String, isFinal: Bool)]) {
        for group in groups { nodes[group.name] = Node(name: group.name, groupType: group.type, members: group.members) }
        for group in groups {
            for member in group.members {
                if nodes[member] == nil { nodes[member] = Node(name: member, groupType: nil) }
                if !nodes[member]!.parents.contains(group.name) { nodes[member]!.parents.append(group.name) }
            }
        }
        for rule in rules {
            if nodes[rule.policy] == nil { nodes[rule.policy] = Node(name: rule.policy, groupType: nil) }
            nodes[rule.policy]!.rules.append(rule.number)
            if !roots.contains(rule.policy) { roots.append(rule.policy) }
            if rule.isFinal { finalPolicy = rule.policy }
        }
        unused = groups.map(\.name).filter { nodes[$0]!.rules.isEmpty && nodes[$0]!.parents.isEmpty }
        for group in groups where reaches(group.name, from: group.name, seen: []) { cycles.insert(group.name) }
    }

    private func reaches(_ target: String, from start: String, seen: Set<String>) -> Bool {
        var pending = nodes[start]?.members ?? []
        var visited = seen
        while let member = pending.popLast() {
            if member == target { return true }
            guard visited.insert(member).inserted, nodes[member]?.isGroup == true else { continue }
            pending.append(contentsOf: nodes[member]?.members ?? [])
        }
        return false
    }

    func node(_ name: String) -> Node? { nodes[name] }

    /// Every group or node traffic can reach from `name`, itself excluded.
    func reachable(from name: String) -> Set<String> {
        var out: Set<String> = []
        var stack = nodes[name]?.members ?? []
        while let next = stack.popLast() {
            guard out.insert(next).inserted else { continue }
            stack.append(contentsOf: nodes[next]?.members ?? [])
        }
        out.remove(name)
        return out
    }

    /// Nodes (not groups) reachable from `name`: what its traffic can finally leave through.
    func exits(from name: String) -> [String] {
        if nodes[name]?.isGroup != true { return [name] }
        return reachable(from: name).filter { nodes[$0]?.isGroup != true }.sorted()
    }
}

struct PolicyGraphSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var rules: [RuleRow] = []
    @State private var error: String?
    @State private var focus: String?
    @State private var loading = true

    private var graph: PolicyGraph {
        PolicyGraph(groups: core.policyGroups.map { ($0.group, $0.type, $0.options.map(\.name)) },
                    rules: rules.map { ($0.id, $0.policy, $0.type.uppercased() == "FINAL") })
    }

    var body: some View {
        let graph = graph
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "point.3.connected.trianglepath.dotted", title: L("引用关系"), detail: L("规则把流量交给策略，策略组再交给成员；点一个名称看它的上下游"))
            if let error { ErrorText(raw: error) }
            HStack(alignment: .top, spacing: 16) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle(text: L("规则使用的策略"))
                        if loading { ProgressView().frame(maxWidth: .infinity) }
                        ForEach(graph.roots, id: \.self) { root in
                            PolicyGraphRow(graph: graph, name: root, depth: 0, path: [], focus: $focus)
                        }
                        if !graph.unused.isEmpty {
                            SectionTitle(text: L("没有被引用的组")).padding(.top, 10)
                            ForEach(graph.unused, id: \.self) { name in
                                PolicyGraphRow(graph: graph, name: name, depth: 0, path: [], focus: $focus)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minWidth: 380, maxWidth: .infinity)
                PolicyGraphDetail(graph: graph, name: focus ?? graph.finalPolicy, focus: $focus)
                    .frame(width: 300)
            }
            .frame(minHeight: 440)
            HStack { Spacer(); Button(L("完成")) { dismiss() }.glassButton(prominent: true) }
        }
        .padding(DS.sheetInset).fittedSheet(width: 820)
        .task {
            do { rules = try await core.loadedRules(path: core.configPath) } catch { self.error = error.localizedDescription }
            loading = false
        }
    }
}

/// One name in the tree; groups open to their members, a loop is cut where it repeats.
private struct PolicyGraphRow: View {
    let graph: PolicyGraph
    let name: String
    let depth: Int
    let path: [String]
    @Binding var focus: String?
    @State private var open = false

    var body: some View {
        let node = graph.node(name)
        let repeated = path.contains(name)
        let groupMembers = (node?.members ?? []).filter { graph.node($0)?.isGroup == true }
        let nodeMembers = (node?.members ?? []).count - groupMembers.count
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if node?.isGroup == true && !repeated {
                    Button { withAnimation(DS.spring) { open.toggle() } } label: {
                        Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold)).frame(width: 14)
                    }.buttonStyle(.plain)
                } else {
                    Spacer().frame(width: 14)
                }
                Image(systemName: node?.isGroup == true ? "square.stack.3d.up" : (["DIRECT", "REJECT"].contains(name) ? "arrow.right.circle" : "globe.asia.australia"))
                    .foregroundStyle(DS.ink3).font(.system(size: 11))
                Button { focus = name } label: {
                    Text(subscriptionNodeLabel(name)).font(focus == name ? DS.smallStrong : DS.small)
                        .foregroundStyle(Semantic.outbound(name)).lineLimit(1)
                }.buttonStyle(.plain)
                if let type = node?.groupType { RuleTypeTag(type: type, compact: true) }
                if depth == 0, let rules = node?.rules, !rules.isEmpty {
                    Text(String(format: L("%lld 条规则"), rules.count)).font(DS.caption).foregroundStyle(DS.ink3)
                }
                if graph.finalPolicy == name && depth == 0 { StatusBadge(text: L("默认出口"), tone: DS.accent) }
                if repeated || graph.cycles.contains(name) && depth > 0 && path.contains(name) { StatusBadge(text: L("循环引用"), tone: DS.fail) }
                if node?.isGroup == true && nodeMembers > 0 && !open {
                    Text(String(format: L("%lld 个节点"), nodeMembers)).font(DS.caption).foregroundStyle(DS.ink3)
                }
            }
            .padding(.leading, CGFloat(depth) * 18)
            if open && !repeated {
                ForEach(groupMembers, id: \.self) { member in
                    PolicyGraphRow(graph: graph, name: member, depth: depth + 1, path: path + [name], focus: $focus)
                }
                if nodeMembers > 0 {
                    let leaves = (node?.members ?? []).filter { graph.node($0)?.isGroup != true }
                    ForEach(Array(leaves.prefix(20)), id: \.self) { member in
                        PolicyGraphRow(graph: graph, name: member, depth: depth + 1, path: path + [name], focus: $focus)
                    }
                    if leaves.count > 20 {
                        Text(String(format: L("还有 %lld 个节点"), leaves.count - 20)).font(DS.caption).foregroundStyle(DS.ink3)
                            .padding(.leading, CGFloat(depth + 1) * 18 + 22)
                    }
                }
            }
        }
    }
}

/// Up and down from one name: which rules and groups send traffic to it, and where it can go.
private struct PolicyGraphDetail: View {
    let graph: PolicyGraph
    let name: String?
    @Binding var focus: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let name, let node = graph.node(name) {
                Text(subscriptionNodeLabel(name)).font(DS.heading).lineLimit(2)
                fact(L("规则"), node.rules.isEmpty ? L("没有规则直接使用") : node.rules.map { String(format: L("第 %lld 条"), $0) }.joined(separator: L("、")))
                VStack(alignment: .leading, spacing: 4) {
                    Text("被这些组引用").font(DS.caption).foregroundStyle(DS.ink3)
                    if node.parents.isEmpty { Text("没有").font(DS.small).foregroundStyle(DS.ink2) }
                    ForEach(node.parents, id: \.self) { parent in
                        Button(subscriptionNodeLabel(parent)) { focus = parent }.inlineLink()
                    }
                }
                if node.isGroup {
                    let exits = graph.exits(from: name)
                    fact(L("最终可能的出口"), exits.isEmpty ? L("没有节点（流量会被拒绝）") : String(format: L("%lld 个"), exits.count))
                    if graph.cycles.contains(name) { Text("这个组经过成员又引用了自己").font(DS.small).foregroundStyle(DS.fail) }
                }
            } else {
                Text("选择左边的一个名称").font(DS.small).foregroundStyle(DS.ink2)
            }
            Spacer()
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(DS.caption).foregroundStyle(DS.ink3)
            Text(value).font(DS.small).fixedSize(horizontal: false, vertical: true)
        }
    }
}
