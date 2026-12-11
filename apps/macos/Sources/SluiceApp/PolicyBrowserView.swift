import SluiceMenuKit
import SwiftUI

/// One row of the policy table: a group, or one member of a group (design-system.md 7.3).
struct PolicyRow: Identifiable {
    let id: String
    /// The group this row is, or the group the member belongs to.
    let group: PolicyGroup
    /// The member; nil for the group's own row.
    let option: GroupOption?
    /// The place in the profile (a group) or in its group (a member, the order a fallback
    /// group tries them).
    let place: Int
    let name: String
    /// The member when it is itself a group (a nested group).
    let nested: PolicyGroup?
    /// What the row leads to now: a group's chosen member, followed through nested groups.
    let latency: Int?
    let testing: Bool
    var members: [PolicyRow] = []

    var isGroup: Bool { option == nil }
    /// Measured fastest first, then not measured, then failed (as the nodes table).
    var latencyKey: Int {
        guard let latency else { return 1_000_000 }
        return latency < 0 ? 2_000_000 : latency
    }
    static func groupID(_ name: String) -> String { "g:" + name }
}

/// The rows of the policy table, from the core's groups: a pure function so the latency a
/// group leads to and what a search keeps are testable (design-system.md 4.8).
enum PolicyRows {
    /// The latency `name` leads to: a node's own, or for a group the one its choice leads to.
    /// REJECT goes nowhere: it has no latency to measure, so it is neither 未测试 nor 超时 in a
    /// group's counts (a group of DIRECT and REJECT read "未测试 2 个"). DIRECT is measured like
    /// any node and shows its real result.
    static func isMeasurable(_ name: String) -> Bool { name != "REJECT" }

    /// The reading of a member or group: the shared node lookup (`PolicyLatencyLookup.latency`),
    /// the same figure the nodes page and the status menu show.
    static func latency(of name: String, lookup: PolicyLatencyLookup) -> Int? { lookup.latency(name) }

    static func make(_ groups: [PolicyGroup], query: String, sort: [KeyPathComparator<PolicyRow>],
                     lookup: PolicyLatencyLookup, testingGroups: Set<String>, testingNodes: Set<String>) -> [PolicyRow] {
        let byName = Dictionary(groups.map { ($0.group, $0) }, uniquingKeysWith: { first, _ in first })
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ name: String) -> Bool { query.isEmpty || subscriptionNodeLabel(name).localizedCaseInsensitiveContains(query) }
        return groups.enumerated().compactMap { index, group in
            let groupMatches = matches(group.group)
            let testingGroup = testingGroups.contains(group.group)
            let members = group.options.enumerated().compactMap { place, option -> PolicyRow? in
                guard groupMatches || matches(option.name) else { return nil }
                let nested = byName[option.name]
                return PolicyRow(id: "m:\(group.group)\n\(option.name)", group: group, option: option, place: place + 1,
                                 name: subscriptionShortLabel(option.name), nested: nested,
                                 latency: latency(of: option.name, lookup: lookup),
                                 testing: testingGroup || testingNodes.contains(option.name) || nested.map { testingGroups.contains($0.group) } == true)
            }
            guard groupMatches || !members.isEmpty else { return nil }
            return PolicyRow(id: PolicyRow.groupID(group.group), group: group, option: nil, place: index + 1,
                             name: subscriptionShortLabel(group.group), nested: nil,
                             latency: latency(of: group.group, lookup: lookup),
                             testing: testingGroup || testingNodes.contains(group.selected),
                             members: members.sorted(using: sort))
        }
    }
}

struct PolicyView: View {
    @Environment(Core.self) var core
    @ObservedObject var draft: ConfigDraft
    @State private var filter = ""
    @Environment(\.openWindow) private var openWindow
    @State private var text = ""
    @State private var document = StructuredConfig("")
    /// The one sheet the page shows, if any: the editor or a group's references. One `.sheet` for
    /// both (two sheet modifiers on one view are a known SwiftUI conflict: a sheet left marked
    /// shown blocked every other, and nothing opened until the app restarted, 12-10 in the VM).
    @State private var sheet: PolicySheet?
    private var editing: PolicyEditRequest? {
        get { if case .edit(let request) = sheet { request } else { nil } }
        nonmutating set { sheet = newValue.map(PolicySheet.edit) }
    }
    private var reference: PolicyReferenceRequest? {
        get { if case .references(let request) = sheet { request } else { nil } }
        nonmutating set { sheet = newValue.map(PolicySheet.references) }
    }
    /// Groups opened in the table (their members shown).
    @State private var expandedGroups: Set<String> = []
    /// The section of groups no rule uses: closed until opened.
    @State private var showUnused = false
    @State private var selection: String?
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    /// Whether people left the window's inspector open on this page.
    @AppStorage("policy.inspector") private var showInspector = true
    /// What the window's inspector shows for this page (`PolicyInspectorPane` reads it).
    @State private var inspection = PolicyInspection()
    @State private var scrollTarget: String?
    @State private var sortOrder = [KeyPathComparator(\PolicyRow.place)]
    /// The columns people chose from the header menu, their order and widths (9.2).
    @AppStorage("policy.columns") private var savedColumns = Data()
    @AppStorage("policy.columns.width") private var savedColumnsWidth = 0.0
    @State private var fitted: Set<String> = []
    @State private var tableWidth: CGFloat = 0
    @State private var nameWidth: CGFloat = 220
    @State private var currentWidth: CGFloat = 170
    @State private var settling = false
    /// Bumped to build the table again from the ideal widths (`dropStaleWidths`).
    @State private var tableGeneration = 0
    /// Visual review only: the groups shown open and the row shown selected.
    var previewExpanded: Set<String> = []
    var previewSelection: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var organization: PolicyOrganization {
        PolicyOrganization(document: document, groups: core.policyGroups)
    }

