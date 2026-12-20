import AppKit
import Charts
import ServiceManagement
import SluiceMenuKit
import SwiftUI

struct RuleRow: Identifiable, Sendable, Equatable {
    let id: Int
    let type: String
    let value: String
    /// How the core names this rule in route results: "TYPE,value", or just "FINAL".
    var matchKey: String { value.isEmpty ? type.uppercased() : "\(type.uppercased()),\(value)" }
    let policy: String
    let options: String
    /// A managed source's rule: the subscription it loads from and its stable ID.
    var source: String? = nil
    var sourceID: String? = nil
    /// "module" for a module's rule; a template's otherwise (`CatalogRule.Origin.kind`).
    var sourceKind: String? = nil
    /// A template's rule, which the profile can turn off (`SUBSCRIPTION-RULES,…,skip=`); a
    /// module's is managed on the modules page.
    var fromTemplate: Bool { source != nil && sourceKind != "module" }
}

struct RuleView: View {
    @Environment(Core.self) var core
    @State private var rules: [RuleRow] = []
    @State private var rulesLoaded = false
    @State private var loadedPath = ""
    @State private var rulesLoadError: String?
    @State private var filter = ""
    @State private var target = "www.google.com"
    @State private var result: RouteResult?
    @State private var error: String?
    @State private var testing = false
    @State private var editingRules = false
    @State private var ruleEdit: InlineRuleEdit?
    /// Local rules of the list (by row id) with the profile line each was read from.
    @State private var localLines: [Int: InlineRuleEdit] = [:]
    @State private var skipped: [String: [String]] = [:]
    /// The selected rows (rule ids), the system table's: clicked, ⌘- or ⇧-clicked, ⌘A, ↑/↓; or
    /// the rule a request was opened at or a test hit.
    @State private var selection: Set<Int> = []
    /// A row to bring into view (the rule just added, edited or moved, or the one asked for).
    @State private var scrollTarget: Int?
    /// Visual review only: rows shown as selected once the rules load.
    var previewSelection: Set<Int> = []
    /// The columns people chose from the header menu, their order and widths (9.2).
    @AppStorage("rules.columns") private var savedColumns = Data()
    @AppStorage("rules.columns.width") private var savedColumnsWidth = 0.0
    /// The columns the window is too narrow for (`TableColumnFit`).
    @State private var fitted: Set<String> = []
    @State private var tableWidth: CGFloat = 0
    /// While the table is rebuilt for a new set of columns (see `DashboardRequestsView`).
    @State private var settling = false
    /// Bumped to build the table again from the ideal widths (`dropStaleWidths`).
    @State private var tableGeneration = 0
    /// The policy column's width for the rules now (`policyWidth`); the table is built again when
    /// it changes, as a table keeps the widths it was first built with (VM 12-15: it stayed at
    /// 100 pt, measured before the rules were read).
    @State private var policyColumn: CGFloat = 140
    /// The table takes the keyboard back when the test popover closes, so the rule it hit shows
    /// as the active selection, not the grey one of an unfocused table.
    @FocusState private var tableFocused: Bool
    /// The selected rules in the window's inspector (`RulesInspectorPane`).
    @State private var inspection = RulesInspection()
    @AppStorage("rules.inspector") private var showInspector = true
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    /// The connections each rule decided, by row id, while the core runs and the page shows.
    @State private var hits: [Int: UInt64] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The core writes `FINAL` and a rule's value as it parsed them; compare loosely.
    nonisolated private static func same(_ reported: String, _ key: String) -> Bool {
        let tidy = { (s: String) in s.replacingOccurrences(of: " ", with: "").uppercased() }
        return tidy(reported) == tidy(key) || (tidy(reported).hasPrefix("FINAL") && tidy(key) == "FINAL")
    }

    /// Whether a request's reported rule is the rule `key` (`RuleRow.matchKey`): the same text, or
    /// the same text followed by what the core adds after a rule set (“|download via” or a GeoIP
    /// database's “|country”, `src/rule.rs` `Display for Matcher`; options such as `no-resolve`
    /// are never written). The one matcher: the requests table, the rules page and the request
    /// inspector's position all read it.
    nonisolated static func decided(reported: String, key: String) -> Bool {
        if same(reported, key) { return true }
        let tidy = { (s: String) in s.replacingOccurrences(of: " ", with: "").uppercased() }
        let (r, k) = (tidy(reported), tidy(key))
        guard r.count > k.count, r.hasPrefix(k) else { return false }
        return r[r.index(r.startIndex, offsetBy: k.count)] == "|"
    }

    /// The rules the search leaves.
    private var shownRules: [RuleRow] {
        filter.isEmpty ? rules : rules.filter {
            $0.value.localizedCaseInsensitiveContains(filter) || $0.policy.localizedCaseInsensitiveContains(filter)
                // The 出站策略 column reads 直连 / 拒绝 (`OutboundTag`): those words find the rules too.
                || Outbound.title($0.policy).localizedCaseInsensitiveContains(filter)
                || $0.type.localizedCaseInsensitiveContains(filter) || ($0.source?.localizedCaseInsensitiveContains(filter) ?? false)
        }
    }

