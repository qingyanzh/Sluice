import AppKit
import SwiftUI
import SluiceMenuKit

/// Only display metadata is extracted; passwords and subscription tokens stay out of the UI.
struct NodeRecord: Identifiable {
    let id: String
    let name: String
    let kind: String
    let endpoint: String
    let transport: String
    let filter: String
    let interval: String
    let isSubscription: Bool
    let section: String
    let reference: String
    /// From the node library (every profile's), as opposed to one profile's own text.
    var inLibrary = false
    /// A program of the user's carries this node (`ExternalNode`).
    var external: ExternalNode?
    var displayName: String { subscriptionShortLabel(reference) }
    /// The library item this record is, for renames and removals that reach every profile.
    var libraryItem: NodeLibrary.Item? {
        guard inLibrary else { return nil }
        return isChain ? .chain(name) : isSubscription ? .subscription(name) : .node(name)
    }
    var canDelete: Bool { section != "Imported" }

    var isChain: Bool { section == "Chain" }
    var copyableEndpoint: String? { isSubscription || isChain || external != nil ? nil : endpoint }

    init(line: String, id: String, section: String? = nil) {
        if let program = ExternalNode(line: line) {
            self.id = id; name = program.name; reference = program.name; external = program
            kind = L("外部程序"); endpoint = "\(program.programName) · 127.0.0.1:\(program.port)"
            transport = program.udp ? "SOCKS5 · TCP / UDP" : "SOCKS5 · TCP"
            filter = ""; interval = ""; isSubscription = false; self.section = section ?? "Proxy"
            return
        }
        self.id = id
        let pair = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        name = pair.first ?? line
        reference = name
        let body = (section == "Subscription" ? "select, " : "") + (pair.count > 1 ? pair[1] : "")
        var quoted = false
        let parts = body.split { c in
            if c == "\"" { quoted.toggle() }
            return c == "," && !quoted
        }.map { $0.trimmingCharacters(in: .whitespaces) }
        var parameters: [String: String] = [:]
        for part in parts.dropFirst() {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2 { parameters[kv[0].lowercased()] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        }
        isSubscription = parameters["policy-path"] != nil
        self.section = section ?? (isSubscription ? "Subscription" : "Proxy")
        kind = isSubscription ? "订阅" : (parts.first ?? "未知").uppercased()
        if let source = parameters["policy-path"] {
            endpoint = URL(string: source)?.host ?? "本地订阅文件"
        } else if (parts.first ?? "").lowercased() == "direct" {
            endpoint = parameters["interface"].map { "网卡 \($0)" } ?? "默认网络"
        } else {
            let host = parts.count > 1 ? parts[1] : ""
            let port = parts.count > 2 ? parts[2] : ""
            endpoint = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)"
        }
        let layer = parameters["grpc"] == "true" ? "gRPC" : parameters["ws"] == "true" ? "WebSocket" : "TCP"
        transport = ["hysteria2", "hy2", "tuic"].contains(parts.first?.lowercased() ?? "") ? "QUIC / TLS" :
            parameters["shadow-tls-password"] != nil ? "TCP / ShadowTLS" :
            layer + (parameters["reality-public-key"] != nil ? " / REALITY" : (parameters["tls"] == "true" || ["https", "socks5-tls", "trojan", "anytls", "http2", "trust-tunnel", "trusttunnel", "masque"].contains(parts.first?.lowercased() ?? "")) ? " / TLS" : "")
        filter = parameters["policy-regex-filter"] ?? "不过滤"
        interval = humanInterval(Int(parameters["update-interval"] ?? "") ?? 86400)
    }

    init(chain: StructuredConfig.Group) {
        id = "Chain:" + chain.name; reference = chain.name; name = chain.name
        kind = "链路节点"; endpoint = chain.members.map(subscriptionNodeLabel).joined(separator: " → ")
        transport = "TCP / UDP"; filter = ""; interval = ""; isSubscription = false; section = "Chain"
    }

