import SwiftUI

/// A section's sheet always saves against the exact profile and document it opened.
struct ProfilePageEdit: Identifiable {
    let id = UUID()
    let section: String
    let line: Int?
    let snapshot: String
    let path: String
}

struct ProfileConfigSection: View {
    @Environment(Core.self) private var core
    let section: String
    let title: String
    let text: String
    let reloaded: () -> Void
    @State private var editing: ProfilePageEdit?
    @State private var busy = false
    @State private var error: String?

    private struct Row: Identifiable { let id: Int; let columns: [String] }
    private var entries: [StructuredConfig.Entry<String>] { ProfilePageConfig(text: text).entries(in: section) }
    private var rows: [Row] {
        entries.compactMap { entry in
            if section == "Host", let host = DNSHostEntry(line: entry.value) { return Row(id: entry.id, columns: [host.domain, host.address]) }
            if section == "DNS Rule", let rule = DNSRuleEntry(line: entry.value) { return Row(id: entry.id, columns: [rule.matcher, rule.servers, rule.outbound.isEmpty ? L("跟随 DNS 设置") : rule.outbound]) }
            return nil
        }
    }

    /// A group of the page's form: one row per entry (it opens the entry's editor, right-click
    /// edits or deletes, a deletion takes effect at once with an undo offer). The add button is on
    /// the title's line, empty or not (on a row of its own under the entries, it moved beside the
    /// words of the empty list).
    var body: some View {
        Section {
            if let error { ErrorText(raw: error) }
            if entries.count > rows.count {
                Text(L("部分行无法以表格显示，已保留原文，需在配置文件中编辑"))
                    .font(DS.footnote).foregroundStyle(DS.ink2)
            }
            ForEach(rows) { row in
                EntryRow(columns: row.columns, enabled: core.canChangeProfile && !busy,
                         edit: { editing = request(row.id) }, delete: { delete(row) })
            }
            if entries.isEmpty { Text(L("暂无条目")).foregroundStyle(DS.ink2) }
        } header: {
            HStack(alignment: .firstTextBaseline, spacing: DS.inline) {
                Text(title)
                Spacer(minLength: DS.inline)
                Button(L("添加…")) { editing = request(nil) }.controlSize(.small)
                    .disabled(!core.canChangeProfile || busy)
                    .accessibilityLabel(title + L("，") + L("添加…"))
            }
        }
        .sheet(item: $editing) { request in
            ProfileConfigEntrySheet(request: request, title: title) { line in await save(line, request: request) }
        }
    }
    private func delete(_ row: Row) {
        let request = request(row.id)
        busy = true
        Task {
            error = await save(nil, request: request)
            if error == nil { core.offerUndo("已删除 \(row.columns.first ?? title)", after: Self.text(of: request, with: nil)) }
            busy = false
        }
    }
    private func request(_ id: Int?) -> ProfilePageEdit { .init(section: section, line: id, snapshot: text, path: core.configPath) }
    /// The profile with the request's entry as `line`, or without it.
    private static func text(of request: ProfilePageEdit, with line: String?) -> String {
        ProfilePageConfig(text: request.snapshot).setting(line, at: request.line, in: request.section)
    }
    private func save(_ line: String?, request: ProfilePageEdit) async -> String? {
        guard core.configPath == request.path, core.readConfig() == request.snapshot, core.canChangeProfile else { return L("配置已切换、更新或正在应用，关闭后重新编辑") }
        let updated = Self.text(of: request, with: line)
        let result = await core.saveConfig(updated, expected: request.snapshot, undo: .named(line == nil ? "删除条目" : request.line == nil ? "添加条目" : "编辑条目"))
        if core.configPath == request.path { reloaded() }
        return result
    }
}

/// One entry: its columns, a chevron that says the row opens, and the same two actions on
/// right-click. Return or a click edits; ⌫ deletes the focused row.
private struct EntryRow: View {
    let columns: [String]
    let enabled: Bool
    let edit: @MainActor () -> Void
    let delete: @MainActor () -> Void

    private var commands: CommandSet {
        var set = CommandSet()
        set.set(.edit, enabled: enabled, edit)
        set.set(.delete, enabled: enabled,
                confirm: .undoable, delete)
        return set
    }
    var body: some View {
        Button(action: edit) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                ForEach(columns.indices, id: \.self) { column in
                    Text(columns[column]).font(DS.code).foregroundStyle(column == 0 ? DS.ink : DS.ink2).lineLimit(2).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .appHelp(columns[column])
                }
                Image(systemName: "chevron.right").font(DS.footnote).foregroundStyle(DS.ink2).frame(width: 12)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .contextMenu { ContextCommands([.command(.edit), .separator, .command(.delete)], commands) }
        // ⌫ and the accessibility action run the menu's delete, with its confirmation.
        .onDeleteCommand(perform: enabled ? { commands[.delete]?.perform() } : nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint(L("打开编辑"))
        .accessibilityAction(named: L("删除")) { commands[.delete]?.perform() }
    }
}

struct ProfileConfigEntrySheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    let request: ProfilePageEdit
    let title: String
    let save: (String) async -> String?
    @State private var host: DNSHostEntry
    @State private var rule: DNSRuleEntry
    @State private var error: String?
    @State private var busy = false
    /// The entry as it opened, as it would be written (`written`): save waits for a change.
    private let opened: String