    var body: some View {
        let rows = shownRules
        VStack(spacing: 0) {
            // Before macOS 26.1 the test is a card above the table.
            if !finderStyle { routeTest.padding(.horizontal, DS.gutter).padding(.top, 12).padding(.bottom, DS.gap) }
            if let rulesLoadError {
                ErrorText(raw: rulesLoadError).padding(.horizontal, DS.gutter).padding(.vertical, 8)
            }
            VStack(spacing: 0) {
                // Built once its width is known, with only the columns that fit (9.2 table pages).
                Group {
                    if tableWidth > 0 { rulesTable(rows) } else { Color.clear }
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
                .onChange(of: hasSources) { refit() }
                Divider()
                footer(shown: rows.count)
            }
            // Edge to edge under Finder's toolbar; a card before.
            .modifier(RulesSurface(card: !finderStyle))
            .padding(.horizontal, finderStyle ? 0 : DS.gutter).padding(.bottom, finderStyle ? 0 : DS.gutter)
        }
        .onChange(of: core.focusedRule, initial: true) { _, rule in reveal(rule) }
        .onChange(of: rulesLoaded) { _, loaded in
            reveal(core.focusedRule)
            if loaded, !previewSelection.isEmpty { selection = previewSelection }
        }
        .paneHeader {
            PaneHeader(title: "规则", inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "rules", prompt: "搜索规则", text: $filter))
        }
        .sheet(isPresented: $editingRules, onDismiss: { Task { await load() } }) { LocalRulesSheet() }
        .sheet(item: $ruleEdit) { edit in
            let document = StructuredConfig(edit.snapshot)
            RuleConfigSheet(rule: edit.rule, isNew: edit.line == nil, policies: document.policies,
                            groups: document.groups.map(\.value.name),
                            hasFinal: document.rules.contains { $0.value.isFinal }) { rule, atTop in
                guard core.readConfig() == edit.snapshot else { return L("配置已被修改，关闭后重新打开") }
                guard !document.secondFinal(rule, at: edit.line) else { return L(StructuredConfig.secondFinalReason) }
                var updated = document
                if atTop { updated.prependRule(rule) }
                else if let before = edit.before { updated.insertRule(rule, before: before) }
                else { updated.setRule(rule, at: edit.line) }
                // The rule just added or changed is selected and scrolled to once it is in the list.
                saveRules(updated.serialise(), expected: edit.snapshot,
                          select: [Self.key(type: rule.type, value: rule.isFinal ? "" : rule.value, policy: rule.policy)])
                return nil
            }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)|\(core.configRevision)") {
            guard !core.reloading else { return }
            if loadedPath != core.configPath {
                rules = []; rulesLoaded = false; rulesLoadError = nil
                loadedPath = core.configPath
            }
            await load()
            result = nil; error = nil
        }
        .onChange(of: target) { result = nil; error = nil }
        .onChange(of: testShown) { _, shown in if !shown { tableFocused = true } }
        // The main menu acts on the selected rule.
        .escapeClearsSelection(!selection.isEmpty) { selection = [] }
        .focusedSceneValue(\.pageCommands, pageCommands)
        .onChange(of: core.requestedPageAction, initial: true) { _, action in
            switch action {
            case .addRule: ruleEdit = newRule()
            case .testRule: testShown = true
            case .batchEditRules: editingRules = true
            default: return
            }
            core.requestedPageAction = nil
        }
        // The answer points at its rule in the table: selected and scrolled into view.
        .onChange(of: result?.rule) { _, rule in if let rule { core.focusedRule = rule } }
        // The selected rules in the window's inspector: one view for as long as the page shows,
        // only the selection changes (a new view resizes the column, see the nodes page).
        // Hits while the page shows and the core runs: every 3 s, as the rule sets page reads its own.
        .task(id: "\(pageActive)|\(core.state)|\(core.configRevision)") {
            guard pageActive, core.state == .running, let api = core.api else { hits = [:]; return }
            while !Task.isCancelled {
                if let read = try? await api.ruleHits() {
                    let next = RuleHits.byRow(read, rows: rules)
                    if next != hits { hits = next; inspection.hits = next }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onChange(of: RulesInspectorKey(active: pageActive, selection: selection, rules: rules, local: Set(localLines.keys),
                                        editable: core.canChangeProfile), initial: true) { _, key in
            guard let inspector = windowInspector else { return }
            guard key.active else { inspector.detach("rules"); return }
            if inspector.owner != "rules" {
                inspector.attach("rules", shown: showInspector, help: "在右侧显示选中规则的匹配、出站与来源") { showInspector = $0 }
                inspector.show("rules", RulesInspectorPane(model: inspection))
            }
            let place = Dictionary(uniqueKeysWithValues: rules.enumerated().map { ($1.id, $0 + 1) })
            inspection.places = place
            inspection.hasRules = !rules.isEmpty
            inspection.rules = rules.filter { selection.contains($0.id) }
            inspection.local = key.local
            inspection.hits = hits
            inspection.commands = { chosen in
                guard let first = chosen.first else { return CommandSet() }
                return rowCommands(first, targets: Set(chosen.map(\.id)))
            }
        }
        .onDisappear { windowInspector?.detach("rules") }
    }

    /// Selects `rule` and scrolls to it, clearing the search so it is in the list.
    private func reveal(_ rule: String?) {
        guard let rule, rulesLoaded, let row = rules.first(where: { RuleView.decided(reported: rule, key: $0.matchKey) }) else { return }
        filter = ""
        selection = [row.id]
        core.focusedRule = nil
        scrollTarget = row.id
    }

    // MARK: table

    /// Whether the profile follows a template or source: only then do rules have a 来源.
    /// A module's rules come from outside the profile too (VM 12-12: with no subscription the
    /// column was hidden and a module's rule read as local).
    private var hasSources: Bool { rules.contains { $0.source != nil || localLines[$0.id] == nil } }

    /// The columns and the order they give way: the source first, then
    /// the hits (narrow, and the one reading the core adds: VM 12-17 hid it first and kept the
    /// source), then the type; the number, the target and the policy never hide. The four that stay at the
    /// narrowest window (900 pt less the sidebar, about 680 pt of table) fit there with the
    /// table's spacing; the target takes what the window adds (the other columns stop at a
    /// maximum, so a wide window lengthens the target, not the empty end of the policy).
    /// The policy column is as wide as the longest policy these rules use (100–280 pt): at a fixed
    /// 140 pt “🚀 节点选择” was cut while the target column had 800 pt to spare (VM 12-15).
    static func columns(policy: CGFloat = 140) -> TableColumnFit {
        TableColumnFit(columns: [
            .init(id: "number", ideal: 44),
            .init(id: "type", ideal: 112, hide: 3),
            // Leaves room for the type in a 1180 pt window with the inspector open: without it `cn` and
            // `CN` read alike (VM 12-19).
            .init(id: "target", ideal: 240),
            .init(id: "policy", ideal: policy),
            .init(id: "source", ideal: 120, hide: 1),
            .init(id: "hits", ideal: 64, hide: 2),
        ])
    }
    /// The widest policy name in the rules, as the column draws it (body face, cell margins).
    nonisolated static func policyWidth(_ policies: some Sequence<String>) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = Set(policies).map { (Outbound.title($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(280, max(100, (widest + 20).rounded(.up)))
    }
    private var columns: TableColumnFit { Self.columns(policy: policyColumn) }
    /// The policy column's minimum: the longest name whole while the table has room for the
    /// number, type and target columns' minimums beside it (36 + 104 + 160 pt and margins), else
    /// what is left, never under 90 pt.
    private var policyMinimum: CGFloat {
        guard tableWidth > 0 else { return 90 }
        return max(90, min(policyColumn, tableWidth - 36 - 104 - 160 - 48))
    }
    private func ideal(_ id: String) -> CGFloat { columns.columns.first { $0.id == id }?.ideal ?? 60 }

    private var fittedColumns: FittedColumns<RuleRow> {
        FittedColumns(stored: FittedColumns.decode(savedColumns), fitted: fitted)
    }
    /// The table's customization: people's, with what does not fit (or does not apply) hidden.
    private var columnCustomization: Binding<TableColumnCustomization<RuleRow>> {
        Binding(get: { fittedColumns.shown },
                set: { if !settling { savedColumns = FittedColumns.encode(fittedColumns.receiving($0)); savedColumnsWidth = tableWidth } })
    }
    /// Widths recorded at another table width (another window size, the sidebar shown or not)
    /// no longer fill it: the table is built from the ideal widths instead (`FittedColumns.isStale`).
    private func dropStaleWidths() {
        guard tableWidth > 0, FittedColumns<RuleRow>.isStale(recordedAt: savedColumnsWidth, width: tableWidth) else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(FittedColumns<RuleRow>.decode(savedColumns), ids: columns.columns.map(\.id)))
        savedColumnsWidth = tableWidth
        tableGeneration += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }
    private func refit() {
        guard tableWidth > 0 else { return }
        let stored = FittedColumns<RuleRow>.decode(savedColumns)
        // A profile written here has no sources: its 来源 column is not offered at all.
        let fit = hasSources ? columns : TableColumnFit(columns: columns.columns.filter { $0.id != "source" })
        var next = fit.hidden(width: tableWidth) { stored[visibility: $0] }
        if !hasSources { next.insert("source") }
        guard next != fitted else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(stored, ids: columns.columns.map(\.id)))
        fitted = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }

    private func rulesTable(_ rows: [RuleRow]) -> some View {
        ScrollViewReader { proxy in
            table(rows)
                .onChange(of: scrollTarget) { _, id in
                    guard let id else { return }
                    DispatchQueue.main.async {
                        withAnimation(reduceMotion ? nil : DS.spring) { proxy.scrollTo(id, anchor: .center) }
                        scrollTarget = nil
                    }
                }
        }
    }

    /// Rules match top to bottom, so their order is their meaning: no column sorts (9.3).
    private func table(_ rows: [RuleRow]) -> some View {
        // Numbered by place in the whole list, so a search keeps each rule's number and a rule
        // moved by dragging is numbered for its new place at once.
        let place = Dictionary(uniqueKeysWithValues: rules.enumerated().map { ($1.id, $0 + 1) })
        let reorderable = filter.isEmpty && core.canChangeProfile
        return Table(of: RuleRow.self, selection: $selection, columnCustomization: columnCustomization) {
            TableColumn("序号") { (rule: RuleRow) in
                Text(verbatim: "\(place[rule.id] ?? rule.id)").monospacedDigit().cellForeground(DS.ink2, soft: true)
            }
            .width(min: 36, ideal: ideal("number"), max: 60).alignment(.trailing)
            .customizationID("number").disabledCustomizationBehavior(.visibility)
            // As wide as the longest type (PROCESS-BUNDLE): the tag never wraps or cuts, and a
            // narrower column let it run over the target (seen in the test VM).
            TableColumn("类型") { (rule: RuleRow) in
                RuleTypeTag(type: rule.type).frame(maxWidth: .infinity, alignment: .leading).clipped()
            }
            .width(min: 104, ideal: ideal("type"), max: 150).customizationID("type")
            TableColumn("匹配目标") { (rule: RuleRow) in RuleTargetCell(rule: rule) }
                .width(min: 160, ideal: fittedColumns.filling("target", in: columns, width: tableWidth)).customizationID("target").disabledCustomizationBehavior(.visibility)
            // Its minimum follows the longest policy (capped), as 策略's 当前 column: a table reads
            // the ideal width only when it is built, but keeps to the minimum (VM 12-15).
            TableColumn("出站策略") { (rule: RuleRow) in OutboundTag(name: rule.policy) }
                .width(min: policyMinimum, ideal: ideal("policy"), max: 320).customizationID("policy").disabledCustomizationBehavior(.visibility)
            // Not offered for a profile written here, whose every rule is this Mac's.
            TableColumn("来源") { (rule: RuleRow) in
                let origin = RuleOrigin(rule: rule, local: localLines[rule.id] != nil)
                Text(verbatim: origin.short).cellForeground(DS.ink2, soft: true).lineLimit(1).truncationMode(.tail)
                    .appHelp(origin.help)
            }
            .width(min: 64, ideal: ideal("source"), max: 160).customizationID("source")
            .disabledCustomizationBehavior(hasSources ? [] : .visibility)
            // The connections the rule decided while the core runs (`GET /v1/rules`).
            TableColumn("命中") { (rule: RuleRow) in
                Text(verbatim: hits[rule.id].map { DisplayFormat.count(Int($0)) } ?? DisplayFormat.none)
                    .monospacedDigit().cellForeground(hits[rule.id] == nil ? DS.inkFaint : hits[rule.id].map { $0 > 0 } == true ? DS.ink : DS.ink2, soft: true)
            }
            .width(min: 48, ideal: ideal("hits"), max: 90).alignment(.trailing).customizationID("hits")
        } rows: {
            // Local rules other than FINAL move by dragging, the selection with them; the drop is
            // placed and checked by `reordered` (a slot local rules cannot take changes nothing).
            ForEach(rows) { rule in
                if reorderable, let local = localLines[rule.id], !local.isFinal {
                    TableRow(rule).draggable(Self.line(rule))
                } else {
                    TableRow(rule)
                }
            }
            .dropDestination(for: String.self) { index, lines in dropLines(lines, at: index) }
        }
        .font(DS.body).alternatingRowBackgrounds(TableStripes.shown(rows.count))
        // A rule's row as a node's (`DS.tableRowHeight`); the table has no parent rows.
        .environment(\.defaultMinListRowHeight, DS.tableRowHeight)
        // A new set of fitted columns builds a new table (see `DashboardRequestsView.table`).
        .id(TableIdentity(fitted: fitted, generation: tableGeneration))
        .onChange(of: rules.map(\.policy), initial: true) { _, policies in
            let width = Self.policyWidth(policies)
            guard width != policyColumn else { return }
            policyColumn = width
            settling = true
            savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(FittedColumns<RuleRow>.decode(savedColumns), ids: columns.columns.map(\.id)))
            tableGeneration += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
        }
        .focused($tableFocused)
        .contextMenu(forSelectionType: Int.self) { ids in
            if let id = ids.first, let rule = rules.first(where: { $0.id == id }) {
                ContextCommands(Self.rowMenu, rowCommands(rule, targets: ids))
            } else {
                ContextCommands([.command(.addRule)], .one(.addRule) { ruleEdit = newRule() })
            }
        } primaryAction: { ids in
            // Double-click and Return edit a local rule.
            guard ids.count == 1, let id = ids.first, let local = localLines[id], core.canChangeProfile else { return }
            ruleEdit = local
        }
        .onDeleteCommand {
            // ⌫ runs the menu's delete, with its confirmation (3.4).
            guard let first = rows.first(where: { selection.contains($0.id) }) else { return }
            rowCommands(first, targets: selection)[.delete].map { if $0.enabled { $0.perform() } }
        }
        // 编辑 → 拷贝: the selected rules as profile lines.
        .onCopyCommand {
            let lines = rows.filter { selection.contains($0.id) }.map(Self.line)
            return lines.isEmpty ? [] : [NSItemProvider(object: lines.joined(separator: "\n") as NSString)]
        }
        .appHelp(L(skipped.isEmpty && !hasSources ? "双击或按 Return 编辑本地规则，拖动本地规则排序，⌫ 删除" : "双击或按 Return 编辑本地规则，右键可停用来源规则"))
        .overlay {
            if rows.isEmpty { emptyState.transition(.opacity) }
        }
        .animation(DS.highlight, value: rulesLoaded)
    }

    /// Why the table is empty, in the system's empty view (9.2 table pages, 11).
    @ViewBuilder private var emptyState: some View {
        if !rulesLoaded && rulesLoadError == nil {
            ContentUnavailableView {
                Label { Text(L("正在载入规则")) } icon: { ProgressView().controlSize(.large) }
            }
        } else if !rules.isEmpty {
            ContentUnavailableView {
                EmptyLabel(L("暂无匹配的规则"), "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除搜索")).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("清除搜索")) { filter = "" }.glassButton()
            }
        } else if rulesLoaded {
            ContentUnavailableView {
                EmptyLabel(L("暂无规则"), "line.3.horizontal.decrease.circle")
            } description: {
                Text(L("规则决定流量分配给哪个策略组")).foregroundStyle(DS.ink2)
            } actions: {
                Button { ruleEdit = newRule() } label: { CommandLabel(.addRule) }.glassButton().disabled(!core.canChangeProfile)
                    .appHelp(core.canChangeProfile ? "添加一条本地规则，放在最终规则之前" : "Sluice 正在启动或应用配置，完成后可添加规则")
            }
        }
    }

    /// The status line: the count, and the count the search leaves (9.2).
    private func footer(shown: Int) -> some View {
        HStack {
            Spacer()
            Text(verbatim: shown == rules.count || filter.isEmpty
                 ? L("\(DisplayFormat.count(rules.count)) 条规则")
                 : L("显示 \(DisplayFormat.count(shown)) / \(DisplayFormat.count(rules.count)) 条规则"))
                .monospacedDigit()
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, finderStyle ? DS.gutter : 12).frame(height: DashboardRequestsView.edgeHeight)
    }

    private var finderStyle: Bool { true }
    @State private var testShown = false
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// The search field shortens on a narrow page (measured in the running window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 530, withText: 630)

    /// Mail's grouping: testing on its own; editing, adding and the
    /// occasional restore in one capsule; then the search.
    @ViewBuilder private var toolbarItems: some View {
        let disabled = skipped.values.map(\.count).reduce(0, +)
        PageItem("rules.test") {
            Button { testShown.toggle() } label: { CommandLabel(.testRule) }
                .actionHelp(AppCommand.testRule.shortTitle, detail: "输入主机，查看其匹配的规则和策略组")
                .solidPopover(isPresented: $testShown, arrowEdge: .bottom) {
                    routeTestBody.padding(16).frame(width: 440)
                }
        }
        PageItem("rules.batch", gap: false) {
            Button { editingRules = true } label: { CommandLabel(.batchEditRules) }
                .disabled(!core.canChangeProfile)
                .actionHelp(AppCommand.batchEditRules.shortTitle, detail: "在表格中多选、批量修改和排序本地规则")
        }
        PageItem("rules.add", gap: disabled == 0) {
            Button { ruleEdit = newRule() } label: { CommandLabel(.addRule) }
                .disabled(!core.canChangeProfile)
                .actionHelp(AppCommand.addRule.shortTitle, detail: "添加一条本地规则，放在最终规则之前")
        }
        if disabled > 0 {
            PageItem("rules.more") {
                Menu {
                    Button("恢复已停用的 \(disabled) 条规则") { restoreSkipped() }
                } label: { Label("更多", systemImage: "ellipsis") }
                .toolbarMenu(indicator: false)
                .actionHelp("更多", detail: "重新启用所有已在本地停用的来源规则")
            }
        }
    }

    /// The rule test as one compact toolbar row; its answer sits on the same line.
    private var routeTest: some View {
        routeTestBody
            .padding(.horizontal, 12).padding(.vertical, 8)
            .glass()
    }

    /// The field, the test and its answer: a card above the table before macOS 26.1, the
    /// toolbar's 测试规则 popover after. The answer's rule is also selected in the table.
    private var routeTestBody: some View {
        let running = core.state == .running
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "scope").font(DS.bodyStrong).foregroundStyle(DS.ink2)
                    .accessibilityHidden(true)
                // The field's own prompt, hidden by an input method's composition.
                // The system's text field (2026-12-09: no longer a plain field on drawn glass).
                QuietTextField(text: $target, prompt: Text(L("测试主机，如 www.google.com")).foregroundStyle(DS.inkFaint))
                    .textFieldStyle(FormCardFieldStyle()).onSubmit(check)
                    .accessibilityLabel("测试主机")
                    .frame(minWidth: 180, maxWidth: .infinity)
                Button(testing ? "正在测试…" : "测试", action: check).glassButton().disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testing)
                    .appHelp(target.isEmpty ? "输入要测试的主机" : "查看目标匹配的规则，不建立连接")
                Spacer(minLength: 8)
                // How the answer is reached: a plain fact, not a verdict (6.4); what offline
                // matching leaves out is in its tooltip.
                Text(L(running ? "内核判定" : "离线匹配")).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    .appHelp(running ? "由运行中的内核判定" : "Sluice 未运行：按配置自上而下离线匹配，跳过 GEOSITE、GEOIP、规则集和需要 DNS 解析的规则，策略组的实际选择以运行时为准")
            }
                if let result {
                    // One run of words that wraps: rule · group → exit, whole (VM 12-15: the rule and the
                    // group were cut on one line, and nothing stood between the group and the node).
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "arrow.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink2)
                        Text("\(Text(verbatim: result.rule).font(DS.bodyStrong)) \(Text(verbatim: "·").foregroundStyle(DS.ink2)) \(Text(verbatim: subscriptionNodeLabel(result.policy)).foregroundStyle(DS.ink2)) \(Text(verbatim: "→").foregroundStyle(DS.ink2)) \(Text(verbatim: Outbound.title(result.outbound)))",
                             tableName: "RuleTestLine")
                            .font(DS.body).fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .transition(.opacity)
                }
            if let error, result == nil { ErrorText(raw: error) }
        }
        .animation(DS.spring, value: result?.rule)
    }

    private func load() async {
        let path = core.configPath
        do {
            let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let kind = ProfileKind.of(text)
            let loaded = try await core.browserRules(path: path, text: text)
            skipped = Dictionary(uniqueKeysWithValues: kind.followed.map { ($0, ManagedRules.skipped(source: $0, in: text)) }).filter { !$0.value.isEmpty }
            guard !Task.isCancelled, core.configPath == path else { return }
            let lines = Self.localLines(rows: loaded, text: text)
            rules = Self.withProfileOptions(loaded, lines: lines)
            localLines = lines
            rulesLoaded = true
            rulesLoadError = nil
        } catch {
            guard !Task.isCancelled, core.configPath == path else { return }
            rulesLoadError = "无法读取规则：\(error.localizedDescription)"
        }
    }

    private func setSkipped(_ id: String, source: String, _ skip: Bool) {
        let text = core.readConfig()
        guard let updated = ManagedRules.setSkipped(id, source: source, skip, in: text) else { return }
        Task {
            if let error = await core.saveConfig(updated, expected: text) { rulesLoadError = error } else { await load() }
        }
    }

    /// The line in the profile that a local rule of the list was read from: the first rule of
    /// the same type, value and policy (the core reports rules in file order).
    /// The profile's own rows read their options from the profile line: the core's list (used
    /// when modules or managed sources load) prints a rule set without its no-resolve (VM 26).
    static func withProfileOptions(_ rows: [RuleRow], lines: [Int: InlineRuleEdit]) -> [RuleRow] {
        rows.map { row in
            guard let local = lines[row.id], local.rule.options != row.options else { return row }
            return RuleRow(id: row.id, type: row.type, value: row.value, policy: row.policy, options: local.rule.options,
                           source: row.source, sourceID: row.sourceID, sourceKind: row.sourceKind)
        }
    }

    static func localLines(rows: [RuleRow], text: String) -> [Int: InlineRuleEdit] {
        let key = { (type: String, value: String, policy: String) in "\(type.uppercased())|\(value.replacingOccurrences(of: " ", with: ""))|\(policy)" }
        var entries: [String: [StructuredConfig.Entry<StructuredConfig.Rule>]] = [:]
        for entry in StructuredConfig(text).rules { entries[key(entry.value.type, entry.value.value, entry.value.policy), default: []].append(entry) }
        var used: [String: Int] = [:]
        var out: [Int: InlineRuleEdit] = [:]
        for row in rows where row.source == nil {
            let k = key(row.type, row.value, row.policy)
            let n = used[k, default: 0]; used[k] = n + 1
            guard let list = entries[k], list.indices.contains(n) else { continue }
            out[row.id] = InlineRuleEdit(line: list[n].id, rule: list[n].value, snapshot: text)
        }
        return out
    }

    private func newRule() -> InlineRuleEdit {
        var rule = StructuredConfig.Rule()
        rule.policy = StructuredConfig(core.readConfig()).groups.first?.value.name ?? "DIRECT"
        return InlineRuleEdit(line: nil, rule: rule, snapshot: core.readConfig())
    }

    private func moveLocal(_ edit: InlineRuleEdit, by offset: Int) {
        guard let line = edit.line else { return }
        var updated = StructuredConfig(edit.snapshot)
        // FINAL stays last.
        let ids = updated.rules.filter { !$0.value.isFinal }.map(\.id)
        guard let index = ids.firstIndex(of: line), ids.indices.contains(index + offset) else { return }
        updated.move(line, by: offset, in: "Rule")
        saveRules(updated.serialise(), expected: edit.snapshot,
                  select: [Self.key(type: edit.rule.type, value: edit.rule.value, policy: edit.rule.policy)])
    }

    /// The rules of `ids` that can be deleted or moved: local ones, not FINAL.
    private func deletable(_ ids: Set<Int>) -> Set<Int> {
        ids.filter { localLines[$0].map { !$0.isFinal } ?? false }
    }

    /// The rows a drag carried, from their profile lines: the selected rows first (a drag of the
    /// selection carries every selected row's line), then any other local rule with that line.
    /// Nil when a line is not a movable local rule of this list (text dragged in from elsewhere).
    static func dragged(_ lines: [String], rows: [RuleRow], local: [Int: InlineRuleEdit], selection: Set<Int>) -> Set<Int>? {
        let movable = rows.filter { local[$0.id].map { !$0.isFinal } ?? false }
        let ordered = movable.filter { selection.contains($0.id) } + movable.filter { !selection.contains($0.id) }
        var used: Set<Int> = []
        for line in lines {
            guard let row = ordered.first(where: { !used.contains($0.id) && line == Self.line($0) }) else { return nil }
            used.insert(row.id)
        }
        return used.isEmpty ? nil : used
    }

    /// The profile with the local rules `moving` (row ids) put at `gap` of the list (0: above the
    /// first row). The slot is placed by the rows next to it: in front of the local rule below it,
    /// or right after the local rule above it (a slot between two source rules has no line of
    /// its own). Nil when the slot is not a place local rules can go, or nothing would move.
    static func reordered(rows: [RuleRow], local: [Int: InlineRuleEdit], moving: Set<Int>, gap: Int) -> String? {
        let edits = rows.filter { moving.contains($0.id) }.compactMap { local[$0.id] }
        guard !edits.isEmpty, edits.count == moving.count, !edits.contains(where: \.isFinal),
              let snapshot = edits.first?.snapshot, edits.allSatisfy({ $0.snapshot == snapshot }), gap >= 0, gap <= rows.count else { return nil }
        let lines = Set(edits.compactMap(\.line))
        var document = StructuredConfig(snapshot)
        let next = rows[gap...].first { !moving.contains($0.id) }
        let previous = rows[..<gap].last { !moving.contains($0.id) }
        if let next, let line = local[next.id]?.line {
            guard document.moveLines(lines, before: line, in: "Rule") else { return nil }
        } else if let previous, let edit = local[previous.id], !edit.isFinal, let line = edit.line {
            guard document.moveLines(lines, after: line, in: "Rule") else { return nil }
        } else {
            return nil
        }
        let text = document.serialise()
        return text == snapshot ? nil : text
    }

    /// A drop of rule lines at `index` of the table: ignored while searching (the rows shown are
    /// not the whole list) and where `reordered` finds no place for local rules. The system table
    /// cannot refuse a slot before the drop, so an invalid one leaves the list as it was.
    private func dropLines(_ lines: [String], at index: Int) {
        guard filter.isEmpty, core.canChangeProfile,
              let ids = Self.dragged(lines, rows: rules, local: localLines, selection: selection) else { return }
        _ = dropRules(ids, at: index)
    }

    /// Puts the dragged rules at `gap`: the list moves them at once (they slide into place) and
    /// the profile is written behind it; a failed write reloads the old order.
    private func dropRules(_ ids: Set<Int>, at gap: Int) -> Bool {
        guard let text = Self.reordered(rows: rules, local: localLines, moving: ids, gap: gap),
              let snapshot = localLines[ids.first ?? -1]?.snapshot,
              let order = ListReorder.reordered(rules.map(\.id), moving: ids, gap: gap) else { return false }
        let byID = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
        withAnimation(reduceMotion ? nil : DS.spring) {
            rules = order.compactMap { byID[$0] }
            selection = ids
        }
        // After the reload the rows are numbered by place: the moved ones are where they landed.
        let landed = Set(order.enumerated().filter { ids.contains($0.element) }.map { $0.offset + 1 })
        Task {
            if let error = await core.saveConfig(text, expected: snapshot) {
                rulesLoadError = error
                await load()
            } else {
                rulesLoadError = nil
                await load()
                selection = landed
            }
        }
        return true
    }

    /// Deletes the local rules of `ids` at once and offers 撤销, as a single deletion does.
    private func deleteRules(_ ids: Set<Int>) {
        let removing = deletable(ids)
        let edits = removing.compactMap { localLines[$0] }
        guard let snapshot = edits.first?.snapshot, edits.allSatisfy({ $0.snapshot == snapshot }) else { return }
        if edits.count == 1, let edit = edits.first { delete(edit); return }
        var updated = StructuredConfig(snapshot)
        do { try updated.deleteBatch(Set(edits.compactMap(\.line)), in: "Rule") } catch { rulesLoadError = error.localizedDescription; return }
        let after = updated.serialise()
        collapse(removing)
        Task {
            if let error = await core.saveConfig(after, expected: snapshot) { rulesLoadError = error; await load() }
            else {
                rulesLoadError = nil
                await load()
                core.offerUndo(String(format: L("已删除 %lld 条规则"), edits.count), before: snapshot, after: after)
            }
        }
    }

    /// Writes the rules and reloads the list; `select` (rule keys, `RuleView.key`) become the
    /// selection afterwards and the first is scrolled to, so the rules a change touched are the
    /// ones marked, wherever they landed.
    private func saveRules(_ text: String, expected: String, select keys: [String] = []) {
        Task {
            if let error = await core.saveConfig(text, expected: expected) { rulesLoadError = error; await load() }
            else {
                rulesLoadError = nil
                await load()
                guard !keys.isEmpty else { return }
                var wanted = keys.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
                var found: [Int] = []
                for row in rules where row.source == nil {
                    let key = Self.key(type: row.type, value: row.value, policy: row.policy)
                    if let left = wanted[key], left > 0 { wanted[key] = left - 1; found.append(row.id) }
                }
                guard let first = found.first else { return }
                withAnimation(reduceMotion ? nil : DS.highlight) { selection = Set(found) }
                scrollTarget = first
            }
        }
    }

    /// Deleted rows fold away at once (the rows below close up) while the profile is written;
    /// a failed write reloads them.
    private func collapse(_ ids: Set<Int>) {
        guard !ids.isEmpty else { return }
        withAnimation(reduceMotion ? nil : DS.spring) {
            rules.removeAll { ids.contains($0.id) }
            selection.subtract(ids)
        }
    }

    /// A rule as the list and the profile both name it.
    static func key(type: String, value: String, policy: String) -> String {
        "\(type.uppercased())|\(value.replacingOccurrences(of: " ", with: ""))|\(policy)"
    }

    /// A rule's menu, in groups; what cannot run for this rule is left out.
    static let rowMenu: [CommandEntry] = [
        .command(.showHitRequests), .separator,
        .command(.edit), .command(.insertAbove), .command(.toggleEnabled), .command(.batchEditRules), .separator,
        .command(.moveUp), .command(.moveDown), .command(.moveToTop), .command(.moveToBottom), .separator,
        .command(.delete),
    ]

    /// What a rule's menu and the main menu can do with `rule`. `targets` are the rows the
    /// command acts on: the system gives a row's menu the selection when the row is in it, else
    /// the row alone; the main menu acts on the selection.
    private func rowCommands(_ rule: RuleRow, targets: Set<Int>) -> CommandSet {
        var set = CommandSet()
        let editable = core.canChangeProfile
        let local = localLines[rule.id]
        let several = deletable(targets)
        // The requests this rule decided, in the panel.
        set.set(.showHitRequests) {
            core.requestFocus = RequestFocus(requestID: nil, host: rule.matchKey, rule: rule.matchKey)
            core.showPanel(.recent)
        }
        if targets.count > 1, !several.isEmpty {
            set.set(.delete, enabled: editable, title: String(format: L("删除所选 %lld 条规则"), several.count),
                    confirm: .alert(.init(title: String(format: L("删除 %lld 条规则"), several.count),
                                          message: L("将从当前配置中移除所选规则。可通过“编辑 > 撤销”恢复"), button: L("删除")))) { deleteRules(several) }
        } else if let local {
            set.set(.delete, enabled: editable && !local.isFinal,
                    confirm: .undoable) { delete(local) }
        }
        if rule.fromTemplate, let source = rule.source, let id = rule.sourceID {
            // The final rule catches what nothing else does: turning it off is not offered.
            let final = rule.type.uppercased() == "FINAL" || rule.type.uppercased() == "MATCH"
            set.set(.toggleEnabled, enabled: editable && !final,
                    title: final ? L("停用（最终规则不能停用）") : L("停用此条来自「\(source)」的规则")) { setSkipped(id, source: source, true) }
        } else if let local {
            let movable = editable && !local.isFinal
            // Several local rules move together to an edge; one step up or down is for one rule.
            let moving = several.count > 1 ? several : [rule.id]
            set.set(.edit, enabled: editable) { ruleEdit = local }
            set.set(.insertAbove, enabled: editable) { ruleEdit = local.inserting() }
            set.set(.moveUp, enabled: movable) { moveLocal(local, by: -1) }
            set.set(.moveDown, enabled: movable) { moveLocal(local, by: 1) }
            set.set(.moveToTop, enabled: movable, title: edgeTitle(top: true, count: moving.count)) { moveToEdge(moving, top: true) }
            set.set(.moveToBottom, enabled: movable, title: edgeTitle(top: false, count: moving.count)) { moveToEdge(moving, top: false) }
        } else {
            set.set(.batchEditRules, enabled: editable) { editingRules = true }
        }
        return set
    }

    /// The main menu's 规则与策略 for this page: 新建 adds a rule; the rest act on the one selected rule.
    private var pageCommands: CommandSet {
        var set = CommandSet()
        if selection.count == 1, let id = selection.first, let rule = rules.first(where: { $0.id == id }) {
            set = rowCommands(rule, targets: selection)
            set[.delete] = nil // 编辑 → 删除 (⌫) deletes the selection
        }
        set.set(.newItem, enabled: core.canChangeProfile, title: L("新建规则…")) { ruleEdit = newRule() }
        return set
    }

    /// A rule as its profile line, for 拷贝.
    static func line(_ rule: RuleRow) -> String {
        ([rule.type, rule.value, rule.policy].filter { !$0.isEmpty } + (rule.options.isEmpty ? [] : [rule.options])).joined(separator: ",")
    }

    /// "移到规则开头" or, for several rules, "将 N 条规则移到最前".
    private func edgeTitle(top: Bool, count: Int) -> String {
        if count > 1 { return String(format: L(top ? "将 %lld 条规则移到规则开头" : "将 %lld 条规则移到最终规则之前"), count) }
        return L(top ? "移到规则开头" : "移到最终规则之前")
    }

    private func moveToEdge(_ moving: Set<Int>, top: Bool) {
        guard let snapshot = moving.first.flatMap({ localLines[$0]?.snapshot }),
              let text = Self.movedToEdge(rows: rules, local: localLines, moving: moving, top: top) else { return }
        let keys = rules.filter { moving.contains($0.id) }.map { Self.key(type: $0.type, value: $0.value, policy: $0.policy) }
        saveRules(text, expected: snapshot, select: keys)
    }

    /// The profile with the local rules `moving` put first in [Rule] (ahead of every source's
    /// line too, as a rule added "at the top" is) or last before FINAL. Nil when nothing moves.
    static func movedToEdge(rows: [RuleRow], local: [Int: InlineRuleEdit], moving: Set<Int>, top: Bool) -> String? {
        let edits = rows.filter { moving.contains($0.id) }.compactMap { local[$0.id] }
        guard !edits.isEmpty, edits.count == moving.count, !edits.contains(where: \.isFinal),
              let snapshot = edits.first?.snapshot, edits.allSatisfy({ $0.snapshot == snapshot }) else { return nil }
        let lines = Set(edits.compactMap(\.line))
        var document = StructuredConfig(snapshot)
        let others = document.sectionLines("Rule").filter { !lines.contains($0) }
        if top {
            guard let first = others.first else { return nil }
            guard document.moveLines(lines, before: first, in: "Rule") else { return nil }
        } else if let final = document.rules.first(where: { $0.value.isFinal && !lines.contains($0.id) })?.id {
            guard document.moveLines(lines, before: final, in: "Rule") else { return nil }
        } else {
            guard let last = others.last, document.moveLines(lines, after: last, in: "Rule") else { return nil }
        }
        let text = document.serialise()
        return text == snapshot ? nil : text
    }

    /// Deletes at once and offers 撤销 at the bottom of the window, instead of asking first.
    private func delete(_ edit: InlineRuleEdit) {
        var updated = StructuredConfig(edit.snapshot)
        guard let line = edit.line else { return }
        updated.delete(line, in: "Rule")
        let after = updated.serialise()
        collapse(Set(localLines.filter { $0.value.line == line }.map(\.key)))
        Task {
            if let error = await core.saveConfig(after, expected: edit.snapshot) { rulesLoadError = error; await load() }
            else {
                rulesLoadError = nil
                await load()
                core.offerUndo("已删除规则 \(edit.rule.type)", before: edit.snapshot, after: after)
            }
        }
    }

    private func restoreSkipped() {
        let text = core.readConfig()
        let updated = skipped.keys.reduce(text) { text, source in ManagedRules.clearSkipped(source: source, in: text) }
        Task {
            if let error = await core.saveConfig(updated, expected: text) { rulesLoadError = error } else { await load() }
        }
    }

    private func check() {
        guard !testing else { return }
        let submitted = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !submitted.isEmpty else { return }
        result = nil
        error = nil
        if core.state != .running {
            testing = true
            let path = core.configPath
            Task {
                defer { testing = false }
                await load()
                guard core.configPath == path, target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted else { return }
                guard rulesLoadError == nil else { error = rulesLoadError; return }
                if let hit = RuleMatcher.match(submitted, in: rules) {
                    result = RouteResult(target: submitted, rule: hit.matchKey, policy: hit.policy, outbound: hit.policy)
                } else { error = "无规则匹配此目标，且配置缺少最终规则" }
            }
            return
        }
        testing = true
        // Bound to the profile and core it was asked of: an answer arriving after a switch
        // is the old profile's routing, not this one's.
        let path = core.configPath, generation = core.controlGeneration
        Task {
            defer { testing = false }
            do {
                let answer = try await core.route(submitted)
                guard core.acceptsControlReply(path: path, generation: generation) else { return }
                if target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted { result = answer; error = nil }
            } catch {
                guard core.acceptsControlReply(path: path, generation: generation) else { return }
                if target.trimmingCharacters(in: .whitespacesAndNewlines) == submitted { result = nil; self.error = "规则测试失败\n\(error.localizedDescription)" }
            }
        }
    }
}