    var body: some View {
        let organization = organization
        let rows = PolicyRows.make(core.strategyGroups, query: filter, sort: sortOrder, lookup: core.latencyLookup,
                                   testingGroups: core.testingGroups, testingNodes: core.testingNodes)
        let used = rows.filter { !organization.isUnused($0.group.group) }
        let unused = rows.filter { organization.isUnused($0.group.group) }
        VStack(spacing: 0) {
            route(organization)
            Divider()
            VStack(spacing: 0) {
                // Built once its width is known, with only the columns that fit (9.2 table pages).
                Group {
                    if tableWidth > 0 { policyTable(used: used, unused: unused, organization: organization) } else { Color.clear }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The first width, before the table is built: widths it recorded at another width
                // are dropped now, not 400 ms later. Built from widths saved in a wider window, the
                // columns overflowed (延迟 past the right edge at 620 pt) until that rebuild; hiding
                // the server column used to reset them first and hid this.
                .onTableWidthChange { width in
                    let first = tableWidth == 0
                    tableWidth = width
                    if first { dropStaleWidths() }
                    refit()
                }
                // Once the width has settled: widths the table recorded at another width are rebuilt.
                .task(id: tableWidth) { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { dropStaleWidths() } }
                .onChange(of: savedColumns) { refit() }
                .onChange(of: hasSources) { refit() }
                .onChange(of: Self.longestName(rows), initial: true) { _, width in
                    DispatchQueue.main.async { nameWidth = width; refit() }
                }
                .onChange(of: Self.longestCurrent(rows), initial: true) { _, width in
                    DispatchQueue.main.async { currentWidth = width; refit() }
                }
                Divider()
                footer(rows: rows, all: filter.isEmpty ? rows : PolicyRows.make(core.strategyGroups, query: "", sort: sortOrder,
                                                                                 lookup: core.latencyLookup, testingGroups: core.testingGroups,
                                                                                 testingNodes: core.testingNodes))
            }
        }
        .paneHeader {
            // The title alone; the actions are the window's toolbar items, as Finder's; the
            // outbound mode is the route's first step on the page (docs/design-system.md 7.3).
            PaneHeader(title: "策略", inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
        .onPageVisibility { if $0 { refreshText() } }
        // The selected group or member in the window's inspector: one view for as long as the
        // page shows, only its data changes (a new view resizes the column, see the nodes page).
        .onChange(of: PolicyInspectorKey(active: pageActive, selection: selection, groups: core.strategyGroups.count), initial: true) { _, key in
            guard let inspector = windowInspector else { return }
            guard key.active else { inspector.detach("policy"); return }
            if inspector.owner != "policy" {
                inspector.attach("policy", shown: showInspector, help: "在右侧显示选中策略组或成员的详情") { showInspector = $0 }
                inspector.show("policy", PolicyInspectorPane(model: inspection))
            }
            let row = key.selection.flatMap { find($0, in: rows) }
            inspection.group = row?.isGroup == true ? row?.group.group : (row?.nested?.group)
            inspection.member = row?.isGroup == false && row?.nested == nil ? row?.option?.name : nil
            inspection.memberGroup = inspection.member == nil ? nil : row?.group.group
            inspection.usage = inspection.group.map { organization.referenceList(of: $0) } ?? ""
            inspection.groupCommands = (row.flatMap { $0.isGroup ? $0.group : $0.nested }).map { groupCommands($0, organization: organization) }
            inspection.memberCommands = row.flatMap { $0.isGroup ? nil : memberCommands($0) }
        }
        // A search that hides the selected row clears the selection: the inspector showed a row
        // that was no longer in the table.
        .onChange(of: filter) {
            if let selected = selection, find(selected, in: rows) == nil { selection = nil }
        }
        // 文件 → 新建, and the main menu's commands on the selected group or member (3.4).
        .escapeClearsSelection(selection != nil) { selection = nil }
        .focusedSceneValue(\.pageCommands, pageCommands(rows, organization: organization))
        .onChange(of: core.requestedPageAction, initial: true) { _, action in
            guard action == .newGroup else { return }
            core.requestedPageAction = nil
            edit(nil)
        }
        // A node inspector's 所属策略组 link: the group selected here.
        .onChange(of: core.requestedPolicyGroup, initial: true) { _, name in
            guard let name else { return }
            core.requestedPolicyGroup = nil
            reveal(name)
        }
        .onChange(of: core.requestedGroupEdit, initial: true) { _, name in
            guard let name else { return }
            core.requestedGroupEdit = nil
            editGroup(named: name)
        }
        .onChange(of: core.strategyGroups.isEmpty, initial: true) { _, empty in
            guard !empty else { return }
            if !previewExpanded.isEmpty { expandedGroups = previewExpanded }
            if let previewSelection { selection = previewSelection }
        }
        .task(id: "\(core.configPath)|\(core.state == .running)") {
            refreshText()
            if core.state != .running { await core.loadNodeCatalog() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshText() }
        .onChange(of: core.reloading) { _, busy in if !busy { refreshText() } }
        .sheet(item: $sheet, onDismiss: refreshText) { sheet in
            switch sheet {
            case .edit(let request): PolicyGroupSaveSheet(request: request)
            case .references(let request): PolicyReferencesSheet(request: request)
            }
        }
    }

    // MARK: route

    /// The route the traffic no rule claims takes, as one line: the outbound mode (a system pop-up
    /// button, the route's first step), then each group to the node it ends at, with its
    /// latency. A group in it selects its row; the middle folds to "…" on a narrow page.
    private func route(_ organization: PolicyOrganization) -> some View {
        let mode = OutboundMode(rawValue: core.mode) ?? .rule
        let global = core.menuGlobalRoute
        let path = organization.outboundPath(mode: mode, globalSelection: global.selected)
        // In global mode the first step is the pop-up of global choices.
        let steps = mode == .global ? Array(path.dropFirst()) : path
        let running = core.state == .running
        return HStack(spacing: DS.inline) {
            Picker("出站模式", selection: Binding(get: { mode }, set: { core.setMode($0.rawValue) })) {
                ForEach(OutboundMode.allCases) { Text(LocalizedStringKey($0.title)).tag($0) }
            }
            .pickerStyle(.menu).tint(nil).labelsHidden().fixedSize()
            // Neutral like every control (6.1 2): the window's accent would tint the pop-up.
            .tint(Color(nsColor: .labelColor))
            .disabled(!running || !core.canChangeRouting)
            .actionHelp("出站模式", detail: !running ? "启动内核后可切换出站模式"
                        : mode == .direct ? "直接连接模式不经过策略组"
                        : mode == .global ? "所有流量经所选全局出口" : "未命中专用规则的流量使用默认出口")
            if mode == .global {
                separator
                // A menu sized to the choice in use: a pop-up button is as wide as its longest
                // item, and global choices include every node (seen in the test VM).
                Menu {
                    Picker("全局出口", selection: Binding(get: { global.selected }, set: { core.selectGlobal($0) })) {
                        ForEach(global.options, id: \.self) { Text(verbatim: MenuPolicyPresentation.optionLabel($0)).tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                } label: {
                    Text(verbatim: MenuPolicyPresentation.optionLabel(global.selected)).lineLimit(1)
                }
                .menuStyle(.button).fixedSize()
                .tint(Color(nsColor: .labelColor))
                .disabled(!running || !core.canChangeRouting)
                .actionHelp("全局出口", detail: "全局模式下所有流量经过的策略组或节点")
            }
            ViewThatFits(in: .horizontal) {
                routeSteps(steps, folded: false)
                routeSteps(steps, folded: true)
            }
            Spacer(minLength: 0)
        }
        .font(DS.body)
        .padding(.horizontal, DS.gutter).padding(.vertical, DS.inline)
    }

    private var separator: some View {
        Text(verbatim: "›").foregroundStyle(DS.ink3).accessibilityHidden(true)
    }

    /// The groups and the node after the mode; folded, only the last group and the node, the
    /// whole route in the help of the "…".
    private func routeSteps(_ steps: [String], folded: Bool) -> some View {
        let shown = folded && steps.count > 2 ? Array(steps.suffix(2)) : steps
        let groups = Set(core.strategyGroups.map(\.group))
        return HStack(spacing: DS.inline) {
            if folded && steps.count > 2 {
                separator
                Text(verbatim: "…").foregroundStyle(DS.ink2)
                    .appHelp(steps.map(subscriptionNodeLabel).joined(separator: " › "))
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { index, step in
                separator
                if groups.contains(step) {
                    Button { reveal(step) } label: { Text(verbatim: subscriptionShortLabel(step)).lineLimit(1) }
                        .buttonStyle(.plain).foregroundStyle(DS.ink)
                        .appHelp(L("在表格中显示 \(subscriptionNodeLabel(step))"))
                } else {
                    Text(verbatim: subscriptionShortLabel(step)).foregroundStyle(DS.ink).lineLimit(1)
                        .appHelp(subscriptionNodeLabel(step))
                }
                if index == shown.count - 1, !groups.contains(step), step != "DIRECT" {
                    LatencyCell(milliseconds: PolicyRows.latency(of: step, lookup: core.latencyLookup),
                                testing: core.isTesting(node: step))
                }
            }
        }
        .fixedSize()
    }

    // MARK: table

    /// Whether some group comes from a template or source: only then is 来源 offered.
    private var hasSources: Bool { core.strategyGroups.contains { PolicyOrganization.importedSource(of: $0.group) != nil } }

    /// The columns (design-system.md 5, 7.2): what choosing and comparing need, nothing the nodes
    /// page owns. This page answers "which node does each group use now, and is it fast": the
    /// name, the current choice and the latency, none of which hides. A node's server, protocol
    /// and transport are the nodes page's (“在节点页查看”); the server column here repeated them.
    private var columns: TableColumnFit {
        TableColumnFit(columns: [
            .init(id: "name", ideal: nameWidth),
            .init(id: "current", ideal: currentWidth),
            .init(id: "latency", ideal: 88),
        ])
    }

    /// The widest current choice, so a node's name is not cut (6.7 rule 1) while there is room.
    static func longestCurrent(_ rows: [PolicyRow]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = rows.lazy.map { ($0.group.selected.isEmpty ? "" : subscriptionShortLabel($0.group.selected)) as NSString }
            .map { $0.size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(300, max(120, (widest + 48).rounded(.up)))
    }

    /// The widest name in the table's font, with the room its icon, check and indent take (the
    /// name is the outline column, the first: the system puts the disclosure and indent there).
    static func longestName(_ rows: [PolicyRow]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        // A group's row is its name and its description ("手动选择 · 3 个 · 默认出口"): measured by
        // the name alone, the table thought the server column fitted, kept it, and the row then
        // dropped its description at the default width.
        let groupRows = rows.map { $0.name + "  " + L(PolicyGroupKind.label($0.group.type)) + " · " + L("\(DisplayFormat.count($0.group.options.count)) 个") + " · " + L("默认出口") }
        let names = groupRows + rows.flatMap { $0.members.map(\.name) }
        let widest = names.lazy.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        // At most 380: beyond that the row's description gives way (whole), then the name from
        // the middle, not the current choice beside it.
        return min(380, max(160, (widest + 60).rounded(.up)))
    }

    private var fittedColumns: FittedColumns<PolicyRow> {
        FittedColumns(stored: FittedColumns.decode(savedColumns), fitted: fitted)
    }
    private var columnCustomization: Binding<TableColumnCustomization<PolicyRow>> {
        Binding(get: { fittedColumns.shown },
                set: { if !settling { savedColumns = FittedColumns.encode(fittedColumns.receiving($0)); savedColumnsWidth = tableWidth } })
    }
    /// Widths recorded at another table width (another window size, the sidebar shown or not)
    /// no longer fill it: the table is built from the ideal widths instead (`FittedColumns.isStale`).
    private func dropStaleWidths() {
        guard tableWidth > 0, FittedColumns<PolicyRow>.isStale(recordedAt: savedColumnsWidth, width: tableWidth) else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(FittedColumns<PolicyRow>.decode(savedColumns), ids: columns.columns.map(\.id)))
        savedColumnsWidth = tableWidth
        tableGeneration += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }
    private func refit() {
        guard tableWidth > 0 else { return }
        let stored = FittedColumns<PolicyRow>.decode(savedColumns)
        let next = columns.hidden(width: tableWidth) { stored[visibility: $0] }
        guard next != fitted else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(stored, ids: columns.columns.map(\.id)))
        fitted = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }

    private func policyTable(used: [PolicyRow], unused: [PolicyRow], organization: PolicyOrganization) -> some View {
        let all = used + unused
        let catalog = core.nodeRecords
        return ScrollViewReader { proxy in
            Table(of: PolicyRow.self, selection: $selection, sortOrder: $sortOrder, columnCustomization: columnCustomization) {
                TableColumn("名称", value: \.name, comparator: .localizedStandard) { (row: PolicyRow) in
                    if row.isGroup {
                        PolicyGroupCell(row: row, usage: organization.usageText(of: row.group.group), isDefault: organization.isDefault(row.group.group),
                                        problem: row.group.problem(definition: core.groupDefinitions[row.group.group], subscriptions: core.subscriptions))
                    }
                    else { PolicyMemberCell(row: row, node: catalog[row.option?.name ?? ""]) }
                }
                .width(min: 140, ideal: fittedColumns.filling("name", in: columns, width: tableWidth)).customizationID("name").disabledCustomizationBehavior(.visibility)
                TableColumn("当前") { (row: PolicyRow) in
                    PolicyCurrentCell(core: core, row: row)
                }
                // Its minimum follows its widest node name (capped): when the table narrows (the
                // inspector opened), the system shrinks every column, and node names were cut.
                .width(min: min(currentWidth, 220), ideal: currentWidth, max: 320).customizationID("current")
                TableColumn("延迟", value: \.latencyKey) { (row: PolicyRow) in
                    if row.isGroup && row.group.type == "load-balance" {
                        Text(verbatim: DisplayFormat.none).cellForeground(DS.ink3)
                    } else {
                        LatencyCell(milliseconds: row.latency, testing: row.testing)
                    }
                }
                .width(min: 76, ideal: 88, max: 120).alignment(.trailing)
                .customizationID("latency").disabledCustomizationBehavior(.visibility)
            } rows: {
                ForEach(used) { row in
                    DisclosureTableRow(row, isExpanded: expanded(row.group.group)) {
                        ForEach(row.members) { TableRow($0) }
                    }
                }
                if !unused.isEmpty {
                    // The system's collapsible section (7.3). Its rows sit one outline level in, as
                    // in any macOS outline table with sections: kept (12-11: a hand-made header
                    // to avoid it still indented, and left an empty row under it).
                    Section(isExpanded: Binding(get: { showUnused || !filter.isEmpty }, set: { showUnused = $0 })) {
                        ForEach(unused) { row in
                            DisclosureTableRow(row, isExpanded: expanded(row.group.group)) {
                                ForEach(row.members) { TableRow($0) }
                            }
                        }
                    } header: {
                        Text(verbatim: L("未被规则引用的组 · \(DisplayFormat.count(unused.count))"))
                    }
                }
            }
            .font(DS.body).alternatingRowBackgrounds(all.isEmpty ? .disabled : .enabled)
            // The base row height is a group's, so its disclosure triangle stays centred; member
            // rows are taller (`DS.tableRowHeight`), as nodes on the nodes page.
            .environment(\.defaultMinListRowHeight, DS.tableRowHeight)
            // A new set of fitted columns builds a new table (see `DashboardRequestsView.table`).
            .id(TableIdentity(fitted: fitted, generation: tableGeneration))
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first, let row = find(id, in: all) {
                    if row.isGroup {
                        ContextCommands(Self.groupMenu, groupCommands(row.group, organization: organization))
                    } else {
                        ContextCommands(Self.memberMenu, memberCommands(row))
                    }
                } else {
                    ContextCommands([.command(.newGroup)], .one(.newGroup) { edit(nil) })
                }
            } primaryAction: { ids in
                guard let id = ids.first, let row = find(id, in: all) else { return }
                primary(row, organization: organization)
            }
            .onDeleteCommand {
                guard let id = selection, let row = find(id, in: all), row.isGroup else { return }
                groupCommands(row.group, organization: organization)[.delete]?.perform()
            }
            // 编辑 → 拷贝: the selected group's or member's name.
            .onCopyCommand {
                guard let id = selection, let row = find(id, in: all) else { return [] }
                return [NSItemProvider(object: subscriptionNodeLabel(row.option?.name ?? row.group.group) as NSString)]
            }
            .appHelp(L("双击编辑策略组，或在手动选择组中切换到此节点；右键查看更多操作"))
            .overlay {
                if all.isEmpty { emptyState.transition(.opacity) }
            }
            .animation(DS.highlight, value: core.strategyGroups.isEmpty)
            .onChange(of: scrollTarget) { _, id in
                guard let id else { return }
                DispatchQueue.main.async {
                    withAnimation(reduceMotion ? nil : DS.spring) { proxy.scrollTo(id, anchor: .center) }
                    scrollTarget = nil
                }
            }
        }
    }

    private func find(_ id: String, in rows: [PolicyRow]) -> PolicyRow? {
        for row in rows {
            if row.id == id { return row }
            if let member = row.members.first(where: { $0.id == id }) { return member }
        }
        return nil
    }

    private func expanded(_ name: String) -> Binding<Bool> {
        Binding(get: { expandedGroups.contains(name) || !filter.isEmpty },
                set: { if $0 { expandedGroups.insert(name) } else { expandedGroups.remove(name) } })
    }

    /// Selects a group's row and scrolls to it (a step of the route).
    private func reveal(_ group: String) {
        filter = ""
        if organization.isUnused(group) { showUnused = true }
        selection = PolicyRow.groupID(group)
        scrollTarget = PolicyRow.groupID(group)
    }

    /// Double-click and Return: a member of a manual group of a running core is chosen; a group
    /// this profile owns opens its editor; another opens or closes.
    private func primary(_ row: PolicyRow, organization: PolicyOrganization) {
        if let option = row.option {
            guard row.group.isSelectable, row.group.selected != option.name else { return }
            core.select(group: row.group.group, option: option.name)
        } else if organization.source(of: row.group.group) == nil, core.canChangeProfile {
            edit(row.group)
        } else {
            expanded(row.group.group).wrappedValue.toggle()
        }
    }

    /// Why the table is empty, in the system's empty view (9.2 table pages, 11).
    @ViewBuilder private var emptyState: some View {
        if core.loadingCatalog && core.strategyGroups.isEmpty {
            ContentUnavailableView {
                Label { Text(L("正在载入策略组")) } icon: { ProgressView().controlSize(.large) }
            }
        } else if core.strategyGroups.isEmpty, let failure = core.catalogError {
            ContentUnavailableView {
                Label(L("无法读取策略组"), systemImage: "exclamationmark.triangle")
            } description: {
                // No group at all and an error: the profile itself could not be read. When the core
                // did not classify why (a group naming a policy that does not exist comes as the
                // generic `failed`), say that much; its own words are behind 拷贝详情 and on hover.
                let notice = core.catalogFailureNotice(failure)
                Text(verbatim: notice.code == .failed ? L("配置无法读取，原因见详情") : notice.title)
            } actions: {
                Button(L("重试")) { Task { await core.loadNodeCatalog(force: true) } }.glassButton()
                // The core's words, without its machine line (`@problem {…}`).
                Button(L("拷贝详情")) { copyText(readableNodeReferences(in: Self.peopleLines(failure))) }.glassButton()
            }
            .appHelp(Self.peopleLines(failure))
        } else if core.strategyGroups.isEmpty {
            ContentUnavailableView {
                Label(L("暂无策略组"), systemImage: "square.stack")
            } description: {
                Text(L("策略组决定规则分配的流量使用哪个节点"))
            } actions: {
                Button { edit(nil) } label: { CommandLabel(.newGroup) }.glassButton().disabled(!core.canChangeProfile)
            }
        } else {
            ContentUnavailableView {
                Label(L("暂无匹配的策略组"), systemImage: "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除搜索"))
            } actions: {
                Button(L("清除搜索")) { filter = "" }.glassButton()
            }
        }
    }

    /// The core's failure text for people: without its machine line (`@problem {…}`), which the
    /// app reads and people should not see.
    static func peopleLines(_ failure: String) -> String {
        failure.split(separator: "\n").filter { !$0.hasPrefix(CoreProblem.fatalPrefix) }.joined(separator: "\n")
    }

    /// The status line, as Activity Monitor's: the count and the groups whose node does not
    /// answer on the right, what is going on on the left (design-system.md 7.2 5).
    /// `all`: every group, whatever the search shows: the groups that time out are a fact of the
    /// profile, not of the search (it disappeared while searching).
    private func footer(rows: [PolicyRow], all: [PolicyRow]) -> some View {
        let total = core.strategyGroups.count
        var shown = rows.count == total || filter.isEmpty ? L("\(DisplayFormat.count(total)) 个策略组")
            : L("显示 \(DisplayFormat.count(rows.count)) / \(DisplayFormat.count(total)) 个策略组")
        let failing = all.filter { $0.group.type != "load-balance" && ($0.latency ?? 0) < 0 }.count
        if failing > 0 { shown += " · " + L("\(DisplayFormat.count(failing)) 个组当前节点超时") }
        return HStack(spacing: DS.inline) {
            if !core.testingGroups.isEmpty || !core.testingNodes.isEmpty {
                ProgressView().controlSize(.mini)
                Text(L("正在测试延迟"))
            } else if core.loadingCatalog {
                ProgressView().controlSize(.mini)
                Text(L("正在读取策略组"))
            } else if let failure = core.catalogError, total > 0 {
                Circle().fill(Verdict.problem.color).frame(width: 6, height: 6)
                Text(verbatim: Localization.sentence(core.catalogFailureText(failure))).lineLimit(1).appHelp(Self.peopleLines(failure))
            }
            Spacer()
            Text(verbatim: shown).monospacedDigit().lineLimit(1)
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, finderStyle ? DS.gutter : 12).frame(height: DashboardRequestsView.edgeHeight)
    }

    // MARK: toolbar

    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// The search field shortens on a narrow page (measured in the running window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 570, withText: 670)

    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        // The outbound mode is the first step of the route on the page; occasional views go
        // into 更多, so the toolbar holds three actions at most (docs/design-system.md 7.1).
        PageItem("policy.test") { TestAllLatencyButton(help: "测试当前配置的所有策略组", toolbar: true) }
        PageItem("policy.new") {
            Button { edit(nil) } label: { CommandLabel(.newGroup) }
                .disabled(!core.canChangeProfile)
                .actionHelp(AppCommand.newGroup.shortTitle, detail: "创建策略组并选择节点与出站方式")
        }
        PageItem("policy.more") {
            Menu {
                Button { openWindow(id: "policy-flow") } label: { CommandLabel(.policyFlow) }
            } label: { Label("更多", systemImage: "ellipsis") }
            .toolbarMenu(indicator: false)
            .actionHelp("更多", detail: "规则、策略组和节点之间的引用关系")
        }
        PageSearch(id: "policy", prompt: "节点或策略组", text: $filter,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }

    private var finderStyle: Bool { true }

    // MARK: commands

    static let groupMenu: [CommandEntry] = [
        .command(.selectNode), .command(.testLatency), .separator,
        .command(.edit), .command(.duplicateGroup), .command(.overrideGroup), .command(.setDefaultExit), .command(.relatedRule), .separator,
        .command(.groupReferences), .command(.copyName), .separator,
        .command(.delete),
    ]
    /// A member is chosen, tested and copied here; what the node is (server, protocol, transport)
    /// is on the nodes page, one command away.
    static let memberMenu: [CommandEntry] = [.command(.useInGroup), .command(.testLatency), .command(.edit), .separator, .command(.showInNodes), .command(.copyName)]

    /// What a group's menu does: choose and test (`Core.groupCommands`), then what this profile
    /// can do with it — edit and delete its own, copy or override a template's.
    private func groupCommands(_ group: PolicyGroup, organization: PolicyOrganization) -> CommandSet {
        var set = core.groupCommands(group)
        let owned = organization.source(of: group.group) == nil
        let followed = ProfileKind.of(text).followed
        let canChange = core.canChangeProfile
        if owned {
            set.set(.edit, enabled: canChange) { edit(group) }
            let blocked = PolicyChanges.namesInUse(in: text).contains(group.group)
            set.set(.delete, enabled: canChange && !blocked, title: L(blocked ? "删除策略组（仍被规则或其他策略组使用）" : "删除策略组"),
                    confirm: .alert(.init(title: String(format: L("删除策略组「%@」"), subscriptionNodeLabel(group.group)),
                                          message: L("将从当前配置中移除此策略组。可通过“编辑 > 撤销”恢复"), button: L("删除")))) { delete(group) }
        } else {
            // Shown, not left out: a template's or an import's group is deleted where it comes from.
            set.set(.delete, enabled: false, title: L("删除策略组（来自模板或订阅，需在来源中删除）")) {}
            set.set(.duplicateGroup, enabled: canChange) { copy(group) }
            if PolicyOrganization.importedSource(of: group.group).map({ followed.contains($0) }) == true {
                set.set(.overrideGroup, enabled: canChange) { override(group) }
            }
        }
        if organization.defaultPolicy != group.group {
            set.set(.setDefaultExit, enabled: canChange) { makeDefault(group) }
        }
        set.set(.relatedRule, enabled: canChange) { references(group, link: true) }
        set.set(.groupReferences) { references(group, link: false) }
        set.set(.copyName) { copyText(subscriptionNodeLabel(group.group)) }
        return set
    }

    /// What a member's menu does: choose it in the manual groups that list it (the nodes page's
    /// 用于策略组 ▸), test it, copy its name.
    private func memberCommands(_ row: PolicyRow) -> CommandSet {
        guard let option = row.option else { return CommandSet() }
        var set = CommandSet()
        let groups = core.groups.filter { $0.isSelectable && $0.options.contains { $0.name == option.name } }
        if core.state == .running, !groups.isEmpty {
            set.set(.useInGroup, enabled: core.canChangeRouting && !core.reloading && !core.restarting, choices: groups.map { group in
                CommandChoice(title: subscriptionNodeLabel(group.group), checked: group.selected == option.name) {
                    core.select(group: group.group, option: option.name)
                }
            })
        }
        if let nested = row.nested {
            set.set(.testLatency, enabled: core.canTestNodes && core.testingNodes.isEmpty && !core.testingGroups.contains(nested.group)) { core.test(group: nested.group) }
            // A nested group's row offers what its inspector does (编辑…), not less.
            if organization.source(of: nested.group) == nil {
                set.set(.edit, enabled: core.canChangeProfile) { edit(nested) }
            }
        } else {
            set.set(.testLatency, enabled: core.canTestNodes && !core.isTesting(node: option.name)) { core.test(node: option.name) }
        }
        set.set(.copyName) { copyText(subscriptionNodeLabel(option.name)) }
        // A node member's own row on the nodes page, where its details are. Listed for every
        // member (3.4: never left out), disabled with why when the member is not a node there.
        if row.nested != nil {
            set.set(.showInNodes, enabled: false, title: L("在节点页查看（策略组不是节点）")) {}
        } else if let node = core.nodeRecords[option.name] {
            set.set(.showInNodes) { [core] in core.revealNode(node.id) }
        } else {
            set.set(.showInNodes, enabled: false, title: L("在节点页查看（内置出站，不在节点页）")) {}
        }
        return set
    }

    /// The main menu's: 新建, and the selected row's commands (3.4); 编辑 → 拷贝 and 删除 are the
    /// table's own copy and delete.
    private func pageCommands(_ rows: [PolicyRow], organization: PolicyOrganization) -> CommandSet {
        var set = CommandSet()
        set.set(.newGroup, enabled: core.canChangeProfile) { edit(nil) }
        set.set(.newItem, enabled: core.canChangeProfile, title: L(AppCommand.newGroup.title)) { edit(nil) }
        guard let id = selection, let row = find(id, in: rows) else { return set }
        var selected = row.isGroup ? groupCommands(row.group, organization: organization) : memberCommands(row)
        selected[.delete] = nil
        selected[.copyName] = nil
        return set.merging(selected)
    }

    // MARK: actions

    private func refreshText() {
        let fresh = core.readConfig()
        if text != fresh { text = fresh; document = StructuredConfig(fresh) }
        draft.refresh(path: core.configPath, disk: fresh)
    }
    /// Opens the editor for a group named by a notice. A group this profile does not own (a
    /// template's or an import's) has no editor of its own; the page is shown instead.
    private func editGroup(named name: String) {
        let snapshot = core.readConfig()
        guard organization.source(of: name) == nil,
              let original = StructuredConfig(snapshot).groups.first(where: { $0.value.name == name })?.value else { return }
        editing = PolicyEditRequest(path: core.configPath, text: snapshot, group: original, originalName: original.name, knownGroups: core.policyGroups)
    }

    private func edit(_ group: PolicyGroup?) {
        let snapshot = core.readConfig()
        let original = group.flatMap { selected in StructuredConfig(snapshot).groups.first { $0.value.name == selected.group }?.value }
        editing = PolicyEditRequest(path: core.configPath, text: snapshot, group: original ?? StructuredConfig.Group(), originalName: original?.name, knownGroups: core.policyGroups)
    }

    /// A local version under the source group's own name: everything that uses it keeps
    /// doing so, and it survives updates of the source.
    private func override(_ group: PolicyGroup) {
        let snapshot = core.readConfig()
        let org = PolicyOrganization(document: StructuredConfig(snapshot), groups: core.policyGroups)
        editing = PolicyEditRequest(path: core.configPath, text: snapshot, group: org.ownedCopy(of: group, named: group.group), originalName: nil, knownGroups: core.policyGroups)
    }

    private func copy(_ group: PolicyGroup) {
        let snapshot = core.readConfig()
        let org = PolicyOrganization(document: StructuredConfig(snapshot), groups: core.policyGroups)
        let base = subscriptionNodeLabel(group.group).replacingOccurrences(of: " · 策略组", with: "") + " 副本"
        let taken = ConfigText.names(in: snapshot).union(core.policyGroups.map(\.group))
        var name = base; var suffix = 2
        while taken.contains(name) { name = "\(base) \(suffix)"; suffix += 1 }
        editing = PolicyEditRequest(path: core.configPath, text: snapshot, group: org.ownedCopy(of: group, named: name), originalName: nil, knownGroups: core.policyGroups)
    }
    private func delete(_ group: PolicyGroup) {
        let snapshot = core.readConfig(); let path = core.configPath
        Task {
            if let error = await core.deletePolicyGroup(group.group, path: path, expected: snapshot) { core.fail(L("删除策略组"), message: error) }
            if selection == PolicyRow.groupID(group.group) { selection = nil }
            refreshText()
        }
    }
    private func makeDefault(_ group: PolicyGroup) {
        let snapshot = core.readConfig(); let path = core.configPath
        Task {
            if let error = await core.makeDefaultPolicy(group.group, path: path, expected: snapshot) { core.fail(L("设为默认出口"), message: error) }
            refreshText()
        }
    }
    private func references(_ group: PolicyGroup, link: Bool) {
        reference = PolicyReferenceRequest(name: group.group, organization: organization, linkRule: link, path: core.configPath, text: core.readConfig())
    }
}

/// The check on the member a group uses: the accent (a selection mark, 6.4) through the
/// system tint, the selected row's text colour on the selection.
private struct ChosenMark: View {
    let chosen: Bool
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Image(systemName: "checkmark").font(DS.footnote.weight(.semibold))
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(OnSelection.ink(DS.ink, prominence)) : AnyShapeStyle(.tint))
            .opacity(chosen ? 1 : 0)
            .accessibilityHidden(!chosen)
            .accessibilityLabel(L("当前选择"))
    }
}

/// What a group uses now: for a manual group of a running core a borderless system pop-up of
/// its members (the one in use checked by the system), else the name; a nested group member
/// shows what it uses. A load-balance group spreads each connection.
private struct PolicyCurrentCell: View {
    /// Passed in, not read from the environment: the menu's items are hosted outside the window
    /// and have no `Core` there (crashed in the test VM, 2026-12-07).
    let core: Core
    @Environment(\.backgroundProminence) private var prominence
    let row: PolicyRow

    var body: some View {
        if let nested = row.nested {
            Text(verbatim: current(nested)).cellForeground(DS.ink2).lineLimit(1).truncationMode(.tail)
                .appHelp(subscriptionNodeLabel(nested.selected))
        } else if row.isGroup {
            let group = row.group
            if group.isSelectable, core.state == .running, !group.options.isEmpty {
                Menu {
                    Picker(selection: Binding(get: { group.selected }, set: { core.select(group: group.group, option: $0) })) {
                        ForEach(group.options, id: \.name) { option in
                            Text(verbatim: choice(option)).tag(option.name)
                        }
                    } label: { EmptyView() }
                    .pickerStyle(.inline).labelsHidden()
                } label: {
                    Text(verbatim: current(group)).lineLimit(1).truncationMode(.tail)
                }
                .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)
                // A borderless menu, as `SystemGlass`'s: it draws its title in the tint, so the name stays text colour,
                // the selected row's on the selection (6.1 2, 9.2 6).
                .tint(OnSelection.ink(DS.ink, prominence))
                .disabled(!core.canChangeRouting || core.reloading || core.restarting)
                .actionHelp(subscriptionNodeLabel(group.selected), detail: "切换此策略组使用的节点")
            } else {
                Text(verbatim: current(group)).cellForeground(group.selected.isEmpty ? DS.ink3 : DS.ink).lineLimit(1).truncationMode(.tail)
                    .appHelp(group.isSelectable && core.state != .running ? L("启动内核后可切换") : subscriptionNodeLabel(group.selected))
            }
        }
    }

    private func current(_ group: PolicyGroup) -> String {
        if group.type == "load-balance" { return L("按连接分配") }
        return group.selected.isEmpty ? DisplayFormat.none : NodeNames.compact(group.selected, among: group.options.map(\.name))
    }

    /// A menu item: the member and its reading when it has one ("香港 01 · 42 ms"); a nested
    /// group by the node it uses now, as the table reads it (it had no reading here).
    private func choice(_ option: GroupOption) -> String {
        let name = subscriptionShortLabel(option.name)
        guard let latency = PolicyRows.latency(of: option.name, lookup: core.latencyLookup)
        else { return name }
        return name + " · " + LatencyReading(milliseconds: latency).text
    }
}

private enum PolicySheet: Identifiable {
    case edit(PolicyEditRequest)
    case references(PolicyReferenceRequest)
    var id: UUID {
        switch self {
        case .edit(let request): request.id
        case .references(let request): request.id
        }
    }
}

private struct PolicyEditRequest: Identifiable {
    let id = UUID()
    let path: String
    let text: String
    let group: StructuredConfig.Group
    let originalName: String?
    let knownGroups: [PolicyGroup]
}

private struct PolicyReferenceRequest: Identifiable {
    let id = UUID()
    let name: String
    let organization: PolicyOrganization
    var linkRule = false
    let path: String
    let text: String
}


private struct PolicyGroupSaveSheet: View {
    @Environment(Core.self) var core
    let request: PolicyEditRequest
    @State private var usage = PolicyGroupUse()
    var body: some View {
        // The profile's own policies plus the shared library's manual nodes and chains: a
        // custom profile usually has no [Proxy] of its own any more.
        let library = NodeLibrary.contents(of: core.nodeLibrary.read())
        let own = StructuredConfig(request.text)
        let libraryNames = library.nodes.map(\.name) + library.chains.map(\.name)
        GroupConfigSheet(group: request.group, isNew: request.originalName == nil,
                         policies: own.policies + libraryNames.filter { !own.policies.contains($0) },
                         sourceNames: own.subscriptionNames,
                         chainNames: Set(own.chainNodes.map { $0.value.name } + library.chains.map(\.name)),
                         loadCatalog: { try await core.subscriptionCatalog(in: request.text) },
                         failureText: core.catalogFailureText,
                         usage: $usage, submitTitle: "保存", save: { group in
            await core.savePolicyGroup(group, originalName: request.originalName, usage: usage,
                                       path: request.path, expected: request.text, knownGroups: request.knownGroups)
        }) { _ in nil }
    }
}

private struct PolicyReferencesSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    let request: PolicyReferenceRequest
    @State private var usage = PolicyGroupUse(mode: .rule)
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetHeader(icon: "arrow.triangle.branch", title: subscriptionNodeLabel(request.name), detail: request.linkRule ? "关联专用规则" : "引用与执行链")
            if request.linkRule {
                SheetPicker(label: "规则类型", selection: $usage.ruleType, choices: [
                    SheetChoice(value: "DOMAIN-SUFFIX", title: "域名后缀"), SheetChoice(value: "DOMAIN", title: "完整域名"),
                    SheetChoice(value: "PROCESS-NAME", title: "进程名称"),
                ])
                SheetField(label: "匹配值", prompt: usage.ruleType == "PROCESS-NAME" ? "例如 Safari" : "例如 example.com", text: $usage.value)
                Text("规则插入在最终规则之前，仅处理匹配的请求").font(DS.body).foregroundStyle(DS.ink2)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(request.organization.chain(from: request.name).map(subscriptionNodeLabel).joined(separator: " → ")).font(DS.body).textSelection(.enabled)
                        let rules = request.organization.ruleReferences(to: request.name)
                        let parents = request.organization.parentReferences(to: request.name)
                        if rules.isEmpty && parents.isEmpty { Text("此组尚未被规则或其他组引用，不承载流量").font(DS.body).foregroundStyle(DS.ink2) }
                        ForEach(Array(rules.enumerated()), id: \.offset) { _, rule in Text("规则：\(rule.type) \(rule.value)").font(DS.body) }
                        ForEach(parents, id: \.self) { Text("被策略组引用：\(subscriptionNodeLabel($0))").font(DS.body) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.scrollBarRoom().frame(minHeight: 180, maxHeight: .infinity)
            }
            SheetFooter(error: error, primary: request.linkRule ? "保存规则" : "完成", enabled: !busy,
                        cancel: { dismiss() }) {
                if !request.linkRule { dismiss(); return }
                busy = true
                Task {
                    error = await core.linkPolicyRule(request.name, usage: usage, path: request.path, expected: request.text)
                    busy = false
                    if error == nil { dismiss() }
                }
            }
        }.resizableSheet(width: 560, minHeight: 360, idealHeight: 480).disabled(busy).interactiveDismissDisabled(busy)
    }
}

