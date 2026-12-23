import SwiftUI

/// Two-pane policy group editor: everything that can be a member on the left,
/// grouped by where it comes from; the group's ordered members on the right.
/// Members can mix local nodes, other groups and nodes from any subscription;
/// a whole subscription can also be included dynamically (`use=`).
struct GroupConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var group: StructuredConfig.Group
    let isNew: Bool
    /// DIRECT, REJECT, local groups and local nodes, in config order.
    let policies: [String]
    var sourceNames: [String] = []
    var chainNames: Set<String> = []
    var loadCatalog: (() async throws -> SubscriptionCatalog)? = nil
    /// How a catalog failure is worded (`Core.catalogFailureText` from the page); the editor
    /// needs nothing else of Core.
    var failureText: (String) -> String = { NoticeCatalog.explain($0).title }
    /// Kept for callers; the editor only edits the group itself.
    var usage: Binding<PolicyGroupUse>? = nil
    var submitTitle: String? = nil
    var save: ((StructuredConfig.Group) async -> String?)? = nil
    let apply: (StructuredConfig.Group) -> String?

    @State private var nodes: [SubscriptionNode] = []
    @State private var localGroups: Set<String> = []
    /// The name the group had when the editor opened (nil for a new one): keeping it is no clash.
    @State private var originalName: String?
    /// The group as it opened, as it would be written (`written`): save waits for a change.
    @State private var opened: String?

    /// The line a group is written as: the name trimmed, a subnet group's type, and a url-test
    /// group's reading named (others have none). `submit` writes this; only a difference here
    /// is a change.
    static func written(_ group: StructuredConfig.Group) -> StructuredConfig.Group {
        var group = group
        group.name = StructuredConfig.trim(group.name)
        if group.isSubnet { group.type = "subnet" }
        group.setParameter("latency-metric", to: group.type.lowercased() == "url-test" ? group.latencyMetric : "")
        return group
    }

    /// What is wrong with the name as typed, said under the field while typing, not after
    /// 保存. The save checks the whole profile again; this is what the editor already knows.
    private var nameProblem: String? {
        let name = StructuredConfig.trim(group.name)
        if name.isEmpty { return nil }
        if name.contains(where: { $0.isNewline || ",=".contains($0) }) || ["#", ";", "//", "["].contains(where: name.hasPrefix) {
            return L("名称不能包含逗号、等号，也不能以 #、;、//、[ 开头")
        }
        if name != originalName, Set(policies).union(sourceNames).union(localGroups).union(chains).contains(name) {
            return L("已有同名的策略组、节点或订阅")
        }
        return nil
    }
    @State private var catalogSources: [String] = []
    @State private var catalogChains: Set<String> = []
    private var availableSources: [String] { Array(Set(sourceNames + catalogSources)).sorted() }
    private var chains: Set<String> { chainNames.union(catalogChains) }
    @State private var catalogLoaded = false
    @State private var loadingNodes = false
    @State private var nodesError: String?
    @State private var search = ""
    @State private var source = Library.all
    @State private var error: String?
    @State private var saving = false
    @State private var choosingNodes = false
    @State private var nodeSelection: Set<String> = []
    @State private var choosingMembers = false
    @State private var memberSelection: Set<String> = []
    /// Drags reordering the members and the network conditions (`ListReorder`).
    @State private var memberDrag = ReorderState()
    @State private var conditionDrag = ReorderState()

    var title: String { isNew ? "新建策略组" : "编辑策略组" }

    /// Which part of the library the left pane shows.
    enum Library: Hashable { case all, builtIn, local, subscription(String) }

    static func typeExplanation(_ type: String) -> String {
        switch type {
        case "select": "在策略页手动指定使用的成员"
        case "url-test": "定时测试延迟并使用延迟最低的成员，差值在容差内时不切换"
        case "fallback": "按顺序使用第一个可用的成员，适合主备线路"
        case "load-balance": "将连接分散到各成员，适合带宽相近的多条线路"
        case "smart": "综合延迟、失败记录与站点历史自动选择，可设优先级"
        case "subnet": "按当前 Wi-Fi 或网段选择策略，其他网络使用默认策略"
        default: ""
        }
    }

    static var typeChoices: [SheetChoice<String>] {
        kinds.map { SheetChoice(value: $0.0, title: $0.1, icon: $0.2, detail: typeExplanation($0.0)) }
    }

    private static let kinds: [(String, String, String)] = [
        ("select", "手动选择", "checklist"), ("url-test", "最低延迟", "speedometer"),
        ("fallback", "故障转移", "list.number"), ("load-balance", "负载均衡", "scale.3d"),
        ("smart", "智能策略", "cpu"), ("subnet", "网络环境", "network"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            GeometryReader { geometry in
                if group.isSubnet {
                    networkConditions
                } else {
                    HStack(spacing: 0) {
                        library.frame(width: max(260, geometry.size.width * 0.42))
                        Divider()
                        members.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .frame(minHeight: 260, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .groupedCard()
            footer
        }
        .font(DS.body)
        .resizableSheet(width: 820, minWidth: 720, minHeight: 560, idealHeight: 680)
        .disabled(saving).interactiveDismissDisabled(saving)
        .onChange(of: group) { error = nil; memberSelection.formIntersection(group.members) }
        .onChange(of: source) { nodeSelection = [] }
        .onChange(of: search) { nodeSelection.formIntersection(visibleCandidates.map(\.id)) }
        .task { await refreshNodes() }
        .onAppear { originalName = isNew ? nil : StructuredConfig.trim(group.name); opened = Self.written(group).serialised }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            // What the chosen type does, and when to pick it, under the title.
            // What a group is; how this type chooses is said once, under 类型 (it was said three
            // times: here, under the type and over the members).
            SheetHeader(icon: Symbols.group, title: title,
                        detail: "从成员中选出流量的出口，保存后写入当前配置", trailing: summary)
            // Aligned by their labels (by their bottoms, the name's label sat 22 pt lower).
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    SheetField(label: "名称", prompt: "例如 Proxy", text: $group.name)
                    // The line is always there, so a message does not move what is below.
                    Text(verbatim: nameProblem ?? " ").font(DS.footnote).foregroundStyle(Verdict.problem.color).lineLimit(1)
                        .accessibilityHidden(nameProblem == nil)
                }
                .frame(width: 260)
                SheetPicker(label: "类型", selection: Binding(get: { group.isSubnet ? "subnet" : group.type.lowercased() }, set: { changeType($0) }),
                            choices: Self.typeChoices)
                    .frame(width: 220)
                Spacer(minLength: 0)
            }
            // Only the types that have parameters show them (a slot kept for all left an empty
            // band under the commonest type, 手动选择).
            if group.isAutomatic { automaticParameters }
            if group.type.lowercased() == "smart" { smartParameters }
        }
    }

    private var automaticParameters: some View {
        VStack(alignment: .leading, spacing: 12) {
        HStack(alignment: .top, spacing: 12) {
            // The hints are what the core uses when the field is left empty.
            SheetField(label: "延迟测试地址", prompt: "留空使用内核默认地址", text: $group.url)
            SheetField(label: "间隔（秒）", prompt: String(StructuredConfig.Group.defaultInterval), text: $group.interval).frame(width: 120)
            SheetField(label: "容差（毫秒）", prompt: String(StructuredConfig.Group.defaultTolerance), text: Binding(get: { group.parameter("tolerance") ?? "" },
                                                                                      set: { group.setTolerance($0) })).frame(width: 120)
                .opacity(group.type.lowercased() == "url-test" ? 1 : 0).disabled(group.type.lowercased() != "url-test")
        }
        // Which reading the group compares; the tolerance is in the same reading. Only url-test
        // compares readings (the core refuses it elsewhere).
        if group.type.lowercased() == "url-test" {
            SheetPicker(label: "选路依据", selection: Binding(get: { group.latencyMetric }, set: { group.setParameter("latency-metric", to: $0) }),
                        choices: Self.latencyMetricChoices)
                .frame(width: 220)
        }
        }
    }

    static var latencyMetricChoices: [SheetChoice<String>] {
        StructuredConfig.Group.latencyMetrics.map { metric, title in
            SheetChoice(value: metric, title: L(title), detail: metric == "rtt"
                        ? L("在已建好的连接上再发一个请求，量经节点到测试地址的一次往返；不含握手")
                        : L("从开始到第一个请求的回应：含建连、测试地址的 TLS 握手和一次请求"))
        }
    }

    private var smartParameters: some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetField(label: "策略优先级（可选）", prompt: "HK:0.9;JP:1.2", text: Binding(
                get: { group.parameter("policy-priority") ?? "" },
                set: { group.setParameter("policy-priority", to: $0.isEmpty ? "" : "\"\($0)\"") }))
            Text("优先级为正数，数值越小越优先，可用正则匹配节点名称").font(DS.footnote).foregroundStyle(DS.ink2)
        }
    }

    private var summary: String {
        if group.isSubnet { return "\(group.networkMappings.count) 个网络条件 · 按顺序匹配" }
        let count = group.members.count
        return group.sources.isEmpty ? "\(count) 个成员" : "\(count) 个成员 · 动态包含 \(group.sources.count) 个订阅"
    }

    // MARK: Library

    private struct Candidate: Identifiable, Hashable {
        let id: String
        let title: String
        let detail: String
        let symbol: String
    }

    /// The names `group` can refer to: none of them the group itself, by the name typed or the one
    /// the profile still has it under (a renamed group was offered its old self, and the save refused).
    static func offered(_ names: [String], to group: StructuredConfig.Group, openedAs original: String?) -> [String] {
        let own = [StructuredConfig.trim(group.name), original]
        return names.filter { !$0.isEmpty && !own.contains($0) }
    }

    private var candidates: [Candidate] {
        let builtIn = [Outbound.direct, Outbound.reject].map { Candidate(id: $0, title: Outbound.title($0), detail: $0, symbol: Outbound.isDirect($0) ? Symbols.direct : "nosign") }
        let local = Self.offered(policies, to: group, openedAs: originalName).filter { !Outbound.isBuiltIn($0) }.map {
            Candidate(id: $0, title: $0, detail: chains.contains($0) ? "链路节点" : localGroups.contains($0) ? "策略组" : "本地节点", symbol: chains.contains($0) ? "link" : localGroups.contains($0) ? Symbols.group : Symbols.node)
        }
        let remote = nodes.map { Candidate(id: $0.id, title: $0.name, detail: $0.source, symbol: Symbols.node) }
        switch source {
        case .all: return builtIn + local + remote
        case .builtIn: return builtIn
        case .local: return local
        case .subscription(let name): return remote.filter { $0.detail == name }
        }
    }

    private var visibleCandidates: [Candidate] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return candidates.filter { candidate in
            let allowed = group.type.lowercased() != "smart" || !(Outbound.isBuiltIn(candidate.id) || localGroups.contains(candidate.id) || chains.contains(candidate.id))
            return allowed && (query.isEmpty || candidate.title.localizedCaseInsensitiveContains(query) || candidate.detail.localizedCaseInsensitiveContains(query))
        }
    }

    private var networkPolicies: [String] {
        var seen: Set<String> = []
        return Self.offered(policies + nodes.map(\.id) + group.referencedPolicies, to: group, openedAs: originalName)
            .filter { seen.insert($0).inserted }
    }

    private var networkConditions: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("默认出口").font(DS.heading)
                policyPicker("默认出口", selection: $group.defaultPolicy)
                Spacer()
                Button("添加条件") {
                    var conditions = group.networkMappings
                    var condition = StructuredConfig.Group.NetworkMapping()
                    condition.policy = group.defaultPolicy.isEmpty ? "DIRECT" : group.defaultPolicy
                    conditions.append(condition)
                    group.networkMappings = conditions
                }.glassButton()
            }
            Text("自上而下使用第一个命中的出口，无匹配项或无法读取网络信息时使用默认出口，SSID/BSSID 支持 * 和 ?，TYPE 为 WIFI、WIRED 或 CELLULAR")
                .font(DS.body).foregroundStyle(DS.ink2)
            // Ordered: the first that matches wins. Dragged like every reorderable list (`reorderRow`).
            ScrollView {
                LazyVStack(spacing: 4) {
                    let count = group.networkMappings.count
                    ForEach(Array(group.networkMappings.enumerated()), id: \.offset) { index, _ in
                        networkConditionRow(index)
                            .reorderRow(list: "conditions", id: index, index: index, count: count, state: $conditionDrag, accepts: count > 1,
                                        moving: { [index] }, allows: { ids, gap in ListReorder.reordered(Array(0..<count), moving: ids, gap: gap) != nil },
                                        perform: { ids, gap in
                                            guard let order = ListReorder.reordered(Array(0..<count), moving: ids, gap: gap) else { return false }
                                            let conditions = group.networkMappings
                                            group.networkMappings = order.map { conditions[$0] }
                                            return true
                                        },
                                        preview: { _ in ReorderPreview(title: String(format: L("条件 %lld"), index + 1), count: 1) })
                    }
                }
            }.scrollBarRoom()
            Text("系统可能要求定位权限以提供 Wi-Fi 名称，无法读取的条件不会匹配，可改用路由器地址或本地 IP 网段作为条件")
                .font(DS.footnote).foregroundStyle(DS.ink2)
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func policyPicker(_ title: String, selection: Binding<String>) -> some View {
        SheetPicker(selection: selection, choices: networkPolicies.map { SheetChoice(value: $0, title: subscriptionNodeLabel($0)) },
                    placeholder: "选择出口")
            .frame(minWidth: 140).accessibilityLabel(L(title))
    }

    private func mappingBinding(_ index: Int, _ keyPath: WritableKeyPath<StructuredConfig.Group.NetworkMapping, String>) -> Binding<String> {
        Binding(get: {
            let conditions = group.networkMappings
            return conditions.indices.contains(index) ? conditions[index][keyPath: keyPath] : ""
        }, set: { value in
            var conditions = group.networkMappings
            guard conditions.indices.contains(index) else { return }
            conditions[index][keyPath: keyPath] = value
            group.networkMappings = conditions
        })
    }

    private func networkConditionRow(_ index: Int) -> some View {
        HStack(spacing: 12) {
            Text("\(index + 1)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2).frame(width: 20)
            SheetPicker(selection: mappingBinding(index, \.kind),
                        choices: StructuredConfig.Group.NetworkMapping.kinds.map { SheetChoice(value: $0, title: $0) }, placeholder: "条件类型")
                .frame(width: 130)
            TextField("例如 Home-* / 192.168.1.1 / 10.0.0.0/8", text: mappingBinding(index, \.pattern))
                .textFieldStyle(.sheet).accessibilityLabel("网络条件值")
            policyPicker("匹配出口", selection: mappingBinding(index, \.policy)).flexibleWidth().frame(width: 170)
            Button {
                var conditions = group.networkMappings
                conditions.remove(at: index)
                group.networkMappings = conditions
            } label: { Image(systemName: "minus") }.buttonStyle(RoundIconStyle()).actionHelp("移除条件", detail: "从当前策略组中移除此筛选条件")
        }.padding(.vertical, 4)
    }

    private func changeType(_ type: String) {
        let wasSubnet = group.isSubnet
        let previousPolicies = group.referencedPolicies
        group.type = type
        if type == "subnet" {
            if group.defaultPolicy.isEmpty { group.defaultPolicy = group.members.first ?? "DIRECT" }
            group.members = []
            for key in ["url", "interval", "tolerance", "latency-metric", "policy-priority", "use", "use-by-name", "node-filter"] {
                group.setParameter(key, to: "")
            }
        } else if wasSubnet {
            var seen: Set<String> = []
            group.members = previousPolicies.filter { seen.insert($0).inserted }
            group.networkMappings = []
            group.defaultPolicy = ""
        }
        if type == "smart" {
            group.members.removeAll { Outbound.isBuiltIn($0) || localGroups.contains($0) || chains.contains($0) }
        }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                SheetPicker(selection: $source, choices:
                    [SheetChoice(value: Library.all, title: "全部来源", icon: "tray.full"),
                     SheetChoice(value: Library.builtIn, title: "内置", icon: "shippingbox"),
                     SheetChoice(value: Library.local, title: "本地节点与策略组", icon: "internaldrive")]
                    + availableSources.map { SheetChoice(value: Library.subscription($0), title: "订阅 · \($0)", icon: "link", section: "订阅") })
                SearchField(prompt: "搜索节点", text: $search, width: nil)
            }
            if case .subscription(let name) = source { dynamicToggle(name) }
            if loadingNodes { ProgressView().controlSize(.small).frame(maxWidth: .infinity) }
            if let nodesError {
                HStack(alignment: .firstTextBaseline) {
                    // In the catalog's own words; the core's text on hover.
                    Text(verbatim: Localization.sentence(failureText(nodesError))).font(DS.body).foregroundStyle(Verdict.attention.color).lineLimit(2)
                        .appHelp(nodesError)
                    Spacer()
                    Button("重试") { Task { await refreshNodes() } }.inlineLink()
                }
            }
            let visible = visibleCandidates
            HStack {
                Text("\(visible.count) 项").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
                Spacer()
                Button(choosingNodes ? "完成选择" : "批量选择") { choosingNodes.toggle(); nodeSelection = [] }
                    .inlineLink()
                if !choosingNodes {
                    Button("全部添加") { add(visible.map(\.id)) }
                        .inlineLink().disabled(visible.allSatisfy { group.members.contains($0.id) })
                }
            }
            if choosingNodes {
                HStack {
                    Button(nodeSelection.count == visible.count && !visible.isEmpty ? "取消全选" : "全选") {
                        nodeSelection = nodeSelection.count == visible.count ? [] : Set(visible.map(\.id))
                    }
                    Spacer()
                    Button("添加所选（\(nodeSelection.count)）") {
                        add(visible.filter { nodeSelection.contains($0.id) }.map(\.id)); nodeSelection = []
                    }.disabled(nodeSelection.isEmpty)
                }.inlineLink()
            }
            List(visible) { candidate in
                let added = group.members.contains(candidate.id)
                HStack(spacing: 12) {
                    if choosingNodes {
                        Toggle("选择 " + candidate.title, isOn: Binding(get: { nodeSelection.contains(candidate.id) }, set: { value in
                            if value { nodeSelection.insert(candidate.id) } else { nodeSelection.remove(candidate.id) }
                        })).toggleStyle(.checkbox).labelsHidden()
                    }
                    Button {
                        if choosingNodes {
                            if nodeSelection.contains(candidate.id) { nodeSelection.remove(candidate.id) } else { nodeSelection.insert(candidate.id) }
                        } else { added ? remove(candidate.id) : add([candidate.id]) }
                    } label: {
                      HStack(spacing: 12) {
                        // A name that starts with its flag shows it once, in the name (twice).
                        if candidate.symbol == Symbols.node, let flag = NodeRegion.flag(for: candidate.title),
                           !candidate.title.hasPrefix(flag) {
                            Text(flag).font(DS.body).frame(width: 16)
                        } else {
                            Image(systemName: candidate.symbol).frame(width: 16).foregroundStyle(DS.ink2)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.title).lineLimit(2).truncationMode(.middle)
                            Text(candidate.detail).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        // Whether the candidate is in the group: the "on" state of the row's
                        // add/remove toggle, the accent's own use.
                        Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                            .foregroundStyle(added ? AccentRole.on.color : DS.ink2)
                            .contentTransition(.symbolEffect(.replace))
                    }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .listRowSeparator(.hidden)
            }.scrollBarRoom()
            // The list's own surface: the same system colour as the pane around it.
            .listStyle(.plain)
            .overlay {
                if visible.isEmpty && !loadingNodes {
                    // The glossary's empty-list form (第 8 节: “暂无…”).
                    Text(search.isEmpty ? "此来源暂无节点" : "无匹配的节点").font(DS.body).foregroundStyle(DS.ink2)
                }
            }
        }
        .padding(12)
        .overlay(alignment: .top) { Rectangle().fill(DS.hairline).frame(height: 0.5) }
    }

    private func dynamicToggle(_ name: String) -> some View {
        let on = group.sources.contains(name)
        return Toggle(isOn: Binding(get: { on }, set: { include in
            withMotion(DS.spring) {
                if include { group.sources.append(name) } else { group.sources.removeAll { $0 == name } }
            }
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("动态包含整个订阅").font(DS.bodyStrong)
                Text("订阅更新后自动跟随节点变化").font(DS.footnote).foregroundStyle(DS.ink2)
            }
        }
        .sluiceSwitch()
        .padding(12)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
    }

    // MARK: Members

    private var members: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("成员").font(DS.heading)
                // Only where the order matters: the type's own explanation is under 类型.
                if !choosingMembers && group.type.lowercased() == "fallback" { Text(L("按列表顺序决定优先级，可拖动排序")).font(DS.footnote).foregroundStyle(DS.ink2) }
                Spacer()
                Button(choosingMembers ? "完成选择" : "批量选择") { choosingMembers.toggle(); memberSelection = [] }
                    .inlineLink().disabled(group.members.isEmpty)
                if !group.members.isEmpty && !choosingMembers {
                    // The same link as 批量选择 beside it.
                    Button("清空") { withMotion(DS.spring) { group.members.removeAll() } }.inlineLink()
                }
            }
            if choosingMembers {
                HStack {
                    Button(memberSelection.count == group.members.count && !group.members.isEmpty ? "取消全选" : "全选") {
                        memberSelection = memberSelection.count == group.members.count ? [] : Set(group.members)
                    }
                    Spacer()
                    Button("移除所选（\(memberSelection.count)）") {
                        group.members.removeAll { memberSelection.contains($0) }; memberSelection = []
                    }.disabled(memberSelection.isEmpty)
                }.inlineLink()
            }
            if !group.sources.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    FlowChips(items: group.sources) { name in
                        withMotion(DS.spring) { group.sources.removeAll { $0 == name } }
                    }
                    HStack(spacing: 8) {
                        Text("节点过滤").font(DS.footnote).foregroundStyle(DS.ink2)
                        QuietTextField(text: $group.nodeFilter, prompt: Text("正则，可选，例如 香港|HK").foregroundStyle(DS.ink2)).accessibilityLabel(L("节点过滤"))
                            .textFieldStyle(.sheet)
                    }
                }
                .padding(12)
                .rowHighlight(selected: true, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                .transition(.opacity)
            }
            // Members are tried in order: dragged like every reorderable list (`reorderRow`); while
            // choosing several, a drag carries the chosen ones.
            ScrollView {
                LazyVStack(spacing: 2) {
                    let members = group.members
                    ForEach(Array(members.enumerated()), id: \.element) { index, member in
                        memberRow(member, index: index)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .reorderRow(list: "members", id: index, index: index, count: members.count, state: $memberDrag, accepts: members.count > 1,
                                        moving: { draggedMembers(from: member, at: index) },
                                        allows: { ids, gap in ListReorder.reordered(Array(members.indices), moving: ids, gap: gap) != nil },
                                        perform: { ids, gap in
                                            guard let order = ListReorder.reordered(Array(members.indices), moving: ids, gap: gap) else { return false }
                                            withMotion(DS.spring) { group.members = order.map { members[$0] } }
                                            return true
                                        },
                                        preview: { ids in ReorderPreview(title: subscriptionNodeLabel(member), count: ids.count) })
                    }
                }
            }.scrollBarRoom()
            .overlay {
                if group.members.isEmpty && group.sources.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tray").font(DS.display).foregroundStyle(DS.ink2)
                        Text("从左侧添加节点或策略组").font(DS.body).foregroundStyle(DS.ink2)
                    }
                }
            }
        }
        .padding(12)
        .animation(group.members.count < 20 ? DS.motion(DS.spring) : nil, value: group.members)
        .motion(DS.spring, value: group.sources)
    }

    /// What a drag started on a member moves: the chosen members when choosing several and it
    /// is one of them, else the member itself (as positions in the list).
    private func draggedMembers(from member: String, at index: Int) -> Set<Int> {
        guard choosingMembers, memberSelection.contains(member) else { return [index] }
        return Set(group.members.indices.filter { memberSelection.contains(group.members[$0]) })
    }

    private func memberRow(_ member: String, index: Int) -> some View {
        let node = nodes.first { $0.id == member }
        let missing = catalogLoaded && member.hasPrefix("@") && node == nil
        return HStack(spacing: 12) {
            if choosingMembers {
                Toggle("选择 " + subscriptionNodeLabel(member), isOn: Binding(get: { memberSelection.contains(member) }, set: { value in
                    if value { memberSelection.insert(member) } else { memberSelection.remove(member) }
                })).toggleStyle(.checkbox).labelsHidden()
            }
            Text("\(index + 1)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2).frame(width: 20, alignment: .trailing)
            Image(systemName: "line.3.horizontal").foregroundStyle(DS.ink2)
            VStack(alignment: .leading, spacing: 2) {
                Text(node?.name ?? (Outbound.isBuiltIn(member) ? Outbound.title(member) : subscriptionNodeLabel(member)))
                    .lineLimit(2).truncationMode(.middle)
                Text(node?.source ?? (chains.contains(member) ? "链路节点" : localGroups.contains(member) ? "策略组" : Outbound.isBuiltIn(member) ? "内置" : "本地节点"))
                    .font(DS.footnote).foregroundStyle(DS.ink2)
            }
            Spacer(minLength: 6)
            if missing {
                StatusBadge(text: "已失效", tone: Verdict.attention.color).appHelp("订阅更新后此节点已不存在，运行时将跳过")
            }
            Button { remove(member) } label: { Image(systemName: "minus") }
                .buttonStyle(RoundIconStyle()).actionHelp("移除", detail: "从当前策略组中移除此成员")
        }
        .padding(.vertical, 2)
    }

    // MARK: Footer

    private var footer: some View {
        SheetFooter(error: error, primary: saving ? "正在保存…" : submitTitle ?? "保存",
                    enabled: !saving && EditedForm.canSave(Self.written(group).serialised, opened: opened, isNew: isNew,
                                                            valid: !group.name.trimmingCharacters(in: .whitespaces).isEmpty),
                    cancel: { dismiss() }, action: submit)
    }

    // MARK: Actions

    private func add(_ ids: [String]) {
        var seen = Set(group.members)
        let additions = Self.offered(ids, to: group, openedAs: originalName).filter { seen.insert($0).inserted }
        if additions.count < 20 { withMotion(DS.spring) { group.members += additions } }
        else { group.members += additions }
    }

    private func remove(_ id: String) {
        withMotion(DS.spring) { group.members.removeAll { $0 == id } }
    }

    static func subscriptionSources(in catalog: SubscriptionCatalog) -> [String] {
        let explicit = (catalog.subscriptions ?? []).filter { !$0.isTemplate }.map(\.group)
        return Array(Set(explicit + catalog.nodes.map(\.source))).sorted()
    }

    private func refreshNodes() async {
        guard let loadCatalog, !loadingNodes else { return }
        loadingNodes = true
        defer { loadingNodes = false }
        do {
            let catalog = try await loadCatalog()
            nodes = catalog.nodes
            catalogSources = Self.subscriptionSources(in: catalog)
            localGroups = Set(catalog.groups.filter { $0.type != "relay" }.map(\.group).filter { !$0.hasPrefix("@") })
            catalogChains = Set(catalog.groups.filter { $0.type == "relay" }.map(\.group))
            catalogLoaded = true
            nodesError = catalog.warnings.flatMap { $0.isEmpty ? nil : $0.joined(separator: "\n") }
        } catch { nodesError = error.localizedDescription }
    }

    private func submit() {
        if let nameProblem { error = nameProblem; return }
        let group = Self.written(group)
        guard !group.name.isEmpty, !group.name.contains(where: { $0.isNewline || ",=\r\n".contains($0) }),
              !["#", ";", "//", "["].contains(where: group.name.hasPrefix) else {
            error = L("名称不能为空，也不能包含逗号或等号"); return
        }
        guard StructuredConfig.Group.strategyTypes.contains(group.type.lowercased()) else {
            error = L("此类型不能用于策略组；链路节点需在节点页管理"); return
        }
        guard group.isSubnet || !group.members.isEmpty || !group.sources.isEmpty else {
            error = "至少添加一个成员或订阅"; return
        }
        guard !group.serialised.contains("\r"), !group.serialised.contains("\n"), !group.url.contains(","),
              !group.members.contains(group.name), StructuredConfig.Group(line: group.serialised) == group else {
            error = "成员或参数包含无法保存的字符"; return
        }
        if !group.interval.isEmpty, UInt64(group.interval) == nil { error = "间隔须为非负整数（秒）"; return }
        if let tolerance = group.parameter("tolerance"), UInt64(tolerance) == nil { error = "容差须为非负整数（毫秒）"; return }
        if let failure = group.strategyValidationError { error = failure; return }
        if group.type.lowercased() == "smart", group.members.contains(where: { localGroups.contains($0) || chains.contains($0) }) {
            error = L("智能策略仅能包含代理节点，移除策略组和链路节点"); return
        }
        if !group.nodeFilter.isEmpty, (try? NSRegularExpression(pattern: group.nodeFilter)) == nil {
            error = "节点过滤不是有效的正则表达式"; return
        }
        if let save {
            saving = true
            Task {
                let failure = await save(group)
                saving = false
                if let failure { error = failure } else { dismiss() }
            }
        } else if let failure = apply(group) { error = failure } else { dismiss() }
    }
}

