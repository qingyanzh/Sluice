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
    /// The columns people chose from the header menu, their order and widths.
    @StoredData("rules.columns") private var savedColumns
    /// The selected rules in the window's inspector (`RulesInspectorPane`).
    @State private var inspection = RulesInspection()
    @AppStorage("rules.inspector") private var showInspector = true
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    /// The connections each rule decided, by row id, while the core runs and the page shows.
    @State private var hits: [Int: UInt64] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pageWidth) private var pageWidth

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
            if let rulesLoadError {
                ErrorText(raw: rulesLoadError).padding(.horizontal, DS.pageMargin(pageWidth)).padding(.bottom, DS.gap)
            }
            table(rows)
                .overlay { if rows.isEmpty { emptyState.transition(.opacity) } }
                .animation(DS.highlight, value: rulesLoaded)
                .onTableCard(width: pageWidth)
        }
        .background(PageSurface())
        .onChange(of: core.focusedRule, initial: true) { _, rule in reveal(rule) }
        .onChange(of: rulesLoaded) { _, loaded in
            reveal(core.focusedRule)
            if loaded, !previewSelection.isEmpty { selection = previewSelection }
        }
        .paneHeader {
            PaneHeader(title: "规则", inToolbar: true) {} trailing: { count(shown: rows.count) }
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
                saveRules(updated.serialise(), expected: edit.snapshot, undo: edit.line == nil ? "添加规则" : "编辑规则",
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
    /// A module's rules come from outside the profile too (with no subscription the
    /// column was hidden and a module's rule read as local).
    private var hasSources: Bool { rules.contains { $0.source != nil || localLines[$0.id] == nil } }

    /// The widest policy name in the rules, as the column draws it (body face, cell margins): at a
    /// fixed 140 pt “🚀 节点选择” was cut while the target column had 800 pt to spare.
    nonisolated static func policyWidth(_ policies: some Sequence<String>) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = Set(policies).map { (Outbound.title($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(280, max(100, (widest + 20).rounded(.up)))
    }

    /// The columns; on a narrow page the source goes first, then the hits, then the type.
    private var columns: [CardColumn<RuleRow>] {
        // Numbered by place in the whole list, so a search keeps each rule's number and a rule
        // moved by dragging is numbered for its new place at once.
        let place = Dictionary(rules.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: { a, _ in a })
        let hits = hits, local = localLines, policy = Self.policyWidth(rules.map(\.policy))
        var columns: [CardColumn<RuleRow>] = [
            CardColumn("number", "序号", width: 60, min: 60, max: 72, trailing: true) { rule in
                Text(verbatim: "\(place[rule.id] ?? rule.id)").monospacedDigit().foregroundStyle(DS.ink2)
            },
            // As wide as the longest type (PROCESS-BUNDLE): the tag never wraps or cuts.
            CardColumn("type", "类型", width: 136, min: 124, max: 170, hide: 3) { rule in RuleTypeTag(type: rule.type) },
            CardColumn("target", "匹配目标", width: 220, min: 160, fills: true) { rule in RuleTargetCell(rule: rule) },
            CardColumn("policy", "出站策略", width: policy, min: min(policy, 140), max: 320) { rule in OutboundTag(name: rule.policy) },
        ]
        // Not offered for a profile written here, whose every rule is this Mac's.
        if hasSources {
            columns.append(CardColumn("source", "来源", width: 120, min: 64, max: 200, hide: 1) { rule in
                let origin = RuleOrigin(rule: rule, local: local[rule.id] != nil)
                Text(verbatim: origin.short).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail).appHelp(origin.help)
            })
        }
        // The connections the rule decided while the core runs (`GET /v1/rules`).
        columns.append(CardColumn("hits", "命中", width: 72, min: 56, max: 100, trailing: true, hide: 2) { rule in
            Text(verbatim: hits[rule.id].map { DisplayFormat.count(Int($0)) } ?? DisplayFormat.none)
                .monospacedDigit().foregroundStyle(hits[rule.id] == nil ? DS.inkFaint : (hits[rule.id] ?? 0) > 0 ? DS.ink : DS.ink2)
        })
        return columns
    }

    /// Rules match top to bottom, so their order is their meaning: no column sorts.
    private func table(_ rows: [RuleRow]) -> some View {
        CardTable(name: hasSources ? "rules.sources" : "rules", rows: rows, columns: columns, selection: $selection, savedColumns: $savedColumns, active: pageActive,
                  scrollTarget: $scrollTarget,
                  // Local rules other than FINAL move by dragging, the selection with them, where
                  // local rules can go (`reordered`).
                  move: CardRowMove(canDrag: { filter.isEmpty && core.canChangeProfile && localLines[$0].map { !$0.isFinal } ?? false },
                                    text: { id in rules.first { $0.id == id }.map(Self.line) ?? "" },
                                    accepts: { Self.reordered(rows: rules, local: localLines, moving: $0, gap: $1) != nil },
                                    drop: { _ = dropRules($0, at: $1) }),
                  typeSelect: { $0.value },
                  menu: { ids in
                      if let id = ids.min(), let rule = rules.first(where: { $0.id == id }) { return (Self.rowMenu, rowCommands(rule, targets: ids)) }
                      return ([.command(.addRule)], .one(.addRule) { ruleEdit = newRule() })
                  },
                  // Double-click and Return edit a local rule.
                  open: { ids in
                      guard ids.count == 1, let id = ids.first, let local = localLines[id], core.canChangeProfile else { return }
                      ruleEdit = local
                  },
                  // ⌫ runs the menu's delete, with its confirmation.
                  delete: {
                      guard let first = rows.first(where: { selection.contains($0.id) }) else { return }
                      rowCommands(first, targets: selection)[.delete].map { if $0.enabled { $0.perform() } }
                  },
                  // 编辑 → 拷贝: the selected rules as profile lines.
                  copy: {
                      let lines = rows.filter { selection.contains($0.id) }.map(Self.line)
                      return lines.isEmpty ? nil : lines.joined(separator: "\n")
                  })
            // Another set of columns is another table.
            .id(hasSources)
            .appHelp(L(skipped.isEmpty && !hasSources ? "双击或按 Return 编辑本地规则，拖动本地规则排序，⌫ 删除" : "双击或按 Return 编辑本地规则，右键可停用来源规则"))
    }

    /// Why the table is empty, in the system's empty view.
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

    /// The count, and the count the search leaves.
    private func count(shown: Int) -> some View {
        Text(verbatim: shown == rules.count || filter.isEmpty
             ? L("\(DisplayFormat.count(rules.count)) 条规则")
             : L("显示 \(DisplayFormat.count(shown)) / \(DisplayFormat.count(rules.count)) 条规则"))
            .monospacedDigit()
    }

    @State private var testShown = false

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

    private var routeTestBody: some View {
        let running = core.state == .running
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "scope").font(DS.bodyStrong).foregroundStyle(DS.ink2)
                    .accessibilityHidden(true)
                // The field's own prompt, hidden by an input method's composition.
                // The system's text field (no longer a plain field on drawn glass).
                QuietTextField(text: $target, prompt: Text(L("测试主机，如 www.google.com")).foregroundStyle(DS.ink2))
                    .textFieldStyle(FormCardFieldStyle()).onSubmit(check)
                    .accessibilityLabel("测试主机")
                    .frame(minWidth: 180, maxWidth: .infinity)
                Button(testing ? "正在测试…" : "测试", action: check).glassButton().disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testing)
                    .appHelp(target.isEmpty ? "输入要测试的主机" : "查看目标匹配的规则，不建立连接")
                Spacer(minLength: 8)
                // How the answer is reached: a plain fact, not a verdict; what offline
                // matching leaves out is in its tooltip.
                Text(L(running ? "内核判定" : "离线匹配")).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    .appHelp(running ? "由运行中的内核判定" : "Sluice 未运行：按配置自上而下离线匹配，跳过 GEOSITE、GEOIP、规则集和需要 DNS 解析的规则，策略组的实际选择以运行时为准")
            }
                if let result {
                    // One run of words that wraps: rule · group → exit, whole (the rule and the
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
            if let error = await core.saveConfig(updated, expected: text, undo: .named("修改规则")) { rulesLoadError = error } else { await load() }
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
        saveRules(updated.serialise(), expected: edit.snapshot, undo: "移动规则",
                  select: [Self.key(type: edit.rule.type, value: edit.rule.value, policy: edit.rule.policy)])
    }

    /// The rules of `ids` that can be deleted or moved: local ones, not FINAL.
    private func deletable(_ ids: Set<Int>) -> Set<Int> {
        ids.filter { localLines[$0].map { !$0.isFinal } ?? false }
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
            if let error = await core.saveConfig(text, expected: snapshot, undo: .named("移动规则")) {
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
            if let error = await core.saveConfig(after, expected: snapshot, undo: .named("删除规则")) { rulesLoadError = error; await load() }
            else {
                rulesLoadError = nil
                await load()
                core.offerUndo(String(format: L("已删除 %lld 条规则"), edits.count))
            }
        }
    }

    /// Writes the rules and reloads the list; `select` (rule keys, `RuleView.key`) become the
    /// selection afterwards and the first is scrolled to, so the rules a change touched are the
    /// ones marked, wherever they landed.
    private func saveRules(_ text: String, expected: String, undo: String, select keys: [String] = []) {
        Task {
            if let error = await core.saveConfig(text, expected: expected, undo: .named(undo)) { rulesLoadError = error; await load() }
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
        saveRules(text, expected: snapshot, undo: "移动规则", select: keys)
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
            if let error = await core.saveConfig(after, expected: edit.snapshot, undo: .named("删除规则")) { rulesLoadError = error; await load() }
            else {
                rulesLoadError = nil
                await load()
                core.offerUndo("已删除规则 \(edit.rule.type)")
            }
        }
    }

    private func restoreSkipped() {
        let text = core.readConfig()
        let updated = skipped.keys.reduce(text) { text, source in ManagedRules.clearSkipped(source: source, in: text) }
        Task {
            if let error = await core.saveConfig(updated, expected: text, undo: .named("修改规则")) { rulesLoadError = error } else { await load() }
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

/// A rule's target in the rules table: the value from its start (`.tail`), its options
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
            // Named as the command that opens it: the single rule's sheet is 编辑规则.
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
            if let message = await core.saveConfig(text, expected: original, undo: .named("批量编辑规则")) { error = message } else { dismiss() }
        }
    }
}

/// The rules table's surface: a card before macOS 26.1, none under Finder's toolbar.
