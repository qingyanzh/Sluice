import SwiftUI

/// A removal of a library item with what it would change, worked out when asked.
struct LibraryRemoval: Identifiable {
    let id = UUID()
    let item: NodeLibrary.Item
    let impacts: [NodeLibrary.Impact]
    /// Library chains that go through the item.
    let chains: [String]

    @MainActor init(item: NodeLibrary.Item, core: Core) {
        self.item = item
        (impacts, chains) = core.libraryImpact(ofRemoving: item)
    }

    /// Whether something must be changed by hand first: a rule, a network policy or a chain.
    var blocked: Bool { !chains.isEmpty || impacts.contains(where: \.blocks) }
}

/// "删除「X」？": every profile and group it reaches, the groups left empty, and what
/// stops the removal until it is changed by hand.
struct LibraryRemovalSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let removal: LibraryRemoval
    var removed: () -> Void = {}
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "trash", title: String(format: L("删除%@「%@」？"), removal.item.kind, removal.item.name),
                        detail: removal.impacts.isEmpty && removal.chains.isEmpty ? L("没有配置用到它") : L("所有配置里对它的引用会一起删除"))
            if !removal.impacts.isEmpty || !removal.chains.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if !removal.chains.isEmpty {
                            block(icon: "xmark.octagon.fill", tone: DS.fail, title: L("这些链路经过它，请先修改链路"), lines: removal.chains)
                        }
                        ForEach(removal.impacts, id: \.profile) { impact in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(String(format: L("配置「%@」"), impact.profile)).font(DS.smallStrong)
                                if !impact.rules.isEmpty || !impact.networkPolicies.isEmpty {
                                    block(icon: "xmark.octagon.fill", tone: DS.fail, title: L("这些规则或网络策略直接使用它，请先修改"), lines: impact.rules + impact.networkPolicies)
                                }
                                let changed = impact.groups.filter { !impact.emptied.contains($0) }
                                if !changed.isEmpty { block(icon: "minus.circle", tone: DS.ink2, title: L("从这些策略组中移除"), lines: changed) }
                                if !impact.emptied.isEmpty {
                                    block(icon: "exclamationmark.triangle.fill", tone: DS.warn, title: L("这些策略组会变空，经过它们的流量会被拒绝"), lines: impact.emptied)
                                }
                                if impact.scope { Text("从智能配置的节点范围中去掉").font(DS.small).foregroundStyle(DS.ink2) }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
            SheetFooter(error: error, primary: busy ? L("正在删除…") : String(format: L("删除%@"), removal.item.kind),
                        enabled: !busy && !removal.blocked && core.canChangeProfile, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.removeLibraryItem(removal.item)
                    busy = false
                    if error == nil { dismiss(); removed() }
                }
            }
        }
        .padding(28).fittedSheet(width: 560).disabled(busy).interactiveDismissDisabled(busy)
    }

    private func block(icon: String, tone: Color, title: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label { Text(title).font(DS.small) } icon: { Image(systemName: icon).foregroundStyle(tone) }
            ForEach(lines.prefix(12), id: \.self) { Text(subscriptionNodeLabel($0)).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).padding(.leading, 22) }
            if lines.count > 12 { Text(String(format: L("等 %lld 项"), lines.count)).font(DS.small).foregroundStyle(DS.ink3).padding(.leading, 22) }
        }
    }
}

/// Renaming a library item: every profile's groups, rules, node scopes and saved node
/// choices follow, or nothing changes.
struct LibraryRenameItemSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let item: NodeLibrary.Item
    var renamed: () -> Void = {}
    @State private var name = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeader(icon: "pencil", title: String(format: L("修改%@名称"), item.kind), detail: L("所有配置里的策略组、规则、节点范围和已选节点同步改名"))
            SheetField(label: "名称", prompt: item.name, text: $name)
            SheetFooter(error: error, primary: busy ? L("正在保存…") : L("保存名称"),
                        enabled: !busy && !name.trimmingCharacters(in: .whitespaces).isEmpty && name != item.name && core.canChangeProfile, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.renameLibraryItem(item, to: name)
                    busy = false
                    if error == nil { dismiss(); renamed() }
                }
            }
        }
        .padding(28).fittedSheet(width: 520).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { name = item.name }
    }
}

