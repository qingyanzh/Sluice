import SwiftUI
import AppKit

/// All modes edit ConfigDraft.text. The Config pane owns validation/save/reload.
struct StructuredConfigEditors: View {
    @Environment(Core.self) var core
    @Binding var text: String
    var section: String
    var parsedDocument: StructuredConfig? = nil
    @AppStorage("tableColumnShares") private var columnData = Data()
    @State private var selection: Set<Int> = []
    @State private var anchor: Int?
    /// A drag reordering rows (`ListReorder`).
    @State private var reorder = ReorderState()
    /// One sheet at a time, through one `.sheet(item:)`.
    @State private var editing: Editing?
    @State private var batchError: String?

    private var document: StructuredConfig { parsedDocument ?? StructuredConfig(text) }
    private var ids: [Int] { section == "Rule" ? document.rules.map(\.id) : document.strategyGroups.map(\.id) }
    private var singleSelection: Int? { selection.count == 1 ? selection.first : nil }
    private var allSelected: Bool { !ids.isEmpty && selection.count == ids.count }

    var body: some View {
        // Lives in a dialog: the dialog supplies the margin and the title with the count, so the
        // editor is a toolbar over a grouped card, never a page panel (`glassPanel`) of its own.
        VStack(alignment: .leading, spacing: 12) {
            editorToolbar
            if document.unparsedCount(in: section) > 0 {
                Label("部分行无法以表格显示，已保留原文，需在文本中编辑", systemImage: "info.circle")
                    .font(DS.body).foregroundStyle(DS.ink2)
            }
            if let batchError { ErrorText(raw: batchError) }
            Group { if section == "Rule" { ruleTable } else { groupTable } }
                .clipShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                .groupedCard()
        }
        .sheet(item: $editing) { editing in
            switch editing {
            case .rule(let request):
                RuleConfigSheet(rule: request.rule, isNew: request.line == nil, policies: document.policies,
                                groups: document.groups.map(\.value.name),
                                hasFinal: document.rules.contains { $0.value.isFinal }) { rule, atTop in
                    guard text == request.snapshot else { return Self.draftChanged }
                    guard !document.secondFinal(rule, at: request.line) else { return L(StructuredConfig.secondFinalReason) }
                    mutate { atTop ? $0.prependRule(rule) : $0.setRule(rule, at: request.line) }
                    return nil
                }
            case .group(let request):
                GroupConfigSheet(group: request.group, isNew: request.line == nil, policies: document.policies,
                                 sourceNames: StructuredConfig(request.snapshot).subscriptionNames,
                                 chainNames: Set(StructuredConfig(request.snapshot).chainNodes.map { $0.value.name }),
                                 loadCatalog: { try await core.subscriptionCatalog(in: request.snapshot) },
                                 failureText: core.catalogFailureText) { group in
                    guard text == request.snapshot else { return Self.draftChanged }
                    guard !document.groups.contains(where: { $0.id != request.line && $0.value.name == group.name }),
                          !document.policies.filter({ !document.groups.map { $0.value.name }.contains($0) }).contains(group.name),
                          !ConfigText.lines(of: "Subscription", in: text).contains(where: { $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == group.name })
                    else { return L("已有同名的策略组、节点或订阅") }
                    mutate { $0.setGroup(group, at: request.line) }
                    return nil
                }
            case .batch(let request):
                ConfigBatchEditSheet(section: request.section, count: request.ids.count, policies: document.policies) { patch in
                    guard text == request.snapshot else { return Self.draftChanged }
                    do {
                        var updated = document
                        try updated.applyBatch(patch, to: request.ids, in: request.section)
                        text = updated.serialise()
                        selection = request.ids
                        return nil
                    } catch { return error.localizedDescription }
            }
            }
        }
        .onChange(of: text) { selection.formIntersection(ids) }
        .onChange(of: section) { selection = []; anchor = nil; batchError = nil }
    }

    private var editorToolbar: some View {
        ViewThatFits(in: .horizontal) {
            AdaptiveToolbar { editorActions; Spacer(); selectionSummary }
            VStack(alignment: .leading, spacing: 12) {
                AdaptiveToolbar { editorActions; Spacer(minLength: 0) }
                HStack { Spacer(); selectionSummary }
            }
        }
    }