/// What the rules inspector follows: the page on screen, the selection and the rules it reads.
private struct RulesInspectorKey: Equatable {
    let active: Bool
    let selection: Set<Int>
    let rules: [RuleRow]
    let local: Set<Int>
    let editable: Bool
}

/// Where a rule comes from, in one place for the table and the inspector: a source (template or
/// subscription), the profile itself (本地), or neither: a module's, applied by the core and not
/// in the profile (VM 12-12 read those as 本地).
struct RuleOrigin {
    let rule: RuleRow
    let local: Bool
    /// A module's: the core names it (12-17); one without a name is from an older core.
    var isModule: Bool { rule.sourceKind == "module" || (rule.source == nil && !local) }
    var short: String {
        if isModule { return rule.source ?? L("来自模块") }
        return rule.source ?? (local ? L("本地") : L("来自模块"))
    }
    var long: String {
        if isModule { return rule.source.map { L("来自模块「\($0)」") } ?? L("来自模块") }
        return rule.source.map { L("来自「\($0)」") } ?? (local ? L("本地") : L("来自模块"))
    }
    var help: String {
        if isModule { return L("由启用的模块加入，在模块页管理") }
        if rule.source != nil { return L("来源规则随来源更新，在本地只能停用") }
        return local ? L("写入此配置的规则") : L("由启用的模块加入，在模块页管理")
    }
}

