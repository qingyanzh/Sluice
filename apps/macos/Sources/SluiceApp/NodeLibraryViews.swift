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

    init(item: NodeLibrary.Item, impacts: [NodeLibrary.Impact], chains: [String] = []) {
        self.item = item; self.impacts = impacts; self.chains = chains
    }

    /// Whether something must be changed by hand first: a rule, a network policy or a chain.
    var blocked: Bool { !chains.isEmpty || impacts.contains(where: \.blocks) }
}

extension View {
    /// Deleting a library item: at once, with undo, when nothing else uses it; through the
    /// impact sheet first when profiles, groups or chains would change with it.
    func libraryRemoval(_ removal: Binding<LibraryRemoval?>, removed: @escaping () -> Void = {}) -> some View {
        modifier(LibraryRemovalPresenter(removal: removal, removed: removed))
    }
}

private struct LibraryRemovalPresenter: ViewModifier {
    @Environment(Core.self) private var core
    @Binding var removal: LibraryRemoval?
    let removed: () -> Void
    @State private var reviewing: LibraryRemoval?

    func body(content: Content) -> some View {
        content
            .onChange(of: removal?.id) {
                guard let request = removal else { return }
                removal = nil
                guard request.impacts.isEmpty && request.chains.isEmpty else { reviewing = request; return }
                Task {
                    if let error = await core.removeLibraryItem(request.item) { core.fail(L("删除"), message: error) } else { removed() }
                }
            }
            .sheet(item: $reviewing) { LibraryRemovalSheet(removal: $0, removed: removed) }
    }
}

/// "删除订阅「X」": every profile and group it reaches, the groups left empty, and what
/// stops the removal until it is changed by hand.
struct LibraryRemovalSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let removal: LibraryRemoval
    var removed: () -> Void = {}
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(icon: "trash", title: String(format: L("删除%@「%@」"), removal.item.kind, removal.item.name),
                        detail: removal.impacts.isEmpty && removal.chains.isEmpty ? L("没有配置使用它") : L("将同时移除所有配置中对它的引用"))
            if !removal.impacts.isEmpty || !removal.chains.isEmpty {
                // What changes, as one grouped list: a row per affected place, parted by hairlines.
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !removal.chains.isEmpty {
                            block(icon: "xmark.octagon.fill", verdict: .problem, title: L("这些链路经过它，请先修改链路"), lines: removal.chains)
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                            if !removal.impacts.isEmpty { Divider().padding(.leading, 12) }
                        }
                        ForEach(Array(removal.impacts.enumerated()), id: \.element.profile) { index, impact in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(String(format: L("配置「%@」"), impact.profile)).font(DS.bodyStrong)
                                if !impact.rules.isEmpty || !impact.networkPolicies.isEmpty {
                                    block(icon: "xmark.octagon.fill", verdict: .problem, title: L("这些规则或网络策略直接使用它，请先修改"), lines: impact.rules + impact.networkPolicies)
                                }
                                let changed = impact.groups.filter { !impact.emptied.contains($0) }
                                if !changed.isEmpty { block(icon: "minus.circle", verdict: nil, title: L("从这些策略组中移除"), lines: changed) }
                                if !impact.emptied.isEmpty {
                                    block(icon: "exclamationmark.triangle.fill", verdict: .attention, title: L("这些策略组会变空，经过它们的流量会被拒绝"), lines: impact.emptied)
                                }
                                if impact.scope { Text("从节点范围中移除").font(DS.body).foregroundStyle(DS.ink2) }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if index < removal.impacts.count - 1 { Divider().padding(.leading, 12) }
                        }
                    }
                    .groupedCard()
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
        .fittedSheet(width: 560).disabled(busy).interactiveDismissDisabled(busy)
    }

    /// One kind of change and what it reaches. What stops the removal is a problem, what it
    /// leaves broken needs attention (their symbols in the verdict's colour); a plain change is
    /// in secondary ink.
    private func block(icon: String, verdict: Verdict?, title: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label { Text(title).font(DS.body) } icon: { Image(systemName: icon).foregroundStyle(verdict?.color ?? DS.ink2) }
            ForEach(lines.prefix(12), id: \.self) { Text(subscriptionNodeLabel($0)).font(DS.body).foregroundStyle(DS.ink2).lineLimit(1).padding(.leading, 20) }
            if lines.count > 12 { Text(String(format: L("等 %lld 项"), lines.count)).font(DS.body).foregroundStyle(DS.ink3).padding(.leading, 20) }
        }
    }
}

/// Renaming a library item: every profile's groups, rules, node scopes and saved node
/// choices follow, or nothing changes.
struct LibraryRenameItemSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let item: NodeLibrary.Item
    var renamed: () -> Void = {}
    @State private var name = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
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
        .fittedSheet(width: 520).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { name = item.name }
    }
}

/// "使用节点": which nodes a profile's groups draw on — the same rows as in "新建配置".
struct NodeScopeSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let profile: String
    @State private var choice = ProfileNodeChoice()
    @State private var original = ProfileNodeChoice()
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "checklist", title: String(format: L("「%@」使用的节点"), profile),
                        detail: L("这份配置的策略组、地区组和自动选择仅从这些节点中选择"))
            ProfileNodeScopeSection(choice: $choice)
            SheetFooter(error: error, primary: busy ? L("正在保存…") : L("保存"),
                        enabled: !busy && core.canChangeProfile && choice.isValid && choice != original, cancel: { dismiss() }) {
                busy = true
                Task {
                    let library = NodeLibrary.contents(of: core.nodeLibrary.read())
                    error = await core.setNodeScope(choice.scope(catalog: core.catalogNodes, library: library), profile: profile)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }
        .fittedSheet(width: 580)
        .disabled(busy).interactiveDismissDisabled(busy)
        .task {
            if core.catalogNodes.isEmpty { await core.loadNodeCatalog() }
            let text = (try? core.profiles().read(profile)) ?? ""
            choice = ProfileNodeChoice(NodeScope.read(text), catalog: core.catalogNodes)
            original = choice
        }
    }
}