    @ViewBuilder private var selectionSummary: some View {
        if !selection.isEmpty {
            Text("已选 \(selection.count) 项").font(DS.body).foregroundStyle(DS.ink2).fixedSize()
            Button("取消选择") { selection = []; anchor = nil }.inlineLink().fixedSize()
        }
    }

    private var editorActions: some View {
        HStack {
            Button("添加", systemImage: "plus") { edit(nil) }.adaptiveAction("添加", help: "在当前配置中添加一项")
            Button(selection.count > 1 ? "批量编辑" : "编辑", systemImage: "pencil") {
                if let singleSelection { edit(singleSelection) }
                else { editing = .batch(BatchEdit(ids: selection, section: section, snapshot: text)) }
            }.adaptiveAction(selection.count > 1 ? "批量编辑" : "编辑", help: "编辑选中的配置项目").disabled(selection.isEmpty)
            Button("删除", systemImage: "minus") { deleteSelected() }.adaptiveAction("删除", help: "从配置草稿中删除选中项目").disabled(selection.isEmpty)
            Button { move(-1) } label: { Label("上移", systemImage: "arrow.up") }
                .adaptiveAction("上移", help: "将选中项目向上移动一行").disabled(selection.isEmpty || ids.first.map { selection.contains($0) } == true)
            Button { move(1) } label: { Label("下移", systemImage: "arrow.down") }
                .adaptiveAction("下移", help: "将选中项目向下移动一行").disabled(selection.isEmpty || ids.last.map { selection.contains($0) } == true)
        }.glassButton().fixedSize()
    }

    static func memberPreview(_ members: [String]) -> String {
        let preview = members.prefix(3).map(subscriptionShortLabel).joined(separator: "、")
        return members.count > 3 ? preview + " · 另 \(members.count - 3) 个成员" : preview
    }

    private var ruleTable: some View {
        // The policy as the page names it (直连, not DIRECT) and with the room the mostly empty
        // options column had (VM 12-15: names wrapped beside an empty column).
        editorTable(headers: ["类型", "值", "策略", "选项"], weights: [0.24, 0.34, 0.30, 0.12],
                    rows: document.rules.map { ($0.id, [$0.value.type, $0.value.value, Outbound.title($0.value.policy), $0.value.options]) })
            .overlay { if document.rules.isEmpty { empty("暂无规则", detail: "添加规则后，流量将按从上到下的顺序匹配") } }
    }

    private var groupTable: some View {
        editorTable(headers: ["名称", "类型", "成员 / 最低延迟"], weights: [0.18, 0.22, 0.60],
                    rows: document.strategyGroups.map { item in
                        let group = item.value
                        var detail = group.isSubnet ? "默认：\(group.defaultPolicy) · \(group.networkMappings.count) 个有序条件" : Self.memberPreview(group.members)
                        if !group.sources.isEmpty { detail += (detail.isEmpty ? "" : "\n") + "订阅节点：" + group.sources.joined(separator: "、") }
                        if !group.nodeFilter.isEmpty { detail += "\n节点过滤：" + group.nodeFilter }
                        if !group.url.isEmpty { detail += "\n" + group.url }
                        if !group.interval.isEmpty { detail += "\n每 " + group.interval + " 秒测试" }
                        return (item.id, [group.name, group.type, detail])
                    })
            .overlay { if document.strategyGroups.isEmpty { empty("暂无策略组", detail: "添加策略组，将节点组合为手动或自动策略") } }
    }

