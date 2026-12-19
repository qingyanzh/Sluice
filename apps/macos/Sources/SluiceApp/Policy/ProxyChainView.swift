import SwiftUI

enum ProxyChainChanges {
    static func localNodeKinds(in text: String) throws -> [String: String] {
        var kinds: [String: String] = [:]
        var duplicates = Set<String>()
        for line in ConfigText.lines(of: "Proxy", in: text) {
            let node = NodeRecord(line: line, id: line)
            if kinds.updateValue(node.kind, forKey: node.name) != nil { duplicates.insert(node.name) }
        }
        guard duplicates.isEmpty else {
            throw APIError(message: "本地节点名称重复，先修改配置：\(duplicates.sorted().joined(separator: "、"))")
        }
        return kinds
    }
    static func validate(_ group: StructuredConfig.Group) throws {
        guard group.isRelay, (2...16).contains(group.members.count), group.sources.isEmpty,
              !group.members.contains(where: { $0.isEmpty || Outbound.isBuiltIn($0) }),
              Set(group.members).count == group.members.count else { throw APIError(message: "需选择 2–16 个不同的代理节点") }
    }
    static func uniqueName(in text: String) -> String {
        let names = Set(StructuredConfig(text).policies)
        if !names.contains("Chain") { return "Chain" }
        var number = 2
        while names.contains("Chain \(number)") { number += 1 }
        return "Chain \(number)"
    }
    static func references(to name: String, in text: String, globalSelection: String? = nil) -> [String] {
        let document = StructuredConfig(text)
        return document.groups.filter { $0.value.referencedPolicies.contains(name) }.map { $0.value.name }
            + document.rules.filter { $0.value.policy == name }.map { $0.value.isFinal ? "FINAL" : "\($0.value.type) \($0.value.value)" }
            + (globalSelection == name ? [L("全局出口")] : [])
    }
}

struct ChainEditorRequest: Identifiable {
    let id = UUID()
    let group: StructuredConfig.Group
    let path: String
    let text: String
    let originalName: String?
    /// A chain in the node library (every profile's), saved there.
    var inLibrary = false
    /// A library chain: new, or `group` edited. Named freely against the library and every profile.
    @MainActor static func library(core: Core, group: StructuredConfig.Group? = nil) -> Self {
        let text = core.nodeLibrary.read()
        var value = group ?? StructuredConfig.Group()
        if group == nil {
            value.name = NodeLibrary.unique(Localization.isEnglish ? "Chain" : "链路", taken: NodeLibrary.takenNames(library: text, profiles: core.profileTexts()))
            value.type = "relay"; value.members = ["", ""]
        }
        return Self(group: value, path: core.nodeLibrary.file.path, text: text, originalName: group?.name, inLibrary: true)
    }
    @MainActor static func make(core: Core, group: StructuredConfig.Group? = nil) -> Self {
        let text = core.readConfig()
        var value = group ?? StructuredConfig.Group()
        if group == nil { value.name = ProxyChainChanges.uniqueName(in: text); value.type = "relay"; value.members = ["", ""] }
        return Self(group: value, path: core.configPath, text: text, originalName: group?.name)
    }
}

private struct ChainNodeChoice: Identifiable {
    let id: String
    let title: String
    let source: String
    var protocolName: String = ""
    var label: String { [source, protocolName, title].filter { !$0.isEmpty }.joined(separator: " · ") }
}

struct ProxyChainHop: Identifiable, Equatable {
    let id = UUID()
    var node: String

    static func editable(_ members: [String]) -> [Self] {
        (members + Array(repeating: "", count: max(0, 2 - members.count))).map { Self(node: $0) }
    }

    static func insertRelay(in hops: inout [Self]) {
        hops.insert(Self(node: ""), at: min(hops.count, max(1, hops.count - 1)))
    }
}

enum ProxyChainReorder {
    static func move(_ dragged: UUID, onto target: UUID, in hops: inout [ProxyChainHop]) -> Bool {
        guard let from = hops.firstIndex(where: { $0.id == dragged }), let to = hops.firstIndex(where: { $0.id == target }), from != to else { return false }
        hops.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        return true
    }
}

