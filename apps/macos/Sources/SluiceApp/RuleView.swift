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
    /// The selected row (a rule's id): clicked, moved with ↑/↓, or the rule a request was
    /// opened at or a test hit. Return edits it and ⌫ deletes it, as in Finder.
    @State private var selected: Int?
    @FocusState private var listFocused: Bool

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
                VStack(alignment: .leading, spacing: DS.gap) {
                    routeTest.entrance(0)
                    if let rulesLoadError { ErrorText(raw: rulesLoadError) }
                    HStack(alignment: .lastTextBaseline) {
                        SectionTitle(text: filter.isEmpty ? "\(L("规则")) \(rules.count)" : "\(L("规则")) \(rows.count) / \(rules.count)")
                        Spacer()
                        Text(skipped.isEmpty ? "双击或按 Return 编辑本地规则，⌫ 删除，拖动可移动，右键可插入" : "双击或按 Return 编辑本地规则，来源规则可在右键菜单中停用").font(DS.small).foregroundStyle(DS.ink3)
                    }
                    // The list is only as tall as its rules: a short list stays short.
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            if !rulesLoaded && rulesLoadError == nil {
                                ProgressView("正在加载规则…").font(DS.small).frame(height: 180)
                            } else if rulesLoaded && rows.isEmpty {
                                EmptyState(icon: "line.3.horizontal.decrease.circle", title: rules.isEmpty ? "暂无规则" : "没有匹配的规则",
                                           detail: rules.isEmpty ? "规则决定流量交给哪个策略组，在配置中添加第一条规则" : "尝试其他关键词，或清除搜索查看全部规则",
                                           action: rules.isEmpty ? ("添加规则", { editingRules = true }) : ("清除搜索", { filter = "" }))
                                    .frame(height: 180)
                            }
                            // Every other row a shade darker instead of lines between them.
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, rule in
                                let local = localLines[rule.id]
                                ruleRow(rule).background(index % 2 == 1 ? DS.zebra : .clear).id(rule.id)
                                    .contentShape(Rectangle())
                                    .onTapGesture(count: 2) { if let local, core.canChangeProfile { ruleEdit = local } }
                                    .simultaneousGesture(TapGesture().onEnded { selected = rule.id; listFocused = true })
                                    .accessibilityElement(children: .combine)
                                    .accessibilityAddTraits(selected == rule.id ? [.isButton, .isSelected] : .isButton)
                                    .accessibilityAction(named: L("修改")) { if let local, core.canChangeProfile { ruleEdit = local } }
                                    // A local rule is dragged onto another local rule to go in front of it;
                                    // FINAL takes drops (to go last before it) but stays put itself.
                                    .modifier(LocalRuleReorder(id: local.flatMap { $0.isFinal ? nil : rule.id },
                                                               accepts: local != nil && core.canChangeProfile && filter.isEmpty) { dragged in
                                        dropLocal(dragged, before: rule.id)
                                    })
                                    .contextMenu {
                                        if let source = rule.source, let id = rule.sourceID {
                                            Button("停用这条来自「\(source)」的规则") { setSkipped(id, source: source, true) }
                                        } else if let local {
                                            Button("修改…") { ruleEdit = local }
                                            Button("在上方插入规则…") { ruleEdit = local.inserting() }
                                            Divider()
                                            Button("上移") { moveLocal(local, by: -1) }.disabled(local.isFinal)
                                            Button("下移") { moveLocal(local, by: 1) }.disabled(local.isFinal)
                                            Divider()
                                            Button("删除", role: .destructive) { delete(local) }.disabled(local.isFinal)
                                        } else {
                                            Button("编辑规则…") { editingRules = true }
                                        }
                                    }
                            }
                        } header: { rulesHeader }
                    }
                    .glass()
                    .focusable()
                    .focused($listFocused)
                    .focusEffectDisabled()
                    .onKeyPress(.upArrow) { step(-1, in: rows, scroller) }
                    .onKeyPress(.downArrow) { step(1, in: rows, scroller) }
                    .onKeyPress(.return) {
                        guard let id = selected, let local = localLines[id], core.canChangeProfile else { return .ignored }
                        ruleEdit = local; return .handled
                    }
                    .onDeleteCommand {
                        guard let id = selected, let local = localLines[id], !local.isFinal, core.canChangeProfile else { return }
                        delete(local)
                    }
                }
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
            }
            .onChange(of: core.focusedRule, initial: true) { _, rule in reveal(rule, scroller) }
            .onChange(of: rulesLoaded) { _, _ in reveal(core.focusedRule, scroller) }
            }
        }
        .paneHeader {
            PaneHeader(title: "规则", subtitle: Pane.rule.subtitle) {
                SearchField(prompt: "搜索规则", text: $filter, width: 160)
            } trailing: {
                let disabled = skipped.values.map(\.count).reduce(0, +)
                if disabled > 0 {
                    Button("恢复已停用的 \(disabled) 条") { restoreSkipped() }.glassButton()
                        .appHelp("重新启用所有来自来源、已在本机停用的规则")
                }
                Button { editingRules = true } label: { Label("批量编辑", systemImage: "square.and.pencil") }
                    .glassButton().adaptiveAction("批量编辑", help: "在表格中多选、批量修改和排序本地规则").disabled(!core.canChangeProfile)
                Button { ruleEdit = newRule() } label: { Label("添加规则", systemImage: "plus") }
                    .glassButton(prominent: true).adaptiveAction("添加规则", help: "添加一条本地规则，放在最终规则之前").disabled(!core.canChangeProfile)
                    .guideAnchor(.addRule)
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
                saveRules(updated.serialise(), expected: edit.snapshot)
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
        // The answer points at its rule in the table: marked and scrolled into view.
        .onChange(of: result?.rule) { _, rule in if let rule { core.focusedRule = rule } }
    }

    /// Moves the selection one row and keeps it in view.
    private func step(_ offset: Int, in rows: [RuleRow], _ scroller: ScrollViewProxy) -> KeyPress.Result {
        guard !rows.isEmpty else { return .ignored }
        let index = selected.flatMap { id in rows.firstIndex { $0.id == id } }.map { $0 + offset } ?? (offset > 0 ? 0 : rows.count - 1)
        let row = rows[min(max(index, 0), rows.count - 1)]
        selected = row.id
        scroller.scrollTo(row.id)
        return .handled
    }

    /// Marks `rule` and scrolls to it, clearing the search so it is in the list.
    private func reveal(_ rule: String?, _ scroller: ScrollViewProxy) {
        guard let rule, rulesLoaded, let row = rules.first(where: { RuleView.same(rule, $0.matchKey) }) else { return }
        filter = ""
        selected = row.id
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
                    Text(title).font(DS.caption).foregroundStyle(DS.ink2)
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
            }.padding(.horizontal, 16).frame(height: 36)
        }.frame(height: 36)
        // A pinned header draws on its own layer, outside the card's clip, so it carries the
        // card's rounded top corners itself.
        .surfaceFill(DS.surface, in: UnevenRoundedRectangle(topLeadingRadius: DS.radius, topTrailingRadius: DS.radius, style: .continuous))
    }

    private func ruleRow(_ rule: RuleRow) -> some View {
        // The test's answer says 命中; selection alone is the same blue without the word.
        let matched = result.map { $0.rule.caseInsensitiveCompare(rule.matchKey) == .orderedSame } ?? false
        let hit = matched || selected == rule.id
        return GeometryReader { geometry in
            let width = max(0, geometry.size.width - 32 - 36)
            HStack(spacing: 12) {
                Text("\(rule.id)").font(DS.codeSmall).foregroundStyle(hit ? Color.white.opacity(0.8) : DS.ink3)
                    .frame(width: (width * ruleColumns[0]).rounded(), alignment: .leading)
                // The type as a quiet monospaced label, the same as in requests and the dashboard.
                RuleTypeTag(type: rule.type)
                    .frame(width: (width * ruleColumns[1]).rounded(), alignment: .leading).clipped()
                // One line in one type family: the value in monospaced ink, its options after it
                // in the same face, quieter.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // A whole app reads as the app: its icon and name, the identifier as the tooltip.
                    if rule.type.uppercased() == "PROCESS-BUNDLE", let url = AppLookup.url(for: rule.value) {
                        HStack(spacing: 6) {
                            Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 16, height: 16).alignmentGuide(.firstTextBaseline) { $0.height - 3 }
                            Text(verbatim: AppNames.appName(at: url)).font(DS.small.weight(hit ? .semibold : .regular)).lineLimit(1)
                                .foregroundStyle(hit ? Color.white : DS.ink)
                        }.appHelp(rule.value)
                    } else if rule.value.isEmpty {
                        Text("最终规则").font(DS.small).foregroundStyle(hit ? Color.white : DS.ink2).lineLimit(1)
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
            .padding(.horizontal, 16).frame(height: 36)
            // The matched rule is selected like a row in the requests table: blue, white text;
            // the type and policy tags switch to their selected look (`backgroundProminence`).
            .background {
                if hit {
                    RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous).fill(Color(nsColor: .selectedContentBackgroundColor))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                }
            }
            .environment(\.backgroundProminence, hit ? .increased : .standard)
        }.frame(height: 36)
    }

    /// The rule test as one compact toolbar row; its answer sits on the same line.
    private var routeTest: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "scope").font(DS.smallStrong).foregroundStyle(DS.ink2)
                    .accessibilityHidden(true)
                // The field's own prompt, hidden by an input method's composition.
                QuietTextField(text: $target, prompt: Text(L("测试主机，如 www.google.com")))
                    .textFieldStyle(.plain).font(DS.label).onSubmit(check)
                    .accessibilityLabel("测试主机")
                    .padding(.horizontal, 10).frame(height: DS.controlHeight)
                    .controlSurface(RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous), interactive: false)
                    .frame(minWidth: 180, maxWidth: .infinity)
                Button(testing ? "测试中…" : "测试", action: check).glassButton().disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testing)
                    .appHelp(target.isEmpty ? "先输入要测试的主机" : "查看目标会匹配哪条规则，不会真正建立连接")
                Spacer(minLength: 8)
                // How the answer is reached, as a status chip rather than a loose caption.
                StatusBadge(text: L(core.state == .running ? "内核判定" : "离线匹配"), tone: core.state == .running ? DS.ok : .secondary)
                    .appHelp(core.state == .running ? "由运行中的内核判定" : "内核未运行：按配置自上而下离线匹配，策略组的实际选择以运行时为准")
            }
                if let result {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink3)
                        Text(result.rule).font(DS.smallStrong).lineLimit(1).truncationMode(.middle)
                        Text("·").foregroundStyle(DS.ink3)
                        Text(subscriptionNodeLabel(result.policy)).font(DS.small).foregroundStyle(DS.ink2).lineLimit(1)
                        OutboundTag(name: result.outbound)
                    }
                    .transition(.opacity)
                }
            if offline {
                Text("离线预览会跳过 GEOSITE、GEOIP、规则集和需要 DNS 解析的规则，实际路由以启动后的内核结果为准")
                    .font(DS.caption).foregroundStyle(DS.warn).fixedSize(horizontal: false, vertical: true)
            }
            if let error, result == nil { ErrorText(raw: error) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glass()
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
        saveRules(updated.serialise(), expected: edit.snapshot)
    }

    private func dropLocal(_ dragged: Int, before target: Int) -> Bool {
        guard let moving = localLines[dragged], let target = localLines[target],
              let text = InlineRuleEdit.reordering(moving, before: target) else { return false }
        selected = dragged
        saveRules(text, expected: moving.snapshot)
        return true
    }

    private func saveRules(_ text: String, expected: String) {
        Task {
            if let error = await core.saveConfig(text, expected: expected) { rulesLoadError = error } else { rulesLoadError = nil; await load() }
        }
    }

    /// Deletes at once and offers 撤销 at the bottom of the window, instead of asking first.
    private func delete(_ edit: InlineRuleEdit) {
        var updated = StructuredConfig(edit.snapshot)
        guard let line = edit.line else { return }
        updated.delete(line, in: "Rule")
        let after = updated.serialise()
        Task {
            if let error = await core.saveConfig(after, expected: edit.snapshot) { rulesLoadError = error }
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

    /// The profile with `moving` put in front of `target`; nil when nothing moves, either is
    /// not a local line of the same snapshot, or `moving` is FINAL (which stays last).
    static func reordering(_ moving: InlineRuleEdit, before target: InlineRuleEdit) -> String? {
        guard let line = moving.line, let destination = target.line, line != destination, !moving.isFinal,
              moving.snapshot == target.snapshot else { return nil }
        var document = StructuredConfig(moving.snapshot)
        _ = document.moveBatch([line], before: destination, in: "Rule")
        let text = document.serialise()
        return text == moving.snapshot ? nil : text
    }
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
        VStack(alignment: .leading, spacing: 16) {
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

/// Drag and drop for the rule list's local rows: `id` (nil: not draggable) is carried as text.
private struct LocalRuleReorder: ViewModifier {
    let id: Int?
    let accepts: Bool
    let drop: (Int) -> Bool

    func body(content: Content) -> some View {
        if accepts, let id {
            content.draggable(String(id)).dropDestination(for: String.self) { items, _ in items.first.flatMap(Int.init).map(drop) ?? false }
        } else if accepts {
            content.dropDestination(for: String.self) { items, _ in items.first.flatMap(Int.init).map(drop) ?? false }
        } else {
            content
        }
    }
}
