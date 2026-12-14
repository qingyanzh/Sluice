import AppKit
import SwiftUI

/// The profile's strategy groups and their proxy nodes, plus nodes no group lists.
struct NodeCatalog: Equatable {
    struct Group: Equatable, Identifiable {
        let name: String
        let type: String
        let nodes: [String]
        /// What the group uses now in words (`PolicyGroupFacts.current`), when the core lists it.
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
        if !policyGroups.isEmpty {
            let names = Set(policyGroups.map(\.group))
            let context = groupContext()
            let groups = realStrategyGroups.map { g in
                NodeCatalog.Group(name: g.group, type: g.type,
                                  nodes: g.options.map(\.name).filter { !Outbound.isBuiltIn($0) && !names.contains($0) },
                                  current: g.selected.isEmpty ? nil : context.facts(g).current,
                                  hasDirect: g.options.contains { Outbound.isDirect($0.name) })
            }.filter { !$0.nodes.isEmpty }
            let grouped = Set(groups.flatMap(\.nodes))
            var seen = Set<String>()
            let loose = policyGroups.flatMap { $0.options.map(\.name) }
                .filter { !Outbound.isBuiltIn($0) && !names.contains($0) && !grouped.contains($0) && seen.insert($0).inserted }
            return NodeCatalog(groups: groups, loose: loose)
        }
        let configured = StructuredConfig(readConfig()).strategyGroups.map(\.value)
        let names = Set(configured.map(\.name))
        return NodeCatalog(groups: configured.map { g in
            NodeCatalog.Group(name: g.name, type: g.type, nodes: g.members.filter { !Outbound.isBuiltIn($0) && !names.contains($0) },
                              hasDirect: g.members.contains(where: Outbound.isDirect))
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
    /// The search prompt, which also names the window.
    var prompt = "节点或策略组"
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            SearchField(prompt: L(prompt), text: $query, width: nil)
                .padding(.horizontal, DS.sheetInset).padding(.top, 12).padding(.bottom, 4)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16, pinnedViews: []) {
                    if let wholeGroups, !catalog.groups.filter({ matches($0.name) }).isEmpty {
                        PickerSection(title: "加入整组 · 随组成员与当前选择更新") {
                            ForEach(catalog.groups.filter { matches($0.name) }) { group in
                                let isTaken = taken.contains(group.name)
                                PickerRow(title: subscriptionNodeLabel(group.name),
                                          detail: [L(PolicyGroupKind.label(group.type)), L("\(group.nodes.count) 个节点")].joined(separator: " · "),
                                          ticked: isTaken ? nil : wholeGroups.wrappedValue.contains(group.name),
                                          takenNote: isTaken ? "已加入" : nil,
                                          action: {
                                              if let i = wholeGroups.wrappedValue.firstIndex(of: group.name) { wholeGroups.wrappedValue.remove(at: i) }
                                              else { wholeGroups.wrappedValue.append(group.name) }
                                          }) {
                                    Image(systemName: "square.stack.3d.up").font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2)
                                }
                            }
                        }
                    }
                    ForEach(catalog.groups) { group in
                        let nodes = group.nodes.filter { matches($0) || matches(group.name) }
                        if !nodes.isEmpty { section(title: subscriptionNodeLabel(group.name), detail: PolicyGroupKind.label(group.type), nodes: nodes) }
                    }
                    let loose = catalog.loose.filter(matches)
                    if !loose.isEmpty { section(title: L("其他节点"), detail: nil, nodes: loose) }
                    if catalog.groups.isEmpty && catalog.loose.isEmpty {
                        Text("配置中暂无节点").font(DS.body).foregroundStyle(DS.ink3).frame(maxWidth: .infinity).padding(.vertical, 24)
                    }
                }
                .padding(.horizontal, DS.sheetInset).padding(.vertical, 12)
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
        .inlineLink().disabled(free.isEmpty)
        return PickerSection(title: detail.map { "\(title) · \(L($0))" } ?? title, trailing: AnyView(toggleAll)) {
            ForEach(nodes, id: \.self) { node in
                PickerRow(title: subscriptionNodeLabel(node), ticked: taken.contains(node) ? nil : selected.contains(node),
                          takenNote: taken.contains(node) ? "已加入" : nil,
                          action: { if selected.contains(node) { selected.remove(node) } else { selected.insert(node) } }) {
                    Image(systemName: "server.rack").font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2)
                }
            }
        }
    }
}

