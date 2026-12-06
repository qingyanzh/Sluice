import AppKit
import Charts
import ServiceManagement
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
}

struct RuleView: View {
    @Environment(Core.self) var core
    @AppStorage("tableColumnShares") private var columnData = Data()
    @State private var rules: [RuleRow] = []
    @State private var rulesLoaded = false
    @State private var loadedPath = ""
    @State private var rulesLoadError: String?
    @State private var filter = ""
    @State private var target = "www.google.com"
    @State private var result: RouteResult?
    @State private var offline = false
    @State private var error: String?
    @State private var testing = false
    @State private var editingRules = false
    @State private var ruleEdit: InlineRuleEdit?
    /// Local rules of the list (by row id) with the profile line each was read from.
    @State private var localLines: [Int: InlineRuleEdit] = [:]
    @State private var skipped: [String: [String]] = [:]
    /// The selected rows (rule ids): clicked, ⌘- or ⇧-clicked for several, moved with ↑/↓, or the
    /// rule a request was opened at or a test hit. `selected` is the anchor (the row ⇧ extends
    /// from, ↑/↓ move from); Return edits a single selection and ⌫ deletes the selection.
    @State private var selection: Set<Int> = []
    /// A drag reordering local rules (`ListReorder`).
    @State private var reorder = ReorderState()
    /// A row to bring into view after a change (the rule just added, edited or moved).
    @State private var revealID: Int?
    /// Visual review only: rows shown as selected once the rules load.
    var previewSelection: Set<Int> = []
    /// The anchor of the selection.
    /// opened at or a test hit. Return edits it and ⌫ deletes it, as in Finder.
    @State private var selected: Int?
    @FocusState private var listFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The core writes `FINAL` and a rule's value as it parsed them; compare loosely.
    static func same(_ reported: String, _ key: String) -> Bool {
        let tidy = { (s: String) in s.replacingOccurrences(of: " ", with: "").uppercased() }
        return tidy(reported) == tidy(key) || (tidy(reported).hasPrefix("FINAL") && tidy(key) == "FINAL")
    }

