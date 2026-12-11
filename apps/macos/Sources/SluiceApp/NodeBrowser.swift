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

    /// The record behind a source's own row (`NodeRow.heading`): its name only.
    init(heading id: String, title: String) {
        self.id = id; reference = id; name = title; kind = ""; endpoint = ""; transport = ""
        filter = ""; interval = ""; isSubscription = false; section = "Heading"
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [name, displayName, subscriptionNodeLabel(reference), kind, endpoint, transport].contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

/// One node in the table: the record and what the page reads about it now.
struct NodeRow: Identifiable {
    let record: NodeRecord
    let latency: Int?
    let testing: Bool
    /// The source this row stands for (a subscription, the nodes added by hand, the chains); nil
    /// for a node. A source is a parent row whose children are its nodes (`DisclosureTableRow`).
    var heading: NodeTableSection? = nil
    var id: String { heading?.id ?? record.id }
    var name: String { record.displayName }
    var kind: String { record.kind.uppercased() }
    /// The region the name points to, in the app's language; "" when it points to none.
    let region: String
    var server: String { record.endpoint }

    /// The latency order: measured fastest first, then not measured, then failed.
    var latencyKey: Int {
        guard let latency else { return 1_000_000 }
        return latency < 0 ? 2_000_000 : latency
    }
}

extension NodeRow {
    /// A source's own row, the parent of its nodes.
    init(heading section: NodeTableSection) {
        self.init(record: NodeRecord(heading: section.id, title: section.title), latency: nil, testing: false, region: "")
        heading = section
    }
}

/// A source's nodes in the table: a subscription (with its plan and health), the nodes added
/// by hand, the chains, or a profile's own; `title` is empty for one source shown alone.
struct NodeTableSection: Identifiable {
    let id: String
    let title: String
    /// The subscription it is, when it is one.
    var subscription: String?
    var status: SubscriptionStatus?
    let rows: [NodeRow]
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
    /// The source shown: every node, one subscription, manual nodes or chains.
    @AppStorage("nodes.source") private var sourceKey = "all"
    /// The region the list is narrowed to (an ISO code); nil shows every region.
    @State private var region: String?
    /// The order (`NodeSort`): the 筛选 menu and the table's headers set the same one.
    @AppStorage("nodes.sort") private var sortKey = NodeSort.original.rawValue
    /// The selected rows (record ids), the system table's.
    @State private var selection: Set<String> = []
    /// Visual review only: rows shown as selected once the nodes load.
    var previewSelection: Set<String> = []
    /// The node whose details are open.
    @State private var details: NodeRecord?
    @State private var chainEdit: ChainEditorRequest?
    @State private var scopeProfile: String?
    @State private var removal: LibraryRemoval?
    @State private var subscriptionEdit: SubscriptionSource?
    @State private var libraryRename: NodeLibrary.Item?
    @State private var removeError: String?
    /// The sources folded in the table, one per line.
    @AppStorage("nodes.collapsed") private var collapsed = ""
    /// Whether people left the window's inspector open on this page.
    @AppStorage("nodes.inspector") private var showInspector = true
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// The search field shortens on a narrow page (measured in the running window).
    static let searchFits = ToolbarFit(iconsOnly: 570, withText: 670)
    /// What the window's inspector shows for this page (`NodesInspectorPane` reads it).
    @State private var inspection = NodesInspection()
    @Environment(\.pageActive) private var pageActive
    /// The columns people chose from the header menu, their order and widths (9.2).
    @AppStorage("nodes.columns") private var savedColumns = Data()
    @AppStorage("nodes.columns.width") private var savedColumnsWidth = 0.0
    @State private var fitted: Set<String> = []
    @State private var tableWidth: CGFloat = 0
    @State private var settling = false
    /// Bumped to build the table again from the ideal widths (`dropStaleWidths`).
    @State private var tableGeneration = 0
    /// The name column's ideal width: the longest name shown, so the other columns give way
    /// before a name is cut (6.7 1).
    @State private var nameWidth: CGFloat = 200

    private var finderStyle: Bool { true }

    private var smart: Bool { if case .smart = core.profileKinds[core.activeProfileName ?? ""] ?? .custom { true } else { false } }

    // MARK: toolbar

    private var subscriptionNames: [String] { NodeLibrary.contents(of: core.nodeLibrary.read()).subscriptions.map(\.name) }

    private var sourceName: String {
        switch NodeSource(key: sourceKey) {
        case .all, .subscriptions: return "全部节点"
        case .manual: return "手动添加"
        case .chains: return "链路"
        case .subscription(let name): return name
        }
    }

    /// The page's menus are system toolbar menus.
    private func styled<V: View>(_ menu: V, toolbar: Bool, indicator: Bool = true) -> some View {
        menu.toolbarMenu(indicator: indicator)
    }

    private func sourceMenu(toolbar: Bool) -> some View {
        let subscriptions = subscriptionNames
        let menu = Menu {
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
        return styled(menu, toolbar: toolbar, indicator: false)
    }

    private func filterMenu(regions: [NodeRegionFilter.Region], activeRegion: String?, toolbar: Bool) -> some View {
        let narrowed = activeRegion != nil || sortKey != NodeSort.original.rawValue
        let menu = Menu {
            Picker("地区", selection: Binding(get: { activeRegion ?? "" }, set: { region = $0.isEmpty ? nil : $0 })) {
                Text("全部地区").tag("")
                ForEach(regions, id: \.code) { Text(verbatim: "\(NodeRegionFilter.name($0.code))  \($0.count)").tag($0.code) }
            }
            .pickerStyle(.inline)
            Picker("排序", selection: Binding(get: { NodeSort.menuChoice(sortKey) }, set: { sortKey = $0 })) {
                ForEach(NodeSort.menu, id: \.rawValue) { Text(L($0.title)).tag($0.rawValue) }
            }
            .pickerStyle(.inline)
        } label: {
            // A filter in use shows as the filled symbol, as the system's own filter buttons.
            Label("筛选", systemImage: "line.3.horizontal.decrease.circle")
                .symbolVariant(narrowed ? .fill : .none)
        }
        return styled(menu, toolbar: toolbar, indicator: false)
    }

    private func testAllButton(_ all: [NodeRecord]) -> some View {
        Button { core.testNodes(all.map(\.reference)) } label: {
            Label(LocalizedStringKey(AppCommand.testLatency.title), systemImage: core.testingNodes.isEmpty ? AppCommand.testLatency.icon : "hourglass")
        }
        .disabled(!core.canTestNodes || all.isEmpty || !core.testingNodes.isEmpty || !core.testingGroups.isEmpty)
    }

    private func addMenu(toolbar: Bool) -> some View {
        let menu = Menu { PullDownCommands(Self.addMenu, addCommands, icons: true) } label: { Label("添加", systemImage: "plus") }
        return styled(menu, toolbar: toolbar, indicator: false)
    }

    private func moreMenu(_ all: [NodeRecord], toolbar: Bool) -> some View {
        let menu = Menu {
            Button(refreshing ? "正在刷新…" : "刷新列表", systemImage: "arrow.clockwise") { refreshFromSources() }
                .disabled(refreshing)
            if smart {
                Divider()
                Button(core.confirmingRegions.map { "确认中 \($0.done)/\($0.total)" } ?? "确认出口地区…") { confirmingRegions = true }
                    .disabled(core.state != .running || core.confirmingRegions != nil || all.isEmpty)
                Toggle("每周自动复查出口地区", isOn: Binding(get: { core.autoRecheckRegions }, set: { core.autoRecheckRegions = $0 }))
            }
        } label: { Label("更多", systemImage: "ellipsis") }
        return styled(menu, toolbar: toolbar, indicator: false)
    }

    @ToolbarContentBuilder private func toolbarItems(_ all: [NodeRecord], regions: [NodeRegionFilter.Region], activeRegion: String?) -> some CustomizableToolbarContent {
        // Grouped as Mail groups its buttons: what is shown (source, filter) in one capsule, the
        // test on its own, adding and the rest in one, the inspector's switch last.
        PageItem("nodes.source", gap: false) {
            sourceMenu(toolbar: true)
                .actionHelp("来源", detail: "全部节点、某个订阅、手动添加的节点或链路")
        }
        PageItem("nodes.filter") {
            filterMenu(regions: regions, activeRegion: activeRegion, toolbar: true)
                .actionHelp("筛选", detail: "按地区筛选，按默认顺序、延迟或名称排列；点表头也可排序")
        }
        PageItem("nodes.test") {
            testAllButton(all)
                .actionHelp(core.testingNodes.isEmpty ? AppCommand.testLatency.title : "正在测试…", detail: "测试全部节点的延迟，无需启动代理")
        }
        PageItem("nodes.add", gap: false) {
            addMenu(toolbar: true)
                .actionHelp("添加", detail: "添加订阅、粘贴节点或新建链路")
                .guideAnchor(.addNodes)
        }
        // Three actions at most; refreshing and the smart profile's regions go into 更多.
        PageItem("nodes.more") {
            moreMenu(all, toolbar: true)
                .actionHelp("更多", detail: smart ? "刷新列表；经每个节点查询出口地址，按实际地区放进智能配置的地区组" : "重新下载订阅并读取全部节点")
        }
        // The system's search field as the page's last item, as on the other table pages: over
        // the content, not at the window's far end over the inspector (`.searchable` goes there).
        PageSearch(id: "nodes", prompt: "名称、协议或服务器", text: $search,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }

    // MARK: page

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let allRecords = records.filter { !$0.isSubscription } + core.catalogNodes.map(NodeRecord.init(subscription:))
        let source = NodeSource(key: sourceKey)
        let inSource = allRecords.filter { $0.matches(query) && source.contains($0) }
        let regions = NodeRegionFilter.regions(of: inSource)
        // A region that is no longer among the nodes shown stops narrowing the list.
        let activeRegion = regions.contains { $0.code == region } ? region : nil
        let visible = inSource.filter { activeRegion == nil || NodeRegion.code(for: $0.displayName) == activeRegion }
        // In the chosen order within each source (the sort is stable: ties keep the default order).
        let rows = visible.map(row).sorted(using: NodeSort.comparators(sortKey))
        let sections = tableSections(rows, source: source, filtered: !query.isEmpty || activeRegion != nil)
        VStack(spacing: 0) {
            if core.scopeMissing > 0, let profile = core.activeProfileName {
                GuideStrip(icon: "exclamationmark.circle", text: String(format: L("「%@」的节点范围里有 %lld 个节点已经不在订阅里了"), profile, core.scopeMissing),
                           action: ("调整范围", { scopeProfile = profile }))
                    .padding(.horizontal, DS.gutter).padding(.vertical, 8)
            }
            VStack(spacing: 0) {
                // Built once its width is known, with only the columns that fit (9.2 table pages).
                Group {
                    if tableWidth > 0 { nodesTable(sections, rows: rows, total: allRecords.count) } else { Color.clear }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTableWidthChange { width in tableWidth = width; refit() }
                // Once the width has settled: widths the table recorded at another width are rebuilt.
                .task(id: tableWidth) { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { dropStaleWidths() } }
                .onChange(of: savedColumns) { refit() }
                // After the table's own update: refitting rebuilds the table, which must not happen
                // while it is laying out its rows (AppKit warns of a reentrant delegate).
                .onChange(of: Self.longestName(rows), initial: true) { _, width in
                    DispatchQueue.main.async { nameWidth = width; refit() }
                }
                Divider()
                footer(rows: rows, total: allRecords.count)
            }
        }
        .paneHeader {
            // The title alone; source, filter, actions and search are the window's toolbar
            // items, as Finder's (docs/design-system.md 7.3).
            PaneHeader(title: "节点", inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems(allRecords, regions: regions, activeRegion: activeRegion)))
        }
        .preference(key: PageHasToolbarSearch.self, value: true)
        // A selected subscription's details in the window's inspector (`WindowInspector`, at the
        // split view's detail column so its switch sits above it): the plan, the nodes by verdict,
        // the dates and the source's commands.
        .onChange(of: InspectorKey(active: pageActive, selection: selection.count == 1 ? selection.first : nil,
                                   running: core.state == .running, updating: core.updatingSubscriptions), initial: true) { _, key in
            guard let inspector = windowInspector else { return }
            guard key.active else { inspector.detach("nodes"); return }
            // One content for as long as the page shows, its view never swapped: a new view would
            // reset the column to its ideal width, and the table beside it would change width (the
            // selected row's highlight jumped at its right end). What it shows comes from the model.
            if inspector.owner != "nodes" {
                inspector.attach("nodes", shown: showInspector, help: "在右侧显示选中订阅或节点的详情") { showInspector = $0 }
                inspector.show("nodes", NodesInspectorPane(model: inspection))
            }
            let subscription = selectedSubscription(sections)
            let node = key.selection.flatMap { id in rows.first { $0.id == id && $0.heading == nil }?.record }
            inspection.subscription = subscription?.subscription
            inspection.subscriptionCommands = subscription.map(sourceCommands)
            inspection.node = node
            inspection.nodeCommands = node.map { rowCommands([$0]) }
        }
        .confirmationDialog("确认出口地区", isPresented: $confirmingRegions) {
            Button("经每个节点查询") { Task { regionResult = await core.confirmNodeRegions() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("Sluice 会经每个订阅节点访问 ipify.org 和 ipwho.is 查询出口地址，每个节点产生少量流量。结果按服务器只保存在本机，智能配置的地区组按它归类，名称和实际地区不同的节点会放到实际地区。")
        }
        .alert(regionResult ?? "", isPresented: Binding(get: { regionResult != nil }, set: { if !$0 { regionResult = nil } })) {
            Button("好") { regionResult = nil }
        }
        .alert(removeError ?? "", isPresented: Binding(get: { removeError != nil }, set: { if !$0 { removeError = nil } })) {
            Button("好") { removeError = nil }
        }
        // 文件 → 新建 adds a node here; the main menu acts on the selected nodes (3.4).
        .focusedSceneValue(\.pageCommands, pageCommands(rows))
        .sheet(isPresented: $showAddNode, onDismiss: refresh) { AddNodeSheet() }
        .sheet(isPresented: $showAddSub, onDismiss: refresh) { AddSubscriptionSheet() }
        .sheet(item: $chainEdit, onDismiss: refresh) { request in
            ProxyChainEditor(group: request.group, path: request.path, snapshot: request.text, originalName: request.originalName, inLibrary: request.inLibrary)
        }
        .sheet(item: $details) { NodeDetailSheet(node: $0, latency: latency(for: $0), changed: refresh) }
        .sheet(item: $subscriptionEdit, onDismiss: refresh) { LibrarySubscriptionEditSheet(source: $0) }
        .sheet(item: Binding(get: { libraryRename.map(IdentifiedItem.init) }, set: { libraryRename = $0?.item }), onDismiss: refresh) { LibraryRenameItemSheet(item: $0.item) }
        .libraryRemoval($removal) { selection = []; refresh() }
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
            open(intent)
        }
        .onChange(of: intent) { _, wanted in open(wanted) }
        .onChange(of: loaded) { _, done in if done, !previewSelection.isEmpty { selection = previewSelection } }
        .onChange(of: core.configPath) { refresh() }
        .onChange(of: core.summary.proxyCount) { refresh() }
        .onChange(of: core.summary.subscriptionCount) { refresh() }
        .onChange(of: core.updatingProxyChain) { _, busy in if !busy { refresh() } }
        .onChange(of: core.reloading) { _, busy in if !busy { refresh() } }
    }

    private func open(_ wanted: NodesIntent?) {
        switch wanted {
        case .node: showAddNode = true
        case .subscription: showAddSub = true
        case .chain: chainEdit = .library(core: core)
        case nil: return
        }
        intent = nil
    }

    private func row(_ record: NodeRecord) -> NodeRow {
        NodeRow(record: record, latency: record.isSubscription ? nil : latency(for: record),
                testing: core.isTesting(node: record.reference),
                region: NodeRegion.code(for: record.displayName).map(NodeRegionFilter.name) ?? "")
    }

    // MARK: table

    /// The columns and the order they give way (design-system.md 7.2, 9.3): the region first, then
    /// the protocol; the name and the latency never hide. The name's ideal is the longest name
    /// shown, so a long name sends the other columns away before it is cut.
    private var columns: TableColumnFit {
        TableColumnFit(columns: [
            .init(id: "name", ideal: nameWidth),
            .init(id: "kind", ideal: 84, hide: 3),
            .init(id: "region", ideal: 64, hide: 2),
            .init(id: "server", ideal: 220, hide: 1),
            .init(id: "latency", ideal: 88),
        ])
    }

    /// The widest name among `rows` in the table's font, plus the cell's own room.
    static func longestName(_ rows: [NodeRow]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = rows.lazy.map { ($0.name as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(560, max(160, (widest + 12).rounded(.up)))
    }

    private var fittedColumns: FittedColumns<NodeRow> {
        FittedColumns(stored: FittedColumns.decode(savedColumns), fitted: fitted)
    }
    private var columnCustomization: Binding<TableColumnCustomization<NodeRow>> {
        Binding(get: { fittedColumns.shown },
                set: { if !settling { savedColumns = FittedColumns.encode(fittedColumns.receiving($0)); savedColumnsWidth = tableWidth } })
    }
    /// Widths recorded at another table width (another window size, the sidebar shown or not)
    /// no longer fill it: the table is built from the ideal widths instead (`FittedColumns.isStale`).
    private func dropStaleWidths() {
        guard tableWidth > 0, FittedColumns<NodeRow>.isStale(recordedAt: savedColumnsWidth, width: tableWidth) else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(FittedColumns<NodeRow>.decode(savedColumns), ids: columns.columns.map(\.id)))
        savedColumnsWidth = tableWidth
        tableGeneration += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }
    private func refit() {
        guard tableWidth > 0 else { return }
        let stored = FittedColumns<NodeRow>.decode(savedColumns)
        let next = columns.hidden(width: tableWidth) { stored[visibility: $0] }
        guard next != fitted else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(stored, ids: columns.columns.map(\.id)))
        fitted = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }

    private var sortOrder: Binding<[KeyPathComparator<NodeRow>]> {
        Binding(get: { NodeSort.comparators(sortKey) }, set: { sortKey = NodeSort.key(for: $0) })
    }

    private func nodesTable(_ sections: [NodeTableSection], rows: [NodeRow], total: Int) -> some View {
        Table(of: NodeRow.self, selection: $selection, sortOrder: sortOrder, columnCustomization: columnCustomization) {
            TableColumn("名称", value: \.name, comparator: .localizedStandard) { (node: NodeRow) in
                if let source = node.heading { NodeSourceCell(section: source) } else { NodeNameCell(node: node) }
            }
            .width(min: 140, ideal: fittedColumns.filling("name", in: columns, width: tableWidth)).customizationID("name").disabledCustomizationBehavior(.visibility)
            TableColumn("协议", value: \.kind) { (node: NodeRow) in
                if node.heading == nil { Text(verbatim: NodeProtocolName.display(node.kind)).cellForeground(DS.ink2).lineLimit(1) }
            }
            .width(min: 60, ideal: 84, max: 120).customizationID("kind")
            TableColumn("地区", value: \.region) { (node: NodeRow) in
                if node.heading == nil {
                    Text(verbatim: node.region.isEmpty ? DisplayFormat.none : node.region)
                        .cellForeground(node.region.isEmpty ? DS.ink3 : DS.ink2).lineLimit(1)
                }
            }
            .width(min: 44, ideal: 64, max: 110).customizationID("region")
            TableColumn("服务器", value: \.server) { (node: NodeRow) in
                // A host keeps its domain (the end); a chain's path keeps its first hop.
                if node.heading == nil {
                    Text(verbatim: node.server).cellForeground(DS.ink2).lineLimit(1)
                        .truncationMode(node.record.isChain ? .tail : .head).appHelp(node.server)
                }
            }
            .width(min: 120, ideal: 220, max: 320).customizationID("server")
            TableColumn("延迟", value: \.latencyKey) { (node: NodeRow) in
                if let source = node.heading { NodeSourceAvailability(section: source) }
                else { LatencyCell(milliseconds: node.latency, testing: node.testing) }
            }
            .width(min: 76, ideal: 88, max: 120).alignment(.trailing)
            .customizationID("latency").disabledCustomizationBehavior(.visibility)
        } rows: {
            ForEach(sections) { section in
                if section.title.isEmpty {
                    ForEach(section.rows) { TableRow($0) }
                } else {
                    // A source is an ordinary parent row (as Finder's folders): the system centres
                    // it in its row and indents its nodes.
                    DisclosureTableRow(NodeRow(heading: section), isExpanded: expanded(section.id)) {
                        ForEach(section.rows) { TableRow($0) }
                    }
                }
            }
        }
        // The system's alternating rows. The base row height is a source's, so its disclosure
        // triangle stays centred; node rows are taller (`DS.tableRowHeight`).
        .font(DS.body).alternatingRowBackgrounds(rows.isEmpty ? .disabled : .enabled)
        .environment(\.defaultMinListRowHeight, DS.tableRowHeight)
        // A new set of fitted columns builds a new table (see `DashboardRequestsView.table`).
        .id(TableIdentity(fitted: fitted, generation: tableGeneration))
        .contextMenu(forSelectionType: String.self) { ids in
            let targets = rows.filter { ids.contains($0.id) }.map(\.record)
            // A source's row: that source's commands. Nothing for the empty space (adding is in
            // the toolbar and the main menu).
            if ids.count == 1, let source = sections.first(where: { ids.contains($0.id) }) {
                ContextCommands(Self.sourceMenu, sourceCommands(source))
            } else if !targets.isEmpty {
                ContextCommands(Self.rowMenu, rowCommands(targets))
            }
        } primaryAction: { ids in
            // Double-click and Return: a subscription's editor, a chain's editor, another node's details.
            if ids.count == 1, let source = sections.first(where: { ids.contains($0.id) }) {
                sourceCommands(source)[.edit]?.perform()
                return
            }
            guard ids.count == 1, let node = rows.first(where: { ids.contains($0.id) })?.record else { return }
            open(node)
        }
        .onDeleteCommand {
            let targets = rows.filter { selection.contains($0.id) }.map(\.record)
            if targets.count == 1, let node = targets.first, node.canDelete { delete(node) }
        }
        // 编辑 → 拷贝: the selected nodes' names, one a line.
        .onCopyCommand {
            let names = rows.filter { selection.contains($0.id) }.map(\.record.name)
            return names.isEmpty ? [] : [NSItemProvider(object: names.joined(separator: "\n") as NSString)]
        }
        .appHelp("双击或按 Return 查看节点，右键测试延迟、用于策略组或设为全局出口")
        .overlay {
            if rows.isEmpty { emptyState(total: total).transition(.opacity) }
        }
        .animation(DS.highlight, value: loaded)
    }

    /// The subscription whose row is the one row selected; nil otherwise.
    private func selectedSubscription(_ sections: [NodeTableSection]) -> NodeTableSection? {
        guard selection.count == 1 else { return nil }
        return sections.first { $0.subscription != nil && selection.contains($0.id) }
    }

    private func expanded(_ id: String) -> Binding<Bool> {
        Binding(get: { !collapsed.split(separator: "\n").contains(Substring(id)) },
                set: { open in
                    var set = collapsed.split(separator: "\n").map(String.init).filter { $0 != id }
                    if !open { set.append(id) }
                    collapsed = set.joined(separator: "\n")
                })
    }

    /// Why the table is empty, in the system's empty view (9.2 table pages, 11).
    @ViewBuilder private func emptyState(total: Int) -> some View {
        // With no subscription (in the node library or in the profile itself) the empty view leads
        // with adding nodes, since no node can be missing; a failed read still shows in the status line.
        let subscribed = !subscriptionNames.isEmpty || records.contains(where: \.isSubscription)
        let failure = loadError ?? (subscribed ? core.catalogError : nil)
        if !loaded && loadError == nil || total == 0 && core.loadingCatalog {
            ContentUnavailableView {
                Label { Text(L("正在载入节点")) } icon: { ProgressView().controlSize(.large) }
            }
        } else if total == 0, let failure {
            // As the policy page's: 重试 reads the catalog again, without downloading (that is 刷新列表).
            ContentUnavailableView {
                Label(loadError == nil ? L("无法读取订阅节点") : L("无法读取节点"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: core.catalogFailureText(failure))
            } actions: {
                Button(L("重试")) { refresh(); Task { await core.loadNodeCatalog(force: true); refresh() } }
            }
            .appHelp(failure)
        } else if total == 0 {
            ContentUnavailableView {
                Label(L("暂无节点"), systemImage: "server.rack")
            } description: {
                Text(L("添加订阅批量导入节点，或粘贴单个分享链接"))
            } actions: {
                HStack {
                    Button { showAddSub = true } label: { CommandLabel(.addSubscription) }
                    Button { showAddNode = true } label: { CommandLabel(.addNode) }
                }
            }
        } else if search.isEmpty && region == nil {
            // Nothing is filtered: the chosen source simply has no nodes.
            ContentUnavailableView {
                Label(L("此来源暂无节点"), systemImage: "tray")
            } description: {
                Text(L("在“来源”里选择其他来源，或查看全部节点"))
            } actions: {
                if sourceKey != "all" { Button(L("查看全部节点")) { sourceKey = "all" } }
            }
        } else {
            ContentUnavailableView {
                Label(L("暂无匹配的节点"), systemImage: "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除筛选"))
            } actions: {
                Button(L("清除筛选")) { search = ""; sourceKey = "all"; region = nil }
            }
        }
    }

    /// The status line, as Activity Monitor's: the count and the exceptions on the right, what is
    /// going on (testing, reading, a failed read) on the left (design-system.md 7.2 5).
    private func footer(rows: [NodeRow], total: Int) -> some View {
        let counts = NodeVerdicts(rows.map { $0.record.isSubscription ? nil : $0.latency })
        var shown = rows.count == total ? L("\(DisplayFormat.count(total)) 个节点")
            : L("显示 \(DisplayFormat.count(rows.count)) / \(DisplayFormat.count(total)) 个节点")
        // Only the exceptions, each a whole phrase for translation (9.2 5).
        if counts.slow > 0 { shown += " · " + L("\(DisplayFormat.count(counts.slow)) 个偏慢") }
        if counts.verySlow > 0 { shown += " · " + L("\(DisplayFormat.count(counts.verySlow)) 个很慢") }
        if counts.failed > 0 { shown += " · " + L("\(DisplayFormat.count(counts.failed)) 个超时") }
        if counts.untested > 0 { shown += " · " + L("\(DisplayFormat.count(counts.untested)) 个未测试") }
        return HStack(spacing: 8) {
            if !core.testingNodes.isEmpty {
                ProgressView().controlSize(.mini)
                Text(L("正在测试延迟"))
            } else if core.loadingCatalog || core.updatingSubscriptions {
                ProgressView().controlSize(.mini)
                Text(L("正在读取订阅节点"))
            } else if let failure = loadError ?? core.catalogError {
                // Always visible here, also when the empty view leads with adding nodes.
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Verdict.problem.color)
                Text(verbatim: core.catalogFailureText(failure)).lineLimit(1).appHelp(failure)
            }
            Spacer()
            Text(verbatim: shown).monospacedDigit().lineLimit(1)
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, finderStyle ? DS.gutter : 12).frame(height: DashboardRequestsView.edgeHeight)
    }

    /// The sections: every subscription (those with no nodes too, so a failed one shows), then
    /// nodes added by hand, chains and a profile's own; one source alone has no header unless it
    /// is a subscription, whose header carries its plan.
    private func tableSections(_ rows: [NodeRow], source: NodeSource, filtered: Bool) -> [NodeTableSection] {
        func status(_ name: String) -> SubscriptionStatus? { core.subscriptions.first { $0.group == name } }
        switch source {
        case .manual, .chains:
            return rows.isEmpty ? [] : [NodeTableSection(id: source.key, title: "", rows: rows)]
        case .subscription(let name):
            return [NodeTableSection(id: "sub:" + name, title: name, subscription: name, status: status(name), rows: rows)]
        case .all, .subscriptions:
            var order = filtered ? [] : subscriptionNames
            var bySource: [String: [NodeRow]] = [:]
            for row in rows where !row.record.canDelete {
                if !order.contains(row.record.transport) { order.append(row.record.transport) }
                bySource[row.record.transport, default: []].append(row)
            }
            let local = rows.filter { $0.record.canDelete && !$0.record.isChain && $0.record.inLibrary }
            let chains = rows.filter { $0.record.isChain && $0.record.inLibrary }
            let own = rows.filter { $0.record.canDelete && !$0.record.inLibrary }
            return order.map { NodeTableSection(id: "sub:" + $0, title: $0, subscription: $0, status: status($0), rows: bySource[$0] ?? []) }
                + (local.isEmpty ? [] : [NodeTableSection(id: "manual", title: L("手动添加"), rows: local)])
                + (chains.isEmpty ? [] : [NodeTableSection(id: "chains", title: L("链路"), rows: chains)])
                + (own.isEmpty ? [] : [NodeTableSection(id: "own", title: L("仅这份配置"), rows: own)])
        }
    }

    // MARK: commands

    static let addMenu: [CommandEntry] = [.command(.addSubscription), .command(.addNode), .command(.newChain)]
    static let rowMenu: [CommandEntry] = [.command(.edit), .command(.showDetails), .command(.testLatency), .separator,
                                          .command(.useInGroup), .command(.setGlobalExit), .separator,
                                          .command(.copyName), .command(.copyServer), .separator, .command(.delete)]
    static let sourceMenu: [CommandEntry] = [.command(.updateSubscriptions), .command(.testLatency), .command(.showSourceOnly), .separator,
                                             .command(.edit), .command(.rename), .command(.copyAddress), .separator, .command(.delete)]

    /// The toolbar's 添加 menu and the main menu's: subscriptions, nodes and chains.
    private var addCommands: CommandSet {
        var set = CommandSet()
        set.set(.addSubscription) { showAddSub = true }
        set.set(.addNode) { showAddNode = true }
        set.set(.newChain, enabled: core.canChangeProfile && !core.updatingProxyChain) { chainEdit = .library(core: core) }
        set.set(.newItem, title: L("添加节点…")) { showAddNode = true }
        return set
    }

    private var canTest: Bool { core.canTestNodes && core.testingNodes.isEmpty && core.testingGroups.isEmpty }

    /// What a row's menu does: the system gives it the selection when the row is in it, else the
    /// row alone. Testing and copying names take them all; the rest one node.
    private func rowCommands(_ nodes: [NodeRecord]) -> CommandSet {
        var set = CommandSet()
        let testable = nodes.filter { !$0.isSubscription }.map(\.reference)
        if !testable.isEmpty {
            set.set(.testLatency, enabled: canTest) { core.testNodes(testable) }
        }
        set.set(.copyName) { copyText(nodes.map(\.name).joined(separator: "\n")) }
        guard nodes.count == 1, let node = nodes.first else { return set }
        if node.isChain { set.set(.edit) { open(node) } } else { set.set(.showDetails) { details = node } }
        if let endpoint = node.copyableEndpoint { set.set(.copyServer) { copyText(endpoint) } }
        // The manual groups that list the node, the one it is chosen in checked (12.5's choice).
        let groups = core.groups.filter { $0.isSelectable && $0.options.contains { $0.name == node.reference } }
        if core.state == .running, !groups.isEmpty {
            set.set(.useInGroup, enabled: core.canChangeRouting, choices: groups.map { group in
                CommandChoice(title: group.group, checked: group.selected == node.reference) { core.select(group: group.group, option: node.reference) }
            })
        }
        let global = core.menuGlobalRoute
        if global.options.contains(node.reference), global.selected != node.reference {
            set.set(.setGlobalExit, enabled: core.canChangeRouting) { core.selectGlobal(node.reference) }
        }
        if node.canDelete {
            set.set(.delete, enabled: core.canChangeProfile, title: L("删除节点"), destructive: true) { delete(node) }
        }
        return set
    }

    /// The main menu's: adding, and the selected node's edit, group and global exit (3.4);
    /// 编辑 → 拷贝 and 删除 are the table's own copy and delete.
    private func pageCommands(_ rows: [NodeRow]) -> CommandSet {
        let targets = rows.filter { selection.contains($0.id) }.map(\.record)
        guard !targets.isEmpty else { return addCommands }
        var set = rowCommands(targets)
        if targets.count == 1, let node = targets.first, set[.edit] == nil {
            set.set(.edit, title: L("查看详情…")) { open(node) }
        }
        set[.delete] = nil
        return addCommands.merging(set)
    }

    /// What a source header's menu does (3.4 订阅): test its nodes, show it alone, and for a
    /// subscription edit, rename, copy its address or delete it.
    private func sourceCommands(_ section: NodeTableSection) -> CommandSet {
        var set = CommandSet()
        let testable = section.rows.filter { !$0.record.isSubscription }.map(\.record.reference)
        if !testable.isEmpty { set.set(.testLatency, enabled: canTest, title: L("测试这组节点的延迟")) { core.testNodes(testable) } }
        guard let name = section.subscription else { return set }
        // The core updates every subscription at once; one alone is not yet possible.
        set.set(.updateSubscriptions, enabled: core.state == .running && !core.updatingSubscriptions) {
            Task { if let error = await core.updateSubscriptions() { core.fail(L("更新订阅"), message: error) }; refresh() }
        }
        if sourceKey != "sub:" + name { set.set(.showSourceOnly) { sourceKey = "sub:" + name } }
        if let source = NodeLibrary.contents(of: core.nodeLibrary.read()).subscriptions.first(where: { $0.name == name }) {
            set.set(.edit, enabled: core.canChangeProfile) { subscriptionEdit = source }
            set.set(.rename, enabled: core.canChangeProfile) { libraryRename = .subscription(name) }
            set.set(.copyAddress) { copyText(source.url) }
            set.set(.delete, enabled: core.canChangeProfile, title: L("删除订阅"), destructive: true) { removal = LibraryRemoval(item: .subscription(name), core: core) }
        } else if let own = SubscriptionSource.all(in: core.readConfig(), statuses: core.subscriptions).first(where: { $0.name == name }) {
            set.set(.copyAddress) { copyText(own.url) }
            set.set(.delete, enabled: core.canChangeProfile, title: L("删除订阅"), destructive: true) {
                Task { removeError = await core.removeEntry(name, isSubscription: true); refresh() }
            }
        }
        return set
    }

    /// A library node is removed after its impact is shown; a profile's own at once, with undo.
    private func delete(_ node: NodeRecord) {
        if let item = node.libraryItem {
            removal = LibraryRemoval(item: item, core: core)
        } else if node.canDelete {
            Task {
                removeError = await core.removeEntry(node.name, isSubscription: false)
                if removeError == nil { selection.remove(node.id) }
                refresh()
            }
        }
    }

    private func open(_ node: NodeRecord) {
        if node.isChain {
            let source = node.inLibrary ? core.nodeLibrary.read() : core.readConfig()
            if let chain = StructuredConfig(source).chainNodes.first(where: { $0.value.name == node.name })?.value {
                chainEdit = node.inLibrary ? .library(core: core, group: chain) : .make(core: core, group: chain)
            }
        } else { details = node }
    }

    private func latency(for node: NodeRecord) -> Int? {
        core.nodeLatencies[node.reference] ?? core.groups.lazy.flatMap(\.options).first { $0.name == node.reference && $0.latencyMs != nil }?.latencyMs
    }

    private var refreshing: Bool { core.updatingSubscriptions || core.loadingCatalog }

    /// The toolbar's 刷新列表: downloads the subscriptions again, then re-reads everything.
    private func refreshFromSources() {
        refresh()
        Task {
            if !subscriptionNames.isEmpty {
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

/// A node's name cell: the name in the text colour (whole; cut at its end, with the full name in
/// the help, only when the column cannot hold it, 6.7 item 1) and its server under it in
/// secondary monospaced text, so the row is two lines high as a list of things to choose from.
struct NodeNameCell: View {
    let node: NodeRow

    var body: some View {
        // The name alone, whole; cut at its end only when the column cannot hold it (6.7 1).
        Text(verbatim: node.name).cellForeground(DS.ink).lineLimit(1).truncationMode(.tail)
            .appHelp(node.name)
    }
}

/// A source's own row in the nodes table, one line: a small System Settings style icon, its name,
/// its health when it is not well (`SubscriptionHealth`: the word and the system's warning symbol
/// in the verdict's colour), and after it in secondary text what the provider reports (how many
/// nodes, how much of the plan is used, what is left and when it ends). The whole line is in the
/// help; selecting a subscription opens its details in the inspector (`SubscriptionInspector`).
struct NodeSourceCell: View {
    let section: NodeTableSection

    var body: some View {
        let health = SubscriptionHealth(section.status)
        let flagged = section.subscription != nil && (health.verdict == .attention || health.verdict == .problem)
        let details = Self.details(section)
        HStack(spacing: DS.inline) {
            NodeSourceIcon(section: section, size: NodeRowMetrics.icon)
            Text(verbatim: subscriptionNodeLabel(section.title)).font(DS.groupTitle).cellForeground(DS.ink)
                .lineLimit(1).layoutPriority(2)
            if flagged {
                Label(health.word, systemImage: health.verdict == .problem ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .font(DS.body.weight(.medium)).foregroundStyle(health.verdict.color).lineLimit(1)
                    .fixedSize().layoutPriority(1)
            }
            Text(verbatim: details).font(DS.body).monospacedDigit().cellForeground(DS.ink2)
                .lineLimit(1).truncationMode(.tail)
        }
        // A source's row is `DS.tableGroupRowHeight`, a step above its nodes'.
        .frame(height: DS.tableGroupRowHeight - DS.tableRowPadding)
        .appHelp([subscriptionNodeLabel(section.title), flagged ? (section.status?.lastError ?? health.word) : nil, details]
            .compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }

    /// A subscription, the nodes added by hand, the chains, a profile's own.
    static func symbol(_ section: NodeTableSection) -> String {
        if section.subscription != nil { return "antenna.radiowaves.left.and.right" }
        switch section.id {
        case "chains": return "link"
        case "manual": return "server.rack"
        default: return "doc.text.fill"
        }
    }

    /// The squircle's system colour: blue for a subscription, indigo for chains, grey otherwise.
    static func tint(_ section: NodeTableSection) -> Color {
        if section.subscription != nil { return Color(nsColor: .systemBlue) }
        return section.id == "chains" ? Color(nsColor: .systemIndigo) : Color(nsColor: .systemGray)
    }

    /// "28 个节点 · 已用 223 GB / 378 GB · 剩余 40% · 12月28日到期".
    static func details(_ section: NodeTableSection) -> String {
        var parts = [L("\(DisplayFormat.count(section.rows.count)) 个节点")]
        if let status = section.status {
            if let used = status.used, let total = status.total, total > 0 {
                parts.append(L("已用 \(DisplayFormat.bytes(unsigned: used)) / \(DisplayFormat.bytes(unsigned: total))"))
            }
            parts += planParts(status)
        }
        return parts.joined(separator: " · ")
    }

    /// "剩余 38%", "12月27日到期" (DisplayFormat: what is left rounds down).
    static func planParts(_ status: SubscriptionStatus?) -> [String] {
        guard let status else { return [] }
        var parts: [String] = []
        if let used = status.usedFraction { parts.append(L("剩余 \(DisplayFormat.percent(1 - used, rounding: .down))")) }
        if let date = status.expiryDate { parts.append(L("\(DisplayFormat.date(date))到期")) }
        return parts
    }
}

/// A source's icon as System Settings marks its panes (`SettingsIconTile`). Node rows have none.
struct NodeSourceIcon: View {
    let section: NodeTableSection
    let size: CGFloat

    var body: some View {
        SettingsIconTile(symbol: NodeSourceCell.symbol(section), tint: NodeSourceCell.tint(section), size: size)
    }
}

/// An icon as System Settings marks its panes: a white symbol in proportion to a squircle of one
/// system colour with the system's gradient. Shared by the nodes' sources and the policy groups.
struct SettingsIconTile: View {
    let symbol: String
    let tint: Color
    let size: CGFloat

    var body: some View {
        Image(systemName: symbol)
            // In proportion to the tile, as System Settings draws its icons (6.6: fixed-size tiles).
            .font(.system(size: size * 0.55, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A source's row in the latency column: how many of its measured nodes answer, plain.
struct NodeSourceAvailability: View {
    let section: NodeTableSection

    var body: some View {
        let measured = section.rows.compactMap(\.latency)
        if !measured.isEmpty {
            Text(verbatim: L("\(DisplayFormat.count(measured.filter { $0 >= 0 }.count)) / \(DisplayFormat.count(section.rows.count)) 可用"))
                .font(DS.body).monospacedDigit().cellForeground(DS.ink2).lineLimit(1)
        }
    }
}

/// The nodes table's metrics: sources `DS.tableGroupRowHeight` high, nodes `DS.tableRowHeight`.
enum NodeRowMetrics {
    /// A source's icon in its row (a group's on the policy page): as large as the source row
    /// holds (`DS.tableGroupRowHeight` less the row's padding); the inspector shows it larger.
    static let icon: CGFloat = 22
}

/// How the nodes shown are doing, by the one latency judgement every page uses
/// (`Verdict.latency` over `LatencyClassification`): normal, slow, very slow, timed out, not tested.
struct NodeVerdicts: Equatable {
    var normal = 0, slow = 0, verySlow = 0, failed = 0, untested = 0
    init(_ latencies: [Int?]) {
        for latency in latencies {
            switch Verdict.latency(latency)?.verdict {
            case nil: untested += 1
            case .ok: normal += 1
            case .attention: slow += 1
            default:
                if LatencyClassification(milliseconds: latency) == .timeout { failed += 1 } else { verySlow += 1 }
            }
        }
    }
}

/// The order of the nodes in each source: the 筛选 menu offers the default order, by latency and
/// by name; the table's headers sort by any column, either way.
enum NodeSort: String, CaseIterable {
    case original, latency, name
    var title: String {
        switch self {
        case .original: "默认顺序"
        case .latency: "按延迟"
        case .name: "按名称"
        }
    }
    static let menu: [NodeSort] = [.original, .latency, .name]

    /// The menu's choice for a stored order: a header's ascending latency or name is the menu's.
    static func menuChoice(_ key: String) -> String { NodeSort(rawValue: key)?.rawValue ?? "" }

    /// The table's sort for a stored order ("latency", "name", or "<column>" / "<column>-desc").
    static func comparators(_ key: String) -> [KeyPathComparator<NodeRow>] {
        let descending = key.hasSuffix("-desc")
        let column = descending ? String(key.dropLast(5)) : key
        let order: SortOrder = descending ? .reverse : .forward
        switch column {
        case "latency": return [KeyPathComparator(\NodeRow.latencyKey, order: order)]
        case "name": return [KeyPathComparator(\NodeRow.name, comparator: .localizedStandard, order: order)]
        case "kind": return [KeyPathComparator(\NodeRow.kind, order: order)]
        case "region": return [KeyPathComparator(\NodeRow.region, order: order)]
        case "server": return [KeyPathComparator(\NodeRow.server, order: order)]
        default: return []
        }
    }

    /// The stored order for the table's sort.
    static func key(for comparators: [KeyPathComparator<NodeRow>]) -> String {
        guard let first = comparators.first else { return NodeSort.original.rawValue }
        let columns: [(PartialKeyPath<NodeRow>, String)] = [(\NodeRow.latencyKey, "latency"), (\NodeRow.name, "name"), (\NodeRow.kind, "kind"),
                                                            (\NodeRow.region, "region"), (\NodeRow.server, "server")]
        guard let column = columns.first(where: { $0.0 == first.keyPath })?.1 else { return NodeSort.original.rawValue }
        return first.order == .reverse ? column + "-desc" : column
    }
}

/// The regions among the nodes shown, for the 筛选 menu: the region a node's name points to,
/// most nodes first.
enum NodeRegionFilter {
    struct Region: Equatable { let code: String; let count: Int }

    static func regions(of nodes: [NodeRecord]) -> [Region] {
        var counts: [String: Int] = [:]
        for node in nodes { if let code = NodeRegion.code(for: node.displayName) { counts[code, default: 0] += 1 } }
        return counts.map { Region(code: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.code < $1.code }
    }

    /// In the app's own language (not the system's), so the names read like the rest of the page.
    static func name(_ code: String) -> String {
        let locale = Locale(identifier: Localization.isEnglish ? "en" : "zh-Hans")
        return locale.localizedString(forRegionCode: code).map { $0.replacingOccurrences(of: "中国", with: "") }.flatMap { $0.isEmpty ? nil : $0 } ?? code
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
            // Native grouping and labelled values; the sheet's material belongs to the system.
            GroupBox {
                VStack(spacing: 8) {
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
                        LatencyCell(milliseconds: core.nodeLatencies[node.reference] ?? latency, testing: core.isTesting(node: node.reference))
                    }
                    HStack {
                        Text("近 24 小时可用率").font(DS.body).foregroundStyle(DS.ink2)
                        Spacer(minLength: 16)
                        NodeQualityBadge(node: node.reference)
                    }
                }
                if let result = core.nodeTests[node.reference] {
                    row("连接耗时", DisplayFormat.elapsed(milliseconds: result.connectMs.map(Int64.init)))
                    row("响应延迟", DisplayFormat.latency(milliseconds: result.latencyMs))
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
                .padding(4)
            }
            if node.external != nil {
                Text(core.networkExtensionUsed ? L("当前用系统扩展接管网络，系统扩展不能启动程序；外部程序节点需要辅助程序方式")
                     : L("用到这个节点时 Sluice 启动程序，删除节点或 Sluice 退出时结束它；程序的输出在日志里"))
                    .font(DS.body).foregroundStyle(core.networkExtensionUsed ? Verdict.attention.color : DS.ink2).fixedSize(horizontal: false, vertical: true)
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
            Text(L(title)).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(DS.body)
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
        GlassSegmented(options: [(false, "节点", "server.rack"), (true, "订阅", "link")], selection: $sources).frame(width: 170)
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

/// A protocol as people write it ("AnyTLS", "Hysteria2", "VMess"), not the config's lowercase or
/// all capitals.
enum NodeProtocolName {
    static let names: [String: String] = [
        "anytls": "AnyTLS", "trojan": "Trojan", "vmess": "VMess", "vless": "VLESS", "ss": "Shadowsocks",
        "shadowsocks": "Shadowsocks", "ssr": "ShadowsocksR", "hysteria": "Hysteria", "hysteria2": "Hysteria2",
        "hy2": "Hysteria2", "tuic": "TUIC", "wireguard": "WireGuard", "socks5": "SOCKS5", "socks5-tls": "SOCKS5 TLS",
        "http": "HTTP", "https": "HTTPS", "snell": "Snell", "juicity": "Juicity", "mieru": "Mieru",
        "ssh": "SSH", "direct": "DIRECT", "http2": "HTTP/2", "masque": "MASQUE",
    ]
    static func display(_ kind: String) -> String { names[kind.lowercased()] ?? kind }
}

/// A subscription's details in the nodes page's inspector, laid out as the system's own detail
/// panes (Finder's Get Info, Settings' storage): who it is at the top, the plan as one reading and
/// a bar, the nodes by verdict, then the facts as labelled rows; the row in the table carries the
/// short line, this the whole of it.
struct SubscriptionInspector: View {
    let section: NodeTableSection
    let commands: CommandSet

    var body: some View {
        let status = section.status
        let health = SubscriptionHealth(status)
        let verdicts = NodeVerdicts(section.rows.map(\.latency))
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    NodeSourceIcon(section: section, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: subscriptionNodeLabel(section.title)).font(DS.display).foregroundStyle(DS.ink).lineLimit(1)
                        Text(verbatim: status.map { L("订阅 · \($0.host)") } ?? L("订阅")).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
                // The verdict only when it asks for attention (6.4: a list stresses exceptions).
                if health.verdict == .attention || health.verdict == .problem {
                    Label(health.word, systemImage: Self.symbol(health.verdict))
                        .font(DS.bodyStrong).foregroundStyle(health.verdict.color)
                }
            }
            if let status, let used = status.used, let total = status.total, total > 0 {
                let fraction = min(1, Double(used) / Double(total))
                Section("流量") {
                    VStack(alignment: .leading, spacing: DS.inline) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(verbatim: DisplayFormat.bytes(unsigned: used)).font(DS.display).monospacedDigit().foregroundStyle(DS.ink)
                            Text(verbatim: L("共 \(DisplayFormat.bytes(unsigned: total))")).font(DS.body).foregroundStyle(DS.ink2)
                            Spacer()
                            Text(verbatim: L("剩余 \(DisplayFormat.percent(1 - fraction, rounding: .down))")).font(DS.body).monospacedDigit()
                                .foregroundStyle((1 - fraction) * 100 < DS.quotaLow ? Verdict.problem.color : DS.ink2)
                        }
                        QuotaBar(remaining: (1 - fraction) * 100, fillsUsed: true)
                    }
                    .padding(.vertical, 4)
                }
            }
            Section("节点") {
                LabeledContent("总数", value: L("\(DisplayFormat.count(section.rows.count)) 个"))
                if verdicts.normal > 0 { verdictRow("正常", verdicts.normal, .ok) }
                if verdicts.slow > 0 { verdictRow("偏慢", verdicts.slow, .attention) }
                if verdicts.verySlow > 0 { verdictRow("很慢", verdicts.verySlow, .problem) }
                if verdicts.failed > 0 { verdictRow("超时", verdicts.failed, .problem) }
                if verdicts.untested > 0 { LabeledContent("未测试", value: L("\(DisplayFormat.count(verdicts.untested)) 个")) }
            }
            Section("订阅") {
                if let date = status?.expiryDate { LabeledContent("到期", value: DisplayFormat.date(date)) }
                if let date = status?.lastFetchDate { LabeledContent("更新于", value: DisplayFormat.dateTime(date)) }
                if let error = status?.lastError {
                    Text(verbatim: error).font(DS.footnote).foregroundStyle(Verdict.problem.color).textSelection(.enabled)
                }
            }
            Section {
                HStack {
                    if let edit = commands[.edit] {
                        Button(L("编辑…")) { edit.perform() }.disabled(!edit.enabled)
                    }
                    Spacer()
                    if let update = commands[.updateSubscriptions] {
                        Button(L("更新订阅")) { update.perform() }.disabled(!update.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// A count of nodes with its verdict's dot, as the latency column marks a reading.
    private func verdictRow(_ title: String, _ count: Int, _ verdict: Verdict) -> some View {
        LabeledContent {
            Text(verbatim: L("\(DisplayFormat.count(count)) 个")).monospacedDigit()
        } label: {
            HStack(spacing: DS.inline) {
                Circle().fill(verdict.color).frame(width: 8, height: 8)
                Text(LocalizedStringKey(title))
            }
        }
    }

    static func symbol(_ verdict: Verdict) -> String {
        switch verdict {
        case .ok: "checkmark.circle.fill"
        case .attention: "exclamationmark.triangle.fill"
        case .problem: "xmark.octagon.fill"
        case .neutral, .checking: "clock"
        }
    }
}

/// What the nodes page's inspector content depends on, beyond the live data its view reads itself.
private struct InspectorKey: Equatable {
    let active: Bool
    let selection: String?
    let running: Bool
    let updating: Bool
}

/// What the nodes page's inspector shows: the subscription or the node selected (one at a time),
/// with their commands. The page sets it; `NodesInspectorPane` reads it.
@Observable @MainActor final class NodesInspection {
    var subscription: String?
    var subscriptionCommands: CommandSet?
    var node: NodeRecord?
    var nodeCommands: CommandSet?
}

/// The window inspector's content on the nodes page, one view for as long as the page shows: a
/// subscription's details, a node's, or the empty view. It reads the subscription, the nodes and
/// their latencies from the core itself, so it stays current while it shows.
struct NodesInspectorPane: View {
    @Environment(Core.self) private var core
    let model: NodesInspection

    var body: some View {
        if let subscription = model.subscription, let commands = model.subscriptionCommands {
            let rows = core.catalogNodes.map(NodeRecord.init(subscription:)).filter { $0.transport == subscription }.map { record in
                NodeRow(record: record, latency: latency(record), testing: core.isTesting(node: record.reference), region: "")
            }
            SubscriptionInspector(section: NodeTableSection(id: "sub:" + subscription, title: subscription, subscription: subscription,
                                                            status: core.subscriptions.first { $0.group == subscription }, rows: rows),
                                  commands: commands)
        } else if let node = model.node, let commands = model.nodeCommands {
            NodeInspector(node: node, latency: latency(node), commands: commands)
        } else {
            ContentUnavailableView {
                Label(L("未选择节点"), systemImage: "sidebar.right")
            } description: {
                Text(L("选择一个订阅或节点，查看它的详情"))
            }
        }
    }

    private func latency(_ record: NodeRecord) -> Int? {
        core.nodeLatencies[record.reference] ?? core.groups.lazy.flatMap(\.options).first { $0.name == record.reference && $0.latencyMs != nil }?.latencyMs
    }
}

/// A node's details in the window's inspector, in the same grouped layout as a subscription's: who
/// it is, how it answers now and over a day, how it connects, and the last test's particulars.
struct NodeInspector: View {
    @Environment(Core.self) private var core
    let node: NodeRecord
    let latency: Int?
    let commands: CommandSet

    var body: some View {
        let reading = LatencyReading(milliseconds: latency, testing: core.isTesting(node: node.reference))
        let region = NodeRegion.code(for: node.displayName).map(NodeRegionFilter.name)
        Form {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: node.displayName).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                    Text(verbatim: [NodeProtocolName.display(node.kind), region].compactMap { $0 }.joined(separator: " · "))
                        .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                }
                .padding(.vertical, 4)
            }
            Section("延迟") {
                LabeledContent("最近一次") {
                    HStack(spacing: DS.inline) {
                        if let verdict = reading.verdict ?? (reading.state == .normal ? .ok : nil) {
                            Circle().fill(verdict.color).frame(width: 8, height: 8)
                        }
                        Text(verbatim: reading.text).monospacedDigit().foregroundStyle(reading.verdict?.color ?? DS.ink)
                    }
                    // Testing again: the last reading stays, dimmed, as in the table (6.4).
                    .latencyRefreshing(reading)
                    .accessibilityElement(children: .ignore).accessibilityLabel(reading.spoken)
                }
                // Only once there is a day's record of tests (an empty row says nothing).
                if let availability = NodeQualityHistory.shared.ledger.summary(node.reference, hours: 24, now: Date()).availability {
                    LabeledContent("近 24 小时可用率", value: DisplayFormat.percent(availability, rounding: .down))
                }
            }
            Section("连接") {
                if let program = node.external {
                    LabeledContent("程序", value: program.exec)
                    LabeledContent("SOCKS5 端口", value: "127.0.0.1:\(program.port)")
                } else {
                    LabeledContent("服务器") { Text(verbatim: node.endpoint).font(DS.code).textSelection(.enabled).lineLimit(1).truncationMode(.head) }
                }
                LabeledContent(node.canDelete ? "传输方式" : "来源", value: node.transport)
            }
            if let result = core.nodeTests[node.reference] {
                Section("最近测试") {
                    // Only what the test measured: an empty row says nothing.
                    if let connect = result.connectMs {
                        LabeledContent("连接耗时", value: DisplayFormat.latency(milliseconds: Int(clamping: connect)))
                    }
                    if let latency = result.latencyMs {
                        LabeledContent("响应延迟", value: DisplayFormat.latency(milliseconds: Int(clamping: latency)))
                    }
                    if let outbound = result.outbound { LabeledContent("实际出站") { OutboundTag(name: outbound) } }
                    if let status = result.status { LabeledContent("HTTP 状态", value: String(status)) }
                    if let error = result.error { ErrorText(raw: error) }
                }
            }
            Section {
                HStack {
                    if let copy = commands[.copyServer] {
                        Button(L("拷贝服务器")) { copy.perform() }.disabled(!copy.enabled)
                    }
                    Spacer()
                    if let test = commands[.testLatency] {
                        Button(L("测试延迟")) { test.perform() }.disabled(!test.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
