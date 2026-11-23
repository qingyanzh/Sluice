import SwiftUI

/// A source's identity is independent of its display name (a subscription can be
/// named “手动添加”). Whole subscriptions follow updates; individual nodes stay pinned.
struct ProfileNodeSource: Identifiable, Equatable {
    let id: String
    let name: String
    let subscription: String?
    let nodes: [String]
    let icon: String

    static func make(library: String, catalog: [SubscriptionNode]) -> [Self] {
        let contents = NodeLibrary.contents(of: library)
        var names = contents.subscriptions.map(\.name)
        for node in catalog where !names.contains(node.source) { names.append(node.source) }
        var result = names.map { name in
            Self(id: "subscription:" + name, name: name, subscription: name,
                 nodes: catalog.filter { $0.source == name }.map(\.id), icon: "link")
        }
        if !contents.nodes.isEmpty {
            result.append(Self(id: "manual", name: L("手动添加"), subscription: nil,
                               nodes: contents.nodes.map(\.name), icon: "server.rack"))
        }
        if !contents.chains.isEmpty {
            result.append(Self(id: "chains", name: L("链路"), subscription: nil,
                               nodes: contents.chains.map(\.name), icon: "link.badge.plus"))
        }
        return result
    }
}

struct ProfileNodeSelection: Equatable {
    var all = true
    var subscriptions: [String] = []
    var nodes: Set<String> = []
    var unavailableNodes: Set<String> = []
    private var identities: [String: String] = [:]

    init(scope: NodeScope? = nil, catalog: [SubscriptionNode] = []) {
        if let scope {
            all = false
            subscriptions = scope.subscriptions
            nodes = scope.picked(in: catalog)
            unavailableNodes = Set(scope.nodes.filter { key in
                key.contains("|") && !catalog.contains { $0.identity == key.lowercased() }
            })
        }
        remember(catalog: catalog)
    }

    var isValid: Bool { all || !subscriptions.isEmpty || !nodes.isEmpty || !unavailableNodes.isEmpty }

    func scope(catalog: [SubscriptionNode]) -> NodeScope? {
        guard !all else { return nil }
        var scope = NodeScope.from(subscriptions: subscriptions, picked: nodes, catalog: catalog)
        scope.nodes = scope.nodes.map { identities[$0] ?? $0 }
        scope.nodes += unavailableNodes.sorted().filter { !scope.nodes.contains($0) }
        var seen = Set<String>()
        scope.nodes = scope.nodes.filter { seen.insert($0).inserted }
        return scope
    }

    /// Keep server identities across a rename, a refresh, or a temporarily failed
    /// subscription download. The UI can change without changing the saved choice.
    mutating func remember(catalog: [SubscriptionNode]) {
        for node in catalog { if let identity = node.identity { identities[node.id] = identity } }
        nodes = Set(nodes.map { id in
            guard let identity = identities[id] else { return id }
            return catalog.first { $0.identity == identity }?.id ?? id
        })
        for node in catalog {
            if let identity = node.identity, unavailableNodes.remove(identity) != nil { nodes.insert(node.id) }
        }
    }

    func contains(_ node: String, in source: ProfileNodeSource) -> Bool {
        all || source.subscription.map(subscriptions.contains) == true || nodes.contains(node)
    }

    func includesWhole(_ source: ProfileNodeSource) -> Bool {
        if let subscription = source.subscription { return subscriptions.contains(subscription) }
        return !source.nodes.isEmpty && source.nodes.allSatisfy(nodes.contains)
    }

    mutating func toggleSource(_ source: ProfileNodeSource) {
        all = false
        let included = includesWhole(source)
        if let subscription = source.subscription {
            subscriptions.removeAll { $0 == subscription }
            nodes.subtract(source.nodes)
            if !included { subscriptions.append(subscription) }
        } else if included { nodes.subtract(source.nodes) }
        else { nodes.formUnion(source.nodes) }
    }

    mutating func toggleNode(_ node: String, in source: ProfileNodeSource) {
        all = false
        if let subscription = source.subscription, subscriptions.contains(subscription) {
            subscriptions.removeAll { $0 == subscription }
            nodes.formUnion(source.nodes)
        }
        if nodes.contains(node) { nodes.remove(node) } else { nodes.insert(node) }
    }
}

/// Shared by profile creation and the saved profile's “使用节点” editor.
/// A source is selected here; adding a subscription is a separate, previewed action.
struct ProfileNodePicker: View {
    @EnvironmentObject private var core: Core
    @Binding var selection: ProfileNodeSelection
    var revision = 0
    var addSubscription: (() -> Void)?
    @State private var library = ""
    @State private var query = ""
    @State private var expanded: Set<String> = []