    /// Bounded previews keep long groups from growing into page-sized rows.
    /// Double-click opens the full editor without changing stored values.
    private func editorTable(headers: [String], weights: [CGFloat], rows: [(id: Int, cells: [String])]) -> some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width - 16 - 32 - CGFloat(headers.count - 1) * 12)
            let shares = ColumnSizing.shares(in: columnData, key: section, fallback: weights)
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    Toggle("全选", isOn: Binding(get: { allSelected }, set: { selection = $0 ? Set(ids) : [] }))
                        .toggleStyle(.checkbox).labelsHidden().frame(width: 20).appHelp("全选 / 取消全选")
                    ForEach(headers.indices, id: \.self) { column in
                        Text(headers[column]).font(DS.footnote).foregroundStyle(DS.ink2)
                            .frame(width: (width * shares[column]).rounded(), alignment: .leading)
                            .overlay(alignment: .trailing) {
                                if column < headers.count - 1 {
                                    ColumnResizeHandle { delta in
                                        let current = ColumnSizing.shares(in: columnData, key: section, fallback: weights)
                                        columnData = ColumnSizing.saving(ColumnSizing.resize(current, divider: column, delta: delta, available: width), key: section, in: columnData)
                                    } reset: {
                                        columnData = ColumnSizing.saving(weights, key: section, in: columnData)
                                    }.offset(x: 12)
                                }
                            }
                    }
                }.padding(.vertical, 12).padding(.horizontal, 8)
                Divider()
                ScrollView(.vertical) {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            HStack(alignment: .top, spacing: 12) {
                                Toggle("选择此行", isOn: Binding(get: { selection.contains(row.id) }, set: { value in
                                    if value { selection.insert(row.id) } else { selection.remove(row.id) }
                                    anchor = row.id
                                }))
                                .toggleStyle(.checkbox).labelsHidden().frame(width: 20)
                                .accessibilityLabel("选择 " + row.cells[0])
                                ForEach(headers.indices, id: \.self) { column in
                                    // The first column is a keyword (rule type, group name): one line, set in code.
                                    if column == 0 {
                                        Text(row.cells[column]).font(section == "Rule" ? DS.code : DS.bodyStrong)
                                            .lineLimit(1).minimumScaleFactor(0.8).truncationMode(.middle)
                                            .frame(width: (width * shares[column]).rounded(), alignment: .leading)
                                            .appHelp(row.cells[column])
                                    } else {
                                        // A rule's value is a machine value in the code face, as on the rules page.
                                        Text(row.cells[column]).font(section == "Rule" && column == 1 ? DS.code : DS.body)
                                            .lineLimit(3).truncationMode(.tail)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(width: (width * shares[column]).rounded(), alignment: .leading)
                                            .appHelp(row.cells[column])
                                    }
                                }
                            }
                            .padding(.vertical, 8).padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .rowHighlight(selected: selection.contains(row.id), in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { selection = [row.id]; anchor = row.id; edit(row.id) }
                            .onTapGesture { selectRow(row.id) }
                            .contextMenu { ContextCommands([.command(.edit)], CommandSet.one(.edit) { edit(row.id) }) }
                            .accessibilityAddTraits(selection.contains(row.id) ? [.isSelected] : [])
                            // Drag a row (or the selection it belongs to) above or below another.
                            .reorderRow(list: "batch-" + section, id: row.id, index: index, count: rows.count, state: $reorder,
                                        accepts: ["Rule", "Proxy Group"].contains(section),
                                        moving: { selection.contains(row.id) ? selection : [row.id] },
                                        allows: { ids, gap in ListReorder.reordered(rows.map(\.id), moving: ids, gap: gap) != nil },
                                        perform: { ids, gap in drop(ids, at: gap, order: rows.map(\.id)) },
                                        preview: { ids in ReorderPreview(title: rows.first { ids.contains($0.id) }?.cells.first ?? "", count: ids.count) })
                        }
                    }
                }.scrollBarRoom()
            }
        }
    }

    private func empty(_ title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Text(title).font(DS.heading)
            Text(detail).font(DS.body).foregroundStyle(DS.ink2)
            Button("添加") { edit(nil) }.glassButton(prominent: true)
        }.padding(16)
    }
    private func edit(_ id: Int?) {
        if section == "Rule" {
            editing = .rule(RuleEdit(line: id, rule: document.rules.first { $0.id == id }?.value ?? .init(), snapshot: text))
        } else {
            editing = .group(GroupEdit(line: id, group: document.groups.first { $0.id == id }?.value ?? .init(), snapshot: text))
        }
    }
    private func mutate(_ action: (inout StructuredConfig) -> Void) {
        var updated = document
        action(&updated)
        text = updated.serialise()
        selection = []
        anchor = nil
        batchError = nil
    }
    private func selectRow(_ id: Int) {
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.shift), let anchor, let start = ids.firstIndex(of: anchor), let end = ids.firstIndex(of: id) {
            let range = Set(ids[min(start, end)...max(start, end)])
            selection = modifiers.contains(.command) ? selection.union(range) : range
        } else if modifiers.contains(.command) {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            anchor = id
        } else { selection = [id]; anchor = id }
        batchError = nil
    }
    private func deleteSelected() {
        do {
            var updated = document
            try updated.deleteBatch(selection, in: section)
            text = updated.serialise()
            selection = []; anchor = nil; batchError = nil
        } catch { batchError = error.localizedDescription }
    }
    /// Rows `moving` put at `gap` of the list (`order`): in front of the first row after the slot
    /// that is not moving, or at the end.
    private func drop(_ moving: Set<Int>, at gap: Int, order: [Int]) -> Bool {
        guard ["Rule", "Proxy Group"].contains(section), gap >= 0, gap <= order.count else { return false }
        let target = order[gap...].first { !moving.contains($0) }
        var updated = document
        let moved = updated.moveBatch(moving, before: target, in: section)
        guard moved != moving || updated.serialise() != text else { return false }
        text = updated.serialise()
        selection = moved
        anchor = moved.sorted().first
        batchError = nil
        return true
    }

    private func move(_ offset: Int) {
        var updated = document
        let moved = updated.moveBatch(selection, by: offset, in: section)
        text = updated.serialise()
        selection = moved
        anchor = moved.sorted().first
        batchError = nil
    }
    /// The draft changed behind an open editor (another edit, an undo): saving it would write
    /// over that change. Neutral voice, no 请.
    private static var draftChanged: String { L("草稿已在别处更改，关闭后重新编辑") }

    private enum Editing: Identifiable {
        case rule(RuleEdit), group(GroupEdit), batch(BatchEdit)
        var id: UUID {
            switch self {
            case .rule(let edit): edit.id
            case .group(let edit): edit.id
            case .batch(let edit): edit.id
            }
        }
    }
    private struct BatchEdit: Identifiable {
        let id = UUID()
        let ids: Set<Int>
        let section: String
        let snapshot: String
    }
    private struct RuleEdit: Identifiable {
        let id = UUID()
        let line: Int?
        let rule: StructuredConfig.Rule
        let snapshot: String
    }
    private struct GroupEdit: Identifiable {
        let id = UUID()
        let line: Int?
        let group: StructuredConfig.Group
        let snapshot: String
    }
}