    init(subscription node: SubscriptionNode) {
        id = node.id; reference = node.id; name = node.name
        kind = node.kind?.uppercased() ?? "订阅节点"
        if let server = node.server, let port = node.port {
            endpoint = "\(server.contains(":") ? "[\(server)]" : server):\(port)"
        } else { endpoint = node.source }
        transport = node.source; filter = ""; interval = ""
        isSubscription = false; section = "Imported"
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [name, displayName, subscriptionNodeLabel(reference), kind, endpoint, transport].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

struct NodesView: View {
    @Environment(Core.self) var core
    @Binding var intent: NodesIntent?
    @State private var showAddNode = false
    @State private var showAddSub = false
    @State private var confirmingRegions = false
    @State private var regionResult: String?
    @State private var records: [NodeRecord] = []
    @State private var loaded = false
    @State private var loadError: String?
    @State private var search = ""
    /// The source shown beside the list: every node, one subscription, manual nodes or chains.
    @AppStorage("nodes.source") private var sourceKey = "all"
    /// The region the list is narrowed to (an ISO code); nil shows every region.
    @State private var region: String?
    @AppStorage("nodes.sort") private var sortKey = NodeSort.original.rawValue
    @State private var selected: NodeRecord?
    @State private var chainEdit: ChainEditorRequest?
    @State private var scopeProfile: String?

    /// Titles collapse together only when the complete filter/action row needs room.
    private func actions(_ all: [NodeRecord]) -> some View {
        HStack(spacing: 8) {
        HStack(spacing: 8) {
            // Refreshing fetches: every subscription is downloaded again (through the running
            // core, or the catalog tool when it is stopped) and the list is re-read. It used to
            // only re-read local files, skipping the catalog within five minutes of the last
            // read, so a click usually changed nothing and showed nothing.
            Button { refreshFromSources() } label: {
                // Progress in place of the symbol, so the button keeps its size.
                // The words stay put while it works, so the button keeps its width.
                Label {
                    Text("刷新列表")
                } icon: {
                    Image(systemName: "arrow.clockwise").opacity(refreshing ? 0 : 1)
                        .overlay { if refreshing { ProgressView().controlSize(.mini) } }
                }
            }
                .adaptiveAction("刷新列表", help: refreshing ? "正在刷新…" : "重新下载订阅并读取全部节点")
                .disabled(refreshing)
            Button { core.testNodes(all.map(\.reference)) } label: {
                Label(core.testingNodes.isEmpty ? "测试延迟" : "正在测试…", systemImage: core.testingNodes.isEmpty ? "speedometer" : "hourglass")
            }
            .adaptiveAction(core.testingNodes.isEmpty ? "测试延迟" : "正在测试…", help: "测试全部节点的延迟，无需启动代理")
            .disabled(!core.canTestNodes || all.isEmpty || !core.testingNodes.isEmpty || !core.testingGroups.isEmpty)
            if case .smart = core.profileKinds[core.activeProfileName ?? ""] ?? .custom {
                Menu {
                    Button("立即确认…") { confirmingRegions = true }
                        .disabled(core.state != .running || core.confirmingRegions != nil || all.isEmpty)
                    Toggle("每周自动复查", isOn: Binding(get: { core.autoRecheckRegions }, set: { core.autoRecheckRegions = $0 }))
                } label: {
                    Label(core.confirmingRegions.map { "确认中 \($0.done)/\($0.total)" } ?? "确认出口地区", systemImage: "mappin.and.ellipse")
                } primaryAction: { confirmingRegions = true }
                .glassMenu()
                .appHelp("经每个节点查询它的出口地址，按实际地区放进智能配置的地区组。打开“每周自动复查”后，代理运行时每 7 天自动再查一次，不再询问")
                .disabled(core.confirmingRegions != nil)
            }
        }
        .glassButton()
        .confirmationDialog("确认出口地区", isPresented: $confirmingRegions) {
            Button("经每个节点查询") { Task { regionResult = await core.confirmNodeRegions() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("Sluice 会经每个订阅节点访问 ipify.org 和 ipwho.is 查询出口地址，每个节点产生少量流量。结果按服务器只保存在本机，智能配置的地区组按它归类，名称和实际地区不同的节点会放到实际地区。")
        }
        .alert(regionResult ?? "", isPresented: Binding(get: { regionResult != nil }, set: { if !$0 { regionResult = nil } })) {
            Button("好") { regionResult = nil }
        }
        .fixedSize()
        Menu { PullDownCommands(Self.addMenu, addCommands, icons: true) } label: { Label("添加", systemImage: "plus") }
            .glassMenu(prominent: true).fixedSize()
            .appHelp("添加订阅、粘贴节点或新建链路")
            .guideAnchor(.addNodes)
        }
        .fixedSize()
    }

    private var finderStyle: Bool { if #available(macOS 26.1, *) { true } else { false } }
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// The search field shortens on a narrow page (measured in the running window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 570, withText: 670)

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private func toolbarItems(_ all: [NodeRecord], regions: [NodeRegionFilter.Region], activeRegion: String?) -> some CustomizableToolbarContent {
        let subscriptions = NodeLibrary.contents(of: core.nodeLibrary.read()).subscriptions.map(\.name)
        let source = NodeSource(key: sourceKey)
        let sourceName: String = {
            switch source {
            case .all, .subscriptions: return "全部节点"
            case .manual: return "手动添加"
            case .chains: return "链路"
            case .subscription(let name): return name
            }
        }()
        PageItem("nodes.source") {
            Menu {
                Picker("来源", selection: $sourceKey) {
                    Text("全部节点").tag("all")
                    if !subscriptions.isEmpty {
                        Section("订阅") { ForEach(subscriptions, id: \.self) { Text(verbatim: $0).tag("sub:" + $0) } }
                    }
                    Section("本机") {
                        Text("手动添加").tag("manual")
                        Text("链路").tag("chains")
                    }
                }
                .pickerStyle(.inline).labelsHidden()
            } label: { Label(LocalizedStringKey(sourceName), systemImage: "tray.2") }
            .toolbarMenu()
            .actionHelp("来源", detail: "全部节点、某个订阅、手动添加的节点或链路")
        }
        PageItem("nodes.filter") {
            let narrowed = activeRegion != nil || sortKey != NodeSort.original.rawValue
            Menu {
                Picker("地区", selection: Binding(get: { activeRegion ?? "" }, set: { region = $0.isEmpty ? nil : $0 })) {
                    Text("全部地区").tag("")
                    ForEach(regions, id: \.code) { Text(verbatim: "\(NodeRegionFilter.name($0.code))  \($0.count)").tag($0.code) }
                }
                .pickerStyle(.inline)
                Picker("排序", selection: $sortKey) {
                    ForEach(NodeSort.allCases, id: \.rawValue) { Text(L($0.title)).tag($0.rawValue) }
                }
                .pickerStyle(.inline)
            } label: {
                Label("筛选", systemImage: "line.3.horizontal.decrease")
                    .foregroundStyle(narrowed ? AnyShapeStyle(DS.accent) : AnyShapeStyle(.primary))
            }
            .toolbarMenu()
            .actionHelp("筛选", detail: "按地区筛选，按默认顺序、延迟或名称排列")
        }
        PageItem("nodes.test") {
            Button { core.testNodes(all.map(\.reference)) } label: {
                Label(LocalizedStringKey(AppCommand.testLatency.title), systemImage: core.testingNodes.isEmpty ? AppCommand.testLatency.icon : "hourglass")
            }
            .disabled(!core.canTestNodes || all.isEmpty || !core.testingNodes.isEmpty || !core.testingGroups.isEmpty)
            .actionHelp(core.testingNodes.isEmpty ? AppCommand.testLatency.title : "正在测试…", detail: "测试全部节点的延迟，无需启动代理")
        }
        PageItem("nodes.add") {
            Menu { PullDownCommands(Self.addMenu, addCommands, icons: true) } label: { Label("添加", systemImage: "plus") }
            .toolbarMenu(indicator: false)
            .actionHelp("添加", detail: "添加订阅、粘贴节点或新建链路")
            .guideAnchor(.addNodes)
        }
        // Three actions at most; refreshing and the smart profile's regions go into 更多.
        let smart: Bool = { if case .smart = core.profileKinds[core.activeProfileName ?? ""] ?? .custom { true } else { false } }()
        do {
            PageItem("nodes.more") {
                Menu {
                    Button(refreshing ? "正在刷新…" : "刷新列表", systemImage: "arrow.clockwise") { refreshFromSources() }
                        .disabled(refreshing)
                    if smart {
                        Divider()
                        Button(core.confirmingRegions.map { "确认中 \($0.done)/\($0.total)" } ?? "确认出口地区…") { confirmingRegions = true }
                            .disabled(core.state != .running || core.confirmingRegions != nil || all.isEmpty)
                        Toggle("每周自动复查出口地区", isOn: Binding(get: { core.autoRecheckRegions }, set: { core.autoRecheckRegions = $0 }))
                    }
                } label: { Label("更多", systemImage: "ellipsis") }
                .toolbarMenu(indicator: false)
                .actionHelp("更多", detail: smart ? "刷新列表；经每个节点查询出口地址，按实际地区放进智能配置的地区组" : "重新下载订阅并读取全部节点")
                .confirmationDialog("确认出口地区", isPresented: $confirmingRegions) {
                    Button("经每个节点查询") { Task { regionResult = await core.confirmNodeRegions() } }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("Sluice 会经每个订阅节点访问 ipify.org 和 ipwho.is 查询出口地址，每个节点产生少量流量。结果按服务器只保存在本机，智能配置的地区组按它归类，名称和实际地区不同的节点会放到实际地区。")
                }
                .alert(regionResult ?? "", isPresented: Binding(get: { regionResult != nil }, set: { if !$0 { regionResult = nil } })) {
                    Button("好") { regionResult = nil }
                }
            }
        }
        PageSearch(id: "nodes", prompt: "名称、协议或服务器", text: $search,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let allRecords = records.filter { !$0.isSubscription } + core.catalogNodes.map(NodeRecord.init(subscription:))
        let source = NodeSource(key: sourceKey)
        let inSource = allRecords.filter { $0.matches(query) && source.contains($0) }
        let regions = NodeRegionFilter.regions(of: inSource)
        // A region that is no longer among the nodes shown stops narrowing the list.
        let activeRegion = regions.contains { $0.code == region } ? region : nil
        let visible = inSource.filter { activeRegion == nil || NodeRegion.code(for: $0.displayName) == activeRegion }
        VStack(spacing: 0) {
            if #available(macOS 26.1, *) {
                // The title alone; source, filter, actions and search are the window's toolbar
                // items, as Finder's (docs/design-system.md 9.3).
                PaneHeader(title: "节点", inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems(allRecords, regions: regions, activeRegion: activeRegion)))
                // The answer first: how many nodes, how many work (docs/design-system.md 4.3).
                NodeCountsLine(counts: NodeVerdicts(visible.map { latency(for: $0) }), shown: visible.count, total: allRecords.count)
                    .padding(.horizontal, DS.gutter).padding(.top, 4).padding(.bottom, 12)
            } else {
            PaneHeader(title: "节点", subtitle: "\(allRecords.count) 个节点") { EmptyView() } trailing: { EmptyView() }
            // One toolbar row: what to show on the left, what to do on the right.
            AdaptiveToolbar(spacing: 12) {
                SearchField(prompt: "名称、协议或服务器", text: $search, width: nil)
                    .frame(minWidth: 90, idealWidth: 200, maxWidth: 240)
                if visible.count != allRecords.count {
                    // Only while a search or a source narrows the list; the header has the total.
                    Text(String(format: L("显示 %lld 个"), visible.count)).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3).lineLimit(1).fixedSize()
                }
                Spacer(minLength: 8)
                actions(allRecords)
            }
            .padding(.horizontal, DS.gutter).padding(.top, 4).padding(.bottom, 12)
            }
            if core.scopeMissing > 0, let profile = core.activeProfileName {
                GuideStrip(icon: "exclamationmark.circle", text: String(format: L("「%@」的节点范围里有 %lld 个节点已经不在订阅里了"), profile, core.scopeMissing),
                           action: ("调整范围", { scopeProfile = profile }))
                    .padding(.horizontal, DS.gutter).padding(.bottom, 12)
            }
            if core.loadingCatalog { ProgressView("正在读取订阅节点…").font(DS.body).padding(.bottom, 8) }
            if let loadError = loadError ?? core.catalogError {
                ErrorText(raw: loadError).alertCard(tone: DS.fail).padding(.horizontal, DS.gutter).padding(.bottom, 12)
            }
            HStack(alignment: .top, spacing: DS.gap) {
            // The sources are the toolbar's 来源 menu under Finder's toolbar: no second sidebar.
            if !finderStyle {
                NodeSourceList(selection: $sourceKey, records: allRecords)
                    .frame(width: 236)
                    .padding(.leading, DS.gutter).padding(.bottom, DS.gutter)
            }
            VStack(spacing: 12) {
            // Narrow by region and choose the order: the everyday way to find a node that works.
            if !inSource.isEmpty && !finderStyle {
                HStack(spacing: 12) {
                    NodeRegionFilter(regions: regions, total: inSource.count, selection: Binding(get: { activeRegion }, set: { region = $0 }))
                    Menu {
                        Picker("排序", selection: $sortKey) {
                            ForEach(NodeSort.allCases, id: \.rawValue) { Text(L($0.title)).tag($0.rawValue) }
                        }.pickerStyle(.inline).labelsHidden()
                    } label: {
                        Label(L(NodeSort(rawValue: sortKey)?.title ?? NodeSort.original.title), systemImage: "arrow.up.arrow.down")
                    }
                    .glassMenu().fixedSize()
                    .appHelp("节点的排列顺序")
                }
                .padding(.trailing, DS.gutter)
            }
            ScrollView(.vertical) {
                // One card per source: the subscriptions first (where most nodes are), then
                // nodes added by hand and chains. Each card names its source in its own header
                // and lists its nodes as one-line rows in aligned columns.
                LazyVStack(alignment: .leading, spacing: DS.gap) {
                    if case .subscription(let name) = source {
                        SubscriptionsView(only: name)
                    }
                    ForEach(nodeSections(visible, grouped: source == .all), id: \.title) { section in
                        VStack(spacing: 0) {
                            if !section.title.isEmpty {
                                NodeSectionHeader(title: section.title, nodes: section.nodes, latency: latency(for:),
                                                  icon: section.icon, status: section.local ? nil : core.subscriptions.first { $0.group == section.title })
                                Rectangle().fill(DS.hairline).frame(height: 1)
                            }
                            // As many columns as the width allows (two on a wide window), so a
                            // long subscription is short to scroll and the card has no empty band.
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 420), spacing: 12)], spacing: 0) {
                                ForEach(sorted(section.nodes)) { node in nodeRow(node) }
                            }
                            .padding(.vertical, 8).padding(.horizontal, 4)
                        }
                        // A section on the page under Finder's toolbar: its header and a hairline.
                        .modifier(NodeSectionSurface(card: !finderStyle))
                    }
                }
                // Nodes added, removed or filtered fade in and out instead of jumping.
                .animation(DS.spring, value: visible.count)
                .animation(DS.highlight, value: loaded)
                .padding(.leading, finderStyle ? DS.gutter : 0)
                .padding(.trailing, DS.gutter).padding(.bottom, DS.gutter)

            }
            .overlay {
                if !loaded && loadError == nil {
                    LoadingRows(label: "正在加载节点…", rows: 8, rowHeight: 36, columns: [0.06, 0.54, 0.22, 0.18], zebra: false)
                        .frame(maxHeight: .infinity, alignment: .top).transition(.opacity)
                } else if loaded && allRecords.isEmpty && !core.loadingCatalog {
                    EmptyState(icon: "globe.asia.australia", title: "尚未添加代理节点", detail: "添加订阅批量导入节点，或粘贴单个分享链接",
                               action: ("添加订阅", { showAddSub = true }), secondary: ("添加节点", { showAddNode = true }))
                } else if visible.isEmpty && !core.loadingCatalog {
                    if search.isEmpty && region == nil {
                        // Nothing is filtered: the chosen source simply has no nodes.
                        EmptyState(icon: "tray", title: "此来源暂无节点", detail: "选择左侧的其他来源，或查看全部节点",
                                   action: sourceKey == "all" ? nil : ("查看全部节点", { sourceKey = "all" }))
                    } else {
                        EmptyState(icon: "magnifyingglass", title: "没有匹配的节点", detail: "尝试其他名称、协议或服务器地址",
                                   action: ("清除筛选", { search = ""; sourceKey = "all"; region = nil }))
                    }
                }
            }
            }
            }
        }