/// A rule's target in the rules table: the value from its start (`.tail`, 6.7), its options
/// (no-resolve…) after it in the same face, quieter, giving way first. A whole app reads as the
/// app, its icon and name, the identifier in the tooltip; FINAL is 最终规则.
struct RuleTargetCell: View {
    let rule: RuleRow
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if rule.type.uppercased() == "PROCESS-BUNDLE", let url = AppLookup.url(for: rule.value) {
                HStack(spacing: 8) {
                    Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 16, height: 16).alignmentGuide(.firstTextBaseline) { $0.height - 3 }
                    Text(verbatim: AppNames.appName(at: url)).cellForeground(DS.ink).lineLimit(1).truncationMode(.tail)
                }.appHelp(rule.value)
            } else if rule.value.isEmpty {
                Text(L("最终规则")).cellForeground(DS.ink2).lineLimit(1)
            } else {
                Text(verbatim: rule.value).font(DS.code).cellForeground(DS.ink)
                    .lineLimit(1).truncationMode(.tail).appHelp(rule.value)
            }
            if !rule.options.isEmpty {
                Text(verbatim: rule.options).font(DS.codeSmall).cellForeground(DS.ink2, soft: true).lineLimit(1).layoutPriority(-1)
            }
        }
    }
}

/// Offline rule matching for the common rule types, used while the core is stopped.
/// Types it can't judge without the core (GEOIP, PROCESS-NAME, …) are skipped.
enum RuleMatcher {
    static func match(_ target: String, in rules: [RuleRow]) -> RuleRow? {
        let host = hostPart(target).lowercased()
        for r in rules {
            let v = r.value.lowercased()
            switch r.type.uppercased() {
            case "DOMAIN": if host == v { return r }
            case "DOMAIN-SUFFIX": if host == v || host.hasSuffix("." + v) { return r }
            case "DOMAIN-KEYWORD": if host.contains(v) { return r }
            case "IP-CIDR": if let ip = ipv4(host), let (net, bits) = cidr(v), bits <= 32, bits == 0 || (ip ^ net) >> (32 - bits) == 0 { return r }
            case "FINAL": return r
            default: continue
            }
        }
        return nil
    }

