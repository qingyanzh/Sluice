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
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            SearchField(prompt: L("搜索节点或策略组"), text: $query, width: nil)
                .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14, pinnedViews: []) {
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
                .padding(16)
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
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(verbatim: title).font(DS.smallStrong).foregroundStyle(DS.ink2).lineLimit(1)
                if let detail { Text(L(detail)).font(DS.caption).foregroundStyle(DS.ink3) }
                Spacer()
                Button(all ? L("全部取消") : L("全选 \(free.count) 个")) {
                    if all { selected.subtract(free) } else { selected.formUnion(free) }
                }
                .buttonStyle(.plain).font(DS.caption).foregroundStyle(DS.accent).disabled(free.isEmpty)
            }
            VStack(spacing: 0) {
                ForEach(nodes, id: \.self) { node in row(node) }
            }
            .background(DS.well, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
        }
    }

    private func row(_ node: String) -> some View {
        let isTaken = taken.contains(node)
        let on = isTaken || selected.contains(node)
        return Button {
            guard !isTaken else { return }
            if selected.contains(node) { selected.remove(node) } else { selected.insert(node) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isTaken ? DS.ink3 : on ? DS.accent : DS.ink3)
                    .font(.system(size: 14))
                Text(verbatim: subscriptionNodeLabel(node)).font(DS.small).foregroundStyle(isTaken ? DS.ink3 : DS.ink)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                if isTaken { Text("已加入").font(DS.caption).foregroundStyle(DS.ink3) }
            }
            .padding(.horizontal, 12).frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(DS.spring, value: on)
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
                Text(phase == .choosing ? L("选择节点，Sluice 会经每个节点实测它的出口 IP；看过结果再决定加入哪些")
                     : L("勾选要加入“允许的出口”的 IP"))
                    .font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                if phase == .choosing { shortcuts }
            }
            .padding(16)
            Divider()
            if phase == .choosing {
                NodeChecklist(catalog: catalog, selected: $selected)
            } else {
                resultList
            }
            Divider()
            footer.padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 500, height: 560)
    }

    private var shortcuts: some View {
        HStack(spacing: 8) {
            if !ownNodes.isEmpty {
                Button { selected = Set(ownNodes) } label: { Label(L("本守护的出口节点（\(ownNodes.count)）"), systemImage: "point.3.connected.trianglepath.dotted") }
                    .tintedButton()
            }
            if let domain {
                Button {
                    Task {
                        guard let api = core.api, let route = try? await api.route("\(domain):443") else { note = L("没有问到规则使用的节点"); return }
                        if ["DIRECT", "REJECT"].contains(route.outbound) { note = L("规则让 \(domain) \(route.outbound == "DIRECT" ? "直连" : "被拒绝")，没有节点可测") }
                        else { selected = [route.outbound]; note = L("规则让 \(domain) 走 \(subscriptionShortLabel(route.outbound))") }
                    }
                } label: { Label("规则当前使用的节点", systemImage: "arrow.triangle.branch") }
                    .tintedButton()
            }
            if let note { Text(verbatim: note).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1) }
        }
    }

    private var resultList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(results) { result in
                    resultRow(result)
                    Divider().opacity(0.4)
                }
            }
            .background(DS.well, in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            .padding(16)
        }
    }

    private func resultRow(_ result: Result) -> some View {
        let known = result.range.map(allowed.contains) ?? false
        let on = result.range.map(chosen.contains) ?? false
        return HStack(spacing: 10) {
            if result.running {
                ProgressView().controlSize(.small).frame(width: 16)
            } else if let range = result.range, !known {
                Button { if on { chosen.remove(range) } else { chosen.insert(range) } } label: {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? DS.accent : DS.ink3).font(.system(size: 14))
                }.buttonStyle(.plain)
            } else {
                Image(systemName: result.ip == nil ? "exclamationmark.circle" : "checkmark.shield")
                    .foregroundStyle(result.ip == nil ? DS.fail : DS.ok).font(.system(size: 13)).frame(width: 16)
            }
            Text(verbatim: subscriptionNodeLabel(result.node)).font(DS.small).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if result.running {
                Text("检测中…").font(DS.caption).foregroundStyle(DS.ink3)
            } else if let ip = result.ip {
                Text(verbatim: ip).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                Text(known ? L("已在列表") : L("新")).font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(known ? DS.ink3 : DS.accent)
                    .padding(.horizontal, 6).frame(height: 16).background((known ? DS.ink3 : DS.accent).opacity(0.12), in: Capsule())
            } else {
                Text(verbatim: result.error ?? L("没有取得出口")).font(DS.caption).foregroundStyle(DS.fail).lineLimit(1).truncationMode(.tail)
                    .help(result.error ?? "")
            }
        }
        .padding(.horizontal, 12).frame(minHeight: 36)
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 10) {
            switch phase {
            case .choosing:
                Text(selected.isEmpty ? L("未选择节点") : L("已选 \(selected.count) 个节点")).font(DS.caption).foregroundStyle(DS.ink3)
                Spacer()
                Button("取消") { done([]) }.glassButton().keyboardShortcut(.cancelAction)
                Button(L("检测所选 \(selected.count) 个节点")) { Task { await measure() } }
                    .glassButton(prominent: true).keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || core.state != .running)
                    .help(core.state == .running ? "" : L("Sluice 运行时才能实测"))
            case .measuring, .results:
                let ok = results.filter { $0.ip != nil }.count, failed = results.filter { !$0.running && $0.ip == nil }.count
                Text(L("\(ok) 个取得出口") + (failed > 0 ? L("，\(failed) 个失败") : "")).font(DS.caption).foregroundStyle(DS.ink3)
                Spacer()
                Button("重新选择") { phase = .choosing }.glassButton().disabled(phase == .measuring)
                Button(chosen.isEmpty ? L("完成") : L("加入 \(chosen.count) 个出口")) { done(Array(chosen).sorted()) }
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
            VStack(alignment: .leading, spacing: 8) {
                Text("添加出口节点").font(DS.heading)
                Text("加入整个策略组时，跟随组内成员和它当前选中的节点；也可以只挑几个节点")
                    .font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                if !catalog.groups.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(catalog.groups) { group in
                            let on = groupsPicked.contains(group.name) || taken.contains(group.name)
                            Button {
                                guard !taken.contains(group.name) else { return }
                                if let i = groupsPicked.firstIndex(of: group.name) { groupsPicked.remove(at: i) } else { groupsPicked.append(group.name) }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: on ? "checkmark" : "square.stack.3d.up").font(.system(size: 10, weight: .semibold))
                                    Text(verbatim: subscriptionNodeLabel(group.name)).lineLimit(1)
                                }
                            }
                            .tintedButton()
                            .opacity(taken.contains(group.name) ? 0.5 : 1)
                            .help(L(GroupSection.kindLabel(group.type)) + " · " + L("\(group.nodes.count) 个节点"))
                        }
                    }
                }
            }
            .padding(16)
            Divider()
            NodeChecklist(catalog: catalog, selected: $selected, taken: taken)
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
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 500, height: 580)
    }
}