        // 文件 → 新建 adds a node here; the main menu's add commands open this page's sheets.
        .focusedSceneValue(\.pageCommands, addCommands)
        .sheet(isPresented: $showAddNode, onDismiss: refresh) { AddNodeSheet() }
        .sheet(isPresented: $showAddSub, onDismiss: refresh) { AddSubscriptionSheet() }
        .sheet(item: $chainEdit, onDismiss: refresh) { request in
            ProxyChainEditor(group: request.group, path: request.path, snapshot: request.text, originalName: request.originalName, inLibrary: request.inLibrary)
        }
        .sheet(item: $selected) { NodeDetailSheet(node: $0, latency: latency(for: $0), changed: refresh) }
        .onChange(of: core.requestedNodeScope, initial: true) { _, requested in
            guard requested else { return }
            core.requestedNodeScope = false
            scopeProfile = core.activeProfileName
        }
        .sheet(isPresented: Binding(get: { scopeProfile != nil }, set: { if !$0 { scopeProfile = nil } }), onDismiss: refresh) {
            if let scopeProfile { NodeScopeSheet(profile: scopeProfile) }
        }
        .onAppear {
            refresh()
            switch intent {
            case .node: showAddNode = true
            case .subscription: showAddSub = true
            case .chain: chainEdit = .library(core: core)
            case nil: break
            }
            intent = nil
        }
        .onChange(of: intent) { _, wanted in
            switch wanted {
            case .node: showAddNode = true
            case .subscription: showAddSub = true
            case .chain: chainEdit = .library(core: core)
            case nil: return
            }
            intent = nil
        }
        .onChange(of: core.configPath) { refresh() }
        .onChange(of: core.summary.proxyCount) { refresh() }
        .onChange(of: core.summary.subscriptionCount) { refresh() }
        .onChange(of: core.updatingProxyChain) { _, busy in if !busy { refresh() } }
        .onChange(of: core.reloading) { _, busy in if !busy { refresh() } }
    }

    static let addMenu: [CommandEntry] = [.command(.addSubscription), .command(.addNode), .command(.newChain)]

    /// The toolbar's 添加 menu and the main menu's: subscriptions, nodes and chains.
    private var addCommands: CommandSet {
        var set = CommandSet()
        set.set(.addSubscription) { showAddSub = true }
        set.set(.addNode) { showAddNode = true }
        set.set(.newChain, enabled: core.canChangeProfile && !core.updatingProxyChain) { chainEdit = .library(core: core) }
        set.set(.newItem, title: L("添加节点…")) { showAddNode = true }
        return set
    }

    private struct NodeSection { let title: String; let local: Bool; var icon = "link"; let nodes: [NodeRecord] }

    private func nodeSections(_ nodes: [NodeRecord], grouped: Bool) -> [NodeSection] {
        guard grouped else { return nodes.isEmpty ? [] : [NodeSection(title: "", local: false, nodes: nodes)] }
        let local = nodes.filter { $0.canDelete && !$0.isChain && $0.inLibrary }
        let chains = nodes.filter { $0.isChain && $0.inLibrary }
        // Nodes and chains a profile carries itself.
        let own = nodes.filter { $0.canDelete && !$0.inLibrary }
        var order: [String] = []
        var bySource: [String: [NodeRecord]] = [:]
        for node in nodes where !node.canDelete {
            if bySource[node.transport] == nil { order.append(node.transport) }
            bySource[node.transport, default: []].append(node)
        }
        return order.map { NodeSection(title: $0, local: false, nodes: bySource[$0] ?? []) }
            + (local.isEmpty ? [] : [NodeSection(title: L("手动添加"), local: true, icon: "hand.point.up.left", nodes: local)])
            + (chains.isEmpty ? [] : [NodeSection(title: L("链路"), local: true, icon: "point.3.connected.trianglepath.dotted", nodes: chains)])
            + (own.isEmpty ? [] : [NodeSection(title: L("仅这份配置"), local: true, icon: "doc.text", nodes: own)])
    }

    private func nodeRow(_ node: NodeRecord) -> some View {
        Button { open(node) } label: {
            NodeBrowserRow(node: node, latency: latency(for: node), testing: core.isTesting(node: node.reference))
        }
        .buttonStyle(.plain)
        .overlay {
            RowContextMenu { [node, core, selected = $selected] in
                // Made when the menu opens, so it reads the node's state then.
                var set = CommandSet()
                if node.isChain { set.set(.edit) { open(node) } } else { set.set(.showDetails) { selected.wrappedValue = node } }
                set.set(.testLatency, enabled: !node.isSubscription && core.canTestNodes && !core.isTesting(node: node.reference)) {
                    core.test(node: node.reference)
                }
                set.set(.copyName) { copyText(node.name) }
                if let endpoint = node.copyableEndpoint { set.set(.copyServer) { copyText(endpoint) } }
                let menu = RowContextMenu.Menu()
                menu.addCommands([.command(.edit), .command(.showDetails), .command(.testLatency), .separator, .command(.copyName), .command(.copyServer)], set)
                return menu
            }
        }
    }

    private func open(_ node: NodeRecord) {
        if node.isChain {
            let source = node.inLibrary ? core.nodeLibrary.read() : core.readConfig()
            if let chain = StructuredConfig(source).chainNodes.first(where: { $0.value.name == node.name })?.value {
                chainEdit = node.inLibrary ? .library(core: core, group: chain) : .make(core: core, group: chain)
            }
        } else { selected = node }
    }

    /// A source's nodes in the chosen order. By latency: tested ones fastest first, then the
    /// untested, then the failed, so the usable ones come to the top.
    private func sorted(_ nodes: [NodeRecord]) -> [NodeRecord] {
        switch NodeSort(rawValue: sortKey) ?? .original {
        case .original: return nodes
        case .name: return nodes.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .latency:
            func rank(_ node: NodeRecord) -> (Int, Int) {
                guard let ms = latency(for: node) else { return (1, 0) }
                return ms < 0 ? (2, 0) : (0, ms)
            }
            return nodes.enumerated().sorted { a, b in
                let (x, y) = (rank(a.element), rank(b.element))
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        }
    }

    private func latency(for node: NodeRecord) -> Int? {
        core.nodeLatencies[node.reference] ?? core.groups.lazy.flatMap(\.options).first { $0.name == node.reference && $0.latencyMs != nil }?.latencyMs
    }

    private var refreshing: Bool { core.updatingSubscriptions || core.loadingCatalog }

    /// The toolbar's 刷新列表: downloads the subscriptions again, then re-reads everything.
    private func refreshFromSources() {
        refresh()
        Task {
            let hasSubscriptions = !NodeLibrary.contents(of: core.nodeLibrary.read()).subscriptions.isEmpty
            if hasSubscriptions {
                if let error = await core.updateSubscriptions() { core.fail(L("刷新节点"), message: error) }
            } else {
                await core.loadNodeCatalog(force: true)
            }
            refresh()
        }
    }

    private func refresh() {
        let text: String
        do { text = try String(contentsOfFile: core.configPath, encoding: .utf8) }
        catch {
            loadError = "无法读取节点列表：\(error.localizedDescription)"
            return
        }
        loaded = true
        loadError = nil
        records = ["Subscription", "Proxy"].flatMap { section in
            ConfigText.lines(of: section, in: text).compactMap { line in
                let name = line.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? line
                let node = NodeRecord(line: line, id: "\(section):\(name)", section: section)
                return section == "Proxy" || node.isSubscription ? node : nil
            }
        }
        core.refreshSummary()
        records += StructuredConfig(text).chainNodes.map { NodeRecord(chain: $0.value) }
        // The node library's manual nodes and chains, shared by every profile.
        let library = NodeLibrary.contents(of: core.nodeLibrary.read())
        records += library.nodes.map { node in
            var record = NodeRecord(line: node.line, id: "Library:" + node.name, section: "Proxy")
            record.inLibrary = true
            return record
        }
        records += library.chains.map { chain in
            var record = NodeRecord(chain: chain)
            record.inLibrary = true
            return record
        }
        Task { await core.loadNodeCatalog() }
    }
}

