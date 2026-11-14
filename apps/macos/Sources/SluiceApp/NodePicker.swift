import AppKit
import SwiftUI

/// The profile's strategy groups and their proxy nodes, plus nodes no group lists.
struct NodeCatalog: Equatable {
    struct Group: Equatable, Identifiable {
        let name: String
        let type: String
        let nodes: [String]
        /// The node the group uses now, when the core is running.
        var current: String? = nil
        /// The group lists DIRECT, which a guard never uses.
        var hasDirect = false
        var id: String { name }
    }
    var groups: [Group] = []
    var loose: [String] = []

    /// Every node a set of names leads to: groups expand to their nodes, in order, once each.
    func expand(_ names: [String]) -> [String] {
        var out: [String] = []
        for name in names {
            let nodes = groups.first { $0.name == name }?.nodes ?? [name]
            for node in nodes where !out.contains(node) { out.append(node) }
        }
        return out
    }

    func isGroup(_ name: String) -> Bool { groups.contains { $0.name == name } }
}

extension Core {
    /// Strategy groups and nodes: the core's live list while it runs (subscription members
    /// included), the profile's otherwise. Nested groups and built-ins are left out of members.
    var nodeCatalog: NodeCatalog {
        let builtIns: Set<String> = ["DIRECT", "REJECT"]
        if !policyGroups.isEmpty {
            let names = Set(policyGroups.map(\.group))
            let groups = strategyGroups.map { g in
                NodeCatalog.Group(name: g.group, type: g.type,
                                  nodes: g.options.map(\.name).filter { !builtIns.contains($0) && !names.contains($0) },
                                  current: g.selected.isEmpty ? nil : g.selected,
                                  hasDirect: g.options.contains { $0.name == "DIRECT" })
            }.filter { !$0.nodes.isEmpty }
            let grouped = Set(groups.flatMap(\.nodes))
            var seen = Set<String>()
            let loose = policyGroups.flatMap { $0.options.map(\.name) }
                .filter { !builtIns.contains($0) && !names.contains($0) && !grouped.contains($0) && seen.insert($0).inserted }
            return NodeCatalog(groups: groups, loose: loose)
        }
        let configured = StructuredConfig(readConfig()).strategyGroups.map(\.value)
        let names = Set(configured.map(\.name))
        return NodeCatalog(groups: configured.map { g in
            NodeCatalog.Group(name: g.name, type: g.type, nodes: g.members.filter { !builtIns.contains($0) && !names.contains($0) },
                              hasDirect: g.members.contains("DIRECT"))
        }.filter { !$0.nodes.isEmpty })
    }
}

/// A searchable, grouped checklist of nodes; a group's header ticks or clears all of it.
struct NodeChecklist: View {
    let catalog: NodeCatalog
    @Binding var selected: Set<String>
    /// Nodes already in use: shown, ticked and fixed.
    var taken: Set<String> = []
    /// Whole groups chosen as one item (the guard's exit nodes), when offered.
    var wholeGroups: Binding<[String]>? = nil
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            SearchField(prompt: L("搜索节点或策略组"), text: $query, width: nil)
                .padding(.horizontal, 20).padding(.bottom, 12)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18, pinnedViews: []) {
                    if let wholeGroups, !catalog.groups.filter({ matches($0.name) }).isEmpty {
                        PickerSection(title: "整组") {
                            ForEach(catalog.groups.filter { matches($0.name) }) { group in
                                let isTaken = taken.contains(group.name)
                                PickerRow(title: subscriptionNodeLabel(group.name),
                                          detail: [L(GroupSection.kindLabel(group.type)), L("\(group.nodes.count) 个节点")].joined(separator: " · "),
                                          ticked: isTaken ? nil : wholeGroups.wrappedValue.contains(group.name),
                                          takenNote: isTaken ? "已加入" : nil,
                                          action: {
                                              if let i = wholeGroups.wrappedValue.firstIndex(of: group.name) { wholeGroups.wrappedValue.remove(at: i) }
                                              else { wholeGroups.wrappedValue.append(group.name) }
                                          }) {
                                    Image(systemName: "square.stack.3d.up").font(.system(size: 13, weight: .medium)).foregroundStyle(DS.ink2)
                                }
                            }
                        }
                    }
                    ForEach(catalog.groups) { group in
                        let nodes = group.nodes.filter { matches($0) || matches(group.name) }
                        if !nodes.isEmpty { section(title: subscriptionNodeLabel(group.name), detail: GroupSection.kindLabel(group.type), nodes: nodes) }
                    }
                    let loose = catalog.loose.filter(matches)
                    if !loose.isEmpty { section(title: L("其他节点"), detail: nil, nodes: loose) }
                    if catalog.groups.isEmpty && catalog.loose.isEmpty {
                        Text("配置里还没有节点").font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity).padding(.vertical, 30)
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 16)
            }
        }
    }

    private func matches(_ name: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || name.localizedCaseInsensitiveContains(q) || subscriptionNodeLabel(name).localizedCaseInsensitiveContains(q)
    }

    private func section(title: String, detail: String?, nodes: [String]) -> some View {
        let free = nodes.filter { !taken.contains($0) }
        let all = !free.isEmpty && free.allSatisfy(selected.contains)
        let toggleAll = Button(all ? L("取消全选") : L("全选")) {
            if all { selected.subtract(free) } else { selected.formUnion(free) }
        }
        .buttonStyle(.plain).font(DS.caption).foregroundStyle(DS.accent).disabled(free.isEmpty)
        return PickerSection(title: detail.map { "\(title) · \(L($0))" } ?? title, trailing: AnyView(toggleAll)) {
            ForEach(nodes, id: \.self) { node in
                PickerRow(title: subscriptionNodeLabel(node), ticked: taken.contains(node) ? nil : selected.contains(node),
                          takenNote: taken.contains(node) ? "已加入" : nil,
                          action: { if selected.contains(node) { selected.remove(node) } else { selected.insert(node) } }) {
                    Image(systemName: "circle.hexagongrid").font(.system(size: 13, weight: .medium)).foregroundStyle(DS.ink2)
                }
            }
        }
    }
}