/// "节点范围": which nodes a smart profile's groups choose from. Every node by default
/// (new subscriptions and nodes join on their own), or whole subscriptions (their new
/// nodes join) and single nodes.
struct NodeScopeSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    let profile: String
    @State private var everything = true
    @State private var subscriptions: [String] = []
    @State private var picked: Set<String> = []
    @State private var catalog = NodeCatalog()
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                SheetHeader(icon: "checklist", title: String(format: L("「%@」的节点范围"), profile),
                            detail: L("智能配置的地区组、自动选择和各服务组只从这些节点里选"))
                Toggle("使用全部节点，以后添加的订阅和节点自动加入", isOn: $everything)
                if !everything {
                    Text("整组勾选的订阅，以后更新出来的新节点自动加入；只勾了部分节点的订阅，新节点不会自动加入")
                        .font(DS.small).foregroundStyle(DS.ink2)
                }
            }.padding(24)
            if !everything {
                Divider()
                NodeChecklist(catalog: catalog, selected: $picked, wholeGroups: $subscriptions, prompt: "搜索节点或订阅")
                    .frame(minHeight: 320)
            }
            Divider()
            SheetFooter(error: error, primary: busy ? L("正在保存…") : L("保存"),
                        enabled: !busy && core.canChangeProfile && (everything || !subscriptions.isEmpty || !picked.isEmpty), cancel: { dismiss() }) {
                busy = true
                Task {
                    // "手动添加" and "链路" are groupings of this list, not subscriptions: a whole one
                    // ticked means each of its nodes, saved by name.
                    let synthetic = Dictionary(catalog.groups.filter { $0.type != L("订阅") }.map { ($0.name, $0.nodes) }, uniquingKeysWith: { a, _ in a })
                    let wholeSubscriptions = subscriptions.filter { synthetic[$0] == nil }
                    let expanded = picked.union(subscriptions.flatMap { synthetic[$0] ?? [] })
                    let scope = everything ? nil : NodeScope.from(subscriptions: wholeSubscriptions, picked: expanded, catalog: core.catalogNodes)
                    error = await core.setNodeScope(scope, profile: profile)
                    busy = false
                    if error == nil { dismiss() }
                }
            }.padding(24)
        }
        .resizableSheet(width: 640, minWidth: 560, minHeight: everything ? 260 : 560, idealHeight: everything ? 300 : 680)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onAppear(perform: load)
    }

    private func load() {
        let library = NodeLibrary.contents(of: core.nodeLibrary.read())
        var groups: [NodeCatalog.Group] = []
        var order: [String] = []
        var bySource: [String: [String]] = [:]
        for node in core.catalogNodes {
            if bySource[node.source] == nil { order.append(node.source) }
            bySource[node.source, default: []].append(node.id)
        }
        groups += order.map { NodeCatalog.Group(name: $0, type: L("订阅"), nodes: bySource[$0] ?? []) }
        if !library.nodes.isEmpty { groups.append(NodeCatalog.Group(name: L("手动添加"), type: L("节点"), nodes: library.nodes.map(\.name))) }
        if !library.chains.isEmpty { groups.append(NodeCatalog.Group(name: L("链路"), type: L("链路"), nodes: library.chains.map(\.name))) }
        catalog = NodeCatalog(groups: groups)
        let text = (try? core.profiles().read(profile)) ?? ""
        if let scope = NodeScope.read(text) {
            everything = false
            subscriptions = scope.subscriptions
            picked = scope.picked(in: core.catalogNodes)
        }
    }
}

/// "节点库" as text, for those who prefer editing it by hand; saved only when the core
/// accepts it with the active profile.
struct NodeLibraryTextSheet: View {
    @EnvironmentObject var core: Core
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var original = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHeader(icon: "doc.plaintext", title: "节点库",
                        detail: L("所有配置共用：[Subscription] 订阅，[Proxy] 手动添加的节点，[Proxy Group] 只放链路（relay）。改名请用节点页，那里会同步每份配置的引用"))
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                .frame(minHeight: 360)
            SheetFooter(error: error, primary: busy ? L("检查中…") : L("保存"), enabled: !busy && text != original && core.canChangeProfile, cancel: { dismiss() }) {
                busy = true
                Task {
                    error = await core.saveLibraryText(text, expected: original)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .padding(24).resizableSheet(width: 760, minWidth: 600, minHeight: 520, idealHeight: 620)
        .disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { original = core.nodeLibrary.read(); text = original }
    }
}