    private static func hostPart(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("["), let end = t.firstIndex(of: "]") { return String(t[t.index(after: t.startIndex)..<end]) }
        if t.filter({ $0 == ":" }).count == 1, let c = t.lastIndex(of: ":"), Int(t[t.index(after: c)...]) != nil {
            return String(t[..<c]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func ipv4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let p = parts.compactMap { UInt32($0) }
        guard p.count == 4, p.allSatisfy({ $0 < 256 }) else { return nil }
        return p.reduce(0) { $0 << 8 | $1 }
    }

    private static func cidr(_ s: String) -> (UInt32, UInt32)? {
        let parts = s.split(separator: "/")
        guard parts.count == 2, let ip = ipv4(String(parts[0])), let bits = UInt32(parts[1]) else { return nil }
        return (ip, bits)
    }
}

// MARK: logs

/// The local rules of the current profile, edited as a whole and saved together.
/// A local rule opened from the rules list: the profile text it was read from and its line,
/// or a new rule (no line), optionally inserted before another line.
struct InlineRuleEdit: Identifiable {
    let id = UUID()
    let line: Int?
    let rule: StructuredConfig.Rule
    let snapshot: String
    var before: Int? = nil
    var isFinal: Bool { rule.isFinal }

    func inserting() -> InlineRuleEdit {
        var rule = StructuredConfig.Rule(); rule.policy = self.rule.policy
        return InlineRuleEdit(line: nil, rule: rule, snapshot: snapshot, before: line)
    }
}

struct LocalRulesSheet: View {
    @Environment(Core.self) var core
    @Environment(\.dismiss) private var dismiss
    @State private var original = ""
    @State private var text = ""
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        let managed = ProfileKind.of(original) != .custom
        VStack(alignment: .leading, spacing: 12) {
            // Named as the command that opens it: the single rule's sheet is 编辑规则 (VM 12-15).
            SheetHeader(icon: "line.3.horizontal.decrease.circle", title: "批量编辑规则",
                        detail: managed ? L("来源规则在原位置载入。此处编辑本地规则：位于来源规则之前的优先匹配，之后的在来源规则均未匹配时匹配") : L("自上而下匹配，命中第一条即停止"),
                        trailing: String(format: L("%d 条"), StructuredConfig(text).rules.count))
            StructuredConfigEditors(text: $text, section: "Rule").frame(maxHeight: .infinity)
            SheetFooter(error: error, primary: saving ? "正在保存…" : "保存", enabled: !saving && text != original, cancel: { dismiss() }, action: save)
        }
        .resizableSheet(width: 900, minWidth: 720, minHeight: 520, idealHeight: 660).interactiveDismissDisabled(saving)
        .onAppear { original = core.readConfig(); text = original }
    }

    private func save() {
        saving = true; error = nil
        Task {
            defer { saving = false }
            if let message = await core.saveConfig(text, expected: original) { error = message } else { dismiss() }
        }
    }
}

/// `SUBSCRIPTION-RULES,<source>,skip=<id>|<id>`: the source rules a managed profile leaves out.
enum ManagedRules {
    private static func fields(_ line: String) -> (String, [String])? {
        let trimmed = StructuredConfig.trim(line)
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false).map { StructuredConfig.trim(String($0)) }
        guard parts.count >= 2, parts[0].uppercased() == "SUBSCRIPTION-RULES" else { return nil }
        let ids = parts.dropFirst(2).first { $0.hasPrefix("skip=") }.map { $0.dropFirst(5).split(separator: "|").map(String.init) } ?? []
        return (parts[1], ids)
    }