/// "获取出口 IP": pick nodes, check what each one's exit is, then choose which to allow.
/// Nothing is added before you have seen the results.
struct ExitFinder: View {
    @EnvironmentObject private var core: Core
    let catalog: NodeCatalog
    /// The guard's own exit nodes (route mode), expanded, for the first shortcut.
    let ownNodes: [String]
    /// A guarded domain, to ask which node the rules use for it.
    let domain: String?
    /// Exits already allowed.
    let allowed: [String]
    let done: ([String]) -> Void

    private struct Result: Identifiable {
        let node: String
        var ip: String?
        var error: String?
        var running = true
        var id: String { node }
        var range: String? { ip.map { $0.contains(":") ? "\($0)/128" : "\($0)/32" } }
    }

    @State private var selected: Set<String> = []
    @State private var results: [Result] = []
    @State private var chosen: Set<String> = []
    @State private var phase = Phase.choosing
    @State private var note: String?
    private enum Phase { case choosing, measuring, results }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("获取出口 IP").font(DS.heading)
                Text(phase == .choosing ? L("选择节点实测出口 IP，确认后再加入") : L("勾选要加入的出口"))
                    .font(DS.small).foregroundStyle(DS.ink2)
                if phase == .choosing { shortcuts }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 12)
            if phase == .choosing {
                NodeChecklist(catalog: catalog, selected: $selected)
            } else {
                resultList
            }
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 460, height: 560)
        .background(Backdrop())
    }

    private var shortcuts: some View {
        HStack(spacing: 8) {
            if !ownNodes.isEmpty {
                Button { selected = Set(ownNodes) } label: { Label(L("当前出口节点 \(ownNodes.count)"), systemImage: "point.3.connected.trianglepath.dotted") }
                    .tintedButton()
            }
            if let domain {
                Button {
                    Task {
                        guard let api = core.api, let route = try? await api.route("\(domain):443") else { note = L("未取得规则节点"); return }
                        if ["DIRECT", "REJECT"].contains(route.outbound) { note = L(route.outbound == "DIRECT" ? "规则为直连" : "规则为拒绝") }
                        else { selected = [route.outbound]; note = subscriptionShortLabel(route.outbound) }
                    }
                } label: { Label("规则所用节点", systemImage: "arrow.triangle.branch") }
                    .tintedButton()
            }
            if let note { Text(verbatim: note).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1) }
        }
    }

    private var resultList: some View {
        ScrollView {
            PickerSection(title: "检测结果") {
                ForEach(results) { result in resultRow(result) }
            }
            .padding(.horizontal, 20).padding(.bottom, 16)
        }
    }

    private func resultRow(_ result: Result) -> some View {
        let known = result.range.map(allowed.contains) ?? false
        let on = result.range.map(chosen.contains) ?? false
        let choosable = !result.running && result.range != nil && !known
        return Button {
            guard choosable, let range = result.range else { return }
            if on { chosen.remove(range) } else { chosen.insert(range) }
        } label: {
            HStack(spacing: 12) {
                Group {
                    if result.running { ProgressView().controlSize(.small) }
                    else if result.ip == nil { Image(systemName: "exclamationmark.circle").foregroundStyle(DS.fail) }
                    else { Image(systemName: "circle.hexagongrid").foregroundStyle(DS.ink2) }
                }
                .font(.system(size: 13, weight: .medium)).frame(width: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: subscriptionNodeLabel(result.node)).font(DS.label).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                    if result.running {
                        Text("检测中").font(DS.caption).foregroundStyle(DS.ink3)
                    } else if let ip = result.ip {
                        Text(verbatim: ip).font(DS.code).foregroundStyle(DS.ink2).textSelection(.enabled)
                    } else {
                        Text(verbatim: result.error ?? L("未取得出口")).font(DS.caption).foregroundStyle(DS.fail).lineLimit(1).help(result.error ?? "")
                    }
                }
                Spacer(minLength: 8)
                if known {
                    Text("已在列表").font(DS.caption).foregroundStyle(DS.ink3)
                } else if choosable {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16)).foregroundStyle(on ? DS.accent : DS.ink3.opacity(0.7))
                }
            }
            .padding(.horizontal, 12).frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(DS.spring, value: on)
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 10) {
            switch phase {
            case .choosing:
                Text(selected.isEmpty ? L("未选择节点") : L("已选 \(selected.count) 个节点")).font(DS.caption).foregroundStyle(DS.ink3)
                Spacer()
                Button("取消") { done([]) }.glassButton().keyboardShortcut(.cancelAction)
                Button(selected.isEmpty ? L("检测") : L("检测 \(selected.count) 个节点")) { Task { await measure() } }
                    .glassButton(prominent: true).keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || core.state != .running)
                    .help(core.state == .running ? "" : L("Sluice 运行时可用"))
            case .measuring, .results:
                let ok = results.filter { $0.ip != nil }.count, failed = results.filter { !$0.running && $0.ip == nil }.count
                Text(L("\(ok) 个成功") + (failed > 0 ? " · " + L("\(failed) 个失败") : "")).font(DS.caption).foregroundStyle(DS.ink3)
                Spacer()
                Button("重新选择") { phase = .choosing }.glassButton().disabled(phase == .measuring)
                Button(chosen.isEmpty ? L("完成") : L("加入 \(chosen.count) 个")) { done(Array(chosen).sorted()) }
                    .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(phase == .measuring)
            }
        }
    }

    private func measure() async {
        guard let api = core.api else { return }
        let nodes = catalog.expand(Array(selected)).sorted { subscriptionNodeLabel($0).localizedStandardCompare(subscriptionNodeLabel($1)) == .orderedAscending }
        results = nodes.map { Result(node: $0) }
        chosen = []
        phase = .measuring
        // A few nodes at a time; each answer shows as it comes.
        var queue = nodes[...]
        await withTaskGroup(of: (String, String?, String?).self) { group in
            func next() {
                guard let node = queue.popFirst() else { return }
                group.addTask {
                    do {
                        let exit = try await api.measureExits(policy: node).first
                        return (node, exit?.ip, exit?.error)
                    } catch { return (node, nil, error.localizedDescription) }
                }
            }
            for _ in 0..<4 { next() }
            for await (node, ip, error) in group {
                if let index = results.firstIndex(where: { $0.node == node }) {
                    results[index].ip = ip; results[index].error = error; results[index].running = false
                    if let range = results[index].range, !allowed.contains(range) { chosen.insert(range) }
                }
                next()
            }
        }
        phase = .results
    }
}

/// Picks the guard's exit nodes: whole groups (they follow their members and current choice)
/// or single nodes.
struct RouteNodePicker: View {
    let catalog: NodeCatalog
    let taken: Set<String>
    let done: ([String]) -> Void
    @State private var selected: Set<String> = []
    @State private var groupsPicked: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("添加出口节点").font(DS.heading)
                Text("整组加入时跟随组的成员和当前选择").font(DS.small).foregroundStyle(DS.ink2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 12)
            NodeChecklist(catalog: catalog, selected: $selected, taken: taken, wholeGroups: $groupsPicked)
            Divider()
            HStack {
                Spacer()
                Button("取消") { done([]) }.glassButton().keyboardShortcut(.cancelAction)
                let count = groupsPicked.count + selected.count
                Button(count == 0 ? L("添加") : L("添加 \(count) 项")) {
                    done(groupsPicked + selected.sorted { subscriptionNodeLabel($0).localizedStandardCompare(subscriptionNodeLabel($1)) == .orderedAscending })
                }
                .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(count == 0)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 460, height: 580)
        .background(Backdrop())
    }
}