/// A source's own header inside its card: what it is, how many nodes it has and, for a
/// subscription, how much of the plan is used and when it ends.
struct NodeSectionHeader: View {
    @Environment(Core.self) var core
    let title: String
    let nodes: [NodeRecord]
    let latency: (NodeRecord) -> Int?
    let icon: String
    let status: SubscriptionStatus?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                identity.fixedSize()
                health.fixedSize()
                Spacer(minLength: 12)
                quota.fixedSize()
                testAction
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) { identity; Spacer(minLength: 8); testAction }
                health.fixedSize(horizontal: true, vertical: false)
                HStack(spacing: 12) { quota; Spacer(minLength: 0) }
            }
            .padding(.vertical, 8)
        }
        .padding(.leading, 16).padding(.trailing, 12).frame(minHeight: 38)
    }

    private var identity: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.accent).frame(width: 20)
            Text(subscriptionNodeLabel(title)).font(DS.bodyStrong).foregroundStyle(DS.ink)
                .lineLimit(1).truncationMode(.middle).appHelp(subscriptionNodeLabel(title))
            Text("\(nodes.count)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3).fixedSize()
        }
    }

    @ViewBuilder private var health: some View {
        let measured = nodes.compactMap(latency)
        let failed = measured.filter { $0 < 0 }.count
        if !measured.isEmpty {
            HStack(spacing: 12) {
                Label { Text(String(format: L("%lld 可用"), measured.count - failed)) } icon: { Circle().fill(DS.ok).frame(width: 6, height: 6) }
                if failed > 0 {
                    Label { Text(String(format: L("%lld 失败"), failed)) } icon: { Circle().fill(DS.fail).frame(width: 6, height: 6) }
                }
            }
            .labelStyle(NodeDotLabelStyle())
            .font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
        }
    }

    @ViewBuilder private var quota: some View {
        if let status, let fraction = status.usedFraction {
            Text(plan(status, fraction)).font(DS.footnote.monospacedDigit())
                .foregroundStyle(fraction >= 0.9 ? DS.warn : DS.ink2)
            Capsule().fill(DS.quotaTrack).frame(width: 72, height: 4)
                .overlay(alignment: .leading) {
                    Capsule().fill(fraction >= 0.9 ? DS.warn : DS.accent).frame(width: max(4, 72 * fraction), height: 4)
                }
        } else if let date = status?.expiryDate {
            Text(date.formatted(.dateTime.year().month().day()) + L(" 到期")).font(DS.footnote).foregroundStyle(DS.ink2)
        }
    }

    private var testAction: some View {
        let testing = nodes.contains { core.isTesting(node: $0.reference) }
        return Button { core.testNodes(nodes.filter { !$0.isSubscription }.map(\.reference)) } label: {
            if testing { ProgressView().controlSize(.mini) }
            else { Image(systemName: "speedometer") }
        }
        .buttonStyle(MoreIconStyle())
        .disabled(!core.canTestNodes || !core.testingNodes.isEmpty || !core.testingGroups.isEmpty)
        .actionHelp(testing ? "正在测试…" : "测试这组节点", detail: "只测试这个来源里的节点")
    }

    private func plan(_ status: SubscriptionStatus, _ fraction: Double) -> String {
        var parts = [String(format: L("已用 %lld%%"), Int((fraction * 100).rounded()))]
        if let date = status.expiryDate { parts.append(date.formatted(.dateTime.month(.defaultDigits).day()) + L(" 到期")) }
        return parts.joined(separator: " · ")
    }
}

