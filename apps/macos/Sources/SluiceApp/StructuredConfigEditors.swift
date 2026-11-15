import SwiftUI
import AppKit

/// All modes edit ConfigDraft.text. The Config pane owns validation/save/reload.
struct StructuredConfigEditors: View {
    @EnvironmentObject var core: Core
    @Binding var text: String
    var section: String
    var parsedDocument: StructuredConfig? = nil
    @AppStorage("tableColumnShares") private var columnData = Data()
    @State private var selection: Set<Int> = []
    @State private var anchor: Int?
    @State private var batchEdit: BatchEdit?
    @State private var batchError: String?
    @State private var ruleEdit: RuleEdit?
    @State private var groupEdit: GroupEdit?

    private var document: StructuredConfig { parsedDocument ?? StructuredConfig(text) }
    private var ids: [Int] { section == "Rule" ? document.rules.map(\.id) : document.strategyGroups.map(\.id) }
    private var singleSelection: Int? { selection.count == 1 ? selection.first : nil }
    private var allSelected: Bool { !ids.isEmpty && selection.count == ids.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            editorToolbar
            Text("修改会同步到文本草稿；完成后点击下方的保存按钮")
                .font(DS.small).foregroundStyle(DS.ink2)
            if document.unparsedCount(in: section) > 0 {
                Label("部分行无法显示为表格，已保留原文，请在文本中编辑", systemImage: "info.circle")
                    .font(DS.small).foregroundStyle(DS.warn)
            }
            if let batchError { ErrorText(raw: batchError) }
            if section == "Rule" { ruleTable } else { groupTable }
        }
        .padding(20)
        .glassPanel()
        .sheet(item: $ruleEdit) { request in
            RuleConfigSheet(rule: request.rule, isNew: request.line == nil, policies: document.policies,
                            groups: document.groups.map(\.value.name)) { rule, atTop in
                guard text == request.snapshot else { return "草稿已更新，请关闭后重新编辑" }
                mutate { atTop ? $0.prependRule(rule) : $0.setRule(rule, at: request.line) }
                return nil
            }
        }
        .sheet(item: $groupEdit) { request in
            GroupConfigSheet(group: request.group, isNew: request.line == nil, policies: document.policies,
                             sourceNames: StructuredConfig(request.snapshot).subscriptionNames,
                             chainNames: Set(StructuredConfig(request.snapshot).chainNodes.map { $0.value.name }),
                             loadCatalog: { try await core.subscriptionCatalog(in: request.snapshot) }) { group in
                guard text == request.snapshot else { return "草稿已更新，请关闭后重新编辑" }
                guard !document.groups.contains(where: { $0.id != request.line && $0.value.name == group.name }),
                      !document.policies.filter({ !document.groups.map { $0.value.name }.contains($0) }).contains(group.name),
                      !ConfigText.lines(of: "Subscription", in: text).contains(where: { $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == group.name })
                else { return "这个名称已被使用，请选择其他名称" }
                mutate { $0.setGroup(group, at: request.line) }
                return nil
            }
        }
        .sheet(item: $batchEdit) { request in
            ConfigBatchEditSheet(section: request.section, count: request.ids.count, policies: document.policies) { patch in
                guard text == request.snapshot else { return "草稿已更新，请关闭后重新编辑" }
                do {
                    var updated = document
                    try updated.applyBatch(patch, to: request.ids, in: request.section)
                    text = updated.serialise()
                    selection = request.ids
                    return nil
                } catch { return error.localizedDescription }
            }
        }
        .onChange(of: text) { selection.formIntersection(ids) }
        .onChange(of: section) { selection = []; anchor = nil; batchError = nil }
    }

    private var editorToolbar: some View {
        ViewThatFits(in: .horizontal) {
            AdaptiveToolbar { editorTitle; Spacer(); selectionSummary; editorActions }
            VStack(alignment: .leading, spacing: 12) {
                HStack { editorTitle; Spacer(); selectionSummary }
                AdaptiveToolbar { editorActions; Spacer(minLength: 0) }
            }
        }
    }

    private var editorTitle: some View {
        HStack(spacing: 12) {
            Text(section == "Rule" ? "规则" : "策略组").font(DS.heading)
            Text("\(ids.count)").font(DS.small).monospacedDigit().foregroundStyle(DS.ink3)
        }.fixedSize()
    }

    @ViewBuilder private var selectionSummary: some View {
        if !selection.isEmpty {
            Text("已选 \(selection.count) 项").font(DS.small).foregroundStyle(DS.ink2).fixedSize()
            Button("取消选择") { selection = []; anchor = nil }.buttonStyle(.link).fixedSize()
        }
    }

    private var editorActions: some View {
        HStack {
            Button("添加", systemImage: "plus") { edit(nil) }.adaptiveAction("添加", help: "在当前配置中添加一项")
            Button(selection.count > 1 ? "批量编辑" : "编辑", systemImage: "pencil") {
                if let singleSelection { edit(singleSelection) }
                else { batchEdit = BatchEdit(ids: selection, section: section, snapshot: text) }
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
        editorTable(headers: ["类型", "值", "策略", "选项"], weights: [0.30, 0.32, 0.20, 0.18],
                    rows: document.rules.map { ($0.id, [$0.value.type, $0.value.value, $0.value.policy, $0.value.options]) })
            .overlay { if document.rules.isEmpty { empty("还没有规则", detail: "添加规则后，流量将按从上到下的顺序匹配") } }
    }

    private var groupTable: some View {
        editorTable(headers: ["名称", "类型", "成员 / 自动测试"], weights: [0.18, 0.22, 0.60],
                    rows: document.strategyGroups.map { item in
                        let group = item.value
                        var detail = group.isSubnet ? "默认：\(group.defaultPolicy) · \(group.networkMappings.count) 个有序条件" : Self.memberPreview(group.members)
                        if !group.sources.isEmpty { detail += (detail.isEmpty ? "" : "\n") + "订阅节点：" + group.sources.joined(separator: "、") }
                        if !group.nodeFilter.isEmpty { detail += "\n节点过滤：" + group.nodeFilter }
                        // Subscription groups have no fixed members: say where their nodes come from.
                        if let source = group.parameter("policy-path") {
                            let from = "订阅 · \(subscriptionSourceLabel(source))"
                            detail = detail.isEmpty ? from : from + "\n" + detail
                            if let filter = group.parameter("policy-regex-filter") { detail += "\n过滤：" + filter }
                        }
                        if !group.url.isEmpty { detail += "\n" + group.url }
                        if !group.interval.isEmpty { detail += "\n每 " + group.interval + " 秒测试" }
                        return (item.id, [group.name, group.type, detail])
                    })
            .overlay { if document.strategyGroups.isEmpty { empty("还没有策略组", detail: "添加策略组，将节点组合为手动或自动策略") } }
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
                        .toggleStyle(.checkbox).labelsHidden().frame(width: 20).help("全选 / 取消全选")
                    ForEach(headers.indices, id: \.self) { column in
                        Text(headers[column]).font(DS.caption).foregroundStyle(DS.ink2)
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
                }.padding(.vertical, 10).padding(.horizontal, 8)
                Divider()
                ScrollView(.vertical) {
                    LazyVStack(spacing: 2) {
                        ForEach(rows, id: \.id) { row in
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
                                        Text(row.cells[column]).font(section == "Rule" ? DS.code : DS.smallStrong)
                                            .lineLimit(1).minimumScaleFactor(0.8).truncationMode(.middle)
                                            .frame(width: (width * shares[column]).rounded(), alignment: .leading)
                                            .help(row.cells[column])
                                    } else {
                                        Text(row.cells[column]).font(DS.small)
                                            .lineLimit(3).truncationMode(.tail)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(width: (width * shares[column]).rounded(), alignment: .leading)
                                            .help(row.cells[column])
                                    }
                                }
                            }
                            .padding(.vertical, 9).padding(.horizontal, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selection.contains(row.id) ? DS.accentFill : Color.clear,
                                        in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { selection = [row.id]; anchor = row.id; edit(row.id) }
                            .onTapGesture { selectRow(row.id) }
                            .contextMenu { Button("编辑") { edit(row.id) } }
                            .accessibilityAddTraits(selection.contains(row.id) ? [.isSelected] : [])
                        }
                    }
                }.scrollBarRoom()
            }
        }
    }

    private func empty(_ title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Text(title).font(DS.heading)
            Text(detail).font(DS.small).foregroundStyle(DS.ink2)
            Button("添加") { edit(nil) }.glassButton(prominent: true)
        }.padding(20)
    }
    private func edit(_ id: Int?) {
        if section == "Rule" {
            ruleEdit = RuleEdit(line: id, rule: document.rules.first { $0.id == id }?.value ?? .init(), snapshot: text)
        } else {
            groupEdit = GroupEdit(line: id, group: document.groups.first { $0.id == id }?.value ?? .init(), snapshot: text)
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
    private func move(_ offset: Int) {
        var updated = document
        let moved = updated.moveBatch(selection, by: offset, in: section)
        text = updated.serialise()
        selection = moved
        anchor = moved.sorted().first
        batchError = nil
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
    let apply: (StructuredConfig.Rule, Bool) -> String?
    @State private var error: String?
    @State private var pickingApp = false
    @State private var conditions: [RuleKind.Condition] = []
    @State private var atTop = false
    @State private var typeQuery = ""
    var title: String { isNew ? "添加规则" : "编辑规则" }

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
        return rule.value.isEmpty ? "请填写匹配内容" : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).font(DS.sheetTitle)
                Text("从上到下匹配，命中第一条即停止").font(DS.small).foregroundStyle(DS.ink3)
                Spacer()
            }
            .padding(.horizontal, DS.sheetInset).padding(.top, 18).padding(.bottom, 12)
            HStack(alignment: .top, spacing: 0) {
                typeList.frame(width: 232)
                ScrollView {
                    form.padding(.horizontal, DS.sheetInset).padding(.vertical, 14)
                }
            }
            footer.padding(.horizontal, DS.sheetInset).padding(.top, 6).padding(.bottom, 16)
        }
        .frame(width: 860, height: 640).sharpScrollEdges()
        .background(DS.sheet)
        .onAppear {
            if let alias = RuleKind.aliases[rule.type.uppercased()] { rule.type = alias }
            if kind?.input == .logical { conditions = RuleKind.conditions(rule.value) ?? [] }
        }
        .onChange(of: rule) { error = nil }
        .onChange(of: conditions) { _, value in if kind?.input == .logical { rule.value = RuleKind.serialise(value) } }
    }

    // MARK: Types

    private var typeList: some View {
        VStack(alignment: .leading, spacing: 8) {
            SearchField(prompt: "搜索类型", text: $typeQuery, width: nil).controlSize(.small)
                .padding(.leading, DS.sheetInset).padding(.trailing, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(RuleKind.Category.allCases) { category in
                        let kinds = RuleKind.all.filter { $0.category == category && matches($0) }
                        if !kinds.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(category.title).font(DS.caption.weight(.medium)).foregroundStyle(DS.ink3)
                                    .padding(.leading, 10).padding(.bottom, 2)
                                ForEach(kinds) { item in typeRow(item) }
                            }
                        }
                    }
                }
                .padding(.leading, DS.sheetInset - 10).padding(.trailing, 8).padding(.vertical, 6)
            }.scrollBarRoom()
        }
    }

    private func matches(_ item: RuleKind) -> Bool {
        let q = typeQuery.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || item.id.localizedCaseInsensitiveContains(q) || item.title.localizedCaseInsensitiveContains(q)
            || item.summary.localizedCaseInsensitiveContains(q)
    }

    private func typeRow(_ item: RuleKind) -> some View {
        let on = kind?.id == item.id
        return Button { choose(item) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(on ? DS.labelStrong : DS.label).foregroundStyle(DS.ink)
                Text(item.id).font(.system(size: 10.5, weight: .medium, design: .monospaced)).foregroundStyle(DS.ink3)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? DS.accentWash : .clear, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
            .overlay { if on { RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.accent.opacity(0.35), lineWidth: 0.75) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func choose(_ item: RuleKind) {
        guard item.id != kind?.id else { return }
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

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let kind {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(kind.title).font(DS.heading)
                        RuleTypeTag(type: kind.id)
                    }
                    Text(kind.summary).font(DS.label).foregroundStyle(DS.ink)
                    Text(kind.detail).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                }
                section("匹配内容") { valueEditor(kind) }
                if kind.resolves {
                    section("域名请求") {
                        Toggle(isOn: noResolve) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("不解析域名（no-resolve）").font(DS.label)
                                Text(noResolve.wrappedValue ? "访问域名时直接跳过这条规则，只判断直接访问 IP 的请求，更快且不会提前发出 DNS 查询"
                                                            : "访问域名时先解析出 IP 再判断；放在域名规则之后可以减少解析")
                                    .font(DS.caption).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
                            }
                        }.toggleStyle(.switch).controlSize(.small)
                        .padding(14).groupedCard()
                    }
                }
            } else {
                section("匹配内容") {
                    TextField("值", text: $rule.value).textFieldStyle(.roundedBorder)
                }
            }
            section("命中后使用") { policyPicker }
            if !otherOptions.wrappedValue.isEmpty {
                section("其他选项") {
                    TextField("", text: otherOptions).textFieldStyle(.roundedBorder).font(DS.code)
                    Text("配置里已有的附加参数，原样保留").font(DS.caption).foregroundStyle(DS.ink3)
                }
            }
            if isNew && kind?.id != "FINAL" {
                section("位置") {
                    GlassSegmented(options: [(false, L("其余所有请求之前"), nil), (true, L("最前面"), nil)], selection: $atTop)
                        .frame(width: 300)
                    Text(atTop ? "放在第一条，优先于所有已有规则" : "放在兜底规则之前，排在已有规则之后")
                        .font(DS.caption).foregroundStyle(DS.ink3)
                }
            }
            section("将写入配置") {
                Text(verbatim: preview).font(DS.code).foregroundStyle(DS.ink2).textSelection(.enabled)
                    .lineLimit(3).truncationMode(.middle)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DS.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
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
            Text(L(title)).font(DS.smallStrong).foregroundStyle(DS.ink2)
            content()
        }
    }

    @ViewBuilder private func valueEditor(_ kind: RuleKind) -> some View {
        switch kind.input {
        case .none:
            Text("不需要填写：匹配前面所有规则都没有命中的请求").font(DS.small).foregroundStyle(DS.ink2)
        case .app:
            appRow.padding(14).groupedCard()
            problemLine
        case .choice(let options):
            GlassSegmented(options: options.map { ($0, $0, nil as String?) },
                           selection: Binding(get: { rule.value.uppercased() }, set: { rule.value = $0 }))
                .frame(width: CGFloat(options.count) * 70)
        case .logical:
            conditionEditor(kind)
            problemLine
        case .text:
            TextField("", text: $rule.value, prompt: Text(kind.placeholder).foregroundStyle(DS.ink3))
                .textFieldStyle(.roundedBorder).font(DS.code)
            problemLine
            if !kind.examples.isEmpty {
                ExampleChips(examples: kind.examples) { rule.value = $0 }
            }
        }
    }

    @ViewBuilder private var problemLine: some View {
        if !rule.value.isEmpty || kind?.input == .logical, let problem {
            Label(L(problem), systemImage: "exclamationmark.circle").font(DS.caption).foregroundStyle(DS.warn)
        }
    }

    private func conditionEditor(_ kind: RuleKind) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach($conditions) { $condition in
                let sub = RuleKind.kind(condition.type)
                HStack(spacing: 10) {
                    Picker("", selection: $condition.type) {
                        ForEach(RuleKind.Category.allCases) { category in
                            let kinds = RuleKind.nestableKinds.filter { $0.category == category }
                            if !kinds.isEmpty {
                                Section(category.title) { ForEach(kinds) { Text("\($0.title)  \($0.id)").tag($0.id) } }
                            }
                        }
                    }
                    .labelsHidden().frame(width: 220)
                    TextField("", text: $condition.value, prompt: Text(sub?.placeholder ?? "").foregroundStyle(DS.ink3))
                        .textFieldStyle(.roundedBorder).font(DS.code)
                    Button { conditions.removeAll { $0.id == condition.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).foregroundStyle(DS.ink3).help(L("移除条件"))
                        .disabled(conditions.count <= 1)
                }
                .padding(.vertical, 8)
                if condition.id != conditions.last?.id { Divider().opacity(0.6) }
            }
            if kind.id != "NOT" {
                Divider().opacity(0.6)
                Button { conditions.append(RuleKind.Condition()) } label: { Label("添加条件", systemImage: "plus") }
                    .buttonStyle(.plain).font(DS.smallStrong).foregroundStyle(DS.accent).padding(.vertical, 10)
            }
        }
        .padding(.horizontal, 14).groupedCard()
    }

    private var policyPicker: some View {
        let builtIn = ["DIRECT", "REJECT"]
        let groupNames = policies.filter { groups.contains($0) }
        let nodes = policies.filter { !builtIn.contains($0) && !groups.contains($0) }
        return VStack(alignment: .leading, spacing: 6) {
            Picker("", selection: $rule.policy) {
                Section(L("内置")) {
                    Text(L("DIRECT · 直连")).tag("DIRECT")
                    Text(L("REJECT · 拒绝")).tag("REJECT")
                }
                if !groupNames.isEmpty { Section(L("策略组")) { ForEach(groupNames, id: \.self) { Text(subscriptionNodeLabel($0)).tag($0) } } }
                if !nodes.isEmpty { Section(L("节点")) { ForEach(nodes, id: \.self) { Text(subscriptionNodeLabel($0)).tag($0) } } }
                if !policies.contains(rule.policy) && !builtIn.contains(rule.policy) { Text(rule.policy).tag(rule.policy) }
            }
            .labelsHidden().frame(width: 300, alignment: .leading)
            Text(L(rule.policy == "DIRECT" ? "不经代理，直接连接" : rule.policy == "REJECT" ? "拒绝连接，常用于广告和追踪"
                   : groups.contains(rule.policy) ? "交给策略组，由它选择节点" : "固定使用这个节点"))
                .font(DS.caption).foregroundStyle(DS.ink3)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let error { ErrorText(raw: error) }
            Spacer()
            Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).glassButton()
            Button(isNew ? "添加规则" : "保存") { save() }
                .keyboardShortcut(.defaultAction).glassButton(prominent: true)
                .disabled(problem != nil || rule.policy.isEmpty)
        }
    }

    private func save() {
        var rule = rule
        rule.normalise()
        guard problem == nil, !rule.policy.isEmpty, !rule.serialised.contains("\n"), !rule.serialised.contains("\r"),
              let parsed = StructuredConfig.Rule(line: rule.serialised), parsed == rule
        else { error = L("请填写有效的值和策略，字段不能包含换行或多余的逗号"); return }
        if let failure = apply(rule, atTop && isNew) { error = failure } else { dismiss() }
    }
}

