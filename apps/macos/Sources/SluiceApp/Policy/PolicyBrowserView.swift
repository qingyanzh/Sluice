import SluiceMenuKit
import SwiftUI

/// One row of the policy table: a group, or one member of a group.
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
    /// The group's facts (`PolicyGroupFacts`), on a group's own row only.
    var facts: PolicyGroupFacts?
    /// A nested member's own group's facts (what it uses now, as that group's row reads).
    var nestedFacts: PolicyGroupFacts?
    var members: [PolicyRow] = []

    var isGroup: Bool { option == nil }
    /// Measured fastest first, then not measured, then failed (as the nodes table).
    var latencyKey: Int {
        guard let latency else { return 1_000_000 }
        // Passed without a round trip: after every figure, before the untested and the failures.
        return latency == LatencyValue.noRoundTrip ? 999_999 : latency < 0 ? 2_000_000 : latency
    }
    static func groupID(_ name: String) -> String { "g:" + name }
}

/// The rows of the policy table, from the core's groups: a pure function so the latency a
/// group leads to and what a search keeps are testable.
enum PolicyRows {
    /// The latency `name` leads to: a node's own, or for a group the one its choice leads to.
    /// REJECT goes nowhere: it has no latency to measure, so it is neither 未测试 nor 失败 in a
    /// group's counts (a group of DIRECT and REJECT read "未测试 2 个"). DIRECT is measured like
    /// any node and shows its real result.
    static func isMeasurable(_ name: String) -> Bool { !Outbound.isReject(name) }

    /// The reading of a member or group: the shared node lookup (`PolicyLatencyLookup.latency`),
    /// the same figure the nodes page and the status menu show.
    static func latency(of name: String, lookup: PolicyLatencyLookup) -> Int? { lookup.latency(name) }

    /// A group's row reads its reading and testing from its facts (`PolicyGroupFacts`), the same
    /// facts its inspector, the status menu and the other pages read.
    static func make(_ groups: [PolicyGroup], query: String, sort: [KeyPathComparator<PolicyRow>],
                     context: PolicyGroupContext) -> [PolicyRow] {
        let lookup = context.lookup, testingGroups = context.testingGroups, testingNodes = context.testingNodes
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
                                 name: context.labels[option.name] ?? subscriptionShortLabel(option.name), nested: nested,
                                 latency: latency(of: option.name, lookup: lookup),
                                 testing: testingGroup || testingNodes.contains(option.name) || nested.map { testingGroups.contains($0.group) } == true,
                                 nestedFacts: nested.map(context.facts))
            }
            guard groupMatches || !members.isEmpty else { return nil }
            let facts = context.facts(group)
            return PolicyRow(id: PolicyRow.groupID(group.group), group: group, option: nil, place: index + 1,
                             name: facts.title, nested: nil, latency: facts.latency, testing: facts.testing,
                             facts: facts, members: members.sorted(using: sort))
        }
    }
}

struct PolicyView: View {
    @PrivacySetting private var privacy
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
    /// The groups people expanded, kept across visits as the nodes page keeps its sources
    /// (todo 26: a page switch collapsed them all).
    @AppStorage("policy.expandedGroups") private var expandedStore = ""
    private var expandedGroups: Set<String> {
        get { Set(expandedStore.split(separator: "\n").map(String.init)) }
        nonmutating set { expandedStore = newValue.sorted().joined(separator: "\n") }
    }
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

    /// Built once per profile text and set of groups, not on every redraw: it indexes every rule
    /// by its policy, and a profile of thousands of rules redrawn with each latency reading kept
    /// the page busy for seconds after it opened (user 12-19: “策略页才能稳定内容”).
    @State private var organizationCache = OrganizationCache()
    private var organization: PolicyOrganization {
        organizationCache.value(document: document, generation: documentGeneration, groups: core.policyGroups)
    }
    /// Bumped when `document` is replaced (`refreshText`).
    @State private var documentGeneration = 0