/// Adds or edits one rule. Types are chosen from `RuleKind` by group, each explained with
/// examples; the value is checked as it is typed, IP conditions offer `no-resolve`, combined
/// conditions are built row by row, and the line that will be written is shown before saving.
struct RuleConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: StructuredConfig.Rule
    let isNew: Bool
    let policies: [String]
    /// Names in `policies` that are policy groups (the rest past DIRECT/REJECT are nodes).
    var groups: [String] = []
    /// The profile already ends with a final rule: a new rule cannot be another (VM 12-12).
    var hasFinal = false
    let apply: (StructuredConfig.Rule, Bool) -> String?
    /// The rule being edited is the profile's final rule (it may stay one).
    @State private var startedFinal = false
    @State private var error: String?
    @State private var pickingApp = false
    @State private var conditions: [RuleKind.Condition] = []
    @State private var atTop = false
    @State private var typeQuery = ""
    /// The rule as it opened, in the form it would be written (`written`): save waits for a change.
    @State private var opened: String?
    var title: String { isNew ? "添加规则" : "编辑规则" }

    /// The line a rule is written as: aliases by their name in the type list, combined conditions
    /// as the editor rebuilds them, fields trimmed. Only a difference here is a change: opening a
    /// rule and settling it into the form is not.
    static func written(_ rule: StructuredConfig.Rule) -> String {
        var rule = rule
        if let alias = RuleKind.aliases[rule.type.uppercased()] { rule.type = alias }
        if RuleKind.kind(rule.type)?.input == .logical, let conditions = RuleKind.conditions(rule.value) { rule.value = RuleKind.serialise(conditions) }
        rule.normalise()
        return rule.serialised
    }

    private var kind: RuleKind? { RuleKind.kind(rule.type) }
    private var optionList: [String] { rule.options.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    private var noResolve: Binding<Bool> {
        Binding(get: { optionList.contains { $0.caseInsensitiveCompare("no-resolve") == .orderedSame } },
                set: { on in
                    var rest = optionList.filter { $0.caseInsensitiveCompare("no-resolve") != .orderedSame }
                    if on { rest.append("no-resolve") }
                    rule.options = rest.joined(separator: ",")
                })
    }
    /// Options other than no-resolve, kept as they are.
    private var otherOptions: Binding<String> {
        Binding(get: { optionList.filter { $0.caseInsensitiveCompare("no-resolve") != .orderedSame }.joined(separator: ",") },
                set: { text in
                    let keep = noResolve.wrappedValue ? ["no-resolve"] : []
                    rule.options = (text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } + keep).joined(separator: ",")
                })
    }
    private var problem: String? {
        if let kind { return kind.problem(with: rule.value) }
        return rule.value.isEmpty ? "匹配内容不能为空" : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(icon: "list.bullet.rectangle", title: title, detail: "自上而下匹配，命中第一条即停止")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], DS.sheetInset).padding(.bottom, 12)
            HStack(alignment: .top, spacing: 0) {
                categoryList.frame(width: 276).padding(.leading, DS.sheetInset).padding(.bottom, 8)
                // The scroll bar's room is part of the margin, so the form ends where the footer does.
                ScrollView {
                    form.padding(.leading, DS.sheetInset).padding(.trailing, DS.sheetInset - 12).padding(.bottom, 12)
                }.scrollBarRoom()
            }
            // The line it writes, always in sight above the buttons (it sat at the scroll's foot and
            // was cut off, user 12-19).
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("将写入配置").font(DS.footnote).foregroundStyle(DS.ink2).fixedSize()
                Text(verbatim: preview).font(DS.code).foregroundStyle(DS.ink).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, DS.sheetInset).padding(.top, 12)
            Divider().padding(.top, 12)
            SheetFooter(error: error, primary: isNew ? "添加规则" : "保存",
                        enabled: EditedForm.canSave(Self.written(rule), opened: opened, isNew: isNew, valid: problem == nil && !rule.policy.isEmpty),
                        cancel: { dismiss() }, action: save)
                .padding(.horizontal, DS.sheetInset).padding(.top, 8).padding(.bottom, DS.sheetInset)
        }
        // The sheet surface (and `onCard`, so buttons sit white like every dialog's); the header,
        // list and footer lay out their own `DS.sheetInset` edges.
        .resizableSheet(width: 860, minWidth: 760, minHeight: 520, idealHeight: 600, inset: false)
        .onAppear {
            opened = Self.written(rule)
            startedFinal = rule.isFinal
            if let alias = RuleKind.aliases[rule.type.uppercased()] { rule.type = alias }
            if kind?.input == .logical { conditions = RuleKind.conditions(rule.value) ?? [] }
        }
        .onChange(of: rule) { error = nil }
        // A search that hides the current type moves to the first type it still shows, so the
        // two levels and the form always agree.
        .onChange(of: typeQuery) {
            if let kind, matches(kind) { return }
            if let best = RuleKind.best(for: typeQuery) { choose(best) }
        }
        .onChange(of: conditions) { _, value in if kind?.input == .logical { rule.value = RuleKind.serialise(value) } }
    }

    // MARK: Types

    /// The first level: what the rule looks at. Each category says it in one line, so the list
    /// reads as seven choices rather than thirty-three types; a search narrows both levels.
    private var categoryList: some View {
        VStack(alignment: .leading, spacing: 12) {
            SearchField(prompt: "搜索类型", text: $typeQuery, width: nil).controlSize(.small)
            // The system's list and selection (2026-12-09: no longer drawn rows): arrows, focus and
            // the selected row's look are the system's.
            List(selection: Binding(get: { shownCategory }, set: { category in
                // A disabled row is still reached with the arrow keys: the final rule's category
                // stays closed while the profile has one.
                if category == .fallback && finalTaken { return }
                // A category always shows one of its types: keep the current one if it belongs here.
                if let category, kind?.category != category, let first = kinds(in: category).first { choose(first) }
            })) {
                ForEach(RuleKind.Category.allCases) { category in
                    let count = kinds(in: category).count
                    if count > 0 {
                        let blocked = category == .fallback && finalTaken
                        categoryRow(category, count: count).tag(category)
                            .disabled(blocked)
                            .appHelp(blocked ? L(StructuredConfig.secondFinalReason) : "")
                    }
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if RuleKind.Category.allCases.allSatisfy({ kinds(in: $0).isEmpty }) {
                    // Readable on the list's background (VM 12-12: the faintest ink did not show).
                    Text("无匹配的类型").font(DS.body).foregroundStyle(DS.ink2)
                }
            }
        }
    }

    private func kinds(in category: RuleKind.Category) -> [RuleKind] {
        RuleKind.all.filter { $0.category == category && matches($0) }
    }

    private var shownCategory: RuleKind.Category { kind?.category ?? .domain }

    /// A profile keeps one final rule: another rule cannot become one (new, or edited from
    /// another kind). Offered disabled with the reason, not hidden (6.1 第 6 条).
    private var finalTaken: Bool { hasFinal && !startedFinal }

    private func categoryRow(_ category: RuleKind.Category, count: Int) -> some View {
        // Rows of a system sidebar list: `.secondary` stays so the selected row turns it white (6.2).
        Label {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(L(category.title)).font(DS.body)
                    Spacer(minLength: 4)
                    if !typeQuery.isEmpty || count > 1 {
                        Text(verbatim: "\(count)").font(DS.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Text(L(category.detail)).font(DS.footnote).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)
        } icon: {
            Image(systemName: category.icon)
        }
    }

    /// The second level: the types of the chosen category, as the system's radio group above the
    /// form (2026-12-09: no longer drawn tiles).
    @ViewBuilder private var typeTiles: some View {
        let items = kinds(in: shownCategory)
        // One pop-up, not a column of seven radios that pushed the form down (user 12-19).
        if items.count > 1 {
            section("类型") {
                SheetPicker(selection: Binding(get: { kind?.id ?? "" }, set: { id in
                    if let item = items.first(where: { $0.id == id }) { choose(item) }
                }), choices: items.map { SheetChoice(value: $0.id, title: $0.localizedTitle + "  " + $0.id) })
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func matches(_ item: RuleKind) -> Bool {
        let q = typeQuery.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || item.id.localizedCaseInsensitiveContains(q) || item.title.localizedCaseInsensitiveContains(q)
            || item.summary.localizedCaseInsensitiveContains(q)
    }

    private func choose(_ item: RuleKind) {
        guard item.id != kind?.id, !(item.category == .fallback && finalTaken) else { return }
        let wasLogical = kind?.input == .logical
        rule.type = item.id
        if item.input == .logical {
            if !wasLogical { conditions = [RuleKind.Condition()]; rule.value = RuleKind.serialise(conditions) }
        } else if wasLogical || item.input == .app || item.input == .none {
            rule.value = ""
        } else if case .choice(let options) = item.input, !options.contains(rule.value.uppercased()) {
            rule.value = options[0]
        }
        if !item.resolves { noResolve.wrappedValue = false }
    }

    // MARK: Form

    /// Three groups, parted by hairlines: what the rule matches (type, its explanation, the
    /// value), what a hit does (policy, position), and the line it writes.
    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let kind {
                VStack(alignment: .leading, spacing: 12) {
                    typeTiles
                    VStack(alignment: .leading, spacing: 4) {
                        // The chosen tile already names the type; a category of one type has no
                        // tiles, so its name heads the explanation instead.
                        if kinds(in: kind.category).count <= 1 {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(verbatim: kind.localizedTitle).font(DS.heading).foregroundStyle(DS.ink)
                                RuleTypeTag(type: kind.id)
                            }
                        }
                        Text(L(kind.summary)).font(DS.bodyStrong).foregroundStyle(DS.ink)
                        Text(L(kind.detail)).font(DS.body).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                section("匹配内容") { valueEditor(kind) }
                if kind.resolves {
                    section("域名请求") {
                        SheetRowGroup {
                            SheetSwitchRow(title: "不解析域名（no-resolve）",
                                           detail: noResolve.wrappedValue ? "目标为域名时跳过此规则，仅判定直接访问 IP 的请求，速度更快且不会提前发起 DNS 查询"
                                                                          : "目标为域名时先解析 IP 再判定，置于域名规则之后可减少解析",
                                           isOn: noResolve)
                        }
                    }
                }
            } else {
                section("匹配内容") {
                    TextField("值", text: $rule.value).textFieldStyle(.sheet)
                }
            }
            Divider().overlay(DS.hairline)
            section("命中后使用") { policyPicker }
            if !otherOptions.wrappedValue.isEmpty {
                section("其他选项") {
                    TextField("", text: otherOptions).textFieldStyle(.sheetCode)
                    Text("配置中已有的附加参数，保持不变").font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
            if isNew && kind?.id != "FINAL" {
                section("位置") {
                    GlassSegmented(options: [(false, L("最终规则之前"), nil), (true, L("规则开头"), nil)], selection: $atTop)
                        // At the column's start, under its title (VM 12-12: it sat centred).
                        .frame(width: 300, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(atTop ? "位于规则开头，先于所有已有规则" : "位于已有规则之后、最终规则之前")
                        .font(DS.footnote).foregroundStyle(DS.ink2)
                }
            }
        }
    }

    private var preview: String {
        var copy = rule
        copy.normalise()
        return copy.serialised
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SheetLabel(title)
            content()
        }
    }

    @ViewBuilder private func valueEditor(_ kind: RuleKind) -> some View {
        switch kind.input {
        case .none:
            Text("无需填写：匹配之前所有规则均未命中的请求").font(DS.body).foregroundStyle(DS.ink2)
        case .app:
            appRow.padding(12).groupedCard()
            problemLine
        case .choice(let options):
            GlassSegmented(options: options.map { ($0, $0, nil as String?) },
                           selection: Binding(get: { rule.value.uppercased() }, set: { rule.value = $0 }))
                .frame(width: CGFloat(options.count) * 70)
        case .logical:
            conditionEditor(kind)
            problemLine
        case .text:
            QuietTextField(text: $rule.value, prompt: Text(kind.placeholder).foregroundStyle(DS.inkFaint))
                .textFieldStyle(.sheetCode)
                .sheetInvalid(!rule.value.isEmpty && problem != nil)
            problemLine
            if !kind.examples.isEmpty {
                ExampleChips(examples: kind.examples) { rule.value = $0 }
            }
            if kind.id == "RULE-SET" {
                HStack(spacing: 8) {
                    PublicRuleSetMenu { rule.value = $0 }
                    if let set = PublicRuleSet.named(rule.value) {
                        Text(verbatim: set.name).font(DS.footnote).foregroundStyle(DS.ink2)
                    }
                }
            }
        }
    }

    @ViewBuilder private var problemLine: some View {
        if !rule.value.isEmpty || kind?.input == .logical, let problem {
            Label(L(problem), systemImage: "exclamationmark.circle").font(DS.footnote).foregroundStyle(Verdict.problem.color)
        }
    }

    private func conditionEditor(_ kind: RuleKind) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach($conditions) { $condition in
                let sub = RuleKind.kind(condition.type)
                HStack(spacing: 12) {
                    SheetPicker(selection: $condition.type, choices: RuleKind.Category.allCases.flatMap { category in
                        RuleKind.nestableKinds.filter { $0.category == category }
                            .map { SheetChoice(value: $0.id, title: "\($0.localizedTitle)  \($0.id)", section: category.title) }
                    }, placeholder: "条件类型").frame(width: 240)
                    QuietTextField(text: $condition.value, prompt: Text(sub?.placeholder ?? "").foregroundStyle(DS.inkFaint))
                        .textFieldStyle(.sheetCode)
                    Button { conditions.removeAll { $0.id == condition.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).foregroundStyle(DS.ink2).actionHelp("移除条件", detail: "")
                        .disabled(conditions.count <= 1)
                }
                .padding(.vertical, 8)
                if condition.id != conditions.last?.id { Divider().opacity(0.6) }
            }
            if kind.id != "NOT" {
                Divider().opacity(0.6)
                Button { conditions.append(RuleKind.Condition()) } label: { Label("添加条件", systemImage: "plus") }
                    .inlineLink().font(DS.bodyStrong).padding(.vertical, 12)
            }
        }
        .padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading).groupedCard()
    }

    private var policyPicker: some View {
        let builtIn = ["DIRECT", "REJECT"]
        let groupNames = policies.filter { groups.contains($0) }
        let nodes = policies.filter { !builtIn.contains($0) && !groups.contains($0) }
        return VStack(alignment: .leading, spacing: 8) {
            SheetPicker(selection: $rule.policy, choices:
                [SheetChoice(value: "DIRECT", title: "DIRECT · 直连", icon: "arrow.right", section: "内置"),
                 SheetChoice(value: "REJECT", title: "REJECT · 拒绝", icon: "nosign", section: "内置")]
                + groupNames.map { SheetChoice(value: $0, title: subscriptionNodeLabel($0), icon: "square.stack.3d.up", section: "策略组") }
                + nodes.map { SheetChoice(value: $0, title: subscriptionNodeLabel($0), icon: "globe", section: "节点") }
                + (!policies.contains(rule.policy) && !builtIn.contains(rule.policy) ? [SheetChoice(value: rule.policy, title: rule.policy)] : []),
                placeholder: "选择策略")
            .frame(width: 320, alignment: .leading)
            Text(L(rule.policy == "DIRECT" ? "不经代理，直接连接" : rule.policy == "REJECT" ? "拒绝连接，常用于广告和追踪"
                   : groups.contains(rule.policy) ? "由策略组选择节点" : "固定使用此节点"))
                .font(DS.footnote).foregroundStyle(DS.ink2)
        }
    }

    private func save() {
        var rule = rule
        rule.normalise()
        guard problem == nil, !rule.policy.isEmpty, !rule.serialised.contains("\n"), !rule.serialised.contains("\r"),
              let parsed = StructuredConfig.Rule(line: rule.serialised), parsed == rule
        else { error = L("值或策略无效，字段不能包含换行或多余的逗号"); return }
        if let failure = apply(rule, atTop && isNew) { error = failure } else { dismiss() }
    }
}

/// A choice in the rule editor's two levels: at rest plain (a category) or a hairline tile (a
/// type), under the pointer and when chosen the shared row highlight.
/// Example values as small chips; picking one fills the field.
struct ExampleChips: View {
    let examples: [String]
    let pick: (String) -> Void
    var body: some View {
        HStack(spacing: 8) {
            Text("示例").font(DS.footnote).foregroundStyle(DS.ink2)
            ForEach(examples, id: \.self) { example in
                Button { pick(example) } label: {
                    Text(verbatim: example).font(DS.codeSmall).foregroundStyle(DS.ink2)
                        .padding(.horizontal, 8).frame(height: 20)
                        .quietPanel(in: RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous))
                }.buttonStyle(.plain)
            }
        }
        .lineLimit(1)
    }
}

extension RuleConfigSheet {
    /// A whole app (helpers included) by bundle identifier: picked, not typed.
    fileprivate var appRow: some View {
        let url = rule.value.isEmpty ? nil : AppLookup.url(for: rule.value)
        return HStack(spacing: 12) {
            if let url {
                Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: AppNames.appName(at: url)).font(DS.body)
                    Text(verbatim: rule.value).font(DS.footnote).foregroundStyle(DS.ink2)
                }
            } else {
                IconTile(symbol: "app.dashed", size: 28)
                Text(rule.value.isEmpty ? "未选择应用" : "本机未安装 · \(rule.value)").font(DS.body).foregroundStyle(DS.ink2)
            }
            Spacer()
            Button(rule.value.isEmpty ? "选择应用…" : "更换…") { pickingApp = true }.glassButton()
                .solidPopover(isPresented: $pickingApp, arrowEdge: .bottom) {
                    AppPicker(title: "选择应用") { apps in
                        pickingApp = false
                        if let app = apps.first { rule.value = app.bundleID }
                    }
                }
        }
    }
}

private func choices(_ values: [String], including value: String) -> [String] {
    values.contains(value) ? values : [value] + values
}
