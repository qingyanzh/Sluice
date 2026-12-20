import AppKit
import SwiftUI
import SluiceMenuKit

struct NodesView: View {
    @Environment(Core.self) var core
    @PrivacySetting private var privacy
    @Binding var intent: NodesIntent?
    /// The one sheet the page shows (one `.sheet(item:)`, as the policy page's `PolicySheet`).
    @State private var sheet: NodesSheet?
    /// While a test the person started runs, the rows keep the order they had when it began:
    /// readings arrive and dim in place instead of rows moving under the pointer (6.4).
    @State private var heldOrder: [String]?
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
    @State private var removeError: String?
    /// A row to scroll to once the table shows it (`reveal`).
    @State private var scrollTarget: String?
    /// A node asked for before the catalog had loaded (`reveal`), and one that was not found.
    @State private var pendingReveal: String?
    @State private var revealMissing: String?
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
    /// The latency column's ideal: its widest text (a source's "59 / 120 可用"), so it is never cut.
    @State private var latencyWidth: CGFloat = 88
    /// The region column's ideal: its widest region name in the interface language.
    @State private var regionWidth: CGFloat = 64

    private var finderStyle: Bool { true }

    private var smart: Bool { if case .smart = core.profileKinds[core.activeProfileName ?? ""] ?? .custom { true } else { false } }

    // MARK: toolbar