/// Removable chips for the subscriptions a group includes dynamically.
private struct FlowChips: View {
    let items: [String]
    let remove: (String) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items, id: \.self) { item in
                    HStack(spacing: 4) {
                        Image(systemName: "link").font(DS.footnote)
                        Text("整个订阅 · \(item)").font(DS.footnote)
                        Button { remove(item) } label: { Image(systemName: "xmark").font(DS.footnote).fontWeight(.bold) }
                            .buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("移除订阅", detail: "从当前策略组中移除此订阅来源")
                    }
                    .padding(.horizontal, 8).frame(height: 22)
                    // A chip names what is included: text colour, not the accent.
                    .foregroundStyle(DS.ink)
                    .quietPanel(in: Capsule())
                }
            }
        }
    }
}

extension StructuredConfig.Group {
    mutating func setTolerance(_ value: String) {
        // The reading stays what it is shown as: a tolerance alone would mean first responses, so
        // the line names its reading before the tolerance changes.
        if type.lowercased() == "url-test", parameter("latency-metric") == nil { setParameter("latency-metric", to: latencyMetric) }
        let value = StructuredConfig.trim(value)
        parameters.removeAll { StructuredConfig.trim(String($0.prefix { $0 != "=" })).lowercased() == "tolerance" }
        if !value.isEmpty { parameters.append("tolerance=\(value)") }
    }
}