    var body: some View {
        let organization = organization
        let context = core.groupContext(organization: organization)
        let rows = PolicyRows.make(core.strategyGroups, query: filter, sort: sortOrder, context: context)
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
                footer(rows: rows, all: filter.isEmpty ? rows : PolicyRows.make(core.strategyGroups, query: "", sort: sortOrder, context: context))
            }
        }
        .paneHeader {
            // The title alone; the actions are the window's toolbar items, as Finder's; the
            // outbound mode is the route's first step on the page.
            PaneHeader(title: "策略", inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "policy", prompt: "节点或策略组", text: $filter))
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
            inspection.organization = organization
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
            ThemePicker(title: L("出站模式"), selection: Binding(get: { mode }, set: { core.setMode($0.rawValue) }),
                        choices: OutboundMode.allCases.map { ThemeChoice(value: $0, title: L($0.title)) })
            .disabled(!running || !core.canChangeRouting)
            .actionHelp("出站模式", detail: !running ? "启动 Sluice 后可切换出站模式"
                        : mode == .direct ? "直接连接模式不经过策略组"
                        : mode == .global ? "所有流量经所选全局出口" : "未命中专用规则的流量使用默认出口")
            if mode == .global {
                separator
                // A menu sized to the choice in use: a pop-up button is as wide as its longest
                // item, and global choices include every node (seen in the test VM).
                Menu {
                    Picker("全局出口", selection: Binding(get: { global.selected }, set: { core.selectGlobal($0) })) {
                        ForEach(global.options, id: \.self) { Text(verbatim: PolicyGroupFacts.optionLabel($0, labels: core.groupLabels)).tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                } label: {
                    Text(verbatim: PolicyGroupFacts.optionLabel(global.selected, labels: core.groupLabels)).lineLimit(1)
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
        Text(verbatim: "›").foregroundStyle(DS.ink2).accessibilityHidden(true)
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
                if index == shown.count - 1, !groups.contains(step), !Outbound.isDirect(step) {
                    LatencyCell(milliseconds: PolicyRows.latency(of: step, lookup: core.latencyLookup),
                                testing: core.isTesting(node: step), absence: core.coreAbsence)
                }
            }
        }
        .fixedSize()
    }

    // MARK: table

    /// Whether some group comes from a template or source: only then is 来源 offered.
    private var hasSources: Bool { core.strategyGroups.contains { PolicyOrganization.importedSource(of: $0.group) != nil } }

    /// The columns: what choosing and comparing need, nothing the nodes
    /// page owns. This page answers "which node does each group use now, and is it fast": the
    /// name, the current choice and the latency, none of which hides. A node's server, protocol
    /// and transport are the nodes page's (“在节点页查看”); the server column here repeated them.
    private var columns: TableColumnFit {
        TableColumnFit(columns: [
            .init(id: "name", ideal: nameWidth),
            .init(id: "current", ideal: currentWidth),
            .init(id: "latency", ideal: max(88, LatencyCell.minimumColumnWidth)),
        ])
    }

    /// The widest current choice, so a node's name is not cut (6.7 rule 1) while there is room.
    static func longestCurrent(_ rows: [PolicyRow]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = rows.lazy.map { ($0.facts?.compactCurrent ?? "") as NSString }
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
        let groupRows = rows.compactMap(\.facts).map { $0.title + "  " + $0.kind + " · " + L("\(DisplayFormat.count($0.total)) 个") + " · " + L("默认出口") }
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
        let absence = core.coreAbsence
        return ScrollViewReader { proxy in
            Table(of: PolicyRow.self, selection: $selection, sortOrder: $sortOrder, columnCustomization: columnCustomization) {
                TableColumn("名称", value: \.name, comparator: .localizedStandard) { (row: PolicyRow) in
                    // One form for the whole table, decided by its width: per row, some said
                    // “2 个失败” and others a bare dot (VM 12-15).
                    if let facts = row.facts { PolicyGroupCell(facts: facts, compact: tableWidth > 0 && tableWidth < 720) }
                    else { PolicyMemberCell(row: row, node: catalog[row.option?.name ?? ""]) }
                }
                .width(min: 140, ideal: fittedColumns.filling("name", in: columns, width: tableWidth)).customizationID("name").disabledCustomizationBehavior(.visibility)
                TableColumn("当前") { (row: PolicyRow) in
                    PolicyCurrentCell(core: core, row: row)
                }
                // Its minimum follows its widest node name (capped): when the table narrows (the
                // inspector opened), the system shrinks every column, and node names were cut.
                // At the narrowest window with the inspector open the three columns could not all
                // keep their minimums and ran under the inspector (VM 12-15): 当前 gives way to
                // 140 pt (node names cut in the middle, whole on hover) before anything is hidden.
                .width(min: min(currentWidth, 140), ideal: currentWidth, max: 320).customizationID("current")
                TableColumn("延迟", value: \.latencyKey) { (row: PolicyRow) in
                    if row.facts?.spreads == true {
                        Text(verbatim: DisplayFormat.none).cellForeground(DS.inkFaint)
                    } else {
                        LatencyCell(milliseconds: row.latency, testing: row.testing, absence: absence)
                    }
                }
                // Never narrower than its widest reading (`LatencyCell.minimumColumnWidth`).
                .width(min: LatencyCell.minimumColumnWidth, ideal: max(88, LatencyCell.minimumColumnWidth), max: max(120, LatencyCell.minimumColumnWidth)).alignment(.trailing)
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
                        // The system toggles a section only from its hover chevron; a click on the
                        // title did nothing (VM round 25), so the title toggles it too.
                        Text(verbatim: L("未被规则引用的组 · \(DisplayFormat.count(unused.count))"))
                            .contentShape(Rectangle())
                            .onTapGesture { if filter.isEmpty { showUnused.toggle() } }
                            .accessibilityAddTraits(.isButton)
                    }
                }
            }
            .font(DS.body).alternatingRowBackgrounds(TableStripes.shown(all.count))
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
                primary(row)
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
            // Only over rows: over an empty table it told how to edit rows that are not there.
            .appHelp(all.isEmpty ? "" : L("双击展开策略组，或切换到手动选择组中的节点；按回车编辑，右键查看更多操作"))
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

    /// Double-click: a member of a manual group is chosen; every group opens or closes, whoever owns
    /// it. Editing is 编辑… (↩, the row's menu, the inspector): it used to open on a double-click
    /// for some groups and not for others.
    private func primary(_ row: PolicyRow) {
        if let option = row.option {
            guard row.group.isSelectable, row.group.selected != option.name else { return }
            core.select(group: row.group.group, option: option.name)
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
                EmptyLabel(L("无法读取策略组"), "exclamationmark.triangle")
            } description: {
                // No group at all and an error: the profile itself could not be read. When the core
                // did not classify why (a group naming a policy that does not exist comes as the
                // generic `failed`), say that much; its own words are behind 拷贝详情 and on hover.
                let notice = core.catalogFailureNotice(failure)
                Text(verbatim: notice.code == .failed ? L("配置无法读取，原因见详情") : privacy.redact(notice.title)).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("重试")) { Task { await core.loadNodeCatalog(force: true) } }.glassButton()
                // The core's words, without its machine line (`@problem {…}`).
                // Masked by the choice made now, as every raw error (`PrivacyDisplay.redact`).
                Button(L("拷贝详情")) { copyText(privacy.redact(readableNodeReferences(in: NoticeCatalog.peopleLines(failure)))) }.glassButton()
            }
            .appHelp(privacy.redact(NoticeCatalog.peopleLines(failure)))
        } else if core.strategyGroups.isEmpty {
            ContentUnavailableView {
                EmptyLabel(L("暂无策略组"), "square.stack")
            } description: {
                Text(L("策略组决定规则分配的流量使用哪个节点")).foregroundStyle(DS.ink2)
            } actions: {
                Button { edit(nil) } label: { CommandLabel(.newGroup) }.glassButton().disabled(!core.canChangeProfile)
            }
        } else {
            ContentUnavailableView {
                EmptyLabel(L("暂无匹配的策略组"), "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除搜索")).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("清除搜索")) { filter = "" }.glassButton()
            }
        }
    }

    /// The status line, as Activity Monitor's: the count and the groups whose node does not
    /// answer on the right, what is going on on the left.
    /// `all`: every group, whatever the search shows: the groups that time out are a fact of the
    /// profile, not of the search (it disappeared while searching).
    private func footer(rows: [PolicyRow], all: [PolicyRow]) -> some View {
        let total = core.strategyGroups.count
        var shown = rows.count == total || filter.isEmpty ? L("\(DisplayFormat.count(total)) 个策略组")
            : L("显示 \(DisplayFormat.count(rows.count)) / \(DisplayFormat.count(total)) 个策略组")
        let failing = all.filter { $0.facts?.timesOut == true }.count
        // Singular for one in English (`Localization.count`).
        if failing > 0 { shown += " · " + Localization.count("%lld 个组当前节点测试失败", failing) }
        return HStack(spacing: DS.inline) {
            if !core.testingGroups.isEmpty || !core.testingNodes.isEmpty {
                ProgressView().controlSize(.mini)
                Text(L("正在测试延迟"))
            } else if core.loadingCatalog {
                ProgressView().controlSize(.mini)
                Text(L("正在读取策略组"))
            } else if let failure = core.catalogError, total > 0 {
                Circle().fill(Verdict.problem.fill).frame(width: 6, height: 6)
                Text(verbatim: Localization.sentence(core.catalogFailureText(failure))).lineLimit(1).appHelp(NoticeCatalog.peopleLines(failure))
            } else if let absence = core.coreAbsence {
                CoreAbsenceStatus(absence: absence, starting: core.state == .starting)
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

    @ViewBuilder private var toolbarItems: some View {
        // The outbound mode is the first step of the route on the page; occasional views go
        // into 更多, so the toolbar holds three actions at most.
        // Every page's order: how to look at it, what to do, then add (user 12-19).
        PageItem("policy.flow") {
            Button { openWindow(id: "policy-flow") } label: { CommandLabel(.policyFlow) }
                .actionHelp(AppCommand.policyFlow.shortTitle, detail: "规则、策略组和节点之间的引用关系")
        }
        PageItem("policy.test") { TestAllLatencyButton(help: "测试当前配置的所有策略组", toolbar: true) }
        PageItem("policy.new") {
            Button { edit(nil) } label: { CommandLabel(.newGroup) }
                .disabled(!core.canChangeProfile)
                .actionHelp(AppCommand.newGroup.shortTitle, detail: "创建策略组并选择节点与出站方式")
        }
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
                    confirm: .undoable) { delete(group) }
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
            set.set(.testLatency, enabled: core.canTestNodes && core.testingNodes.isEmpty && !core.testingGroups.contains(nested.group),
                    title: core.testLatencyTitle()) { core.test(group: nested.group) }
            // A nested group's row offers what its inspector does (编辑…), not less.
            if organization.source(of: nested.group) == nil {
                set.set(.edit, enabled: core.canChangeProfile) { edit(nested) }
            }
        } else {
            set.set(.testLatency, enabled: core.canTestNodes && !core.isTesting(node: option.name), title: core.testLatencyTitle()) { core.test(node: option.name) }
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
        if text != fresh { text = fresh; document = StructuredConfig(fresh); documentGeneration += 1 }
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
        if let nested = row.nested, let facts = row.nestedFacts {
            // A nested member reads as that group's own row does.
            Text(verbatim: facts.compactCurrent).cellForeground(DS.ink2).lineLimit(1).truncationMode(.tail)
                .appHelp(subscriptionNodeLabel(nested.selected))
        } else if let facts = row.facts {
            let group = row.group
            if group.isSelectable, core.state == .running, !group.options.isEmpty {
                Menu {
                    let lookup = core.latencyLookup
                    Picker(selection: Binding(get: { group.selected }, set: { core.select(group: group.group, option: $0) })) {
                        ForEach(group.options, id: \.name) { option in
                            Text(verbatim: PolicyGroupFacts.choice(option.name, lookup: lookup, labels: core.groupLabels)).tag(option.name)
                        }
                    } label: { EmptyView() }
                    .pickerStyle(.inline).labelsHidden()
                } label: {
                    Text(verbatim: facts.compactCurrent).lineLimit(1).truncationMode(.tail)
                }
                .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize(horizontal: false, vertical: true)
                // A borderless menu, as `SystemGlass`'s: it draws its title in the tint, so the name stays text colour,
                // the selected row's on the selection (6.1 2, 9.2 6).
                .tint(OnSelection.ink(DS.ink, prominence))
                .disabled(!core.canChangeRouting || core.reloading || core.restarting)
                .actionHelp(subscriptionNodeLabel(group.selected), detail: "切换此策略组使用的节点")
            } else {
                Text(verbatim: facts.compactCurrent).cellForeground(group.selected.isEmpty ? DS.ink2 : DS.ink).lineLimit(1).truncationMode(.tail)
                    .appHelp(group.isSelectable && core.state != .running ? L("启动 Sluice 后可切换") : subscriptionNodeLabel(group.selected))
            }
        }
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
                VStack(alignment: .leading, spacing: 12) {
                    Text(request.organization.chain(from: request.name).map(subscriptionNodeLabel).joined(separator: " → ")).font(DS.body).textSelection(.enabled)
                    let rules = request.organization.ruleReferences(to: request.name)
                    let parents = request.organization.parentReferences(to: request.name)
                    if rules.isEmpty && parents.isEmpty { Text("此组尚未被规则或其他组引用，不承载流量").font(DS.body).foregroundStyle(DS.ink2) }
                    ForEach(Array(rules.enumerated()), id: \.offset) { _, rule in Text("规则：\(rule.type) \(rule.value)").font(DS.body) }
                    ForEach(parents, id: \.self) { Text("被策略组引用：\(subscriptionNodeLabel($0))").font(DS.body) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if request.linkRule {
                // Waits for a value, as every sheet's main button does (VM 12-15).
                SheetFooter(error: error, primary: "保存规则",
                            enabled: !busy && !usage.value.trimmingCharacters(in: .whitespaces).isEmpty, cancel: { dismiss() }) {
                    busy = true
                    Task {
                        error = await core.linkPolicyRule(request.name, usage: usage, path: request.path, expected: request.text)
                        busy = false
                        if error == nil { dismiss() }
                    }
                }
            } else {
                // Read-only: one button that closes it, by Return or Esc (it had 取消 and 完成).
                HStack {
                    Spacer()
                    Button("完成") { dismiss() }.glassButton(prominent: true)
                        .keyboardShortcut(.defaultAction)
                }
                // Esc too: an invisible button (a hidden one takes no shortcut).
                .background { Button("") { dismiss() }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true) }
            }
        }
        // As tall as what it says (VM 12-15: two lines in a 480 pt sheet).
        .fittedSheet(width: 560).disabled(busy).interactiveDismissDisabled(busy)
    }
}

/// A group's own row, one line as a source's on the nodes page: its type as a monochrome system
/// symbol (`ObjectSymbol`), its name, and after it in secondary text how it chooses, its members and what is wrong
/// with them ("最低延迟 · 26 个 · 5 个失败"), a group no rule uses saying so last.
/// Everything it shows is passed in: a table builds the rows it inserts (expanding a group,
/// searching) outside the window's environment, where reading `Core` from it crashed the app
/// (12-11 in the VM; `PolicyCurrentCell` met the same in 12-07).
struct PolicyGroupCell: View {
    /// The group's facts (`PolicyGroupFacts`): the row only lays them out.
    let facts: PolicyGroupFacts
    /// A narrow table: every row gives its exceptions as coloured dots (their words in the help
    /// and the inspector), so the names keep the room.
    var compact = false
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        // A group left with nothing is an error; its member count would read as a normal group.
        let details = [facts.kind, facts.isEmpty ? nil : L("\(DisplayFormat.count(facts.total)) 个")].compactMap { $0 }.joined(separator: " · ")
        let parts = facts.exceptions
        let tail = facts.usage?.isDefault == true ? " · " + L("默认出口") : ""
        // One run of text (the selected row's text colour on the selection).
        let full = Text("\(coloured(details, DS.ink2))\(exceptionRun(parts, leading: true))\(coloured(tail, DS.ink2))" as LocalizedStringKey)
        let exceptionsOnly = exceptionRun(parts, leading: false)
        let name = Text(verbatim: facts.title).font(DS.groupTitle).cellForeground(DS.ink).lineLimit(1)
        HStack(spacing: DS.inline) {
            ObjectSymbol(symbol: PolicyGroupKind.icon(facts.type))
            // The description gives way whole; then the exceptions become dots and the name is cut
            // from the middle (the last form ViewThatFits falls back to). The exceptions stay in
            // colour: they are what the row is for when narrow (12-11).
            if compact {
                HStack(spacing: DS.inline) {
                    name.truncationMode(.middle)
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        Circle().fill(part.verdict.latencyFill).frame(width: 6, height: 6).accessibilityLabel(Text(verbatim: part.text))
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DS.inline) { name.fixedSize(); full.font(DS.body).monospacedDigit().lineLimit(1).fixedSize() }
                    // The description gives way; the exceptions stay in words, the name cut first.
                    HStack(spacing: DS.inline) {
                        name.truncationMode(.middle)
                        if !parts.isEmpty { exceptionsOnly.font(DS.body).lineLimit(1).fixedSize() }
                    }
                }
            }
        }
        .frame(height: DS.tableGroupRowHeight - DS.tableRowPadding)
        .appHelp([subscriptionNodeLabel(facts.name), details, facts.usage?.sentence, facts.problem?.detail].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .combine)
    }

    private func coloured(_ text: String, _ colour: Color) -> Text {
        Text(verbatim: text).foregroundStyle(OnSelection.ink(colour, prominence))
    }

    /// The exceptions as one run, " · " between them in the secondary ink.
    private func exceptionRun(_ parts: [PolicyGroupFacts.Exception], leading: Bool) -> Text {
        parts.enumerated().reduce(Text(verbatim: "")) { run, item in
            let separator = item.offset > 0 || leading ? coloured(" · ", DS.ink2) : Text(verbatim: "")
            return Text("\(run)\(separator)\(coloured(item.element.text, item.element.verdict.latencyColor))" as LocalizedStringKey)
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
                    Image(systemName: PolicyGroupKind.icon(nested.type)).symbolRenderingMode(.hierarchical).cellForeground(DS.ink2)
                        .accessibilityLabel(L(PolicyGroupKind.label(nested.type)))
                } else if let flag {
                    Text(verbatim: flag).accessibilityHidden(true)
                } else {
                    Image(systemName: Outbound.isDirect(name) ? "arrow.left.and.right" : Outbound.isReject(name) ? "nosign" : "globe")
                        .cellForeground(DS.ink2).accessibilityHidden(true)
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
    /// Who refers to the groups (the profile as the page last read it), for the group's facts.
    var organization: PolicyOrganization?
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
            PolicyGroupInspector(group: group, facts: core.groupContext(organization: model.organization).facts(group), commands: commands)
        } else {
            // With no group at all there is nothing to choose: say why (the profile could not be
            // read, or it has none), not "choose one".
            let unreadable = core.strategyGroups.isEmpty && core.catalogError != nil
            ContentUnavailableView {
                EmptyLabel(unreadable ? L("无法读取策略组") : core.strategyGroups.isEmpty ? L("暂无策略组") : L("未选择策略组"), "sidebar.right")
            } description: {
                Text(unreadable ? L("配置无法读取，原因见详情") : core.strategyGroups.isEmpty ? L("新建策略组后，在此处查看其详情") : L("选择策略组或成员以查看详情")).foregroundStyle(DS.ink2)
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
    /// The group's facts (`PolicyGroupFacts`), the same its row and the status menu read.
    let facts: PolicyGroupFacts
    let commands: CommandSet

    var body: some View {
        // Testing again: the last reading stays, dimmed, as in the table (6.4).
        let reading = LatencyReading(milliseconds: facts.latency, testing: facts.testing)
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    ObjectSymbol(symbol: PolicyGroupKind.icon(facts.type), header: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: facts.title).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                        Text(verbatim: facts.kind).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
                if let problem = facts.problem {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(problem.title, systemImage: problem.verdict == .problem ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .font(DS.bodyStrong).foregroundStyle(problem.verdict.color)
                        Text(verbatim: problem.detail).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section("当前") {
                if facts.isSelectable, core.state == .running, !group.options.isEmpty {
                    let lookup = core.latencyLookup
                    ThemePicker(title: L("选用"), label: true,
                                selection: Binding(get: { group.selected }, set: { core.select(group: group.group, option: $0) }),
                                choices: group.options.map { ThemeChoice(value: $0.name, title: PolicyGroupFacts.choice($0.name, lookup: lookup, labels: core.groupLabels)) },
                                placeholder: PolicyGroupFacts.choice(group.selected, lookup: lookup, labels: core.groupLabels))
                    .disabled(!core.canChangeRouting || core.reloading || core.restarting)
                } else {
                    LabeledContent("选用", value: facts.current)
                }
                if !facts.spreads {
                    // The chosen node's latest reading, the row both node inspectors use.
                    LatencyReadingRow(reading: reading)
                }
                if let basis = facts.selectionBasis {
                    LabeledContent("选路依据", value: basis)
                        .appHelp(L("最低延迟组按这个读数比较成员，差值不超过容差时不切换"))
                }
            }
            PolicyGroupMembersSection(facts: facts)
            Section("用途") {
                LabeledContent("被引用", value: facts.usage.map { $0.references.isEmpty ? DisplayFormat.none : $0.references } ?? DisplayFormat.none)
                // The user's own group is 本地 (8: 本机 is this Mac's network or host only).
                LabeledContent("来源", value: PolicyOrganization.importedSource(of: facts.name) ?? L("本地"))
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
        .formStyle(.cards)
    }
}

/// A group's members by verdict (总数, 可用, 失败, 未测试; 6.4), from its facts: the policy
/// page's group inspector and the activity page's exit inspector show this one section.
struct PolicyGroupMembersSection: View {
    let facts: PolicyGroupFacts

    var body: some View {
        Section("成员") {
            LabeledContent("总数", value: L("\(DisplayFormat.count(facts.total)) 个"))
            if facts.members.available > 0 { NodeCountRow(title: "可用", count: facts.members.available, verdict: nil) }
            if facts.members.failed > 0 { NodeCountRow(title: "失败", count: facts.members.failed, verdict: .problem) }
            if facts.members.untested > 0 { NodeCountRow(title: "未测试", count: facts.members.untested, verdict: nil) }
        }
    }
}

/// A node member in the window's inspector: what choosing and comparing need, not the node's
/// own details, which are the nodes page's. The reading comes from the one lookup (`PolicyLatencyLookup`), a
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
                // A failed test says why, in the test's own terms (the nodes page's row); the
                // rest of the test is on the nodes page.
                NodeFailureReasonRow(reference: node.reference)
                NodeRoundTripReasonRow(reference: node.reference)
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
        .formStyle(.cards)
    }
}


/// The policy page's `PolicyOrganization`, kept until the profile text or the groups change.
/// A reference held in `@State`, so filling it while the page is drawn redraws nothing.
@MainActor final class OrganizationCache {
    private var key: (generation: Int, groups: [PolicyGroup])?
    private var cached: PolicyOrganization?
    func value(document: StructuredConfig, generation: Int, groups: [PolicyGroup]) -> PolicyOrganization {
        if let key, let cached, key.generation == generation, key.groups == groups { return cached }
        let made = PolicyOrganization(document: document, groups: groups)
        key = (generation, groups); cached = made
        return made
    }
}