    private var subscriptionNames: [String] { NodeLibrary.contents(of: core.nodeLibrary.read()).subscriptions.filter { !$0.isTemplate }.map(\.name) }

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
                // The user's own nodes and chains: 本地 (8: 本机 is this Mac only).
                Section("本地") {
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
            // The 服务器 column's eye: a system table's column title holds no button, so the
            // page's view options carry it, with the eye's symbol and words (`PrivacyEyeButton`).
            Divider()
            PrivacyEyeMenuItem(kind: .server)
        } label: {
            // A filter in use shows as the filled symbol, as the system's own filter buttons.
            Label("筛选", systemImage: "line.3.horizontal.decrease.circle")
                .symbolVariant(narrowed ? .fill : .none)
        }
        return styled(menu, toolbar: toolbar, indicator: false)
    }

    /// 测试延迟, or 停止测试 while a test of several nodes the person started runs (the mockup's
    /// toggle; nothing more starts, tests under way still report).
    private func testAllButton(_ all: [NodeRecord]) -> some View {
        Group {
            if core.canStopNodeTests {
                Button { core.stopNodeTests() } label: { Label(L("停止测试"), systemImage: "stop.circle") }
            } else {
                Button { core.testNodes(all.filter { !$0.isSubscription }.map(\.reference)) } label: {
                    Label(LocalizedStringKey(AppCommand.testLatency.title), systemImage: AppCommand.testLatency.icon)
                }
                .disabled(!canTest || all.isEmpty)
            }
        }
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
                Button(core.confirmingRegions.map { "正在确认 \($0.done)/\($0.total)" } ?? "确认出口地区…") { confirmingRegions = true }
                    .disabled(core.state != .running || core.confirmingRegions != nil || all.isEmpty)
                Toggle("每周自动复查出口地区", isOn: Binding(get: { core.autoRecheckRegions }, set: { core.autoRecheckRegions = $0 }))
            }
        } label: { Label("更多", systemImage: "ellipsis") }
        return styled(menu, toolbar: toolbar, indicator: false)
    }

    @ViewBuilder private func toolbarItems(_ all: [NodeRecord], regions: [NodeRegionFilter.Region], activeRegion: String?) -> some View {
        // Grouped as Mail groups its buttons: what is shown (source, filter) in one capsule, the
        // test on its own, adding and the rest in one, the inspector's switch last.
        PageItem("nodes.source", gap: false) {
            sourceMenu(toolbar: true)
                .actionHelp("来源", detail: "全部节点、单个订阅、手动添加的节点或链路")
        }
        PageItem("nodes.filter") {
            filterMenu(regions: regions, activeRegion: activeRegion, toolbar: true)
                .actionHelp("筛选", detail: "按地区筛选，按默认顺序、延迟或名称排列；点按表头也可排序")
        }
        PageItem("nodes.test") {
            testAllButton(all)
                // Disabled: the title says why, as the right-click and main menus do (3.4).
                .actionHelp(core.canStopNodeTests ? "停止测试" : core.testLatencyTitle() ?? AppCommand.testLatency.title,
                            detail: core.canStopNodeTests ? "不再开始新的测试，已开始的测试照常返回结果"
                                : core.testLatencyBlocked == nil ? "测试全部节点的延迟，无需启动代理" : "内核可用后可测试延迟")
        }
        // Three actions at most; refreshing and the smart profile's regions go into 更多.
        // A smart profile's regions make it a menu; otherwise the one item is a button (a menu
        // holding only 刷新列表, VM 12-15). Two identifiers: an item that changes kind in place
        // is not laid out again by the toolbar.
        // Every page's order: view options, actions, add, then more (user 12-19).
        if !smart {
            PageItem("nodes.refresh") {
                Button { refreshFromSources() } label: { Label(refreshing ? "正在刷新…" : "刷新列表", systemImage: "arrow.clockwise") }
                    .disabled(refreshing)
                    .actionHelp("刷新列表", detail: "重新下载订阅并读取全部节点")
            }
        }
        PageItem("nodes.add") {
            addMenu(toolbar: true)
                .actionHelp("添加", detail: "添加订阅、粘贴节点或新建链路")
        }
        if smart {
            PageItem("nodes.more") {
                moreMenu(all, toolbar: true)
                    .actionHelp("更多", detail: "刷新列表；经每个节点查询出口地址，按实际地区归入智能配置的地区组")
            }
        }
        // The system's search field as the page's last item, as on the other table pages: over
        // the content, not at the window's far end over the inspector (`.searchable` goes there).
    }

    // MARK: page

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let allRecords = records.filter { !$0.isSubscription } + core.catalogNodes.map(NodeRecord.init(subscription:))
        let source = NodeSource(key: sourceKey)
        let inSource = allRecords.filter { $0.matches(query, privacy: privacy) && source.contains($0) }
        let regions = NodeRegionFilter.regions(of: inSource)
        // A region that is no longer among the nodes shown stops narrowing the list.
        let activeRegion = regions.contains { $0.code == region } ? region : nil
        let visible = inSource.filter { activeRegion == nil || NodeRegion.code(for: $0.displayName) == activeRegion }
        // In the chosen order within each source (the sort is stable: ties keep the default order).
        let lookup = core.latencyLookup
        let rows = NodeSort.ordered(visible.map { row($0, lookup: lookup) }, key: sortKey, held: heldOrder)
        let sections = tableSections(rows, source: source, filtered: !query.isEmpty || activeRegion != nil)
        let testingByHand = core.canStopNodeTests || !core.testingNodes.isEmpty
        VStack(spacing: 0) {
            if core.scopeMissing > 0, let profile = core.activeProfileName {
                GuideStrip(icon: "exclamationmark.circle", text: String(format: L("「%@」的节点范围中有 %lld 个节点已不在订阅中"), profile, core.scopeMissing),
                           action: ("调整范围", { sheet = .scope(profile) }))
                    .padding(.horizontal, DS.gutter).padding(.vertical, 8)
            }
            VStack(spacing: 0) {
                // Built once its width is known, with only the columns that fit (9.2 table pages).
                Group {
                    if tableWidth > 0 {
                        ScrollViewReader { proxy in
                            nodesTable(sections, rows: rows, total: allRecords.count)
                                .onChange(of: scrollTarget, initial: true) { _, id in
                                    guard let id else { return }
                                    DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center); scrollTarget = nil }
                                }
                        }
                    } else { Color.clear }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTableWidthChange { width in
                    // Widths saved at another width are dropped with the first width, before the
                    // table is built, not 400 ms after it showed (a second build moved the columns
                    // once the page had opened, user 12-19).
                    let first = tableWidth == 0
                    tableWidth = width
                    if first { dropStaleWidths() }
                    refit()
                }
                // Once the width has settled: widths the table recorded at another width are rebuilt.
                .task(id: tableWidth) { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { dropStaleWidths() } }
                .onChange(of: savedColumns) { refit() }
                // After the table's own update: refitting rebuilds the table, which must not happen
                // while it is laying out its rows (AppKit warns of a reentrant delegate).
                // Widths from every node of the source, not only those a search leaves: typing
                // must not add and remove columns (nodes page, 2026-12-11).
                .onChange(of: Self.widths(allRecords.filter { source.contains($0) }.map { row($0, lookup: lookup) }, sections: sections), initial: true) { _, widths in
                    DispatchQueue.main.async { nameWidth = widths.name; latencyWidth = widths.latency; regionWidth = widths.region; refit() }
                }
                Divider()
                footer(rows: rows, total: allRecords.count)
            }
        }
        .paneHeader {
            // The title alone; source, filter, actions and search are the window's toolbar
            // items, as Finder's.
            PaneHeader(title: "节点", inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems(allRecords, regions: regions, activeRegion: activeRegion)))
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "nodes", prompt: "名称、协议或服务器", text: $search))
        }
        // A selected subscription's details in the window's inspector (`WindowInspector`, at the
        // split view's detail column so its switch sits above it): the plan, the nodes by verdict,
        // the dates and the source's commands.
        .onChange(of: InspectorKey(active: pageActive, selection: selection.sorted(),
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
            var nodes = rows.filter { key.selection.contains($0.id) && $0.heading == nil }.map(\.record)
            // A group that is not a subscription (手动添加, 仅此配置) stands for its nodes: their
            // summary, not “未选择节点” (VM 12-15).
            if subscription == nil, nodes.isEmpty,
               let group = rows.first(where: { key.selection.contains($0.id) && $0.heading != nil })?.heading {
                nodes = group.rows.map(\.record)
            }
            inspection.subscription = subscription?.subscription
            inspection.subscriptionCommands = subscription.map(sourceCommands)
            inspection.node = nodes.count == 1 ? nodes.first : nil
            inspection.nodes = nodes.count > 1 ? nodes : []
            inspection.nodeCommands = nodes.isEmpty ? nil : rowCommands(nodes)
        }
        .confirmationDialog("确认出口地区", isPresented: $confirmingRegions) {
            Button("经每个节点查询") { Task { regionResult = await core.confirmNodeRegions() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("Sluice 将经每个订阅节点访问 ipify.org 和 ipwho.is 查询出口地址，每个节点产生少量流量。结果按服务器仅保存在本机，智能配置的地区组据此归类，名称与实际地区不符的节点将归入实际地区")
        }
        .alert(regionResult ?? "", isPresented: Binding(get: { regionResult != nil }, set: { if !$0 { regionResult = nil } })) {
            Button("好") { regionResult = nil }
        }
        .alert(removeError ?? "", isPresented: Binding(get: { removeError != nil }, set: { if !$0 { removeError = nil } })) {
            Button("好") { removeError = nil }
        }
        // A selection a search or filter hides is dropped: the inspector and the main menu never
        // act on a row that is not shown (6.9 选中).
        .onChange(of: Set(rows.map(\.id)).union(sections.map(\.id))) { _, shown in
            let kept = selection.intersection(shown)
            if kept != selection { selection = kept }
        }
        .escapeClearsSelection(!selection.isEmpty) { selection = [] }
        // 文件 → 新建 adds a node here; the main menu acts on the selected nodes (3.4).
        .focusedSceneValue(\.pageCommands, pageCommands(rows))
        // One sheet for every kind (two sheet modifiers on one view can leave one stuck, 6.9 弹框).
        .sheet(item: $sheet, onDismiss: refresh) { sheet in
            switch sheet {
            case .addNode: AddNodeSheet()
            case .addSubscription: AddSubscriptionSheet()
            case .chain(let request):
                ProxyChainEditor(group: request.group, path: request.path, snapshot: request.text, originalName: request.originalName, inLibrary: request.inLibrary)
            case .subscription(let source): LibrarySubscriptionEditSheet(source: source)
            case .rename(let item): LibraryRenameItemSheet(item: item)
            case .removal(let removal): LibraryRemovalSheet(removal: removal) { selection = [] }
            case .scope(let profile): NodeScopeSheet(profile: profile)
            case .external(let program): ExternalNodeSheet(node: program)
            }
        }
        // Readings arrive in place while a test the person started runs: the order is held.
        .onChange(of: testingByHand) { _, testing in heldOrder = testing ? rows.map(\.id) : nil }
        .onChange(of: core.requestedNodeScope, initial: true) { _, requested in
            guard requested else { return }
            core.requestedNodeScope = false
            if let profile = core.activeProfileName { sheet = .scope(profile) }
        }
        .onAppear {
            refresh()
            open(intent)
        }
        .onChange(of: intent) { _, wanted in open(wanted) }
        // “在节点页查看” from the policy page: this node selected, its details in the inspector.
        .onChange(of: core.requestedNodeReveal, initial: true) { _, id in
            guard let id else { return }
            core.requestedNodeReveal = nil
            reveal(id)
        }
        .onChange(of: core.loadingCatalog) { _, loading in if !loading, let id = pendingReveal { reveal(id) } }
        .onChange(of: loaded) { _, done in if done, let id = pendingReveal { reveal(id) } }
        .alert(L("节点页中没有此节点"), isPresented: Binding(get: { revealMissing != nil }, set: { if !$0 { revealMissing = nil } })) {
            Button("好") { revealMissing = nil }
        } message: {
            Text(verbatim: String(format: L("「%@」不在当前配置的节点中，可能已从订阅中移除"), subscriptionNodeLabel(revealMissing.flatMap { $0.split(separator: ":", maxSplits: 1).last.map(String.init) } ?? "")))
        }
        .onChange(of: loaded) { _, done in if done, !previewSelection.isEmpty { selection = previewSelection } }
        .onChange(of: core.configPath) { refresh() }
        .onChange(of: core.summary.proxyCount) { refresh() }
        .onChange(of: core.summary.subscriptionCount) { refresh() }
        .onChange(of: core.updatingProxyChain) { _, busy in if !busy { refresh() } }
        .onChange(of: core.reloading) { _, busy in if !busy { refresh() } }
    }

    private func open(_ wanted: NodesIntent?) {
        switch wanted {
        case .node: sheet = .addNode
        case .subscription: sheet = .addSubscription
        case .chain: sheet = .chain(.library(core: core))
        case nil: return
        }
        intent = nil
    }

    private func row(_ record: NodeRecord, lookup: PolicyLatencyLookup) -> NodeRow {
        NodeRow(record: record, latency: NodeRow.latency(of: record, lookup: lookup),
                testing: core.isTesting(node: record.reference),
                region: NodeRegion.code(for: record.displayName).map(NodeRegionFilter.name) ?? "")
    }

    // MARK: table

    /// The columns and the order they give way: the region first, then
    /// the protocol; the name and the latency never hide. The name's ideal is the longest name
    /// shown, so a long name sends the other columns away before it is cut.
    private var columns: TableColumnFit {
        TableColumnFit(columns: [
            .init(id: "name", ideal: nameWidth),
            .init(id: "kind", ideal: 84, hide: 3),
            .init(id: "region", ideal: regionWidth, hide: 2),
            .init(id: "server", ideal: 220, hide: 1),
            .init(id: "latency", ideal: latencyWidth),
        ])
    }

    /// The ideal widths of the columns whose text varies: name, latency (a source's availability)
    /// and region, each its widest text in the table's font plus the cell's own room.
    struct ColumnWidths: Equatable { var name: CGFloat; var latency: CGFloat; var region: CGFloat }
    static func widths(_ rows: [NodeRow], sections: [NodeTableSection]) -> ColumnWidths {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        func widest(_ texts: [String]) -> CGFloat { texts.lazy.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0 }
        let availability = sections.map(NodeSourceAvailability.text).compactMap { $0 }
        return ColumnWidths(name: longestName(rows),
                            latency: max(88, LatencyCell.minimumColumnWidth, (widest(availability + [L("正在测试…")]) + 16).rounded(.up)),
                            region: min(200, max(64, (widest(rows.map(\.region)) + 16).rounded(.up))))
    }

    /// The widest name among `rows` in the table's font, plus the cell's own room.
    static func longestName(_ rows: [NodeRow]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = rows.lazy.map { ($0.name as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        // Capped as the policy page's (6.9 列宽): one very long name must not send protocol,
        // region and server away in a wide window; a longer name is cut at its end, whole on hover.
        return min(320, max(160, (widest + 12).rounded(.up)))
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
        // Read here, not in a cell: the table builds cells outside the window's environment.
        let absence = core.coreAbsence
        return Table(of: NodeRow.self, selection: $selection, sortOrder: sortOrder, columnCustomization: columnCustomization) {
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
                        .cellForeground(node.region.isEmpty ? DS.inkFaint : DS.ink2).lineLimit(1)
                }
            }
            // Never narrower than its widest region name: the table gave the room to the name column and
            // cut "Hong Kong" in the English window (VM, 2026-12-11); if it cannot fit, it is hidden.
            .width(min: regionWidth, ideal: regionWidth, max: max(regionWidth, 200)).customizationID("region")
            TableColumn("服务器", value: \.server) { (node: NodeRow) in
                // A host keeps its domain (the end); a node without a server of its own (a chain,
                // a direct node) reads "—" (6.7 #2): its hops or interface are in the inspector.
                if node.heading == nil {
                    let shown = node.record.shownEndpoint(privacy)
                    Text(verbatim: node.server.isEmpty ? DisplayFormat.none : shown).cellForeground(node.server.isEmpty ? DS.inkFaint : DS.ink2).lineLimit(1)
                        .truncationMode(.head).appHelp(shown)
                }
            }
            .width(min: 120, ideal: 220, max: 320).customizationID("server")
            TableColumn("延迟", value: \.latencyKey) { (node: NodeRow) in
                if let source = node.heading { NodeSourceAvailability(section: source) }
                else { LatencyCell(milliseconds: node.latency, testing: node.testing, absence: absence) }
            }
            .width(min: latencyWidth, ideal: latencyWidth, max: max(latencyWidth, 200)).alignment(.trailing)
            .customizationID("latency").disabledCustomizationBehavior(.visibility)
        } rows: {
            ForEach(sections) { section in
                if section.title.isEmpty {
                    ForEach(section.rows) { TableRow($0) }
                } else if section.rows.isEmpty {
                    // A source with no nodes (a failed or filtered-out subscription) is a plain
                    // row: an arrow that opens on nothing says there is something inside.
                    TableRow(NodeRow(heading: section))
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
        .font(DS.body).alternatingRowBackgrounds(TableStripes.shown(rows.count))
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
            } else if ids.isEmpty {
                // Blank space: adding, as on the rules page (3.4).
                ContextCommands(Self.addMenu, addCommands)
            }
        } primaryAction: { ids in
            // Double-click and Return (9.1): a subscription's or chain's editor, an external
            // program's; any other node shows the inspector. A source with nothing to edit opens or
            // closes, as a folder in Finder does.
            if ids.count == 1, let source = sections.first(where: { ids.contains($0.id) }) {
                if let edit = sourceCommands(source)[.edit], edit.enabled { edit.perform() }
                else if !source.rows.isEmpty { expanded(source.id).wrappedValue.toggle() }
                return
            }
            guard ids.count == 1, let node = rows.first(where: { ids.contains($0.id) })?.record else { return }
            open(node)
        }
        .onDeleteCommand {
            let targets = rows.filter { selection.contains($0.id) }.map(\.record)
            // ⌫ runs the menu's delete, with its confirmation (3.4).
            if targets.count == 1 { rowCommands(targets)[.delete].map { if $0.enabled { $0.perform() } } }
        }
        // 编辑 → 拷贝: each selected node's share link, one a line; a node
        // without one (a subscription's, or one a link cannot fully say) by its name.
        .onCopyCommand {
            let records = rows.filter { selection.contains($0.id) }.map(\.record)
            guard !records.isEmpty else { return [] }
            let text = records.map { record in record.line.flatMap(core.shareLink) ?? record.name }.joined(separator: "\n")
            return [NSItemProvider(object: text as NSString)]
        }
        // Only over rows, as the policy table's.
        .appHelp(rows.isEmpty ? "" : "双击或按 Return 查看或编辑，右键测试延迟、用于策略组或设为全局出口")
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

    /// Shows one node: every source and region, no search, its source expanded, the row selected
    /// and scrolled to.
    /// While the subscriptions' nodes are still loading, a requested node waits for them
    /// instead of failing quietly; once loaded and still not there, the page says so.
    private func reveal(_ id: String) {
        if !loaded { refresh() }
        let all = records.filter { !$0.isSubscription } + core.catalogNodes.map(NodeRecord.init(subscription:))
        // The section is the table's own (`tableSections` over every source, unfiltered), so a
        // profile's own chain opens under 仅此配置, not under the library's 链路.
        let lookup = core.latencyLookup
        let section = tableSections(all.map { row($0, lookup: lookup) }, source: .all, filtered: false)
            .first { $0.rows.contains { $0.id == id } }
        guard let section else {
            if core.loadingCatalog || !loaded { pendingReveal = id } else { pendingReveal = nil; revealMissing = id }
            return
        }
        pendingReveal = nil
        search = ""
        region = nil
        sourceKey = NodeSource.all.key
        expanded(section.id).wrappedValue = true
        selection = [id]
        scrollTarget = id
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
                EmptyLabel(loadError == nil ? L("无法读取订阅节点") : L("无法读取节点"), "exclamationmark.triangle")
            } description: {
                Text(verbatim: privacy.redact(core.catalogFailureText(failure))).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("重试")) { refresh(); Task { await core.loadNodeCatalog(force: true); refresh() } }
            }
            .appHelp(failure)
        } else if total == 0 {
            ContentUnavailableView {
                EmptyLabel(L("暂无节点"), "server.rack")
            } description: {
                Text(L("添加订阅批量导入节点，或粘贴单个分享链接")).foregroundStyle(DS.ink2)
            } actions: {
                HStack {
                    Button { sheet = .addSubscription } label: { CommandLabel(.addSubscription) }
                    Button { sheet = .addNode } label: { CommandLabel(.addNode) }
                }
            }
        } else if search.isEmpty && region == nil {
            // Nothing is filtered: the chosen source simply has no nodes.
            ContentUnavailableView {
                EmptyLabel(L("此来源暂无节点"), "tray")
            } description: {
                Text(L("在“来源”中选择其他来源，或查看全部节点")).foregroundStyle(DS.ink2)
            } actions: {
                if sourceKey != "all" { Button(L("查看全部节点")) { sourceKey = "all" } }
            }
        } else {
            ContentUnavailableView {
                EmptyLabel(L("无匹配的节点"), "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除筛选")).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("清除筛选")) { search = ""; sourceKey = "all"; region = nil }
            }
        }
    }

    /// The status line, as Activity Monitor's: the count and the exceptions on the right, what is
    /// going on (testing, reading, a failed read) on the left.
    private func footer(rows: [NodeRow], total: Int) -> some View {
        let counts = NodeVerdicts(rows.filter { $0.heading == nil && !$0.record.isSubscription && PolicyRows.isMeasurable($0.record.reference) }.map(\.latency))
        let count = rows.count == total ? L("\(DisplayFormat.count(total)) 个节点")
            : L("显示 \(DisplayFormat.count(rows.count)) / \(DisplayFormat.count(total)) 个节点")
        // Only the exceptions, each a whole phrase for translation (9.2 5).
        var exceptions: [String] = []
        if counts.failed > 0 { exceptions.append(L("\(DisplayFormat.count(counts.failed)) 个失败")) }
        if counts.untested > 0 { exceptions.append(L("\(DisplayFormat.count(counts.untested)) 个未测试")) }
        let shown = ([count] + exceptions).joined(separator: " · ")
        return HStack(spacing: 8) {
            if let progress = core.nodeTestProgress {
                ProgressView().controlSize(.mini)
                Text(verbatim: L("正在测试延迟 \(DisplayFormat.count(progress.done))/\(DisplayFormat.count(progress.total))")).monospacedDigit()
            } else if !core.testingNodes.isEmpty {
                ProgressView().controlSize(.mini)
                Text(L("正在测试延迟"))
            } else if core.loadingCatalog || core.updatingSubscriptions {
                ProgressView().controlSize(.mini)
                Text(L("正在读取订阅节点"))
            } else if let failure = loadError ?? core.catalogError {
                // Always visible here, also when the empty view leads with adding nodes.
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Verdict.problem.fill)
                Text(verbatim: privacy.redact(core.catalogFailureText(failure))).lineLimit(1).appHelp(failure)
            } else if let absence = core.coreAbsence {
                CoreAbsenceStatus(absence: absence, starting: core.state == .starting)
            }
            Spacer(minLength: 8)
            // Narrow: the status on the left gives way first, then the total; the exceptions stay
            // (6.9 列宽, nodes page 2026-12-11).
            ViewThatFits(in: .horizontal) {
                Text(verbatim: shown)
                Text(verbatim: exceptions.isEmpty ? count : exceptions.joined(separator: " · "))
            }
            .monospacedDigit().lineLimit(1).layoutPriority(1).appHelp(shown)
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, finderStyle ? DS.gutter : 12).frame(height: DashboardRequestsView.edgeHeight)
    }

    /// Every subscription a section is made for, also one with no node: the library's in its
    /// order, then the profile's own the core reports. Templates are rules, not subscriptions.
    static func subscriptionOrder(library: [String], statuses: [SubscriptionStatus]) -> [String] {
        library + statuses.filter { !$0.isTemplate }.map(\.group).filter { !library.contains($0) }
    }

    /// The sections: every subscription (those with no nodes too, so a failed one shows), then
    /// nodes added by hand, chains and a profile's own; one source alone has no header unless it
    /// is a subscription, whose header carries its plan.
    private func tableSections(_ rows: [NodeRow], source: NodeSource, filtered: Bool) -> [NodeTableSection] {
        func status(_ name: String) -> SubscriptionStatus? { core.subscriptions.first { $0.group == name } }
        func section(_ name: String, rows: [NodeRow]) -> NodeTableSection {
            NodeTableSection(id: "sub:" + name, title: name, subscription: name, status: status(name), rows: rows,
                             failure: core.subscriptionFailureReason(name))
        }
        switch source {
        case .manual, .chains:
            return rows.isEmpty ? [] : [NodeTableSection(id: source.key, title: "", rows: rows)]
        case .subscription(let name):
            return [section(name, rows: rows)]
        case .all, .subscriptions:
            // Every subscription, also one with no node (a failed or filtered-out one must show):
            // the node library's and the profile's own, as the core reports them.
            var order = filtered ? [] : Self.subscriptionOrder(library: subscriptionNames, statuses: core.subscriptions)
            var bySource: [String: [NodeRow]] = [:]
            for row in rows where !row.record.canDelete {
                let source = row.record.source ?? ""
                if !order.contains(source) { order.append(source) }
                bySource[source, default: []].append(row)
            }
            let local = rows.filter { $0.record.canDelete && !$0.record.isChain && $0.record.inLibrary }
            let chains = rows.filter { $0.record.isChain && $0.record.inLibrary }
            let own = rows.filter { $0.record.canDelete && !$0.record.inLibrary }
            return order.map { section($0, rows: bySource[$0] ?? []) }
                + (local.isEmpty ? [] : [NodeTableSection(id: "manual", title: L("手动添加"), rows: local)])
                + (chains.isEmpty ? [] : [NodeTableSection(id: "chains", title: L("链路"), rows: chains)])
                + (own.isEmpty ? [] : [NodeTableSection(id: "own", title: L("仅此配置"), rows: own)])
        }
    }

    // MARK: commands

    static let addMenu: [CommandEntry] = [.command(.addSubscription), .command(.addNode), .command(.newChain)]
    static let rowMenu: [CommandEntry] = [.command(.edit), .command(.showDetails), .command(.testLatency), .separator,
                                          .command(.useInGroup), .command(.setGlobalExit), .separator,
                                          .command(.copyName), .command(.copyServer), .separator, .command(.rename), .command(.delete)]
    static let sourceMenu: [CommandEntry] = [.command(.updateSubscription), .command(.testLatency), .command(.showSourceOnly), .separator,
                                             .command(.addNode), .command(.newChain),
                                             .command(.edit), .command(.rename), .command(.copyAddress), .separator, .command(.delete)]

    /// The toolbar's 添加 menu and the main menu's: subscriptions, nodes and chains.
    private var addCommands: CommandSet {
        var set = CommandSet()
        set.set(.addSubscription) { sheet = .addSubscription }
        set.set(.addNode) { sheet = .addNode }
        set.set(.newChain, enabled: core.canChangeProfile && !core.updatingProxyChain) { sheet = .chain(.library(core: core)) }
        set.set(.newItem, title: L("添加节点…")) { sheet = .addNode }
        return set
    }

    private var canTest: Bool { core.canTestNodes && core.testingNodes.isEmpty && core.testingGroups.isEmpty }

    /// What a row's menu does: the system gives it the selection when the row is in it, else the
    /// row alone. Testing and copying names take them all; the rest one node.
    private func rowCommands(_ nodes: [NodeRecord]) -> CommandSet {
        var set = CommandSet()
        let testable = nodes.filter { !$0.isSubscription }.map(\.reference)
        if !testable.isEmpty {
            set.set(.testLatency, enabled: canTest,
                    title: core.testLatencyTitle(nodes.count > 1 ? Localization.count("测试 %lld 个节点的延迟", testable.count) : nil)) { core.testNodes(testable) }
        }
        set.set(.copyName) { copyText(nodes.map(\.name).joined(separator: "\n")) }
        // Several nodes: the commands of one node are listed, disabled, saying why (3.4).
        guard nodes.count == 1, let node = nodes.first else {
            let one = L("（只对单个节点）")
            for command in [AppCommand.edit, .showDetails, .useInGroup, .setGlobalExit, .copyServer, .rename] {
                set.set(command, enabled: false, title: L(command.title).replacingOccurrences(of: "…", with: "") + one) {}
            }
            set.set(.delete, enabled: false, title: L("删除节点") + one) {}
            return set
        }
        // Editing where there is an editor (a chain, an external program); every node's details
        // are the inspector's (the details sheet is gone, 9.1).
        if node.isChain || node.external != nil { set.set(.edit, enabled: core.canChangeProfile) { open(node) } }
        else { set.set(.edit, enabled: false, title: node.source != nil ? L("编辑（订阅中的节点随订阅更新）") : L("编辑（此节点没有可编辑的设置）")) {} }
        set.set(.showDetails) { showDetails(node) }
        if let item = node.libraryItem {
            set.set(.rename, enabled: core.canChangeProfile) { sheet = .rename(item) }
        } else {
            set.set(.rename, enabled: false, title: node.source != nil ? L("重命名（订阅中的节点随订阅更新）") : L("重命名（在配置文本中修改）")) {}
        }
        if let endpoint = node.copyableEndpoint { set.copyServer(endpoint, privacy) }
        else { set.set(.copyServer, enabled: false, title: L("拷贝服务器（此节点没有自己的服务器）")) {} }
        // The manual groups that list the node, the one it is chosen in checked (12.5's choice).
        let groups = core.groups.filter { $0.isSelectable && $0.options.contains { $0.name == node.reference } }
        if let absence = core.coreAbsence {
            set.set(.useInGroup, enabled: false, title: String(format: L("%@（%@）"), L(AppCommand.useInGroup.title), absence)) {}
        } else if groups.isEmpty {
            set.set(.useInGroup, enabled: false, title: L("用于策略组（不在任何手动选择的组中）")) {}
        } else {
            set.set(.useInGroup, enabled: core.canChangeRouting, choices: groups.map { group in
                CommandChoice(title: subscriptionShortLabel(group.group), checked: group.selected == node.reference) { core.select(group: group.group, option: node.reference) }
            })
        }
        let global = core.menuGlobalRoute
        if global.selected == node.reference {
            set.set(.setGlobalExit, enabled: false, title: L("设为全局出口（已是全局出口）")) {}
        } else if global.options.contains(node.reference) {
            set.set(.setGlobalExit, enabled: core.canChangeRouting) { core.selectGlobal(node.reference) }
        } else {
            set.set(.setGlobalExit, enabled: false, title: L("设为全局出口（不在全局出口的选项中）")) {}
        }
        if node.canDelete {
            set.set(.delete, enabled: core.canChangeProfile, title: L("删除节点"),
                    confirm: node.libraryItem != nil ? .sheet : .alert(.init(title: String(format: L("删除节点「%@」"), node.displayName),
                                                                             message: L("将从当前配置中移除此节点。可通过“编辑 > 撤销”恢复"), button: L("删除")))) { delete(node) }
        } else {
            // Shown, not left out: a subscription's node comes and goes with the subscription.
            set.set(.delete, enabled: false, title: L("删除节点（订阅中的节点随订阅更新）")) {}
        }
        return set
    }

    /// The main menu's: adding, and the selected node's edit, group and global exit (3.4);
    /// 编辑 → 拷贝 and 删除 are the table's own copy and delete.
    private func pageCommands(_ rows: [NodeRow]) -> CommandSet {
        let targets = rows.filter { selection.contains($0.id) }.map(\.record)
        guard !targets.isEmpty else { return addCommands }
        var set = rowCommands(targets)
        // The main menu's 编辑… carries Return (3.4): on a node with no editor it shows the details,
        // as Return in the table does, so the key means one thing.
        if targets.count == 1, let node = targets.first, set[.edit]?.enabled != true {
            set.set(.edit, title: L("查看详情")) { showDetails(node) }
        }
        set[.delete] = nil
        return addCommands.merging(set)
    }

    /// What a source header's menu does (3.4 订阅): test its nodes, show it alone, and for a
    /// subscription edit, rename, copy its address or delete it.
    private func sourceCommands(_ section: NodeTableSection) -> CommandSet {
        var set = CommandSet()
        let testable = section.rows.filter { !$0.record.isSubscription }.map(\.record.reference)
        if !testable.isEmpty { set.set(.testLatency, enabled: canTest, title: core.testLatencyTitle(L("测试此来源的节点延迟"))) { core.testNodes(testable) } }
        // Only this source's nodes (a subscription's, the manual ones or the chains), or back to all.
        let key = section.subscription.map { "sub:" + $0 } ?? (section.id == "chains" ? "chains" : section.id == "manual" ? "manual" : nil)
        if let key {
            if sourceKey == key { set.set(.showSourceOnly, title: L("显示全部来源")) { sourceKey = "all" } }
            else { set.set(.showSourceOnly, title: section.subscription == nil ? L("仅显示此来源的节点") : nil) { sourceKey = key } }
        }
        guard let name = section.subscription else {
            // A local source adds what it holds.
            if section.id == "chains" { set.set(.newChain, enabled: core.canChangeProfile && !core.updatingProxyChain) { sheet = .chain(.library(core: core)) } }
            else { set.set(.addNode) { sheet = .addNode } }
            return set
        }
        // This subscription alone (`POST /v1/subscriptions/update?name=`; VM round 16: the
        // inspector offered 更新全部订阅 on one subscription).
        set.set(.updateSubscription, enabled: core.state == .running && !core.updatingSubscriptions) {
            Task { if let error = await core.updateSubscriptions(only: name) { core.fail(L("更新订阅"), message: error) }; refresh() }
        }
        if let source = NodeLibrary.contents(of: core.nodeLibrary.read()).subscriptions.first(where: { $0.name == name }) {
            set.set(.edit, enabled: core.canChangeProfile) { sheet = .subscription(source) }
            set.set(.rename, enabled: core.canChangeProfile) { sheet = .rename(.subscription(name)) }
            set.copyAddress(source.url, privacy)
            set.set(.delete, enabled: core.canChangeProfile, title: L("删除订阅"), confirm: .sheet) { sheet = .removal(LibraryRemoval(item: .subscription(name), core: core)) }
        } else if let own = SubscriptionSource.all(in: core.readConfig(), statuses: core.subscriptions).first(where: { $0.name == name }) {
            set.copyAddress(own.url, privacy)
            set.set(.delete, enabled: core.canChangeProfile, title: L("删除订阅"),
                    confirm: .alert(.init(title: String(format: L("删除订阅「%@」"), subscriptionNodeLabel(name)),
                                          message: L("将从当前配置中移除此订阅及其节点。可通过“编辑 > 撤销”恢复"), button: L("删除")))) {
                Task { removeError = await core.removeEntry(name, isSubscription: true); refresh() }
            }
        }
        return set
    }

    /// A library node is removed after its impact is shown; a profile's own at once, with undo.
    private func delete(_ node: NodeRecord) {
        if let item = node.libraryItem {
            sheet = .removal(LibraryRemoval(item: item, core: core))
        } else if node.canDelete {
            Task {
                removeError = await core.removeEntry(node.name, isSubscription: false)
                if removeError == nil { selection.remove(node.id) }
                refresh()
            }
        }
    }

    /// Double-click and Return on a node (9.1): its editor when it has one, else its details in
    /// the inspector.
    private func open(_ node: NodeRecord) {
        if node.isChain {
            let source = node.inLibrary ? core.nodeLibrary.read() : core.readConfig()
            if let chain = StructuredConfig(source).chainNodes.first(where: { $0.value.name == node.name })?.value {
                sheet = .chain(node.inLibrary ? .library(core: core, group: chain) : .make(core: core, group: chain))
            }
        } else if let program = node.external, core.canChangeProfile {
            sheet = .external(program)
        } else { showDetails(node) }
    }

    /// 查看详情: the node selected and the inspector shown.
    private func showDetails(_ node: NodeRecord) {
        selection = [node.id]
        windowInspector?.set(true)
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

/// What the nodes page's inspector content depends on, beyond the live data its view reads itself.
private struct InspectorKey: Equatable {
    let active: Bool
    let selection: [String]
    let running: Bool
    let updating: Bool
}

/// What the nodes page's inspector shows: the subscription or the node selected, or several
/// nodes together, with their commands. The page sets it; `NodesInspectorPane` reads it.
@Observable @MainActor final class NodesInspection {
    var subscription: String?
    var subscriptionCommands: CommandSet?
    var node: NodeRecord?
    /// Several nodes selected (Finder's Get Info for several items: how many, how they answer).
    var nodes: [NodeRecord] = []
    var nodeCommands: CommandSet?
}