    init(request: ProfilePageEdit, title: String, save: @escaping (String) async -> String?) {
        self.request = request; self.title = title; self.save = save
        let line = ProfilePageConfig(text: request.snapshot).entries(in: request.section).first { $0.id == request.line }?.value ?? ""
        let host = DNSHostEntry(line: line) ?? DNSHostEntry(), rule = DNSRuleEntry(line: line) ?? DNSRuleEntry()
        _host = State(initialValue: host); _rule = State(initialValue: rule)
        opened = Self.written(section: request.section, host: host, rule: rule).line
    }

    /// The line the entry is written as, and what is wrong with it: host and DNS rule fields
    /// trimmed first, as `submit` writes them. Only a difference in the line is a change.
    static func written(section: String, host: DNSHostEntry, rule: DNSRuleEntry) -> (line: String, problem: String?) {
        if section == "Host" {
            var host = host
            host.domain = StructuredConfig.trim(host.domain); host.address = StructuredConfig.trim(host.address)
            return (host.line, host.problem)
        }
        var rule = rule
        rule.value = StructuredConfig.trim(rule.value); rule.outbound = StructuredConfig.trim(rule.outbound)
        return (rule.line, rule.problem)
    }
    private var entry: (line: String, problem: String?) { Self.written(section: request.section, host: host, rule: rule) }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "slider.horizontal.3", title: title, detail: "检查通过后保存到当前配置，运行中的内核将重新加载")
            VStack(alignment: .leading, spacing: 12) {
                if request.section == "Host" { hostFields } else { ruleFields }
            }
            // Saving waits for a complete entry, as every other sheet's main button does (the DNS
            // rule sheet offered a solid 保存 with its value still empty).
            SheetFooter(error: error, primary: busy ? L("正在保存…") : L("保存"),
                        enabled: !busy && entry.problem == nil
                            && EditedForm.canSave(entry.line, opened: opened, isNew: request.line == nil, valid: core.canChangeProfile),
                        cancelEnabled: !busy, cancel: { dismiss() }, action: submit)
        }
        // As tall as its fields (it opened 640 pt tall with a third of that used).
        .fittedSheet(width: 620).interactiveDismissDisabled(busy)
    }
    private var hostFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetField(label: "域名", prompt: "例如 example.com 或 *.example.com", text: $host.domain)
            SheetField(label: "地址", prompt: "例如 192.0.2.1 或 server:https://1.1.1.1/dns-query", text: $host.address)
            Text(L("可填写静态 IP、server: 上游或 script: 脚本引用，按从上到下优先匹配"))
                .font(DS.footnote).foregroundStyle(DS.ink2)
        }.disabled(busy)
    }
    private var ruleFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetPicker(label: "匹配类型", selection: $rule.kind, choices: DNSRuleEntry.kinds.map { SheetChoice(value: $0, title: $0 == "FINAL" ? L("最终规则（FINAL）") : $0) })
            if rule.kind != "FINAL" { SheetField(label: "匹配内容", prompt: "域名、正则、规则集地址或逻辑条件", text: $rule.value) }
            SheetField(label: "DNS 服务器", prompt: "多台服务器用逗号分隔", text: $rule.servers)
            SheetField(label: "出站（可选）", prompt: "留空跟随 DNS 设置，可填 DIRECT、节点或策略组名", text: $rule.outbound)
            Menu(L("选择已有出站")) {
                Button(L("跟随 DNS 设置")) { rule.outbound = "" }
                ForEach(StructuredConfig(request.snapshot).policies, id: \.self) { policy in Button(policy) { rule.outbound = policy } }
            }.glassMenu()
            Text(L("规则从上到下匹配，指定代理出站时只支持 DoH（https://）或 DoT（tls://）"))
                .font(DS.footnote).foregroundStyle(DS.ink2)
        }.disabled(busy)
    }
    private func submit() {
        guard !busy else { return }
        let (line, problem) = entry
        if let problem { error = problem; return }
        busy = true; error = nil
        Task { error = await save(line); busy = false; if error == nil { dismiss() } }
    }
}