/// One node as one line: region, name, protocol and latency in fixed columns, so the rows of a
/// source line up. The server and everything else are in the node's details.
struct NodeBrowserRow: View {
    let node: NodeRecord
    let latency: Int?
    var testing = false
    @State private var hovering = false

    var body: some View {
        line
        .padding(.horizontal, 12)
        .frame(height: 32)
        .rowHighlight(selected: false, hovering: hovering, in: RoundedRectangle(cornerRadius: DS.smallRadius - 2, style: .continuous))
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .appHelp("查看 \(node.name) 的详情")
    }

    /// Region, name, protocol and latency; the server and the rest are in the details.
    private var line: some View {
        HStack(spacing: 12) {
            NodeRegionMark(node: node)
            Text(node.displayName).font(DS.body).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(node.kind.uppercased()).font(DS.codeSmall).tracking(0.2).foregroundStyle(DS.ink3).lineLimit(1)
                .fixedSize()
            Group {
                if node.isSubscription { Color.clear } else { LatencyBadge(latency: latency, testing: testing) }
            }
            .frame(width: 64, alignment: .trailing)
        }
    }
}

private struct NodeDotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title }
    }
}

/// The order of the nodes in each source.
/// How the nodes shown are doing, by the one judgement every page uses
/// (`LatencyClassification`): normal, slow (over 300 ms), failed, not tested yet.
struct NodeVerdicts: Equatable {
    var normal = 0, slow = 0, failed = 0, untested = 0
    init(_ latencies: [Int?]) {
        for latency in latencies {
            switch LatencyClassification(milliseconds: latency) {
            case .untested: untested += 1
            case .good: normal += 1
            case .ok, .slow: slow += 1
            case .timeout: failed += 1
            }
        }
    }
}