private struct ProxyChainHopFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ProxyChainEditor: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    @State var group: StructuredConfig.Group
    let path: String
    let snapshot: String
    let originalName: String?
    @State private var choices: [ChainNodeChoice] = []
    @State private var loading = true
    @State private var error: String?
    @State private var saving = false
    @State private var hops: [ProxyChainHop]
    @State private var draggedHop: UUID?
    @State private var hoveredHop: UUID?
    @State private var hopFrames: [UUID: CGRect] = [:]
    @State private var removal: LibraryRemoval?
    let inLibrary: Bool
    /// The subscriptions' nodes for a profile's text; nil reads them with the core's catalog tool
    /// (`Core.subscriptionCatalog`). Tests pass a fixed catalog.
    let loadCatalog: ((String) async throws -> SubscriptionCatalog)?
    init(group: StructuredConfig.Group, path: String, snapshot: String, originalName: String?, inLibrary: Bool = false,
         loadCatalog: ((String) async throws -> SubscriptionCatalog)? = nil) {
        _group = State(initialValue: group)
        _hops = State(initialValue: ProxyChainHop.editable(group.members))
        self.path = path; self.snapshot = snapshot; self.originalName = originalName; self.inLibrary = inLibrary
        self.loadCatalog = loadCatalog
        opened = Self.written(group, hops: ProxyChainHop.editable(group.members))
    }
    /// The chain as it opened, as it would be written (`written`): save waits for a change.
    private let opened: String
    /// The line a chain is written as: the name trimmed, the hops in order.
    static func written(_ group: StructuredConfig.Group, hops: [ProxyChainHop]) -> String {
        var group = group
        group.name = StructuredConfig.trim(group.name); group.members = hops.map(\.node)
        return group.serialised
    }
    private func readCatalog(in text: String) async throws -> SubscriptionCatalog {
        if let loadCatalog { return try await loadCatalog(text) }
        return try await core.subscriptionCatalog(in: text)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                // Named as the command that opened it (新建链路…; it said 配置链路节点).
                SheetHeader(icon: "point.3.connected.trianglepath.dotted", title: originalName == nil ? "新建链路" : "编辑链路",
                            detail: "从不同订阅选择节点，按入口到出口的顺序连接")
                SheetField(label: "链路名称", prompt: "例如 Chain", text: $group.name)
            }
            VStack(alignment: .leading, spacing: 8) {
                SheetLabel("节点顺序（拖动把手调整）")
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach($hops) { $hop in
                            let index = hops.firstIndex(where: { $0.id == hop.id }) ?? 0
                            HStack(spacing: 12) {
                                Image(systemName: "line.3.horizontal").foregroundStyle(DS.ink2)
                                    .frame(width: 20, height: 28).contentShape(Rectangle()).appHelp("拖动调整顺序")
                                    .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("proxyChainHops"))
                                        .onChanged { value in
                                            draggedHop = hop.id
                                            hoveredHop = hops.first { candidate in
                                                hopFrames[candidate.id].map { value.location.y >= $0.minY && value.location.y <= $0.maxY } ?? false
                                            }?.id
                                        }
                                        .onEnded { _ in
                                            defer { draggedHop = nil; hoveredHop = nil }
                                            guard let target = hoveredHop else { return }
                                            _ = ProxyChainReorder.move(hop.id, onto: target, in: &hops)
                                        })
                                // A hop's place on one line, as a list's label column (the number over
                                // the word doubled every row's height, user 12-19).
                                Text(index == 0 ? "入口" : index == hops.count - 1 ? "出口" : "中转 \(index)")
                                    .font(DS.body).foregroundStyle(DS.ink2).frame(width: 56, alignment: .leading)
                                SheetPicker(selection: $hop.node, choices:
                                    choices.filter { candidate in candidate.id == hop.node || !hops.contains(where: { $0.node == candidate.id }) }
                                        .map { SheetChoice(value: $0.id, title: $0.label) }
                                    + (!hop.node.isEmpty && !choices.contains(where: { $0.id == hop.node })
                                       ? [SheetChoice(value: hop.node, title: subscriptionNodeLabel(hop.node))] : []),
                                    placeholder: "选择节点")
                                    .accessibilityLabel(L("第 \(index + 1) 跳"))
                                // The row runs the list's width, the remove button at its end.
                                Spacer(minLength: 0)
                                Button { hops.removeAll { $0.id == hop.id } } label: { Image(systemName: "minus") }
                                    .buttonStyle(RoundIconStyle()).disabled(hops.count <= 2).actionHelp("移除节点", detail: "从链路中移除此中转节点")
                            }.padding(.vertical, 4).padding(.horizontal, 12)
                                .rowHighlight(selected: false, hovering: hoveredHop == hop.id, in: Rectangle())
                                .opacity(draggedHop == hop.id ? 0.6 : 1)
                                .background(GeometryReader { geometry in
                                    Color.clear.preference(key: ProxyChainHopFrames.self, value: [hop.id: geometry.frame(in: .named("proxyChainHops"))])
                                })
                        }
                        // Adding a relay is the list's last row, inside it (it sat apart under an empty card).
                        Divider().padding(.leading, 12)
                        Button { ProxyChainHop.insertRelay(in: &hops) } label: {
                            Label(L("添加中转"), systemImage: "plus.circle").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain).foregroundStyle(hops.count >= 16 ? DS.ink2 : AccentRole.link.color)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .disabled(hops.count >= 16)
                    }.padding(.vertical, 4)
                        .animation(DS.spring, value: hops.map(\.id))
                }.scrollBarRoom().coordinateSpace(name: "proxyChainHops")
                    // As tall as its rows, scrolling past eight hops: a fixed 240 pt card left a
                    // blank half under two hops (user 12-19).
                    .frame(height: min(CGFloat(hops.count) * 42 + 52, 380))
                    .onPreferenceChange(ProxyChainHopFrames.self) { hopFrames = $0 }
                    .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                    .groupedCard()
                if loading { ProgressView("正在读取节点…").controlSize(.small) }
            }
            VStack(alignment: .leading, spacing: 12) {
                DisclosureGroup("节点协议与使用范围") {
                    VStack(alignment: .leading, spacing: 8) {
                        protocolScope("任意一跳", value: "SOCKS5 · HTTP(S)/HTTP2 CONNECT · SSH · Shadowsocks · Trojan · VMess · VLESS · AnyTLS · Hysteria2 · TUIC · WireGuard · Snell · TrustTunnel · MASQUE")
                    }.padding(.top, 8)
                }.font(DS.body)
                Text(L("UDP：每一跳需支持对应的 TCP 或 UDP 通道，HTTP CONNECT 和 SSH 只支持 TCP")).font(DS.body).foregroundStyle(DS.ink2)
                if let error { ErrorText(raw: error) }
                HStack(spacing: 12) {
                    if inLibrary, let originalName {
                        Button(role: .destructive) { removal = LibraryRemoval(item: .chain(originalName), core: core) } label: { Label("删除", systemImage: "trash") }
                            .glassButton()
                    }
                    Spacer()
                    Button("取消") { dismiss() }.glassButton().keyboardShortcut(.cancelAction)
                    // Saving needs a name and a node at every hop (VM 12-12: it was enabled empty).
                    Button("保存") { save() }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
                        .disabled(!canSave)
                }
            }
        }
        .fittedSheet(width: 600)
        .disabled(saving).interactiveDismissDisabled(saving)
        .task { await load() }
        .libraryRemoval($removal) { dismiss() }
    }
    private func protocolScope(_ scope: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(L(scope)).font(DS.bodyStrong).foregroundStyle(DS.ink2).frame(width: 64, alignment: .leading)
            Text(value).font(DS.body).foregroundStyle(DS.ink2).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func load() async {
        defer { loading = false }
        if inLibrary {
            // Library nodes, other library chains, and the subscriptions' nodes.
            let contents = NodeLibrary.contents(of: snapshot)
            var result = contents.nodes.map { ChainNodeChoice(id: $0.name, title: $0.name, source: L("手动添加"), protocolName: NodeRecord(line: $0.line, id: $0.name).kind) }
            result += contents.chains.filter { $0.name != originalName }.map { ChainNodeChoice(id: $0.name, title: $0.name, source: L("链路"), protocolName: "") }
            do {
                let catalog = try await readCatalog(in: core.readConfig())
                result += catalog.nodes.map { ChainNodeChoice(id: $0.id, title: $0.name, source: $0.source, protocolName: $0.kind?.uppercased() ?? "") }
            } catch { self.error = error.localizedDescription }
            var seen = Set<String>()
            choices = result.filter { seen.insert($0.id).inserted }
            return
        }
        let document = StructuredConfig(snapshot)
        let groupNames = Set(document.groups.map { $0.value.name })
        let kinds: [String: String]
        do { kinds = try ProxyChainChanges.localNodeKinds(in: snapshot) }
        catch { self.error = error.localizedDescription; return }
        var result = document.policies.filter { !groupNames.contains($0) && !Outbound.isBuiltIn($0) }
            .map { ChainNodeChoice(id: $0, title: $0, source: L("本地节点"), protocolName: kinds[$0] ?? "") }
        do {
            let catalog = try await readCatalog(in: snapshot)
            result += catalog.nodes.map { ChainNodeChoice(id: $0.id, title: $0.name, source: $0.source, protocolName: $0.kind?.uppercased() ?? "") }
        } catch { self.error = error.localizedDescription }
        var seen = Set<String>()
        choices = result.filter { seen.insert($0.id).inserted }
    }
    private var canSave: Bool {
        EditedForm.canSave(Self.written(group, hops: hops), opened: opened, isNew: originalName == nil,
                           valid: !group.name.trimmingCharacters(in: .whitespaces).isEmpty && hops.count >= 2
                               && hops.allSatisfy { !$0.node.trimmingCharacters(in: .whitespaces).isEmpty })
    }

    private func save() {
        group.members = hops.map(\.node)
        do {
            _ = try ProxyChainChanges.localNodeKinds(in: snapshot)
            try ProxyChainChanges.validate(group)
        } catch { self.error = error.localizedDescription; return }
        saving = true
        Task {
            let error = inLibrary
                ? await core.saveLibraryChain(group, originalName: originalName, expected: snapshot)
                : await core.saveProxyChain(group, originalName: originalName, path: path, expected: snapshot)
            saving = false
            if let error { self.error = error } else { dismiss() }
        }
    }
}