    static func skipped(source: String, in text: String) -> [String] {
        ConfigText.lines(of: "Rule", in: text).compactMap(fields).first { $0.0 == source }?.1 ?? []
    }

    private static func rewrite(source: String, in text: String, _ change: ([String]) -> [String]) -> String? {
        var section = ""
        var changed = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let trimmed = StructuredConfig.trim(line)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") { section = trimmed; return line }
            guard section == "[Rule]", let (name, ids) = fields(line), name == source else { return line }
            changed = true
            let kept = change(ids)
            return "SUBSCRIPTION-RULES,\(name)" + (kept.isEmpty ? "" : ",skip=" + kept.joined(separator: "|"))
        }
        return changed ? lines.joined(separator: "\n") : nil
    }

    /// The profile with one source rule skipped or restored; nil when the source has no rule line.
    static func setSkipped(_ id: String, source: String, _ skip: Bool, in text: String) -> String? {
        rewrite(source: source, in: text) { ids in skip ? (ids.contains(id) ? ids : ids + [id]) : ids.filter { $0 != id } }
    }

    static func clearSkipped(source: String, in text: String) -> String {
        rewrite(source: source, in: text) { _ in [] } ?? text
    }
}

/// The rules table's surface: a card before macOS 26.1, none under Finder's toolbar.
private struct RulesSurface: ViewModifier {
    let card: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if card { content.glass() } else { content }
    }
}