/// The nodes page's first line: the count, then the verdicts once tested, the exceptions in
/// their colour (docs/design-system.md 4.2, 4.3).
struct NodeCountsLine: View {
    let counts: NodeVerdicts
    let shown: Int
    let total: Int
    var body: some View {
        HStack(spacing: 12) {
            Text(shown == total ? L("\(total) 个节点") : L("显示 \(shown) / \(total) 个节点"))
                .font(DS.bodyStrong).foregroundStyle(DS.ink).monospacedDigit()
            if counts.normal + counts.slow + counts.failed > 0 {
                verdict(L("正常"), counts.normal, DS.ok)
                if counts.slow > 0 { verdict(L("偏慢"), counts.slow, DS.warn) }
                if counts.failed > 0 { verdict(L("超时"), counts.failed, DS.fail) }
                if counts.untested > 0 { Text(L("未测试 \(counts.untested)")).foregroundStyle(DS.ink2) }
            } else if total > 0 {
                Text(L("尚未测试延迟")).foregroundStyle(DS.ink2)
            }
            Spacer(minLength: 0)
        }
        .font(DS.body).monospacedDigit()
    }
    private func verdict(_ word: String, _ count: Int, _ tone: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(tone).frame(width: 6, height: 6)
            Text("\(word) \(count)").foregroundStyle(DS.ink)
        }
    }
}

/// A source's nodes: a card before macOS 26.1, a section on the page after (its header and a
/// hairline, no surface of its own).
struct NodeSectionSurface: ViewModifier {
    let card: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if card { content.glass() } else { content.padding(.bottom, 8) }
    }
}

enum NodeSort: String, CaseIterable {
    case original, latency, name
    var title: String {
        switch self {
        case .original: "默认顺序"
        case .latency: "按延迟"
        case .name: "按名称"
        }
    }
}

/// The regions among the nodes shown, as a row of chips with their counts: the region a node's
/// name points to, most nodes first. Picking one narrows the list; "全部" shows them all.
struct NodeRegionFilter: View {
    struct Region: Equatable { let code: String; let count: Int }
    let regions: [Region]
    let total: Int
    @Binding var selection: String?