/// A group's own row, one line as a source's on the nodes page: its type as a System Settings
/// icon, its name, and after it in secondary text how it chooses, its members and what is wrong
/// with them ("最低延迟 · 26 个 · 5 个超时"), a group no rule uses saying so last.
/// Everything it shows is passed in: a table builds the rows it inserts (expanding a group,
/// searching) outside the window's environment, where reading `Core` from it crashed the app
/// (12-11 in the VM; `PolicyCurrentCell` met the same in 12-07).
struct PolicyGroupCell: View {
    let row: PolicyRow
    let usage: String
    let isDefault: Bool
    /// What is wrong with the group (`PolicyGroup.problem`), worked out by the page.
    let problem: (title: String, detail: String)?
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let group = row.group
        let failed = group.options.filter { PolicyRows.isMeasurable($0.name) && ($0.latencyMs ?? 0) < 0 }.count
        // A group left with nothing is an error; a note on it (a missing region) is for attention.
        let empty = problem != nil && group.noteText == nil
        let details = [L(PolicyGroupKind.label(group.type)), empty ? nil : L("\(DisplayFormat.count(group.options.count)) 个")].compactMap { $0 }.joined(separator: " · ")
        let parts = Self.exceptions(failed: empty ? 0 : failed, problem: problem, isNote: group.noteText != nil)
        let exceptions = parts.map(\.text)
        let tail = isDefault ? " · " + L("默认出口") : ""
        // One run of text (the selected row's text colour on the selection).
        let full = Text("\(coloured(details, DS.ink2))\(exceptionRun(parts, leading: true))\(coloured(tail, DS.ink2))" as LocalizedStringKey)
        let exceptionsOnly = exceptionRun(parts, leading: false)
        let name = Text(verbatim: row.name).font(DS.groupTitle).cellForeground(DS.ink).lineLimit(1)
        HStack(spacing: DS.inline) {
            SettingsIconTile(symbol: PolicyGroupKind.icon(group.type), tint: PolicyGroupKind.tint(group.type), size: NodeRowMetrics.icon)
            // The description gives way whole, then the name from the middle; the exceptions
            // (timeouts, a failed subscription) stay to the last: they are what the row is for
            // when narrow (12-11: the red problem went first, before a long name was cut).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DS.inline) { name.fixedSize(); full.font(DS.body).monospacedDigit().lineLimit(1).fixedSize() }
                HStack(spacing: DS.inline) { name.fixedSize(); exceptionsOnly.font(DS.body).lineLimit(1).fixedSize() }
                HStack(spacing: DS.inline) {
                    name.truncationMode(.middle)
                    if !exceptions.isEmpty { exceptionsOnly.font(DS.body).lineLimit(1).fixedSize().layoutPriority(1) }
                }
            }
        }
        .frame(height: DS.tableGroupRowHeight - DS.tableRowPadding)
        .appHelp([subscriptionNodeLabel(group.group), details, L(usage), problem?.detail].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }

    /// The row's exceptions, each in its own verdict's colour (6.4). "N 个超时" is always the
    /// error red, however many of the members it counts: it used to take amber when only some
    /// timed out and red when all did, so one word read two ways in one table (12-11). The group's
    /// own problem keeps its verdict: a note (a missing region) for attention, an empty group red.
    static func exceptions(failed: Int, problem: (title: String, detail: String)?, isNote: Bool) -> [(text: String, verdict: Verdict)] {
        var parts: [(text: String, verdict: Verdict)] = []
        if failed > 0 { parts.append((L("\(DisplayFormat.count(failed)) 个超时"), .problem)) }
        if let problem { parts.append((problem.title, isNote ? .attention : .problem)) }
        return parts
    }

    private func coloured(_ text: String, _ colour: Color) -> Text {
        Text(verbatim: text).foregroundStyle(OnSelection.ink(colour, prominence))
    }

    /// The exceptions as one run, " · " between them in the secondary ink.
    private func exceptionRun(_ parts: [(text: String, verdict: Verdict)], leading: Bool) -> Text {
        parts.enumerated().reduce(Text(verbatim: "")) { run, item in
            let separator = item.offset > 0 || leading ? coloured(" · ", DS.ink2) : Text(verbatim: "")
            return Text("\(run)\(separator)\(coloured(item.element.text, item.element.verdict.color))" as LocalizedStringKey)
        }
    }
}