/// "检测出口 IP": pick nodes, check what each one's exit is, then choose which to allow.
/// Nothing is added before you have seen the results.
struct ExitFinder: View {
    @Environment(Core.self) private var core
    let catalog: NodeCatalog
    /// The guard's own exit nodes (route mode), expanded, for the first shortcut.
    let ownNodes: [String]
    /// A guarded domain, to ask which node the rules use for it.
    let domain: String?
    /// Exits already allowed.
    let allowed: [String]
    /// The guard whose check to measure with (its probe), when it is saved already.
    var guardName: String? = nil
    /// The guard's `exit-family`: which of a node's addresses is picked first.
    var family: String? = nil
    let done: ([String]) -> Void


    @StateObject private var selection = ExitNodeSelection()
    /// What is being measured and what came back. A reference the measuring task writes to,
    /// so its answers land even when SwiftUI rebuilds this popover while it waits.
    @StateObject private var run = ExitMeasurement()
    /// The running detection, cancelled when the window closes so queued nodes stop.
    @State private var measuring: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            if run.phase == .choosing {
                shortcuts.padding(.horizontal, DS.sheetInset).padding(.top, 12)
                NodeChecklist(catalog: catalog, selected: $selection.selected, prompt: "搜索要检测出口的节点")
            } else {
                resultList.padding(.top, 8)
            }
            footer.padding(.horizontal, DS.sheetInset).padding(.top, 4).padding(.bottom, 12)
        }
        .frame(width: 520, height: run.phase == .choosing ? 580 : resultHeight)
        .background(DS.sheet)
        .onDisappear { selection.cancelLookup(); measuring?.cancel(); measuring = nil }
    }

    private var resultHeight: CGFloat {
        let rows = run.results.reduce(CGFloat.zero) { height, result in
            height + (result.running ? 64 : result.reached ? 124 : 84)
        }
        return min(580, max(220, rows + 116))
    }

    /// One-click selections, and below them what the rule lookup found, on a line of its own
    /// with the node's full name (a bare, cut-off name beside the buttons read as a stray label).
    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !ownNodes.isEmpty {
                    Button { selection.chooseCurrent(ownNodes) } label: { Label(L("当前出口节点 \(ownNodes.count)"), systemImage: "point.3.connected.trianglepath.dotted") }
                        .tintedButton()
                        .appHelp(L("选中本守护当前使用的全部出口节点"))
                }
                if let domain {
                    Button {
                        Task {
                            await selection.chooseRuleNode(domain: domain) {
                                guard let api = core.api else { throw APIError(message: L("未能获取规则命中的节点")) }
                                return try await api.route("\(domain):443").outbound
                            }
                        }
                    } label: { Label("规则命中的节点", systemImage: "arrow.triangle.branch") }
                        .tintedButton()
                        .appHelp(L("按当前规则查找访问 \(domain) 所用的节点并选中"))
                }
                Spacer(minLength: 0)
            }
            if let note = selection.note {
                Label { Text(verbatim: note).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "info.circle") }
                    .font(DS.footnote).foregroundStyle(DS.ink2).appHelp(note)
                    .transition(.opacity)
            }
        }
        .animation(DS.spring, value: selection.note)
    }

    private var resultList: some View {
        ScrollView {
            ExitFinderResults(results: run.results, chosen: $run.chosen, allowed: allowed)
                .padding(.horizontal, DS.sheetInset).padding(.vertical, 12)
        }
    }

    @ViewBuilder private var footer: some View {
        HStack(spacing: 12) {
            switch run.phase {
            case .choosing:
                Text(selection.selected.isEmpty ? L("未选择节点") : L("已选 \(selection.selected.count) 个节点")).font(DS.footnote).foregroundStyle(DS.ink3)
                Spacer()
                Button("取消") { done([]) }.glassButton().keyboardShortcut(.cancelAction)
                Button(selection.selected.isEmpty ? L("检测") : L("检测 \(selection.selected.count) 个节点")) { measuring?.cancel(); measuring = Task { await measure() } }
                    .glassButton(prominent: true).keyboardShortcut(.defaultAction)
                    .disabled(selection.selected.isEmpty || core.state != .running)
                    .appHelp(core.state == .running ? "" : L("Sluice 运行时可用"))
            case .measuring, .results:
                let ok = run.results.filter(\.reached).count, failed = run.results.filter { !$0.running && !$0.reached }.count
                let exits = Set(run.results.flatMap { [$0.ipv4, $0.ipv6].compactMap { $0 } }).count
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("\(ok) 个节点 · \(exits) 个出口"))
                    if failed > 0 { Text(L("\(failed) 个失败")).foregroundStyle(Verdict.problem.color) }
                }
                .font(DS.footnote).foregroundStyle(DS.ink3)
                PrivacyEyeButton(kind: .exitIP)
                Spacer()
                Button("重新选择") { run.phase = .choosing }.glassButton().disabled(run.phase == .measuring)
                Button(run.chosen.isEmpty ? L("完成") : L("加入 \(run.chosen.count) 个")) { done(Array(run.chosen).sorted()) }
                    .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(run.phase == .measuring)
            }
        }
    }

    private func measure() async {
        guard let api = core.api else { return }
        let nodes = catalog.expand(Array(selection.selected)).sorted { subscriptionNodeLabel($0).localizedStandardCompare(subscriptionNodeLabel($1)) == .orderedAscending }
        await run.measure(nodes, api: api, guardName: guardName, family: family, allowed: allowed)
    }
}