    static func regions(of nodes: [NodeRecord]) -> [Region] {
        var counts: [String: Int] = [:]
        for node in nodes { if let code = NodeRegion.code(for: node.displayName) { counts[code, default: 0] += 1 } }
        return counts.map { Region(code: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.code < $1.code }
    }

    /// In the app's own language (not the system's), so the chips read like the rest of the page.
    static func name(_ code: String) -> String {
        let locale = Locale(identifier: Localization.isEnglish ? "en" : "zh-Hans")
        return locale.localizedString(forRegionCode: code).map { $0.replacingOccurrences(of: "中国", with: "") }.flatMap { $0.isEmpty ? nil : $0 } ?? code
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip(nil, title: L("全部"), count: total)
                ForEach(regions, id: \.code) { region in chip(region.code, title: Self.name(region.code), count: region.count) }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chip(_ code: String?, title: String, count: Int) -> some View {
        let on = selection == code
        return Button { withAnimation(DS.spring) { selection = code } } label: {
            HStack(spacing: 4) {
                Text(title).font(DS.body)
                Text("\(count)").font(DS.footnote.monospacedDigit()).foregroundStyle(on ? DS.accent : DS.ink3)
            }
            .foregroundStyle(on ? DS.accent : DS.ink2)
            // The system control height and title size, level with the menus in its row.
            .padding(.horizontal, 12).frame(height: DS.controlHeight)
            .background(on ? DS.accent.opacity(0.12) : DS.ink3.opacity(0.07), in: Capsule())
            .overlay(Capsule().strokeBorder(on ? DS.accent.opacity(0.3) : .clear, lineWidth: 0.75))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

/// Where a node is, as its region code in a small chip (the same for every region, rather than
/// flags for some and letters for others); a chain shows its link, a node without a region a globe.
struct NodeRegionMark: View {
    let node: NodeRecord
    var body: some View {
        Group {
            if node.isChain || node.isSubscription {
                Image(systemName: "link").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.accent)
            } else if let code = NodeRegion.code(for: node.displayName) {
                Text(code).font(DS.regionCode).foregroundStyle(DS.ink2)
                    .frame(width: 26, height: 18)
                    .background(DS.ink3.opacity(0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: "globe").font(DS.footnote).foregroundStyle(DS.ink3)
            }
        }
        .frame(width: 30)
    }
}

struct NodeDetailSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let node: NodeRecord
    let latency: Int?
    var changed: () -> Void = {}
    @State private var working = false
    @State private var error: String?
    @State private var impact: LibraryRemoval?
    @State private var renaming = false
    @State private var editingExternal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: node.isSubscription ? "link" : node.external != nil ? "terminal" : "server.rack", title: node.displayName,
                        detail: node.isSubscription ? "订阅信息" : "节点连接信息")
            VStack(spacing: 12) {
                row("类型", node.kind)
                if let program = node.external {
                    row("程序", program.exec)
                    if !program.args.isEmpty { row("参数", program.args) }
                    row("SOCKS5 端口", "127.0.0.1:\(program.port)")
                } else {
                    row("服务器", node.endpoint)
                }
                if node.isSubscription {
                    row("名称过滤", node.filter)
                    row("更新间隔", node.interval)
                } else {
                    row(node.canDelete ? "传输方式" : "来源", node.transport)
                    HStack {
                        Text("最近延迟").font(DS.body).foregroundStyle(DS.ink2)
                        Spacer(minLength: 16)
                        LatencyBadge(latency: core.nodeLatencies[node.reference] ?? latency, testing: core.isTesting(node: node.reference))
                    }
                    HStack {
                        Text("近 24 小时可用率").font(DS.body).foregroundStyle(DS.ink2)
                        Spacer(minLength: 16)
                        NodeQualityBadge(node: node.reference)
                    }
                }
                if let result = core.nodeTests[node.reference] {
                    row("连接耗时", result.connectMs.map { "\($0) ms" } ?? "—")
                    row("响应延迟", result.latencyMs.map { "\($0) ms" } ?? "—")
                    if let outbound = result.outbound {
                        HStack(alignment: .firstTextBaseline) {
                            Text("实际出站").font(DS.body).foregroundStyle(DS.ink2)
                            Spacer(minLength: 16)
                            OutboundTag(name: outbound)
                        }
                    }
                    if let status = result.status { row("HTTP 状态", String(status)) }
                    if let url = result.testURL { row("测试地址", url) }
                    if let error = result.error {
                        ErrorText(raw: error)
                    }
                }
            }
            .padding(DS.cardPadding).glass()
            if node.external != nil {
                Text(core.networkExtensionUsed ? L("当前用系统扩展接管网络，系统扩展不能启动程序；外部程序节点需要辅助程序方式")
                     : L("用到这个节点时 Sluice 启动程序，删除节点或 Sluice 退出时结束它；程序的输出在日志里"))
                    .font(DS.body).foregroundStyle(core.networkExtensionUsed ? DS.warn : DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Text(node.inLibrary ? L("节点库中的节点由所有配置共用，改名和删除会同步到每份配置") : node.canDelete ? L("这份配置自带的节点，升级迁移时会移进节点库") : String(format: L("此节点由订阅「%@」管理，随订阅自动更新"), node.transport))
                .font(DS.body).foregroundStyle(DS.ink2)
            if let error { ErrorText(raw: error) }
            HStack {
                if let item = node.libraryItem {
                    Button(role: .destructive) { impact = LibraryRemoval(item: item, core: core) } label: { Label("删除", systemImage: "trash") }
                        .glassButton().disabled(working)
                    if node.external != nil {
                        Button("编辑…") { editingExternal = true }.glassButton().disabled(working || !core.canChangeProfile)
                    } else {
                        Button("修改名称…") { renaming = true }.glassButton().disabled(working || !core.canChangeProfile)
                    }
                } else if node.canDelete {
                    Button(role: .destructive) { deleteOwn() } label: { Label("删除", systemImage: "trash") }
                        .glassButton().disabled(working)
                }
                if node.isSubscription {
                    Button {
                        if core.state == .running { core.reload() }
                        Task { await core.loadNodeCatalog(); changed() }
                    } label: { Label("刷新节点", systemImage: "arrow.triangle.2.circlepath") }
                        .glassButton().disabled(core.loadingCatalog || core.reloading)
                        .appHelp("重新下载订阅并重载配置")
                } else {
                    if let endpoint = node.copyableEndpoint {
                        Button("拷贝服务器") { copyText(endpoint) }.glassButton()
                    }
                    Button(L(core.isTesting(node: node.reference) ? "正在测试…" : AppCommand.testLatency.title)) { core.test(node: node.reference) }
                        .glassButton().disabled(!core.canTestNodes || core.isTesting(node: node.reference))
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).glassButton(prominent: true)
            }
        }
        .fittedSheet(width: 480)
        .libraryRemoval($impact) { changed(); dismiss() }
        .sheet(isPresented: $renaming) {
            if let item = node.libraryItem { LibraryRenameItemSheet(item: item) { changed(); dismiss() } }
        }
        .sheet(isPresented: $editingExternal) {
            if let program = node.external { ExternalNodeSheet(node: program) { changed(); dismiss() } }
        }
    }

    /// A node or subscription the profile carries itself: removed at once, with undo.
    private func deleteOwn() {
        working = true
        Task {
            error = await core.removeEntry(node.name, isSubscription: node.isSubscription)
            working = false
            if error == nil { changed(); dismiss() }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(DS.ink2)
            Spacer(minLength: 16)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
        }.font(DS.body)
    }
}

func copyText(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

/// "24 小时", "30 分钟", "45 秒".
func humanInterval(_ seconds: Int) -> String {
    if seconds >= 3600, seconds % 3600 == 0 { return "\(seconds / 3600) 小时" }
    if seconds >= 60, seconds % 60 == 0 { return "\(seconds / 60) 分钟" }
    return "\(seconds) 秒"
}

/// The nodes page: every node, or the subscriptions they come from.
struct NodesPage: View {
    @Binding var intent: NodesIntent?
    @AppStorage(NodesPage.sourcesKey) private var sources = false
    static let sourcesKey = "nodesPage.sources"

    var body: some View { NodesView(intent: $intent) }

    /// The sidebar page for a requested one: subscriptions are a source on the nodes page,
    /// shown with the first subscription selected.
    static func open(_ pane: Pane) -> Pane {
        if pane == .subscriptions {
            if !(UserDefaults.standard.string(forKey: "nodes.source") ?? "").hasPrefix("sub:") {
                UserDefaults.standard.set("subs", forKey: "nodes.source")
            }
            return .nodes
        }
        return pane
    }
}

/// "节点 | 订阅" at the start of the nodes page's header row.
struct NodesPageSwitch: View {
    @AppStorage(NodesPage.sourcesKey) private var sources = false
    var body: some View {
        GlassSegmented(options: [(false, "节点", "globe.asia.australia"), (true, "订阅", "link")], selection: $sources).frame(width: 170)
    }
}


/// Where the nodes on the page come from.
enum NodeSource: Equatable {
    case all, manual, chains, subscriptions
    case subscription(String)

    init(key: String) {
        switch key {
        case "manual": self = .manual
        case "chains": self = .chains
        case "subs": self = .subscriptions
        default: self = key.hasPrefix("sub:") ? .subscription(String(key.dropFirst(4))) : .all
        }
    }
    var key: String {
        switch self {
        case .all: "all"
        case .manual: "manual"
        case .chains: "chains"
        case .subscriptions: "subs"
        case .subscription(let name): "sub:" + name
        }
    }
    func contains(_ node: NodeRecord) -> Bool {
        switch self {
        case .all: true
        case .manual: node.canDelete && !node.isChain
        case .chains: node.isChain
        case .subscriptions: !node.canDelete
        case .subscription(let name): !node.canDelete && node.transport == name
        }
    }
}

/// The sources beside the node list, as a sidebar inside the page: every node, each
/// subscription with how much of its plan is used, manual nodes and chains.
struct NodeSourceList: View {
    @Environment(Core.self) var core
    @Binding var selection: String
    let records: [NodeRecord]

    var body: some View {
        let library = NodeLibrary.contents(of: core.nodeLibrary.read())
        let subscriptions = library.subscriptions.map(\.name)
        // As tall as its rows: a short list is a short card, a long one scrolls inside it.
        // A panel the full height of the page, as a sidebar is, scrolling inside when long.
        ScrollView { list(subscriptions) }.scrollIndicators(.never)
            .frame(maxHeight: .infinity, alignment: .top)
            .glass()
        .onAppear { settle(subscriptions) }
        .onChange(of: subscriptions) { _, names in settle(names) }
    }

    /// "Subscriptions" opens on the first one; a remembered subscription that has since been
    /// removed or renamed falls back to every node, so the list is never empty with nothing chosen.
    private func settle(_ subscriptions: [String]) {
        if selection == "subs" { selection = subscriptions.first.map { "sub:" + $0 } ?? "all" }
        else if case .subscription(let name) = NodeSource(key: selection), !subscriptions.contains(name) { selection = "all" }
    }

    private func list(_ subscriptions: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            row(.all, icon: "square.grid.2x2", title: L("全部节点"), count: records.count)
            header("订阅")
            if subscriptions.isEmpty {
                Text("暂无订阅").font(DS.footnote).foregroundStyle(DS.ink3).padding(.horizontal, 12).padding(.vertical, 8)
            }
            ForEach(subscriptions, id: \.self) { name in
                let status = core.subscriptions.first { $0.group == name }
                row(.subscription(name), icon: "link", title: name, count: records.filter { !$0.canDelete && $0.transport == name }.count,
                    detail: detail(status), alert: alert(status))
            }
            header("本机")
            row(.manual, icon: "hand.point.up.left", title: L("手动添加"), count: records.filter { $0.canDelete && !$0.isChain }.count)
            row(.chains, icon: "point.3.connected.trianglepath.dotted", title: L("链路"), count: records.filter(\.isChain).count)
        }
        .padding(8)
    }

    private func header(_ text: String) -> some View {
        Text(L(text)).font(DS.captionStrong).foregroundStyle(DS.ink3).padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 2)
    }

    /// Plan used and expiry, as short as a sidebar allows.
    private func detail(_ status: SubscriptionStatus?) -> String? {
        guard let status else { return nil }
        var parts: [String] = []
        if let fraction = status.usedFraction { parts.append(String(format: L("已用 %lld%%"), Int((fraction * 100).rounded()))) }
        if let date = status.expiryDate { parts.append(date.formatted(.dateTime.month(.defaultDigits).day()) + L(" 到期")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func alert(_ status: SubscriptionStatus?) -> Color? {
        guard let status else { return nil }
        if status.lastError != nil { return DS.fail }
        if let date = status.expiryDate, date < Date() { return DS.fail }
        if let fraction = status.usedFraction, fraction >= 0.9 { return DS.warn }
        return nil
    }

    private func row(_ source: NodeSource, icon: String, title: String, count: Int, detail: String? = nil, alert: Color? = nil) -> some View {
        let on = NodeSource(key: selection) == source
        return Button { withAnimation(DS.spring) { selection = source.key } } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(DS.footnote).fontWeight(.medium)
                    .foregroundStyle(on ? DS.accent : DS.ink2).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(subscriptionNodeLabel(title)).font(on ? DS.bodyStrong : DS.body).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                    if let detail { Text(detail).font(DS.footnote).foregroundStyle(alert ?? DS.ink3).lineLimit(1) }
                }
                Spacer(minLength: 4)
                if let alert, detail == nil { Circle().fill(alert).frame(width: 6, height: 6) }
                Text("\(count)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
            }
            .padding(.horizontal, 12).frame(minHeight: 30).padding(.vertical, 4)
            .background { if on { RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).fill(DS.selectionFill(onCard: true)) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}
