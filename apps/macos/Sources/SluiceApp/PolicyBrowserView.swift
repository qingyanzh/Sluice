import SluiceMenuKit
import SwiftUI

/// One row of the policy table: a group, or one member of a group (design-system.md 9.3).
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
    static func latency(of name: String, measured: Int?, groups: [String: PolicyGroup], known: [String: Int]) -> Int? {
        var current = name
        var seen: Set<String> = []
        var value = measured
        while let group = groups[current], seen.insert(current).inserted {
            guard !group.selected.isEmpty, group.selected != "*" else { return nil }
            value = group.options.first { $0.name == group.selected }?.latencyMs
            current = group.selected
        }
        return value ?? known[current]
    }

    static func make(_ groups: [PolicyGroup], query: String, sort: [KeyPathComparator<PolicyRow>],
                     nodeLatencies: [String: Int], testingGroups: Set<String>, testingNodes: Set<String>) -> [PolicyRow] {
        let byName = Dictionary(groups.map { ($0.group, $0) }, uniquingKeysWith: { first, _ in first })
        var known = nodeLatencies
        for option in groups.flatMap(\.options) where known[option.name] == nil {
            if let latency = option.latencyMs { known[option.name] = latency }
        }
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
                                 latency: latency(of: option.name, measured: option.latencyMs, groups: byName, known: known),
                                 testing: testingGroup || testingNodes.contains(option.name) || nested.map { testingGroups.contains($0.group) } == true)
            }
            guard groupMatches || !members.isEmpty else { return nil }
            let chosen = group.options.first { $0.name == group.selected }
            return PolicyRow(id: PolicyRow.groupID(group.group), group: group, option: nil, place: index + 1,
                             name: subscriptionShortLabel(group.group), nested: nil,
                             latency: group.selected.isEmpty ? nil : latency(of: group.selected, measured: chosen?.latencyMs, groups: byName, known: known),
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
    @State private var editing: PolicyEditRequest?
    @State private var reference: PolicyReferenceRequest?
    /// Groups opened in the table (their members shown).
    @State private var expandedGroups: Set<String> = []
    /// The section of groups no rule uses: closed until opened.
    @State private var showUnused = false
    @State private var selection: String?
    @State private var scrollTarget: String?
    @State private var sortOrder = [KeyPathComparator(\PolicyRow.place)]
    /// The columns people chose from the header menu, their order and widths (9.2).
    @AppStorage("policy.columns") private var savedColumns = Data()
    @State private var fitted: Set<String> = []
    @State private var tableWidth: CGFloat = 0
    @State private var nameWidth: CGFloat = 220
    @State private var settling = false
    /// Visual review only: the groups shown open and the row shown selected.
    var previewExpanded: Set<String> = []
    var previewSelection: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var organization: PolicyOrganization {
        PolicyOrganization(document: document, groups: core.policyGroups)
    }

    var body: some View {
        let organization = organization
        let rows = PolicyRows.make(core.strategyGroups, query: filter, sort: sortOrder, nodeLatencies: core.nodeLatencies,
                                   testingGroups: core.testingGroups, testingNodes: core.testingNodes)
        let used = rows.filter { organization.usage(of: $0.group.group) != "未引用" }
        let unused = rows.filter { organization.usage(of: $0.group.group) == "未引用" }
        VStack(spacing: 0) {
            route(organization)
            Divider()
            VStack(spacing: 0) {
                // Built once its width is known, with only the columns that fit (9.2 table pages).
                Group {
                    if tableWidth > 0 { policyTable(used: used, unused: unused, organization: organization) } else { Color.clear }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onTableWidthChange { width in tableWidth = width; refit() }
                .onChange(of: savedColumns) { refit() }
                .onChange(of: hasSources) { refit() }
                .onChange(of: Self.longestName(rows), initial: true) { _, width in
                    DispatchQueue.main.async { nameWidth = width; refit() }
                }
                Divider()
                footer(rows: rows)
            }
        }
        .paneHeader {
            if #available(macOS 26.1, *) {
                // The title alone; the actions are the window's toolbar items, as Finder's; the
                // outbound mode is the route's first step on the page (docs/design-system.md 9.3).
                PaneHeader(title: "策略", inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems))
            } else {
                PaneHeader(title: "策略", subtitle: "\(core.strategyGroups.count) 个策略组") {
                    SearchField(prompt: "搜索节点或策略组", text: $filter, width: 240)
                } trailing: {
                    Button { openWindow(id: "policy-flow") } label: { CommandLabel(.policyFlow) }
                        .glassButton().adaptiveAction("引用关系", help: "规则、策略组和节点之间的引用关系")
                    TestAllLatencyButton(help: "测试当前配置的所有策略组")
                    Button { edit(nil) } label: { CommandLabel(.newGroup) }
                        .glassButton().adaptiveAction(AppCommand.newGroup.shortTitle, help: "创建策略组并选择节点与出站方式").disabled(!core.canChangeProfile)
                }
            }
        }
        .onPageVisibility { if $0 { refreshText() } }
        // 文件 → 新建, and the main menu's commands on the selected group or member (3.4).
        .focusedSceneValue(\.pageCommands, pageCommands(rows, organization: organization))
        .onChange(of: core.requestedPageAction, initial: true) { _, action in
            guard action == .newGroup else { return }
            core.requestedPageAction = nil
            edit(nil)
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
        .sheet(item: $editing, onDismiss: refreshText) { request in
            PolicyGroupSaveSheet(request: request)
        }
        .sheet(item: $reference, onDismiss: refreshText) { request in
            PolicyReferencesSheet(request: request)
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
            .pickerStyle(.menu).labelsHidden().fixedSize()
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
                    LatencyCell(milliseconds: PolicyRows.latency(of: step, measured: nil, groups: [:], known: knownLatencies),
                                testing: core.isTesting(node: step))
                }
            }
        }
        .fixedSize()
    }

    /// The latencies the core reports, by node: tested nodes and group members.
    private var knownLatencies: [String: Int] {
        var known = core.nodeLatencies
        for option in core.strategyGroups.flatMap(\.options) where known[option.name] == nil {
            if let latency = option.latencyMs { known[option.name] = latency }
        }
        return known
    }

    // MARK: table

    /// Whether some group comes from a template or source: only then is 来源 offered.
    private var hasSources: Bool { core.strategyGroups.contains { PolicyOrganization.importedSource(of: $0.group) != nil } }

    /// The columns and the order they give way (design-system.md 9.2, 9.3): the source first,
    /// then the use, the type, the place and the member count; the name, the current choice and
    /// the latency never hide. The name's ideal is the longest name shown, so a long name sends
    /// the other columns away before it is cut.
    private var columns: TableColumnFit {
        TableColumnFit(columns: [
            .init(id: "name", ideal: nameWidth),
            .init(id: "number", ideal: 44, hide: 4),
            .init(id: "kind", ideal: 76, hide: 3),
            .init(id: "current", ideal: 170),
            .init(id: "latency", ideal: 104),
            .init(id: "members", ideal: 120, hide: 5),
            .init(id: "usage", ideal: 120, hide: 2),
            .init(id: "source", ideal: 100, hide: 1),
        ].filter { hasSources || $0.id != "source" })
    }

    /// The widest name in the table's font, with the room its icon, check and indent take (the
    /// name is the outline column, the first: the system puts the disclosure and indent there).
    static func longestName(_ rows: [PolicyRow]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let names = rows.flatMap { [$0.name] + $0.members.map(\.name) }
        let widest = names.lazy.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(480, max(160, (widest + 60).rounded(.up)))
    }

    private var fittedColumns: FittedColumns<PolicyRow> {
        FittedColumns(stored: FittedColumns.decode(savedColumns), fitted: fitted)
    }
    private var columnCustomization: Binding<TableColumnCustomization<PolicyRow>> {
        Binding(get: { fittedColumns.shown },
                set: { if !settling { savedColumns = FittedColumns.encode(fittedColumns.receiving($0)) } })
    }
    private func refit() {
        guard tableWidth > 0 else { return }
        let stored = FittedColumns<PolicyRow>.decode(savedColumns)
        var next = columns.hidden(width: tableWidth) { stored[visibility: $0] }
        if !hasSources { next.insert("source") }
        guard next != fitted else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(stored, ids: columns.columns.map(\.id) + ["source"]))
        fitted = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }

    private func policyTable(used: [PolicyRow], unused: [PolicyRow], organization: PolicyOrganization) -> some View {
        let all = used + unused
        return ScrollViewReader { proxy in
            Table(of: PolicyRow.self, selection: $selection, sortOrder: $sortOrder, columnCustomization: columnCustomization) {
                TableColumn("名称", value: \.name, comparator: .localizedStandard) { (row: PolicyRow) in
                    PolicyNameCell(row: row)
                }
                .width(min: 140, ideal: nameWidth).customizationID("name").disabledCustomizationBehavior(.visibility)
                TableColumn("序号", value: \.place) { (row: PolicyRow) in
                    Text(verbatim: "\(row.place)").monospacedDigit().cellForeground(DS.ink3, soft: true)
                }
                .width(min: 36, ideal: 44, max: 60).alignment(.trailing).customizationID("number")
                TableColumn("方式") { (row: PolicyRow) in
                    if let group = row.isGroup ? row.group : row.nested {
                        Text(verbatim: L(PolicyGroupKind.label(group.type))).cellForeground(DS.ink2).lineLimit(1)
                            .appHelp(L(PolicyGroupKind.orderHint(group.type)))
                    }
                }
                .width(min: 60, ideal: 76, max: 110).customizationID("kind")
                TableColumn("当前") { (row: PolicyRow) in
                    PolicyCurrentCell(core: core, row: row)
                }
                .width(min: 110, ideal: 170, max: 300).customizationID("current").disabledCustomizationBehavior(.visibility)
                TableColumn("延迟", value: \.latencyKey) { (row: PolicyRow) in
                    if row.isGroup && row.group.type == "load-balance" {
                        Text(verbatim: DisplayFormat.none).cellForeground(DS.ink3)
                    } else {
                        LatencyCell(milliseconds: row.latency, testing: row.testing)
                    }
                }
                // As wide as the longest reading ("624 ms · 很慢"): the word is the point, it never cuts.
                .width(min: 96, ideal: 104, max: 140).alignment(.trailing)
                .customizationID("latency").disabledCustomizationBehavior(.visibility)
                TableColumn("成员") { (row: PolicyRow) in
                    if row.isGroup { PolicyMembersCell(group: row.group) }
                }
                .width(min: 64, ideal: 120, max: 200).customizationID("members")
                TableColumn("用途") { (row: PolicyRow) in
                    if row.isGroup {
                        let usage = organization.usage(of: row.group.group)
                        Text(verbatim: L(usage)).cellForeground(usage == "未引用" ? DS.ink3 : usage.hasPrefix("默认出口") ? DS.ink : DS.ink2)
                            .lineLimit(1).appHelp(L(usage))
                    }
                }
                .width(min: 64, ideal: 120, max: 200).customizationID("usage")
                TableColumn("来源") { (row: PolicyRow) in
                    if row.isGroup {
                        Text(verbatim: PolicyOrganization.importedSource(of: row.group.group) ?? L("本机")).cellForeground(DS.ink2).lineLimit(1)
                    }
                }
                .width(min: 64, ideal: 100, max: 160).customizationID("source")
                .disabledCustomizationBehavior(hasSources ? [] : .visibility)
            } rows: {
                ForEach(used) { row in
                    DisclosureTableRow(row, isExpanded: expanded(row.group.group)) {
                        ForEach(row.members) { TableRow($0) }
                    }
                }
                if !unused.isEmpty {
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
            // A new set of fitted columns builds a new table (see `DashboardRequestsView.table`).
            .id(fitted)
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
            .appHelp(L("双击编辑策略组，或在手动选择组里切换到这个节点；右键查看更多操作"))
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
        if organization.usage(of: group) == "未引用" { showUnused = true }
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
                Text(verbatim: NoticeCatalog.explain(failure).title)
            } actions: {
                Button(L("重试")) { Task { await core.loadNodeCatalog(force: true) } }.glassButton()
            }
            .appHelp(failure)
        } else if core.strategyGroups.isEmpty {
            ContentUnavailableView {
                Label(L("暂无策略组"), systemImage: "square.stack")
            } description: {
                Text(L("策略组决定规则交来的流量使用哪个节点"))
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

    /// The status line, as Activity Monitor's: the count and the groups whose node does not
    /// answer on the right, what is going on on the left (design-system.md 9.2 5).
    private func footer(rows: [PolicyRow]) -> some View {
        let total = core.strategyGroups.count
        var shown = rows.count == total || filter.isEmpty ? L("\(DisplayFormat.count(total)) 个策略组")
            : L("显示 \(DisplayFormat.count(rows.count)) / \(DisplayFormat.count(total)) 个策略组")
        let failing = rows.filter { $0.group.type != "load-balance" && ($0.latency ?? 0) < 0 }.count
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
                Text(verbatim: NoticeCatalog.explain(failure).title).lineLimit(1).appHelp(failure)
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

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        // The outbound mode is the first step of the route on the page; occasional views go
        // into 更多, so the toolbar holds three actions at most (docs/design-system.md 9.1).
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
        PageSearch(id: "policy", prompt: "搜索节点或策略组", text: $filter,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }

    private var finderStyle: Bool { if #available(macOS 26.1, *) { true } else { false } }

    // MARK: commands

    static let groupMenu: [CommandEntry] = [
        .command(.selectNode), .command(.testLatency), .separator,
        .command(.edit), .command(.duplicateGroup), .command(.overrideGroup), .command(.setDefaultExit), .command(.relatedRule), .separator,
        .command(.groupReferences), .command(.copyName), .separator,
        .command(.delete),
    ]
    static let memberMenu: [CommandEntry] = [.command(.useInGroup), .command(.testLatency), .separator, .command(.copyName)]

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
            set.set(.delete, enabled: canChange && !blocked, title: L(blocked ? "删除策略组（仍被使用）" : "删除策略组"), destructive: true) { delete(group) }
        } else {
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
        } else {
            set.set(.testLatency, enabled: core.canTestNodes && !core.isTesting(node: option.name)) { core.test(node: option.name) }
        }
        set.set(.copyName) { copyText(subscriptionNodeLabel(option.name)) }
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

/// A row's name: a group's type symbol (its category hue) and name; a member's check (the one
/// the group uses), a nested group's type symbol, and the name in full (6.7 1).
private struct PolicyNameCell: View {
    let row: PolicyRow

    var body: some View {
        HStack(spacing: DS.inline) {
            if let option = row.option {
                ChosenMark(chosen: row.group.selected == option.name)
                if let nested = row.nested { kindIcon(nested.type) }
            } else {
                kindIcon(row.group.type)
            }
            Text(verbatim: row.name).cellForeground(DS.ink).lineLimit(1).truncationMode(.tail)
        }
        .appHelp(subscriptionNodeLabel(row.option?.name ?? row.group.group))
    }

    private func kindIcon(_ type: String) -> some View {
        Image(systemName: PolicyGroupKind.icon(type)).cellForeground(PolicyGroupKind.tint(type))
            .accessibilityLabel(L(PolicyGroupKind.label(type)))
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
                .actionHelp(subscriptionNodeLabel(group.selected), detail: "切换这个策略组使用的节点")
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

    /// A menu item: the member and its reading when it has one ("香港 01 · 42 ms").
    private func choice(_ option: GroupOption) -> String {
        let name = subscriptionShortLabel(option.name)
        guard option.latencyMs != nil else { return name }
        return name + " · " + LatencyReading(milliseconds: option.latencyMs).text
    }
}

/// How many members a group has, and how many failed once tested: the exceptions in their
/// verdict's colour (4.3), all failed a problem, some an attention. A group whose regions the
/// core had to drop (`noteText`) says so here, its note in the help.
private struct PolicyMembersCell: View {
    let group: PolicyGroup
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let failed = group.options.filter { ($0.latencyMs ?? 0) < 0 }.count
        let note = group.noteText
        let exceptions = [failed > 0 ? L("\(DisplayFormat.count(failed)) 个超时") : nil, note != nil ? L("缺少可用地区") : nil].compactMap { $0 }
        let verdict: Verdict = failed > 0 && failed == group.options.count ? .problem : .attention
        let count = L("\(DisplayFormat.count(group.options.count)) 个")
        (Text(verbatim: count).foregroundStyle(OnSelection.ink(DS.ink2, prominence))
         + Text(verbatim: exceptions.isEmpty ? "" : " · " + exceptions.joined(separator: " · "))
            .foregroundStyle(OnSelection.ink(verdict.color, prominence)))
            .monospacedDigit().lineLimit(1)
            .appHelp(note ?? ([count] + exceptions).joined(separator: " · "))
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
                Text("规则插入在 FINAL 之前，只处理匹配的请求").font(DS.body).foregroundStyle(DS.ink2)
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
