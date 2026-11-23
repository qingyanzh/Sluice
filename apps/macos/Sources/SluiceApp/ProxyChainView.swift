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
            throw APIError(message: "本地节点名称重复，请先修改配置：\(duplicates.sorted().joined(separator: "、"))")
        }
        return kinds
    }
    static func validate(_ group: StructuredConfig.Group) throws {
        guard group.isRelay, (2...16).contains(group.members.count), group.sources.isEmpty,
              group.parameter("policy-path") == nil, !group.members.contains(where: { $0.isEmpty || ["DIRECT", "REJECT"].contains($0) }),
              Set(group.members).count == group.members.count else { throw APIError(message: "请选择 2–16 个不同的代理节点") }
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
    static func removing(_ name: String, in text: String) throws -> String {
        var document = StructuredConfig(text)
        guard let entry = document.chainNodes.first(where: { $0.value.name == name }) else { throw APIError(message: "链路节点已被删除，请刷新后重试") }
        let used = references(to: name, in: text)
        guard used.isEmpty else { throw APIError(message: "链路节点仍被引用，请先修改引用：\(used.joined(separator: "、"))") }
        document.removeEntries(at: [entry.id])
        return document.serialise()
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
            value.name = NodeLibrary.unique(L("链路"), taken: NodeLibrary.takenNames(library: text, profiles: core.profileTexts()))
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

struct ProxyChainCard: View {
    @EnvironmentObject var core: Core
    @State private var chains: [StructuredConfig.Group] = []
    @State private var editing: ChainEditorRequest?
    @State private var deleting: StructuredConfig.Group?
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            AdaptiveToolbar(spacing: 10) {
                Image(systemName: "link").font(DS.heading).foregroundStyle(DS.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("链路节点").font(DS.heading)
                    Text("将多个节点串联，供策略组选择").font(DS.small).foregroundStyle(DS.ink3)
                }
                Spacer(minLength: 8)
                if core.updatingProxyChain { ProgressView().controlSize(.small) }
                Button("新建链路", systemImage: "plus") { editing = .library(core: core) }
                    .glassButton().adaptiveAction("新建链路", help: "新建链路：把多个节点按顺序串联成一个节点").disabled(!canEdit)
            }
            if chains.isEmpty {
                Text("保存链路后，在策略组中选择使用，不会自动修改默认出口").font(DS.small).foregroundStyle(DS.ink3)
            }
            ForEach(chains, id: \.name) { chain in
                VStack(alignment: .leading, spacing: 10) {
                    AdaptiveToolbar(spacing: 10) {
                        Text(chain.name).font(DS.labelStrong).lineLimit(1)
                        Text("\(chain.members.count) 跳").font(DS.small).foregroundStyle(DS.ink3)
                        Spacer(minLength: 8)
                        LatencyBadge(latency: core.latencyLookup.latency(chain.name), testing: core.isTesting(node: chain.name))
                        Button("测试", systemImage: "gauge.with.dots.needle.33percent") { core.test(node: chain.name) }
                            .glassButton().adaptiveAction("测试", help: "测试整条链路的延迟").disabled(!core.canTestNodes || core.isTesting(node: chain.name) || core.updatingProxyChain)
                        Button("编辑", systemImage: "slider.horizontal.3") { editing = .library(core: core, group: chain) }.glassButton().adaptiveAction("编辑", help: "编辑链路节点及中转顺序").disabled(!canEdit)
                        Button { deleting = chain } label: { Label("删除", systemImage: "trash") }.glassButton().adaptiveAction("删除", help: "删除链路节点").disabled(!canEdit)
                    }
                    Text(chain.members.map(subscriptionNodeLabel).joined(separator: " → "))
                        .font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    let references = ProxyChainChanges.references(to: chain.name, in: core.readConfig(), globalSelection: core.menuGlobalRoute.selected)
                    Text(references.isEmpty ? "尚未被策略组引用" : "引用：" + references.joined(separator: "、"))
                        .font(DS.small).foregroundStyle(DS.ink3).lineLimit(2)
                }.padding(.vertical, 8)
                if chain.name != chains.last?.name { Divider() }
            }
        }.card()
        .task(id: "\(core.configPath)|\(core.updatingProxyChain)|\(core.reloading)") { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .sheet(item: $editing, onDismiss: refresh) { request in
            ProxyChainEditor(group: request.group, path: request.path, snapshot: request.text, originalName: request.originalName, inLibrary: request.inLibrary)
        }
        .confirmationDialog("删除链路节点？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            if let chain = deleting {
                Button("删除", role: .destructive) {
                    Task {
                        core.lastActionError = await core.removeLibraryItem(.chain(chain.name))
                        refresh()
                    }
                }
            }
            Button("取消", role: .cancel) { deleting = nil }
        } message: { Text("被策略组或规则引用的链路无法删除") }
    }
    private var canEdit: Bool { core.canChangeProfile && !core.updatingProxyChain }
    private func refresh() { chains = StructuredConfig(core.nodeLibrary.read()).chainNodes.map(\.value) }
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
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ProxyChainEditor: View {
    @EnvironmentObject var core: Core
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
    init(group: StructuredConfig.Group, path: String, snapshot: String, originalName: String?, inLibrary: Bool = false) {
        _group = State(initialValue: group)
        _hops = State(initialValue: ProxyChainHop.editable(group.members))
        self.path = path; self.snapshot = snapshot; self.originalName = originalName; self.inLibrary = inLibrary
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                SheetHeader(icon: "point.3.connected.trianglepath.dotted", title: "配置链路节点", detail: "从不同订阅选择节点，按入口到出口的顺序连接")
                SheetField(label: "链路名称", prompt: "例如 Chain", text: $group.name)
            }.padding(24)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text("拖拽左侧把手调整节点顺序").font(DS.small).foregroundStyle(DS.ink3).padding(.horizontal, 24)
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach($hops) { $hop in
                            let index = hops.firstIndex(where: { $0.id == hop.id }) ?? 0
                            HStack(spacing: 12) {
                                Image(systemName: "line.3.horizontal").foregroundStyle(DS.ink3)
                                    .frame(width: 28, height: 40).contentShape(Rectangle()).appHelp("拖拽调整顺序")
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
                                VStack(spacing: 5) {
                                    Text("\(index + 1)").font(DS.heading).foregroundStyle(DS.accent)
                                    Text(index == 0 ? "入口" : index == hops.count - 1 ? "出口" : "中转").font(DS.small).foregroundStyle(DS.ink3)
                                }.frame(width: 40)
                                SheetPicker(selection: $hop.node, choices:
                                    choices.filter { candidate in candidate.id == hop.node || !hops.contains(where: { $0.node == candidate.id }) }
                                        .map { SheetChoice(value: $0.id, title: $0.label) }
                                    + (!hop.node.isEmpty && !choices.contains(where: { $0.id == hop.node })
                                       ? [SheetChoice(value: hop.node, title: subscriptionNodeLabel(hop.node))] : []),
                                    placeholder: "选择节点")
                                    .accessibilityLabel(L("第 \(index + 1) 跳"))
                                Button { hops.removeAll { $0.id == hop.id } } label: { Image(systemName: "minus") }
                                    .buttonStyle(RoundIconStyle()).disabled(hops.count <= 2).actionHelp("移除节点", detail: "从链路中移除这个中转节点")
                            }.padding(.vertical, 10).padding(.horizontal, 16)
                                .rowHighlight(selected: false, hovering: hoveredHop == hop.id, in: Rectangle())
                                .opacity(draggedHop == hop.id ? 0.6 : 1)
                                .background(GeometryReader { geometry in
                                    Color.clear.preference(key: ProxyChainHopFrames.self, value: [hop.id: geometry.frame(in: .named("proxyChainHops"))])
                                })
                        }
                    }.padding(.horizontal, 8)
                        .animation(.easeInOut(duration: 0.16), value: hops.map(\.id))
                }.scrollBarRoom().coordinateSpace(name: "proxyChainHops")
                    .onPreferenceChange(ProxyChainHopFrames.self) { hopFrames = $0 }
                if loading { ProgressView("正在读取节点…").controlSize(.small).padding(.horizontal, 24) }
                Button("添加中转", systemImage: "plus") { ProxyChainHop.insertRelay(in: &hops) }
                    .glassButton().disabled(hops.count >= 16).padding(.horizontal, 24)
            }.padding(.vertical, 16).frame(minHeight: 240, maxHeight: .infinity)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                DisclosureGroup("节点协议与使用范围") {
                    VStack(alignment: .leading, spacing: 8) {
                        protocolScope("任意一跳", value: "SOCKS5 · HTTP(S)/HTTP2 CONNECT · SSH · Shadowsocks · Trojan · VMess · VLESS · AnyTLS · Hysteria2 · TUIC · WireGuard · Snell · TrustTunnel · MASQUE")
                    }.padding(.top, 6)
                }.font(DS.small)
                Text("UDP：每一跳需支持对应的 TCP 或 UDP 通道，HTTP CONNECT 和 SSH 只支持 TCP").font(DS.small).foregroundStyle(DS.ink3)
                if let error { ErrorText(raw: error) }
                HStack {
                    Button("取消") { dismiss() }.glassButton().keyboardShortcut(.cancelAction)
                    if inLibrary, let originalName {
                        Button(role: .destructive) { removal = LibraryRemoval(item: .chain(originalName), core: core) } label: { Label("删除", systemImage: "trash") }
                            .glassButton()
                    }
                    Spacer()
                    Button("保存链路节点") { save() }.glassButton(prominent: true).keyboardShortcut(.defaultAction)
                }
            }.padding(24)
        }
        .resizableSheet(width: 760, minWidth: 650, minHeight: 540, idealHeight: 660)
        .disabled(saving).interactiveDismissDisabled(saving)
        .task { await load() }
        .sheet(item: $removal) { removal in LibraryRemovalSheet(removal: removal) { dismiss() } }
    }
    private func protocolScope(_ scope: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(L(scope)).font(DS.smallStrong).foregroundStyle(DS.ink2).frame(width: 64, alignment: .leading)
            Text(value).font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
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
                let catalog = try await core.subscriptionCatalog(in: core.readConfig())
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
        var result = document.policies.filter { !groupNames.contains($0) && !["DIRECT", "REJECT"].contains($0) }
            .map { ChainNodeChoice(id: $0, title: $0, source: L("本地节点"), protocolName: kinds[$0] ?? "") }
        do {
            let catalog = try await core.subscriptionCatalog(in: snapshot)
            result += catalog.nodes.map { ChainNodeChoice(id: $0.id, title: $0.name, source: $0.source, protocolName: $0.kind?.uppercased() ?? "") }
        } catch { self.error = error.localizedDescription }
        var seen = Set<String>()
        choices = result.filter { seen.insert($0.id).inserted }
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