/// A member's name cell: the check on the one the group uses and the name (a nested group: its
/// type symbol before it). Its server and protocol are the nodes page's.
private struct PolicyMemberCell: View {
    let row: PolicyRow
    let node: NodeRecord?

    var body: some View {
        let name = row.option?.name ?? row.name
        let flag = row.nested == nil ? NodeRegion.flag(for: row.name) : nil
        HStack(spacing: DS.inline) {
            ChosenMark(chosen: row.group.selected == row.option?.name)
            // One mark in a slot of one width before every name, so the names start together
            // (with a flag in some names and nothing before DIRECT, they did not): a nested
            // group's type, a node's flag, direct's and reject's symbols, a globe otherwise.
            Group {
                if let nested = row.nested {
                    Image(systemName: PolicyGroupKind.icon(nested.type)).cellForeground(PolicyGroupKind.tint(nested.type))
                        .accessibilityLabel(L(PolicyGroupKind.label(nested.type)))
                } else if let flag {
                    Text(verbatim: flag).accessibilityHidden(true)
                } else {
                    Image(systemName: name == "DIRECT" ? "arrow.left.and.right" : name == "REJECT" ? "nosign" : "globe")
                        .cellForeground(DS.ink3).accessibilityHidden(true)
                }
            }
            .frame(width: 18)
            Text(verbatim: flag == nil ? row.name : ExitInspector.withoutFlag(row.name)).cellForeground(DS.ink).lineLimit(1).truncationMode(.tail)
        }
        .appHelp(subscriptionNodeLabel(row.option?.name ?? row.name))
    }
}