    private var sources: [ProfileNodeSource] { ProfileNodeSource.make(library: library, catalog: core.catalogNodes) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSegmented(options: [(true, "全部节点", nil), (false, "选择订阅与节点", nil)], selection: $selection.all)
            HStack(alignment: .top, spacing: 12) {
                Text(selection.all ? L("包含以后添加的订阅和节点") : L("勾选整个订阅会跟随更新，也可以展开只选部分节点"))
                    .font(DS.caption).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let addSubscription {
                    Button(action: addSubscription) { Label("添加订阅", systemImage: "plus") }.inlineLink()
                }
            }
            if sources.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "link.badge.plus").font(DS.title).foregroundStyle(DS.ink3)
                    Text("还没有节点来源").font(DS.labelStrong)
                    Text("添加订阅后，即可在这里选择要使用的节点").font(DS.small).foregroundStyle(DS.ink2)
                }.frame(maxWidth: .infinity).padding(.vertical, 22)
            } else if selection.all {
                VStack(alignment: .leading, spacing: 0) {
                    Text(String(format: L("%lld 个来源 · %lld 个节点"), sources.count, sources.flatMap(\.nodes).count))
                        .font(DS.caption).foregroundStyle(DS.ink3).padding(14)
                    Divider()
                    ForEach(sources) { source in
                        HStack(spacing: 10) {
                            Image(systemName: source.icon).foregroundStyle(DS.ink3).frame(width: 18)
                            Text(source.name).font(DS.small).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text("\(source.nodes.count)").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                            Image(systemName: "checkmark").font(DS.captionStrong).foregroundStyle(DS.accent)
                        }.padding(.horizontal, 14).frame(height: 38)
                    }
                }.groupedCard()
            } else {
                SearchField(prompt: "搜索订阅或节点", text: $query, width: nil)
                if !selection.unavailableNodes.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(DS.warn)
                        Text(String(format: L("%lld 个已选节点暂时不在订阅中，已保留选择"), selection.unavailableNodes.count))
                            .font(DS.caption).foregroundStyle(DS.ink2)
                        Spacer(minLength: 4)
                        Button("移除失效选择") { selection.unavailableNodes = [] }.inlineLink()
                    }
                }
                LazyVStack(spacing: 10) {
                    ForEach(sources) { source in
                        let nodes = source.nodes.filter { matches($0) || matches(source.name) }
                        if matches(source.name) || !nodes.isEmpty { sourceCard(source, visible: nodes) }
                    }
                    if !query.isEmpty && !sources.contains(where: { matches($0.name) || $0.nodes.contains(where: matches) }) {
                        Text("没有匹配的订阅或节点").font(DS.small).foregroundStyle(DS.ink3).padding(16)
                    }
                }
            }
        }
        .onAppear { library = core.nodeLibrary.read(); selection.remember(catalog: core.catalogNodes) }
        .onChange(of: revision) { library = core.nodeLibrary.read() }
        .onChange(of: core.catalogNodes) { library = core.nodeLibrary.read(); selection.remember(catalog: core.catalogNodes) }
    }

    private func matches(_ value: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || value.localizedCaseInsensitiveContains(query) || subscriptionNodeLabel(value).localizedCaseInsensitiveContains(query)
    }

    private func sourceCard(_ source: ProfileNodeSource, visible: [String]) -> some View {
        let whole = selection.includesWhole(source)
        let count = source.nodes.filter { selection.contains($0, in: source) }.count
        let open = expanded.contains(source.id) || !query.isEmpty
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { selection.toggleSource(source) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: whole ? "checkmark.circle.fill" : count > 0 ? "minus.circle.fill" : "circle")
                            .foregroundStyle(whole || count > 0 ? DS.accent : DS.ink3)
                        Image(systemName: source.icon).foregroundStyle(DS.ink2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(source.name).font(DS.labelStrong).lineLimit(1).truncationMode(.middle)
                            Text(whole && source.subscription != nil ? L("整个订阅 · 新节点自动加入") : String(format: L("已选 %lld / %lld 个节点"), count, source.nodes.count))
                                .font(DS.caption).foregroundStyle(DS.ink3)
                        }
                        Spacer(minLength: 4)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(source.name).accessibilityAddTraits(whole ? .isSelected : [])
                if !source.nodes.isEmpty {
                    Button { withAnimation(DS.spring) { if open { expanded.remove(source.id) } else { expanded.insert(source.id) } } } label: {
                        Image(systemName: "chevron.down").rotationEffect(.degrees(open ? 180 : 0))
                    }.buttonStyle(RoundIconStyle()).accessibilityLabel(open ? L("收起节点") : L("展开节点"))
                }
            }.padding(14)
            if open {
                Divider().overlay(DS.hairline)
                ForEach(visible, id: \.self) { node in
                    Button { selection.toggleNode(node, in: source) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: selection.contains(node, in: source) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selection.contains(node, in: source) ? DS.accent : DS.ink3)
                            Text(subscriptionShortLabel(node)).font(DS.small).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }.padding(.horizontal, 18).frame(height: 36).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(selection.contains(node, in: source) ? .isSelected : [])
                }
            }
        }.groupedCard()
    }
}