/// Example values as small chips; picking one fills the field.
struct ExampleChips: View {
    let examples: [String]
    let pick: (String) -> Void
    var body: some View {
        HStack(spacing: 6) {
            Text("示例").font(DS.caption).foregroundStyle(DS.ink3)
            ForEach(examples, id: \.self) { example in
                Button { pick(example) } label: {
                    Text(verbatim: example).font(.system(size: 11, design: .monospaced)).foregroundStyle(DS.ink2)
                        .padding(.horizontal, 7).frame(height: 20)
                        .background(DS.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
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
        return HStack(spacing: 10) {
            if let url {
                Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: AppNames.appName(at: url)).font(DS.label)
                    Text(verbatim: rule.value).font(DS.caption).foregroundStyle(DS.ink3)
                }
            } else {
                IconTile(symbol: "app.dashed", size: 28)
                Text(rule.value.isEmpty ? "未选择应用" : "本机未安装 · \(rule.value)").font(DS.small).foregroundStyle(DS.ink3)
            }
            Spacer()
            Button(rule.value.isEmpty ? "选择应用…" : "更换…") { pickingApp = true }.glassButton()
                .popover(isPresented: $pickingApp, arrowEdge: .bottom) {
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

/// Where a subscription's nodes come from, without its token: the host for URLs,
/// the file name for file:// sources.
func subscriptionSourceLabel(_ source: String) -> String {
    guard let url = URL(string: source) else { return source }
    if url.isFileURL { return url.lastPathComponent }
    return url.host ?? source
}

/// Independent sources and legacy `policy-path` groups in the current draft.
/// it is filtered. Deleting one edits the draft; nothing is written until it is saved.
struct SubscriptionsEditor: View {
    @EnvironmentObject var core: Core
    @Binding var text: String
    @State private var pendingDelete: NodeRecord?

    private var subscriptions: [NodeRecord] {
        ["Subscription", "Proxy Group"].flatMap { section in ConfigText.lines(of: section, in: text).compactMap { line in
            let name = line.split(separator: "=", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? line
            let record = NodeRecord(line: line, id: "\(section):\(name)", section: section)
            return record.isSubscription ? record : nil
        } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("订阅").font(DS.heading)
                Text("\(subscriptions.count)").font(DS.small.monospacedDigit()).foregroundStyle(DS.ink3)
                Spacer()
                Button("在订阅页管理") { core.requestedPane = .subscriptions }.buttonStyle(.link).font(DS.small)
            }
            Text("删除会同步到文本草稿；完成后点击下方的保存按钮").font(DS.small).foregroundStyle(DS.ink2)
            if subscriptions.isEmpty {
                EmptyState(icon: "link", title: "还没有订阅", detail: "在订阅页添加订阅，再到策略页编写策略组",
                           action: ("前往订阅", { core.requestedPane = .subscriptions }))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(subscriptions) { sub in row(sub) }
                    }
                }.scrollBarRoom()
            }
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glass()
        .confirmationDialog("删除订阅「\(pendingDelete?.name ?? "")」？", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
            Button("删除订阅", role: .destructive) {
                if let sub = pendingDelete { text = ConfigText.remove(sub.name, from: sub.section, of: text) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("订阅及其节点引用会从草稿中移除；没有剩余成员的策略组会拒绝连接")
        }
    }

    private func row(_ sub: NodeRecord) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: "link", size: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(sub.name).font(DS.labelStrong).lineLimit(1)
                Text("\(sub.endpoint) · 过滤：\(sub.filter) · 每 \(sub.interval)更新")
                    .font(DS.small).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button(role: .destructive) { pendingDelete = sub } label: { Label("删除", systemImage: "trash") }
                .glassButton()
        }
        .padding(12)
        .wellSurface(DS.well, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
    }
}