/// A rule lookup may finish after the user changes the checklist.
@MainActor final class ExitNodeSelection: ObservableObject {
    @Published var selected: Set<String> = [] {
        didSet {
            guard selected != oldValue else { return }
            note = nil
            cancelLookup()
        }
    }
    @Published private(set) var note: String?
    private var generation = UUID()

    func chooseCurrent(_ nodes: [String]) {
        cancelLookup()
        note = nil
        selected = Set(nodes)
    }

    func cancelLookup() { generation = UUID() }

    func chooseRuleNode(domain: String, lookup: () async throws -> String) async {
        let request = UUID()
        generation = request
        note = nil
        do {
            let outbound = try await lookup()
            guard !Task.isCancelled, generation == request else { return }
            if Outbound.isBuiltIn(outbound) {
                note = L(Outbound.isDirect(outbound) ? "\(domain) 按规则直连，无可检测的节点" : "\(domain) 按规则被拒绝，无可检测的节点")
            } else {
                selected = [outbound]
                note = L("已选中 \(domain) 按规则使用的节点：\(subscriptionNodeLabel(outbound))")
            }
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            note = L("未能获取规则命中的节点")
        }
    }
}

/// Results share address selection across nodes with the same exit.
struct ExitFinderResults: View {
    /// Exits masked while 出口 IP is hidden (`PrivacyDisplay`); the allowed range keeps the real one.
    @PrivacySetting private var privacy
    let results: [ExitMeasurement.Result]
    @Binding var chosen: Set<String>
    let allowed: [String]
    private typealias Result = ExitMeasurement.Result

    var body: some View {
        PickerSection(title: "选择要加入的出口") {
            ForEach(results) { result in resultRow(result) }
        }
    }