/// What the policy page's inspector content depends on.
private struct PolicyInspectorKey: Equatable {
    let active: Bool
    let selection: String?
    let groups: Int
}

/// What the policy page's inspector shows: the group selected (or the group a nested member is),
/// or the node a member is, with their commands. The page sets it; `PolicyInspectorPane` reads it.
@Observable @MainActor final class PolicyInspection {
    var group: String?
    var member: String?
    /// The group whose row the member was selected in.
    var memberGroup: String?
    var usage = ""
    var groupCommands: CommandSet?
    var memberCommands: CommandSet?
}

/// The window inspector's content on the policy page, one view for as long as the page shows.
struct PolicyInspectorPane: View {
    @Environment(Core.self) private var core
    let model: PolicyInspection

    var body: some View {
        if let member = model.member, let commands = model.memberCommands, let node = core.nodeRecords[member] {
            PolicyMemberInspector(node: node, group: model.memberGroup,
                                  latency: PolicyRows.latency(of: member, lookup: core.latencyLookup),
                                  commands: commands)
        } else if let name = model.group, let group = core.strategyGroups.first(where: { $0.group == name }), let commands = model.groupCommands {
            PolicyGroupInspector(group: group, usage: model.usage, commands: commands)
        } else {
            // With no group at all there is nothing to choose: say why (the profile could not be
            // read, or it has none), not "choose one".
            let unreadable = core.strategyGroups.isEmpty && core.catalogError != nil
            ContentUnavailableView {
                Label(unreadable ? L("无法读取策略组") : core.strategyGroups.isEmpty ? L("暂无策略组") : L("未选择策略组"), systemImage: "sidebar.right")
            } description: {
                Text(unreadable ? L("配置无法读取，原因见详情") : core.strategyGroups.isEmpty ? L("新建策略组后，在此处查看其详情") : L("选择策略组或成员以查看详情"))
            }
        }
    }
}

