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
    /// readings arrive and dim in place instead of rows moving under the pointer.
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
    /// What the window's inspector shows for this page (`NodesInspectorPane` reads it).
    @State private var inspection = NodesInspection()
    @Environment(\.pageActive) private var pageActive
    @Environment(\.pageWidth) private var pageWidth
    /// The columns people chose from the header menu, their order and widths.
    @StoredData("nodes.columns") private var savedColumns
    /// The row under the pointer, the table's and the gauge's.
    @State private var hover = NodesHover()
    private let history = NodeDayHistory.shared
    @State private var kept = Kept()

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
                // Disabled: the title says why, as the right-click and main menus do.
                .actionHelp(core.canStopNodeTests ? "停止测试" : core.testLatencyTitle() ?? AppCommand.testLatency.title,
                            detail: core.canStopNodeTests ? "不再开始新的测试，已开始的测试照常返回结果"
                                : core.testLatencyBlocked == nil ? "测试全部节点的延迟，无需启动代理" : "内核可用后可测试延迟")
        }
        // Three actions at most; refreshing and the smart profile's regions go into 更多.
        // A smart profile's regions make it a menu; otherwise the one item is a button (a menu
        // holding only 刷新列表). Two identifiers: an item that changes kind in place
        // is not laid out again by the toolbar.
        // Every page's order: view options, actions, add, then more.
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

    /// What the page shows, worked out once for each redraw.
    private struct Content {
        var records: [NodeRecord], everything: [NodeRow], rows: [NodeRow], sections: [NodeTableSection]
        var regions: [NodeRegionFilter.Region], activeRegion: String?
    }
    /// The last of them; not observed, so keeping it redraws nothing.
    @MainActor private final class Kept { var content: Content? }

    private func current() -> Content {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let allRecords = records.filter { !$0.isSubscription } + core.catalogNodes.map(NodeRecord.init(subscription:))
        let source = NodeSource(key: sourceKey)
        // Every node's row once: the table's, the gauge's and the inspector's overview are parts of it.
        let lookup = core.latencyLookup, users = Self.users(core.strategyGroups, labels: core.groupLabels)
        let everything = allRecords.map { row($0, lookup: lookup, users: users) }
        let inSource = everything.filter { $0.record.matches(query, privacy: privacy) && source.contains($0.record) }
        let regions = NodeRegionFilter.regions(of: inSource.map(\.record))
        // A region that is no longer among the nodes shown stops narrowing the list.
        let activeRegion = regions.contains { $0.code == region } ? region : nil
        // In the chosen order within each source (the sort is stable: ties keep the default order).
        let rows = NodeSort.ordered(inSource.filter { activeRegion == nil || $0.regionCode == activeRegion }, key: sortKey, held: heldOrder)
        let sections = tableSections(rows, source: source, filtered: !query.isEmpty || activeRegion != nil)
        let content = Content(records: allRecords, everything: everything, rows: rows, sections: sections, regions: regions, activeRegion: activeRegion)
        kept.content = content
        return content
    }

    var body: some View {
        // Kept alive behind another page (`MainView.keptAlive`) it shows what it last worked out:
        // every new reading would otherwise sort a list nobody sees.
        let content = pageActive ? current() : kept.content ?? current()
        let (allRecords, everything, rows, sections) = (content.records, content.everything, content.rows, content.sections)
        let (regions, activeRegion) = (content.regions, content.activeRegion)
        let testingByHand = core.canStopNodeTests || !core.testingNodes.isEmpty
        let margin = DS.pageMargin(pageWidth)
        VStack(alignment: .leading, spacing: 0) {
            PageTitleRow(title: "节点") { status(rows: rows, total: allRecords.count) }
            if core.scopeMissing > 0, let profile = core.activeProfileName {
                GuideStrip(icon: "exclamationmark.circle", text: String(format: L("「%@」的节点范围中有 %lld 个节点已不在订阅中"), profile, core.scopeMissing),
                           action: ("调整范围", { sheet = .scope(profile) }))
                    .padding(.bottom, DS.gap)
            }
            if !rows.isEmpty {
                NodesGauge(facts: NodesGaugeFacts(rows), active: pageActive, selection: selection, hover: hover) { id in
                    selection = id.map { [$0] } ?? []
                    if let id, let row = rows.first(where: { $0.id == id }) { show(row, in: sections) }
                }
                .padding(.bottom, DS.cardPadding)
            }
            NodesTable(sections: sections, active: pageActive, absence: core.coreAbsence, coreRunning: core.state == .running, canTest: canTest, privacy: privacy,
                       nameWidth: Self.longestName(rows), hover: hover, collapsed: folded, selection: $selection, sortKey: $sortKey,
                       savedColumns: $savedColumns, scrollTarget: $scrollTarget,
                       menu: { menu(for: $0, sections: sections, rows: rows) }, open: { openRows($0, sections: sections, rows: rows) },
                       delete: { deleteSelected(rows) }, copy: { copied(rows) }, test: { core.testNodes([$0.reference]) })
                .overlay { if sections.isEmpty { emptyState(total: allRecords.count).transition(.opacity) } }
                .animation(DS.highlight, value: loaded)
                .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
                .formCardSurface()
        }
        .padding(.horizontal, margin).padding(.bottom, margin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(PageSurface())
        // The page writes its own name (`PageTitleRow`); the window keeps it for the Window menu.
        .toolbar(removing: pageActive ? .title : nil)
        .toolbarBackgroundVisibility(pageActive ? .hidden : .automatic, for: .windowToolbar)
        // The core's record of every node's last day: as the page shows, and after new results.
        .task(id: HistoryKey(active: pageActive, running: core.state == .running, revision: core.latencyRevision)) {
            if pageActive { await history.follow(core: core) }
        }
        .paneHeader {
            // The window's title; source, filter, actions and search are the window's toolbar
            // items, as Finder's.
            PaneHeader(title: "节点", inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems(allRecords, regions: regions, activeRegion: activeRegion), untitled: true))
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
            inspection.open = { reveal($0) }
            if inspector.owner != "nodes" {
                inspector.attach("nodes", shown: showInspector, help: "在右侧显示选中订阅或节点的详情") { showInspector = $0 }
                inspector.show("nodes", NodesInspectorPane(model: inspection))
            }
            let subscription = selectedSubscription(sections)
            var nodes = rows.filter { key.selection.contains($0.id) && $0.heading == nil }.map(\.record)
            // A group that is not a subscription (手动添加, 仅此配置) stands for its nodes: their
            // summary, not “未选择节点”.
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
        .onChange(of: NodesOverview(rows: everything, sources: Self.sourceCount(allRecords)), initial: true) { _, overview in
            inspection.overview = overview
        }
        // A selection a search or filter hides is dropped: the inspector and the main menu never
        // act on a row that is not shown.
        .onChange(of: Set(rows.map(\.id)).union(sections.map(\.id))) { _, shown in
            let kept = selection.intersection(shown)
            if kept != selection { selection = kept }
        }
        .escapeClearsSelection(!selection.isEmpty) { selection = [] }
        // 文件 → 新建 adds a node here; the main menu acts on the selected nodes (3.4).
        .focusedSceneValue(\.pageCommands, pageActive ? pageCommands(rows) : nil)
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
        // Kept alive between visits: what was edited elsewhere is read as the page comes back.
        .onChange(of: pageActive) { _, active in if active { refresh() } }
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

    private func row(_ record: NodeRecord, lookup: PolicyLatencyLookup, users: [String: [String]] = [:]) -> NodeRow {
        let region = NodeRegion.code(for: record.displayName)
        return NodeRow(record: record, latency: NodeRow.latency(of: record, lookup: lookup),
                testing: core.isTesting(node: record.reference),
                region: region.map(NodeRegionFilter.name) ?? "", regionCode: region ?? "",
                day: history.days[record.reference], users: users[record.reference] ?? [])
    }

    /// The groups that use each node now, by the names the pages write.
    static func users(_ groups: [PolicyGroup], labels: [String: String]) -> [String: [String]] {
        groups.reduce(into: [:]) { out, group in
            out[group.selected, default: []].append(labels[group.group] ?? subscriptionShortLabel(group.group))
        }
    }
    /// How many places the nodes come from: subscriptions, the hand-added, the chains.
    static func sourceCount(_ records: [NodeRecord]) -> Int {
        Set(records.map { $0.source.map { "sub:" + $0 } ?? ($0.isChain ? "chains" : $0.inLibrary ? "manual" : "own") }).count
    }

    // MARK: table

    /// What the longest name among `rows` takes in its cell: the flag before it, the groups that use
    /// it after it.
    static func longestName(_ rows: [NodeRow]) -> CGFloat {
        let tag: [NSAttributedString.Key: Any] = [.font: RowInk.tag], name: [NSAttributedString.Key: Any] = [.font: RowInk.name]
        let widest = rows.lazy.map { row in
            (row.name as NSString).size(withAttributes: name).width
                + (row.users.isEmpty ? 0 : (UseTag.words(row.users) as NSString).size(withAttributes: tag).width + 24)
        }.max() ?? 0
        // Capped as the policy page's (6.9 列宽): one very long name must not send protocol,
        // region and server away in a wide window; a longer name is cut at its end, whole on hover.
        return min(320, max(160, (widest + NodesNameCell.lead + RegionMark.width + 16).rounded(.up)))
    }

    /// The rows' menu: a source's commands, the nodes', or adding on blank space (3.4).
    private func menu(for ids: Set<String>, sections: [NodeTableSection], rows: [NodeRow]) -> (entries: [CommandEntry], actions: CommandSet)? {
        if ids.count == 1, let source = sections.first(where: { ids.contains($0.id) }) { return (Self.sourceMenu, sourceCommands(source)) }
        let targets = rows.filter { ids.contains($0.id) }.map(\.record)
        if !targets.isEmpty { return (Self.rowMenu, rowCommands(targets)) }
        return ids.isEmpty ? (Self.addMenu, addCommands) : nil
    }

    /// Double-click and Return (9.1): a subscription's or chain's editor, an external program's; any
    /// other node shows the inspector. A source with nothing to edit opens or closes, as a folder in
    /// Finder does.
    private func openRows(_ ids: Set<String>, sections: [NodeTableSection], rows: [NodeRow]) {
        guard ids.count == 1 else { return }
        if let source = sections.first(where: { ids.contains($0.id) }) {
            if let edit = sourceCommands(source)[.edit], edit.enabled { edit.perform() }
            else if !source.rows.isEmpty { expanded(source.id).wrappedValue.toggle() }
            return
        }
        if let node = rows.first(where: { ids.contains($0.id) })?.record { open(node) }
    }

    /// ⌫ runs the menu's delete, with its confirmation (3.4).
    private func deleteSelected(_ rows: [NodeRow]) {
        let targets = rows.filter { selection.contains($0.id) }.map(\.record)
        if targets.count == 1, let delete = rowCommands(targets)[.delete], delete.enabled { delete.perform() }
    }

    /// 编辑 → 拷贝: each selected node's share link, one a line; a node without one (a
    /// subscription's, or one a link cannot fully say) by its name.
    private func copied(_ rows: [NodeRow]) -> String? {
        let records = rows.filter { selection.contains($0.id) }.map(\.record)
        return records.isEmpty ? nil : records.map { record in record.line.flatMap(core.shareLink) ?? record.name }.joined(separator: "\n")
    }

    /// Opens the row's source if it is folded, then scrolls to the row.
    private func show(_ row: NodeRow, in sections: [NodeTableSection]) {
        if let section = sections.first(where: { $0.rows.contains { $0.id == row.id } }) { expanded(section.id).wrappedValue = true }
        scrollTarget = row.id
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

    private var folded: Binding<Set<String>> {
        Binding(get: { Set(collapsed.split(separator: "\n").map(String.init)) }, set: { collapsed = $0.sorted().joined(separator: "\n") })
    }

    private func expanded(_ id: String) -> Binding<Bool> {
        Binding(get: { !collapsed.split(separator: "\n").contains(Substring(id)) },
                set: { open in
                    var set = collapsed.split(separator: "\n").map(String.init).filter { $0 != id }
                    if !open { set.append(id) }
                    collapsed = set.joined(separator: "\n")
                })
    }

    /// Why the table is empty, in the system's empty view.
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

    /// Beside the page's title: what is going on (testing, reading, a failed read, the core not
    /// running), and the count with its exceptions, which a test of many replaces by its progress.
    private func status(rows: [NodeRow], total: Int) -> some View {
        let counts = NodeVerdicts(rows.filter { !$0.record.isSubscription && PolicyRows.isMeasurable($0.record.reference) }.map(\.latency))
        let count = rows.count == total ? L("\(DisplayFormat.count(total)) 个节点")
            : L("显示 \(DisplayFormat.count(rows.count)) / \(DisplayFormat.count(total)) 个节点")
        // Only the exceptions, each a whole phrase for translation (9.2 5).
        let failed = counts.failed > 0 ? L("\(DisplayFormat.count(counts.failed)) 个失败") : nil
        let untested = counts.untested > 0 ? L("\(DisplayFormat.count(counts.untested)) 个未测试") : nil
        return HStack(spacing: 12) {
            HStack(spacing: 8) {
                if let progress = core.nodeTestProgress {
                    ThemeBar(fraction: Double(progress.done) / Double(max(1, progress.total)), fill: AccentRole.progress.color).frame(width: 96)
                    Text(verbatim: L("正在测试延迟 \(DisplayFormat.count(progress.done))/\(DisplayFormat.count(progress.total))"))
                } else if !core.testingNodes.isEmpty {
                    ProgressView().controlSize(.mini)
                    Text(L("正在测试延迟"))
                } else if core.loadingCatalog || core.updatingSubscriptions {
                    ProgressView().controlSize(.mini)
                    Text(L("正在读取订阅节点"))
                } else if let failure = loadError ?? core.catalogError {
                    // Always visible here, also when the empty view leads with adding nodes.
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Verdict.problem.fill)
                    Text(verbatim: privacy.redact(core.catalogFailureText(failure))).appHelp(failure)
                } else if let absence = core.coreAbsence {
                    CoreAbsenceStatus(absence: absence, starting: core.state == .starting)
                }
            }
            .lineLimit(1)
            if core.nodeTestProgress == nil, total > 0 {
                // Narrow: what is going on gives way first, then the total; the exceptions stay.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text(verbatim: count)
                        if let failed { Text(verbatim: failed).foregroundStyle(Verdict.problem.latencyColor) }
                        if let untested { Text(verbatim: untested) }
                    }
                    HStack(spacing: 12) {
                        if let failed { Text(verbatim: failed).foregroundStyle(Verdict.problem.latencyColor) }
                        if let untested { Text(verbatim: untested) }
                    }
                }
                .lineLimit(1).layoutPriority(1)
                .appHelp(L("双击或按 Return 查看或编辑，右键测试延迟、用于策略组或设为全局出口"))
            }
        }
        .font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit()
        .accessibilityElement(children: .combine)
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
        // Several nodes: the commands of one node are listed, disabled, saying why.
        guard nodes.count == 1, let node = nodes.first else {
            let one = L("（只对单个节点）")
            for command in [AppCommand.edit, .showDetails, .useInGroup, .setGlobalExit, .copyServer, .rename] {
                set.set(command, enabled: false, title: L(command.title).replacingOccurrences(of: "…", with: "") + one) {}
            }
            set.set(.delete, enabled: false, title: L("删除节点") + one) {}
            return set
        }
        // Editing where there is an editor (a chain, an external program); every node's details
        // are the inspector's (the details sheet is gone).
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

    /// The main menu's: adding, and the selected node's edit, group and global exit;
    /// 编辑 → 拷贝 and 删除 are the table's own copy and delete.
    private func pageCommands(_ rows: [NodeRow]) -> CommandSet {
        let targets = rows.filter { selection.contains($0.id) }.map(\.record)
        guard !targets.isEmpty else { return addCommands }
        var set = rowCommands(targets)
        // The main menu's 编辑… carries Return: on a node with no editor it shows the details,
        // as Return in the table does, so the key means one thing.
        if targets.count == 1, let node = targets.first, set[.edit]?.enabled != true {
            set.set(.edit, title: L("查看详情")) { showDetails(node) }
        }
        set[.delete] = nil
        return addCommands.merging(set)
    }

    /// What a source header's menu does: test its nodes, show it alone, and for a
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
        // This subscription alone (`POST /v1/subscriptions/update?name=`: the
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

    /// Double-click and Return on a node: its editor when it has one, else its details in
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

/// When the page reads the nodes' last day again (`NodeDayHistory`).
private struct HistoryKey: Equatable {
    let active: Bool, running: Bool
    let revision: Int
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
    /// With nothing selected: every node in short.
    var overview = NodesOverview()
    /// Shows a node of the overview in the table.
    @ObservationIgnored var open: (String) -> Void = { _ in }
}