    /// One node: what the guard's check sees, then each family on its own line to pick.
    private func resultRow(_ result: Result) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 12) {
                Group {
                    if result.running { ProgressView().controlSize(.small) }
                    else if !result.reached { Image(systemName: "exclamationmark.circle").foregroundStyle(Verdict.problem.color) }
                    else { Image(systemName: "server.rack").foregroundStyle(DS.ink2) }
                }
                .font(DS.footnote).fontWeight(.medium).frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: subscriptionNodeLabel(result.node)).font(DS.body).foregroundStyle(DS.ink).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    if result.running {
                        Text("正在检测").font(DS.footnote).foregroundStyle(DS.ink3)
                    } else if !result.reached {
                        Text(verbatim: privacy.redact(result.error) ?? L("未能获取出口")).font(DS.footnote).foregroundStyle(Verdict.problem.color).lineLimit(1).appHelp(result.error ?? "")
                    }
                }
                Spacer(minLength: 8)
                if result.v4 != nil && result.v6 != nil {
                    // Either family may carry the traffic: worth a look before allowing only one.
                    Text("双栈").font(DS.footnote).foregroundStyle(Verdict.attention.color)
                        .appHelp(L("该节点同时具备 IPv4 与 IPv6 出口，未指定 IP 版本时可能以任一版本出站"))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: 34)
            if !result.running {
                ForEach([("IPv4", result.ipv4), ("IPv6", result.ipv6)], id: \.0) { label, ip in
                    if let ip { familyLine(label, ip: ip, actual: ip == result.ip) }
                    // The server has no exit of this family (an IPv4-only server is common):
                    // nothing to allow, and the other family is unaffected.
                    else if result.reached { missingLine(label) }
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func missingLine(_ label: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: label).font(DS.footnote).foregroundStyle(DS.ink3).frame(width: 34, alignment: .leading)
            Text(L("无 \(label) 出口")).font(DS.footnote).foregroundStyle(DS.ink3)
            Spacer(minLength: 8)
        }
        .padding(.leading, 32).padding(.trailing, 12).frame(minHeight: 30)
        .appHelp(L("该节点不具备 \(label) 出口，选择“仅 \(label)”将无法连接"))
    }

    private func familyLine(_ label: String, ip: String, actual: Bool) -> some View {
        let range = Result.range(ip)
        let known = allowed.contains(range), on = chosen.contains(range)
        return Button {
            guard !known else { return }
            if on { chosen.remove(range) } else { chosen.insert(range) }
        } label: {
            HStack(spacing: 8) {
                Text(verbatim: label).font(DS.footnote).foregroundStyle(DS.ink3).frame(width: 34, alignment: .leading)
                Text(verbatim: privacy.exitIP(ip)).font(DS.codeStrong).foregroundStyle(DS.ink2).textSelection(.enabled).lineLimit(1).truncationMode(.middle).appHelp(privacy.exitIP(ip))
                if actual { Text("实际出口").font(DS.footnote).foregroundStyle(DS.ink3) }
                Spacer(minLength: 8)
                if known {
                    Text("已在列表中").font(DS.footnote).foregroundStyle(DS.ink3)
                } else {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(DS.body).foregroundStyle(on ? AccentRole.selection.color : DS.ink3.opacity(0.7))
                }
            }
            .padding(.leading, 32).padding(.trailing, 12).frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(DS.highlight, value: on)
    }

}

/// One run of `ExitFinder`: each node's exits as they come back. Every node ends in an
/// answer or an error within `deadline`, so no row is left waiting.
@MainActor
final class ExitMeasurement: ObservableObject {
    enum Phase { case choosing, measuring, results }