/// A group's details in the window's inspector, in the nodes page's layout: who it is, what it
/// uses now (a manual group's choice as the system's picker), its members by verdict, and where
/// it is used.
private struct PolicyGroupInspector: View {
    @Environment(Core.self) private var core
    let group: PolicyGroup
    let usage: String
    let commands: CommandSet

    var body: some View {
        let lookup = core.latencyLookup
        let latency = PolicyRows.latency(of: group.group, lookup: lookup)
        // Testing again: the last reading stays, dimmed, as in the table (6.4).
        let reading = LatencyReading(milliseconds: latency, testing: core.testingGroups.contains(group.group)
                                     || (!group.selected.isEmpty && core.isTesting(node: group.selected)))
        // Each member as the table reads it (a nested group by the node it uses now): counted
        // from the members' own measurements alone, a nested group read "未测试" beside a
        // reading in the table.
        let verdicts = NodeVerdicts(group.options.filter { PolicyRows.isMeasurable($0.name) }
            .map { PolicyRows.latency(of: $0.name, lookup: lookup) })
        let problem = group.problem(definition: core.groupDefinitions[group.group], subscriptions: core.subscriptions)
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    SettingsIconTile(symbol: PolicyGroupKind.icon(group.type), tint: PolicyGroupKind.tint(group.type), size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: subscriptionShortLabel(group.group)).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                        Text(verbatim: L(PolicyGroupKind.label(group.type))).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
                if let problem {
                    let verdict: Verdict = group.noteText != nil ? .attention : .problem
                    VStack(alignment: .leading, spacing: 2) {
                        Label(problem.title, systemImage: verdict == .problem ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .font(DS.bodyStrong).foregroundStyle(verdict.color)
                        Text(verbatim: problem.detail).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section("当前") {
                if group.type == "load-balance" {
                    LabeledContent("选用", value: L("按连接分配"))
                } else if group.isSelectable, core.state == .running, !group.options.isEmpty {
                    Picker(L("选用"), selection: Binding(get: { group.selected }, set: { core.select(group: group.group, option: $0) })) {
                        ForEach(group.options, id: \.name) { Text(verbatim: subscriptionShortLabel($0.name)).tag($0.name) }
                    }
                    // A value, in the text colour, as the route's pop-up button (6.1): not the accent.
                    .tint(nil)
                    .disabled(!core.canChangeRouting || core.reloading || core.restarting)
                } else {
                    LabeledContent("选用", value: group.selected.isEmpty ? DisplayFormat.none : subscriptionShortLabel(group.selected))
                }
                if group.type != "load-balance" {
                    // The chosen node's latest reading, the row both node inspectors use.
                    LatencyReadingRow(reading: reading)
                }
            }
            Section("成员") {
                LabeledContent("总数", value: L("\(DisplayFormat.count(group.options.count)) 个"))
                if verdicts.available > 0 { NodeCountRow(title: "可用", count: verdicts.available, verdict: nil) }
                if verdicts.failed > 0 { NodeCountRow(title: "超时", count: verdicts.failed, verdict: .problem) }
                if verdicts.untested > 0 { NodeCountRow(title: "未测试", count: verdicts.untested, verdict: nil) }
            }
            Section("用途") {
                LabeledContent("被引用", value: usage.isEmpty ? DisplayFormat.none : usage)
                // The user's own group is 本地 (8: 本机 is this Mac's network or host only).
                LabeledContent("来源", value: PolicyOrganization.importedSource(of: group.group) ?? L("本地"))
            }
            Section {
                HStack {
                    if let edit = commands[.edit] {
                        Button(L("编辑…")) { edit.perform() }.disabled(!edit.enabled)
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

/// A node member in the window's inspector: what choosing and comparing need, not the node's
/// own details, which are the nodes page's (design-system.md 5: “每个组现在选的是谁、快不快”
/// here, “哪些节点能用” there). The reading comes from the one lookup (`PolicyLatencyLookup`), a
/// failure keeps its reason, the groups are the nodes page's own section (each opens the group,
/// “当前” only where the group uses it now), and “在节点页查看” opens its row there.
private struct PolicyMemberInspector: View {
    @Environment(Core.self) private var core
    let node: NodeRecord
    /// The group whose row was selected.
    let group: String?
    let latency: Int?
    let commands: CommandSet

    var body: some View {
        let reading = LatencyReading(milliseconds: latency, testing: core.isTesting(node: node.reference))
        Form {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: node.displayName).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                    if let group {
                        Text(verbatim: String(format: L("%@ 的成员"), subscriptionShortLabel(group)))
                            .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
            }
            Section("延迟") {
                // The nodes page's own row (“最近一次”), so the two inspectors read alike.
                LatencyReadingRow(reading: reading)
                // A timeout says why, in the test's own terms (the nodes page's wording); the
                // rest of the test is on the nodes page.
                if let error = core.nodeTests[node.reference]?.error {
                    LabeledContent("原因") {
                        Text(verbatim: NodeTestFailure.reason(error)).foregroundStyle(Verdict.problem.color)
                            .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                    }
                    .appHelp(error)
                }
            }
            NodePolicyGroupsSection(reference: node.reference)
            Section {
                HStack {
                    if let show = commands[.showInNodes] {
                        Button(L(AppCommand.showInNodes.title)) { show.perform() }.disabled(!show.enabled)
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