/// Makes a policy group just for a guard: its nodes, and how the group picks among them.
struct GuardGroupCreator: View {
    @EnvironmentObject private var core: Core
    let catalog: NodeCatalog
    let suggestedName: String
    let done: (String?) -> Void
    @State private var name = ""
    @State private var type = "fallback"
    @State private var selected: Set<String> = []
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("新建守护专用策略组").font(DS.heading)
                HStack(spacing: 10) {
                    TextField(L("策略组名称"), text: $name).textFieldStyle(.roundedBorder).frame(width: 200)
                    GlassSegmented(options: [("fallback", L("故障转移"), nil), ("url-test", L("自动测试"), nil), ("select", L("手动选择"), nil)],
                                   selection: $type).frame(width: 250)
                }
                Text(L(type == "fallback" ? "按顺序使用第一个可用的节点，坏了自动换下一个"
                       : type == "url-test" ? "定时测速，使用最快的节点" : "在策略页手动选择使用哪个节点"))
                    .font(DS.caption).foregroundStyle(DS.ink3)
                if let error { Text(L(error)).font(DS.caption).foregroundStyle(DS.fail) }
            }
            .padding(16)
            Divider()
            NodeChecklist(catalog: catalog, selected: $selected)
            Divider()
            HStack {
                Text(L("已选 \(selected.count) 个节点")).font(DS.caption).foregroundStyle(DS.ink3)
                Spacer()
                Button("取消") { done(nil) }.glassButton().keyboardShortcut(.cancelAction)
                Button(saving ? L("正在创建…") : L("创建并使用")) { Task { await create() } }
                    .glassButton(prominent: true).keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty || trimmedName.isEmpty || saving)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 520, height: 600)
        .onAppear { if name.isEmpty { name = suggestedName } }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    private func create() async {
        guard !catalog.isGroup(trimmedName) else { error = "已有同名策略组"; return }
        saving = true
        defer { saving = false }
        var group = StructuredConfig.Group()
        group.name = trimmedName
        group.type = type
        group.members = selected.sorted { subscriptionNodeLabel($0).localizedStandardCompare(subscriptionNodeLabel($1)) == .orderedAscending }
        if type != "select" { group.url = "http://www.gstatic.com/generate_204"; group.interval = "300" }
        let expected = core.readConfig()
        if let message = await core.savePolicyGroup(group, originalName: nil, usage: PolicyGroupUse(), path: core.configPath,
                                                    expected: expected, knownGroups: core.policyGroups) {
            error = message
            return
        }
        done(trimmedName)
    }
}