    struct Result: Identifiable {
        let node: String
        /// As the guard's check sees it, the node picking the version.
        var ip: String?
        var error: String?
        var v4: String?
        var v6: String?
        var running = true
        var id: String { node }
        static func range(_ ip: String) -> String { ip.contains(":") ? "\(ip)/128" : "\(ip)/32" }
        /// The address to pick first: the guard's version, else what the check sees.
        func preferred(_ family: String?) -> String? {
            switch family { case "ipv4": v4 ?? ip; case "ipv6": v6 ?? ip; default: ip ?? v4 ?? v6 }
        }
        var reached: Bool { ip != nil || v4 != nil || v6 != nil }
        var ipv4: String? { v4 ?? ip.flatMap { $0.contains(":") ? nil : $0 } }
        var ipv6: String? { v6 ?? ip.flatMap { $0.contains(":") ? $0 : nil } }
    }

    @Published var phase = Phase.choosing
    @Published var results: [Result] = []
    @Published var chosen: Set<String> = []
    /// The core checks a node in about 8 seconds at most; past this the row says it timed out.
    nonisolated static let deadline: Duration = .seconds(25)
    private var generation = UUID()

    func measure(_ nodes: [String], api: APIClient, guardName: String?, family: String?, allowed: [String],
                 lookup: (@MainActor @Sendable (String) async -> (String, NodeExit?, String?))? = nil) async {
        guard !Task.isCancelled else { return }
        let mine = UUID()
        generation = mine
        results = nodes.map { Result(node: $0) }
        chosen = []
        phase = .measuring
        // A few nodes at a time; each answer shows as it comes.
        var queue = nodes[...]
        await withTaskGroup(of: (String, NodeExit?, String?).self) { group in
            func next() {
                guard !Task.isCancelled, let node = queue.popFirst() else { return }
                group.addTask {
                    if let lookup { return await lookup(node) }
                    return await Self.exits(of: node, api: api, guardName: guardName)
                }
            }
            for _ in 0..<4 { next() }
            for await (node, exit, error) in group {
                guard !Task.isCancelled, generation == mine else { group.cancelAll(); return }
                if let index = results.firstIndex(where: { $0.node == node }) {
                    results[index].ip = exit?.ip; results[index].v4 = exit?.v4; results[index].v6 = exit?.v6
                    results[index].error = exit?.error ?? error ?? (exit == nil ? L("内核未返回该节点") : nil)
                    results[index].running = false
                    if let ip = results[index].preferred(family), !allowed.contains(Result.range(ip)) { chosen.insert(Result.range(ip)) }
                }
                next()
            }
        }
        guard !Task.isCancelled, generation == mine else { return }
        phase = .results
    }

    /// One node's exits, or why there are none: an error, or no answer within `deadline`.
    nonisolated private static func exits(of node: String, api: APIClient, guardName: String?) async -> (String, NodeExit?, String?) {
        await withTaskGroup(of: (NodeExit?, String?)?.self) { race in
            race.addTask {
                do { return (try await api.measureExits(policy: node, guard: guardName).first, nil) }
                catch { return (nil, error.localizedDescription) }
            }
            race.addTask { try? await Task.sleep(for: deadline); return nil }
            let first = await race.next() ?? nil
            race.cancelAll()
            guard let first else { return (node, nil, L("检测超时")) }
            return (node, first.0, first.1)
        }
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
            NodeChecklist(catalog: catalog, selected: $selected, taken: taken, wholeGroups: $groupsPicked, prompt: "搜索要加入的节点或策略组")
            HStack {
                Spacer()
                Button("取消") { done([]) }.glassButton().keyboardShortcut(.cancelAction)
                let count = groupsPicked.count + selected.count
                Button(count == 0 ? L("添加") : L("添加 \(count) 项")) {
                    done(groupsPicked + selected.sorted { subscriptionNodeLabel($0).localizedStandardCompare(subscriptionNodeLabel($1)) == .orderedAscending })
                }
                .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(count == 0)
            }
            .padding(.horizontal, DS.sheetInset).padding(.top, 4).padding(.bottom, 12)
        }
        .frame(width: 460, height: 580)
        .background(DS.sheet)
    }
}