    var body: some View {
        let rows = rules.filter {
            filter.isEmpty || $0.value.localizedCaseInsensitiveContains(filter) || $0.policy.localizedCaseInsensitiveContains(filter)
                || $0.type.localizedCaseInsensitiveContains(filter)
        }
        GeometryReader { _ in
            ScrollViewReader { scroller in
            ScrollView {
                VStack(alignment: .leading, spacing: finderStyle ? 0 : DS.gap) {
                    if !finderStyle { routeTest.entrance(0) }
                    if let rulesLoadError { ErrorText(raw: rulesLoadError) }
                    if !finderStyle {
                    HStack(alignment: .lastTextBaseline) {
                        SectionTitle(text: filter.isEmpty ? "\(L("规则")) \(rules.count)" : "\(L("规则")) \(rows.count) / \(rules.count)")
                        Spacer()
                        Text(skipped.isEmpty ? "双击或按 Return 编辑本地规则，⌘ 或 ⇧ 点按多选，拖动排序，⌫ 删除" : "双击或按 Return 编辑本地规则，来源规则可在右键菜单中停用").font(DS.body).foregroundStyle(DS.ink3)
                    }
                    }
                    // The list is only as tall as its rules: a short list stays short.
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            if !rulesLoaded && rulesLoadError == nil {
                                LoadingRows(label: "正在加载规则…", rows: 8, columns: ruleColumns).transition(.opacity)
                            } else if rulesLoaded && rows.isEmpty {
                                EmptyState(icon: "line.3.horizontal.decrease.circle", title: rules.isEmpty ? "暂无规则" : "没有匹配的规则",
                                           detail: rules.isEmpty ? "规则决定流量交给哪个策略组，在配置中添加第一条规则" : "尝试其他关键词，或清除搜索查看全部规则",
                                           action: rules.isEmpty ? ("添加规则", { editingRules = true }) : ("清除搜索", { filter = "" }))
                                    .frame(height: 180)
                            }
                            // Every other row a shade darker instead of lines between them.
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, rule in
                                let local = localLines[rule.id]
                                ruleRow(rule, number: filter.isEmpty ? index + 1 : rule.id,
                                        joinsAbove: index > 0 && selection.contains(rows[index - 1].id),
                                        joinsBelow: index + 1 < rows.count && selection.contains(rows[index + 1].id))
                                    .background(index % 2 == 1 ? DS.zebra : .clear).id(rule.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture(count: 2) { if let local, core.canChangeProfile { ruleEdit = local } }
                                    .simultaneousGesture(TapGesture().onEnded { click(rule.id, in: rows); listFocused = true })
                                    .accessibilityElement(children: .combine)
                                    .accessibilityAddTraits(selection.contains(rule.id) ? [.isButton, .isSelected] : .isButton)
                                    .accessibilityAction(named: L("修改")) { if let local, core.canChangeProfile { ruleEdit = local } }
                                    // Local rules move by dragging: above or below the row under the
                                    // pointer, the selection with them; FINAL takes drops but stays put.
                                    .reorderRow(list: "rules", id: rule.id, index: index, count: rows.count, state: $reorder,
                                                accepts: filter.isEmpty && core.canChangeProfile && !localLines.isEmpty,
                                                moving: local.map { $0.isFinal } == false ? { draggedRules(from: rule.id) } : nil,
                                                allows: { ids, gap in Self.reordered(rows: rules, local: localLines, moving: ids, gap: gap) != nil },
                                                perform: { ids, gap in dropRules(ids, at: gap) },
                                                preview: { ids in ReorderPreview(title: rulePreviewTitle(ids), count: ids.count) })
                                    .contextMenu { ContextCommands(Self.rowMenu, rowCommands(rule)) }
                            }
                        } header: { rulesHeader }
                    }
                    // Edge to edge under Finder's toolbar; a card before.
                    .modifier(RulesSurface(card: !finderStyle))
                    .appHelp(finderStyle ? L(skipped.isEmpty ? "双击或按 Return 编辑本地规则，⌘ 或 ⇧ 点按多选，拖动排序，⌫ 删除" : "双击或按 Return 编辑本地规则，来源规则可在右键菜单中停用") : "")
                    .animation(DS.highlight, value: rulesLoaded)
                    .focusable()
                    .focused($listFocused)
                    .focusEffectDisabled()
                    // ⌘A selects every rule shown, Esc clears the selection, as in Finder.
                    .onKeyPress(KeyEquivalent("a"), phases: .down) { press in
                        guard press.modifiers == .command, !rows.isEmpty else { return .ignored }
                        selection = Set(rows.map(\.id)); selected = rows.first?.id
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        guard !selection.isEmpty else { return .ignored }
                        selection = []; return .handled
                    }
                    .onKeyPress(.upArrow) { step(-1, in: rows, scroller) }
                    .onKeyPress(.downArrow) { step(1, in: rows, scroller) }
                    .onKeyPress(.return) {
                        guard selection.count == 1, let id = selection.first, let local = localLines[id], core.canChangeProfile else { return .ignored }
                        ruleEdit = local; return .handled
                    }
                    .onDeleteCommand {
                        guard core.canChangeProfile, !deletableSelection.isEmpty else { return }
                        deleteSelection()
                    }
                    // 编辑 → 拷贝: the selected rules as profile lines.
                    .onCopyCommand {
                        let lines = rows.filter { selection.contains($0.id) }.map(Self.line)
                        return lines.isEmpty ? [] : [NSItemProvider(object: lines.joined(separator: "\n") as NSString)]
                    }
                }
                .padding(.horizontal, finderStyle ? 0 : DS.gutter).padding(.bottom, finderStyle ? 0 : DS.gutter)
                .pageScrollContent()
            }
            .onChange(of: core.focusedRule, initial: true) { _, rule in reveal(rule, scroller) }
            .onChange(of: rulesLoaded) { _, loaded in
                reveal(core.focusedRule, scroller)
                if loaded, !previewSelection.isEmpty { selection = previewSelection }
            }
            .onChange(of: revealID) { _, id in
                guard let id else { return }
                withAnimation(reduceMotion ? nil : DS.spring) { scroller.scrollTo(id) }
                revealID = nil
            }
            }
        }
        // The count is in a status line at the bottom, as Finder's (docs/design-system.md 9.2).
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if finderStyle {
                VStack(spacing: 0) {
                    Divider()
                    HStack {
                        Text(filter.isEmpty ? L("\(rules.count) 条规则") : L("显示 \(rows.count) / \(rules.count) 条规则"))
                        Spacer()
                    }
                    .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                    .padding(.horizontal, DS.gutter).padding(.vertical, 8)
                }
                .background(Backdrop())
            }
        }
        .paneHeader {
            if #available(macOS 26.1, *) {
                PaneHeader(title: "规则", inToolbar: true) {} trailing: {}
                    .modifier(PageToolbar(items: toolbarItems))
            } else {
            PaneHeader(title: "规则", subtitle: Pane.rule.subtitle) {
                SearchField(prompt: "搜索规则", text: $filter, width: 160)
            } trailing: {
                let disabled = skipped.values.map(\.count).reduce(0, +)
                if disabled > 0 {
                    Button("恢复已停用的 \(disabled) 条") { restoreSkipped() }.glassButton()
                        .appHelp("重新启用所有来自来源、已在本机停用的规则")
                }
                Button { editingRules = true } label: { CommandLabel(.batchEditRules) }
                    .glassButton().adaptiveAction(AppCommand.batchEditRules.shortTitle, help: "在表格中多选、批量修改和排序本地规则").disabled(!core.canChangeProfile)
                Button { ruleEdit = newRule() } label: { CommandLabel(.addRule) }
                    .glassButton(prominent: true).adaptiveAction(AppCommand.addRule.shortTitle, help: "添加一条本地规则，放在最终规则之前").disabled(!core.canChangeProfile)
                    .guideAnchor(.addRule)
            }
            }
        }
        .sheet(isPresented: $editingRules, onDismiss: { Task { await load() } }) { LocalRulesSheet() }
        .sheet(item: $ruleEdit) { edit in
            let document = StructuredConfig(edit.snapshot)
            RuleConfigSheet(rule: edit.rule, isNew: edit.line == nil, policies: document.policies,
                            groups: document.groups.map(\.value.name)) { rule, atTop in
                guard core.readConfig() == edit.snapshot else { return L("配置已被修改，请关闭后重新打开") }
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
        .onChange(of: target) { result = nil; error = nil; offline = false }
        // The main menu acts on the selected rule (design-system.md 3.4).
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
        // The answer points at its rule in the table: marked and scrolled into view.
        .onChange(of: result?.rule) { _, rule in if let rule { core.focusedRule = rule } }
    }

    /// Moves the selection one row and keeps it in view.
    private func step(_ offset: Int, in rows: [RuleRow], _ scroller: ScrollViewProxy) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        let index = selected.flatMap { id in rows.firstIndex { $0.id == id } }.map { $0 + offset } ?? (offset > 0 ? 0 : rows.count - 1)
        let row = rows[min(max(index, 0), rows.count - 1)]
        selected = row.id
        selection = [row.id]
        scroller.scrollTo(row.id)
        return .handled
    }

    /// Marks `rule` and scrolls to it, clearing the search so it is in the list.
    private func reveal(_ rule: String?, _ scroller: ScrollViewProxy) {
        guard let rule, rulesLoaded, let row = rules.first(where: { RuleView.same(rule, $0.matchKey) }) else { return }
        filter = ""
        selected = row.id
        selection = [row.id]
        core.focusedRule = nil
        withAnimation(DS.spring) { scroller.scrollTo(row.id, anchor: .center) }
    }

    private let defaultColumns: [CGFloat] = [0.06, 0.20, 0.50, 0.24]
    private var ruleColumns: [CGFloat] { ColumnSizing.shares(in: columnData, key: "RulesBrowser", fallback: defaultColumns) }

    private var rulesHeader: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 32 - 36)
            HStack(spacing: 12) {
                ForEach(Array(["序号", "类型", "匹配目标 / 选项", "出站策略"].enumerated()), id: \.offset) { index, title in
                    Text(title).font(DS.footnote).foregroundStyle(DS.ink2)
                        .frame(width: (width * ruleColumns[index]).rounded(), alignment: .leading)
                        .overlay(alignment: .trailing) {
                            if index < 3 {
                                ColumnResizeHandle { delta in
                                    columnData = ColumnSizing.saving(ColumnSizing.resize(ruleColumns, divider: index, delta: delta, available: width), key: "RulesBrowser", in: columnData)
                                } reset: {
                                    columnData = ColumnSizing.saving(defaultColumns, key: "RulesBrowser", in: columnData)
                                }.offset(x: 12)
                            }
                        }
                }
            }.padding(.horizontal, 12).frame(height: 30)
        }.frame(height: 30)
        // A pinned header draws on its own layer, outside the card's clip, so it carries the
        // card's rounded top corners itself.
        .surfaceFill(DS.surface, in: UnevenRoundedRectangle(topLeadingRadius: DS.radius, topTrailingRadius: DS.radius, style: .continuous))
    }

    /// `number` is the rule's place in the list as shown (its position while unfiltered, so a
    /// rule moved by dragging is numbered for its new place at once).
    /// Selected neighbours (`joinsAbove`, `joinsBelow`) join into one block, rounded only at its
    /// outer corners, as a run of selected rows is in Finder.
    private func ruleRow(_ rule: RuleRow, number: Int, joinsAbove: Bool = false, joinsBelow: Bool = false) -> some View {
        // The test's answer says 命中; selection alone is the same blue without the word.
        let matched = result.map { $0.rule.caseInsensitiveCompare(rule.matchKey) == .orderedSame } ?? false
        let hit = matched || selection.contains(rule.id)
        return GeometryReader { geometry in
            let width = max(0, geometry.size.width - 32 - 36)
            HStack(spacing: 12) {
                Text("\(number)").font(DS.codeSmall).foregroundStyle(hit ? Color.white.opacity(0.8) : DS.ink3)
                    .frame(width: (width * ruleColumns[0]).rounded(), alignment: .leading)
                // The type as a quiet monospaced label, the same as in requests and the dashboard.
                RuleTypeTag(type: rule.type)
                    .frame(width: (width * ruleColumns[1]).rounded(), alignment: .leading).clipped()
                // One line in one type family: the value in monospaced ink, its options after it
                // in the same face, quieter.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // A whole app reads as the app: its icon and name, the identifier as the tooltip.
                    if rule.type.uppercased() == "PROCESS-BUNDLE", let url = AppLookup.url(for: rule.value) {
                        HStack(spacing: 8) {
                            Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 16, height: 16).alignmentGuide(.firstTextBaseline) { $0.height - 3 }
                            Text(verbatim: AppNames.appName(at: url)).font(DS.body.weight(hit ? .semibold : .regular)).lineLimit(1)
                                .foregroundStyle(hit ? Color.white : DS.ink)
                        }.appHelp(rule.value)
                    } else if rule.value.isEmpty {
                        Text("最终规则").font(DS.body).foregroundStyle(hit ? Color.white : DS.ink2).lineLimit(1)
                    } else {
                        Text(verbatim: rule.value).font(hit ? DS.codeStrong : DS.code)
                            .foregroundStyle(hit ? Color.white : DS.ink).lineLimit(1).truncationMode(.middle).appHelp(rule.value)
                    }
                    if !rule.options.isEmpty {
                        Text(verbatim: rule.options).font(DS.codeSmall).foregroundStyle(hit ? Color.white.opacity(0.8) : DS.ink3).lineLimit(1).layoutPriority(-1)
                    }
                }.frame(width: (width * ruleColumns[2]).rounded(), alignment: .leading)
                HStack(spacing: 4) {
                    if matched { Text("命中").font(DS.captionStrong).foregroundStyle(.white) }
                    OutboundTag(name: rule.policy)
                }.frame(width: (width * ruleColumns[3]).rounded(), alignment: .leading).clipped()
            }
            .padding(.horizontal, 12).frame(height: 30)
            // The matched rule is selected like a row in the requests table: blue, white text;
            // the type and policy tags switch to their selected look (`backgroundProminence`).
            .background {
                if hit {
                    let above = joinsAbove && selection.contains(rule.id), below = joinsBelow && selection.contains(rule.id)
                    UnevenRoundedRectangle(topLeadingRadius: above ? 0 : DS.tagRadius, bottomLeadingRadius: below ? 0 : DS.tagRadius,
                                           bottomTrailingRadius: below ? 0 : DS.tagRadius, topTrailingRadius: above ? 0 : DS.tagRadius,
                                           style: .continuous)
                        .fill(Color(nsColor: .selectedContentBackgroundColor))
                        .padding(.horizontal, 4).padding(.top, above ? 0 : 2).padding(.bottom, below ? 0 : 2)
                }
            }
            .environment(\.backgroundProminence, hit ? .increased : .standard)
        }.frame(height: 30)
    }

    private var finderStyle: Bool { if #available(macOS 26.1, *) { true } else { false } }
    @State private var testShown = false
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    /// The search field shortens on a narrow page (measured in the running window, macOS 27).
    static let searchFits = ToolbarFit(iconsOnly: 530, withText: 630)

    @available(macOS 26.1, *)
    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        let disabled = skipped.values.map(\.count).reduce(0, +)
        PageItem("rules.test") {
            Button { testShown.toggle() } label: { CommandLabel(.testRule) }
                .actionHelp(AppCommand.testRule.shortTitle, detail: "输入主机，查看它会匹配哪条规则、交给哪个策略组")
                .solidPopover(isPresented: $testShown, arrowEdge: .bottom) {
                    routeTestBody.padding(16).frame(width: 440)
                }
        }
        PageItem("rules.batch") {
            Button { editingRules = true } label: { CommandLabel(.batchEditRules) }
                .disabled(!core.canChangeProfile)
                .actionHelp(AppCommand.batchEditRules.shortTitle, detail: "在表格中多选、批量修改和排序本地规则")
        }
        PageItem("rules.add") {
            Button { ruleEdit = newRule() } label: { CommandLabel(.addRule) }
                .disabled(!core.canChangeProfile)
                .actionHelp(AppCommand.addRule.shortTitle, detail: "添加一条本地规则，放在最终规则之前")
                .guideAnchor(.addRule)
        }
        if disabled > 0 {
            PageItem("rules.more") {
                Menu {
                    Button("恢复已停用的 \(disabled) 条规则") { restoreSkipped() }
                } label: { Label("更多", systemImage: "ellipsis") }
                .toolbarMenu(indicator: false)
                .actionHelp("更多", detail: "重新启用所有来自来源、已在本机停用的规则")
            }
        }
        PageSearch(id: "rules", prompt: "搜索规则", text: $filter,
                   full: Self.searchFits.fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }

    /// The rule test as one compact toolbar row; its answer sits on the same line.
    private var routeTest: some View {
        routeTestBody
            .padding(.horizontal, 12).padding(.vertical, 8)
            .glass()
    }

    /// The field, the test and its answer: a card above the table before macOS 26.1, the
    /// toolbar's 测试规则 popover after.
    private var routeTestBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "scope").font(DS.bodyStrong).foregroundStyle(DS.ink2)
                    .accessibilityHidden(true)
                // The field's own prompt, hidden by an input method's composition.
                QuietTextField(text: $target, prompt: Text(L("测试主机，如 www.google.com")))
                    .textFieldStyle(.plain).font(.body).onSubmit(check)
                    .accessibilityLabel("测试主机")
                    .padding(.horizontal, 12).frame(height: DS.controlHeight)
                    .controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), interactive: false)
                    .frame(minWidth: 180, maxWidth: .infinity)
                Button(testing ? "正在测试…" : "测试", action: check).glassButton().disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testing)
                    .appHelp(target.isEmpty ? "先输入要测试的主机" : "查看目标会匹配哪条规则，不会真正建立连接")
                Spacer(minLength: 8)
                // How the answer is reached, as a status chip rather than a loose caption.
                StatusBadge(text: L(core.state == .running ? "内核判定" : "离线匹配"), tone: core.state == .running ? DS.ok : .secondary)
                    .appHelp(core.state == .running ? "由运行中的内核判定" : "内核未运行：按配置自上而下离线匹配，策略组的实际选择以运行时为准")
            }
                if let result {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
                        Text(result.rule).font(DS.bodyStrong).lineLimit(1).truncationMode(.middle)
                        Text("·").foregroundStyle(DS.ink3)
                        Text(subscriptionNodeLabel(result.policy)).font(DS.body).foregroundStyle(DS.ink2).lineLimit(1)
                        OutboundTag(name: result.outbound)
                    }
                    .transition(.opacity)
                }
            if offline {
                Text("离线预览会跳过 GEOSITE、GEOIP、规则集和需要 DNS 解析的规则，实际路由以启动后的内核结果为准")
                    .font(DS.footnote).foregroundStyle(DS.warn).fixedSize(horizontal: false, vertical: true)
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
            rules = loaded
            localLines = Self.localLines(rows: loaded, text: text)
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

    /// Click selects one row; ⌘-click adds or removes a row; ⇧-click selects the rows from the
    /// anchor, as in Finder.
    private func click(_ id: Int, in rows: [RuleRow]) {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.shift), let anchor = selected,
           let start = rows.firstIndex(where: { $0.id == anchor }), let end = rows.firstIndex(where: { $0.id == id }) {
            let range = Set(rows[min(start, end)...max(start, end)].map(\.id))
            selection = modifiers.contains(.command) ? selection.union(range) : range
        } else if modifiers.contains(.command) {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            selected = id
        } else {
            selection = [id]; selected = id
        }
    }

    /// The selected rules that can be deleted or moved: local ones, not FINAL.
    private var deletableSelection: Set<Int> {
        selection.filter { localLines[$0].map { !$0.isFinal } ?? false }
    }

    /// What a drag that starts on `id` moves: the selection when the row is part of it, else the row.
    private func draggedRules(from id: Int) -> Set<Int> {
        if selection.contains(id), deletableSelection.count > 1 { return deletableSelection }
        selection = [id]; selected = id
        return [id]
    }

    private func rulePreviewTitle(_ ids: Set<Int>) -> String {
        guard let first = rules.first(where: { ids.contains($0.id) }) else { return "" }
        return first.value.isEmpty ? first.type : "\(first.type),\(first.value)"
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
            if let error = await core.saveConfig(text, expected: snapshot) {
                rulesLoadError = error
                await load()
            } else {
                rulesLoadError = nil
                await load()
                selection = landed
                selected = landed.min()
            }
        }
        return true
    }

    /// Deletes the selected local rules at once and offers 撤销, as a single deletion does.
    private func deleteSelection() {
        let edits = deletableSelection.compactMap { localLines[$0] }
        guard let snapshot = edits.first?.snapshot, edits.allSatisfy({ $0.snapshot == snapshot }) else { return }
        if edits.count == 1, let edit = edits.first { delete(edit); return }
        var updated = StructuredConfig(snapshot)
        do { try updated.deleteBatch(Set(edits.compactMap(\.line)), in: "Rule") } catch { rulesLoadError = error.localizedDescription; return }
        let after = updated.serialise()
        collapse(deletableSelection)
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
                selected = first
                revealID = first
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

    /// What a rule's menu and the main menu can do with `rule` (and the selection it is in).
    private func rowCommands(_ rule: RuleRow) -> CommandSet {
        var set = CommandSet()
        let editable = core.canChangeProfile
        let local = localLines[rule.id]
        // The requests this rule decided, in the panel (design-system.md 3.3).
        set.set(.showHitRequests) {
            core.requestFocus = RequestFocus(requestID: nil, host: rule.matchKey)
            core.showPanel(.recent)
        }
        if selection.count > 1, selection.contains(rule.id), !deletableSelection.isEmpty {
            set.set(.delete, enabled: editable, title: String(format: L("删除所选 %lld 条规则"), deletableSelection.count), destructive: true) { deleteSelection() }
        } else if let local {
            set.set(.delete, enabled: editable && !local.isFinal, destructive: true) { delete(local) }
        }
        if let source = rule.source, let id = rule.sourceID {
            set.set(.toggleEnabled, enabled: editable, title: L("停用这条来自「\(source)」的规则")) { setSkipped(id, source: source, true) }
        } else if let local {
            let movable = editable && !local.isFinal
            set.set(.edit, enabled: editable) { ruleEdit = local }
            set.set(.insertAbove, enabled: editable) { ruleEdit = local.inserting() }
            set.set(.moveUp, enabled: movable) { moveLocal(local, by: -1) }
            set.set(.moveDown, enabled: movable) { moveLocal(local, by: 1) }
            set.set(.moveToTop, enabled: movable, title: edgeTitle("移到最前", for: rule.id)) { moveToEdge(from: rule.id, top: true) }
            set.set(.moveToBottom, enabled: movable, title: edgeTitle("移到最后", for: rule.id)) { moveToEdge(from: rule.id, top: false) }
        } else {
            set.set(.batchEditRules, enabled: editable) { editingRules = true }
        }
        return set
    }

    /// The main menu's 规则与策略 for this page: 新建 adds a rule; the rest act on the one selected rule.
    private var pageCommands: CommandSet {
        var set = CommandSet()
        if selection.count == 1, let id = selection.first, let rule = rules.first(where: { $0.id == id }) {
            set = rowCommands(rule)
            set[.delete] = nil // 编辑 → 删除 (⌫) deletes the selection
        }
        set.set(.newItem, enabled: core.canChangeProfile, title: L("新建规则…")) { ruleEdit = newRule() }
        return set
    }

    /// A rule as its profile line, for 拷贝.
    static func line(_ rule: RuleRow) -> String {
        ([rule.type, rule.value, rule.policy].filter { !$0.isEmpty } + (rule.options.isEmpty ? [] : [rule.options])).joined(separator: ",")
    }

    /// "移到最前" or, for a selection of several that includes this row, "将 N 条规则移到最前".
    private func edgeTitle(_ title: String, for id: Int) -> String {
        let count = selection.contains(id) ? deletableSelection.count : 1
        return count > 1 ? String(format: L(title == "移到最前" ? "将 %lld 条规则移到最前" : "将 %lld 条规则移到最后"), count) : L(title)
    }

    private func moveToEdge(from id: Int, top: Bool) {
        let moving = selection.contains(id) && deletableSelection.count > 1 ? deletableSelection : [id]
        guard let snapshot = localLines[id]?.snapshot,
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
                offline = true
                guard rulesLoadError == nil else { error = rulesLoadError; return }
                if let hit = RuleMatcher.match(submitted, in: rules) {
                    result = RouteResult(target: submitted, rule: hit.matchKey, policy: hit.policy, outbound: hit.policy)
                } else { error = "没有规则命中这个目标，且配置里没有 FINAL 规则" }
            }
            return
        }
        offline = false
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
            SheetHeader(icon: "line.3.horizontal.decrease.circle", title: "编辑规则",
                        detail: managed ? L("来源规则在原位置载入。这里编辑本地规则：写在它之前的先匹配，之后的在来源规则都未命中时匹配") : L("自上而下匹配，命中即停止"),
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
