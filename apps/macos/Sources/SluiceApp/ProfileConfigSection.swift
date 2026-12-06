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
            if let kind = RewriteEntry.Kind(rawValue: section), let rewrite = RewriteEntry(kind: kind, line: entry.value) { return Row(id: entry.id, columns: [rewrite.pattern, rewrite.detail]) }
            return nil
        }
    }
    private var headers: [String] { section == "Host" ? [L("域名"), L("地址")] : section == "DNS Rule" ? [L("匹配"), L("服务器"), L("出站")] : [L("URL 匹配"), L("操作与内容")] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(DS.heading)
                Text(rows.isEmpty ? L("暂无条目") : "\(rows.count)").font(DS.footnote).foregroundStyle(DS.ink3)
                Spacer()
                Button { editing = request(nil) } label: { Label(L("添加"), systemImage: "plus") }
                    .glassButton().disabled(!core.canChangeProfile || busy)
            }
            if let error { ErrorText(raw: error) }
            if entries.count > rows.count {
                Text(L("部分行无法显示为表格，已保留原文，请在配置文件中编辑"))
                    .font(DS.footnote).foregroundStyle(DS.ink2)
            }
            if !rows.isEmpty {
                // A list like the rules page: the row opens its editor, right-click edits or
                // deletes, and a deletion takes effect at once with an undo offer instead of a
                // confirmation, so there is no column of buttons on every row.
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        ForEach(headers, id: \.self) { Text($0).frame(maxWidth: .infinity, alignment: .leading) }
                        Color.clear.frame(width: 12)
                    }.font(DS.captionStrong).foregroundStyle(DS.ink2).padding(.horizontal, 12).padding(.vertical, 12)
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                EntryRow(columns: row.columns, zebra: index % 2 == 1, enabled: core.canChangeProfile && !busy,
                                         edit: { editing = request(row.id) }, delete: { delete(row) })
                            }
                        }
                    }.frame(height: min(300, CGFloat(rows.count) * 44)).nestedScroll()
                }
            }
        }.padding(DS.cardPadding).glass()
        .sheet(item: $editing) { request in
            ProfileConfigEntrySheet(request: request, title: title) { line in await save(line, request: request) }
        }
    }
    private func delete(_ row: Row) {
        let request = request(row.id)
        busy = true
        Task {
            error = await save(nil, request: request)
            if error == nil { core.offerUndo("已删除 \(row.columns.first ?? title)", before: request.snapshot, after: core.readConfig()) }
            busy = false
        }
    }
    private func request(_ id: Int?) -> ProfilePageEdit { .init(section: section, line: id, snapshot: text, path: core.configPath) }
    private func save(_ line: String?, request: ProfilePageEdit) async -> String? {
        guard core.configPath == request.path, core.readConfig() == request.snapshot, core.canChangeProfile else { return L("配置已切换、更新或正在应用，请关闭后重新编辑") }
        let updated = ProfilePageConfig(text: request.snapshot).setting(line, at: request.line, in: section)
        let result = await core.saveConfig(updated, expected: request.snapshot)
        if core.configPath == request.path { reloaded() }
        return result
    }
}

/// One entry: its columns, a chevron that says the row opens, and the same two actions on
/// right-click. Return or a click edits; ⌫ deletes the focused row.
private struct EntryRow: View {
    let columns: [String]
    let zebra: Bool
    let enabled: Bool
    let edit: () -> Void
    let delete: () -> Void

    private var commands: CommandSet {
        var set = CommandSet()
        set.set(.edit, enabled: enabled, edit)
        set.set(.delete, enabled: enabled, destructive: true, delete)
        return set
    }
    @State private var hovering = false
    var body: some View {
        Button(action: edit) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                ForEach(columns.indices, id: \.self) { column in
                    Text(columns[column]).font(DS.code).foregroundStyle(DS.ink).lineLimit(2).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .appHelp(columns[column])
                }
                Image(systemName: "chevron.right").font(DS.footnote).foregroundStyle(DS.ink3).frame(width: 12)
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .background(zebra ? DS.zebra : .clear)
            .rowHighlight(selected: false, hovering: hovering, in: Rectangle())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering = $0 }
        .contextMenu { ContextCommands([.command(.edit), .separator, .command(.delete)], commands) }
        .onDeleteCommand(perform: enabled ? delete : nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint(L("打开编辑"))
        .accessibilityAction(named: L("删除"), delete)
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
    @State private var rewrite: RewriteEntry
    @State private var error: String?
    @State private var busy = false

    init(request: ProfilePageEdit, title: String, save: @escaping (String) async -> String?) {
        self.request = request; self.title = title; self.save = save
        let line = ProfilePageConfig(text: request.snapshot).entries(in: request.section).first { $0.id == request.line }?.value ?? ""
        _host = State(initialValue: DNSHostEntry(line: line) ?? DNSHostEntry())
        _rule = State(initialValue: DNSRuleEntry(line: line) ?? DNSRuleEntry())
        let kind = RewriteEntry.Kind(rawValue: request.section) ?? .url
        _rewrite = State(initialValue: RewriteEntry(kind: kind, line: line) ?? RewriteEntry(kind: kind))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "slider.horizontal.3", title: title, detail: "检查通过后保存到当前配置，运行中的内核会重新加载")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if request.section == "Host" { hostFields }
                    else if request.section == "DNS Rule" { ruleFields }
                    else { rewriteFields }
                }.padding(.vertical, 2)
            }
            SheetFooter(error: error, primary: busy ? L("正在保存…") : L("保存"), enabled: !busy && core.canChangeProfile,
                        cancelEnabled: !busy, cancel: { dismiss() }, action: submit)
        }.resizableSheet(width: 620, minWidth: 480, minHeight: 430, idealHeight: 640).interactiveDismissDisabled(busy)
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
    private var rewriteFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            SheetField(label: "URL 正则", prompt: "例如 ^https://example\\.com/", text: $rewrite.pattern)
            if rewrite.kind == .header || rewrite.kind == .body {
                SheetPicker(label: "方向", selection: $rewrite.response, choices: [.init(value: false, title: "请求"), .init(value: true, title: "响应")])
            }
            switch rewrite.kind {
            case .url:
                SheetPicker(label: "操作", selection: $rewrite.action, choices: [.init(value: "302", title: "302 重定向"), .init(value: "307", title: "307 重定向"), .init(value: "reject", title: "拒绝请求（404）"), .init(value: "reject-200", title: "拒绝：空响应"), .init(value: "reject-dict", title: "拒绝：空 JSON 对象"), .init(value: "reject-array", title: "拒绝：空 JSON 数组"), .init(value: "reject-img", title: "拒绝：透明图片"), .init(value: "header", title: "内部改写 URL")])
                if !rewrite.action.hasPrefix("reject") { SheetField(label: "替换 URL", prompt: "支持 $1 等捕获组", text: $rewrite.replacement) }
            case .header:
                SheetPicker(label: "操作", selection: $rewrite.action, choices: [.init(value: "header-add", title: "追加"), .init(value: "header-del", title: "删除"), .init(value: "header-replace", title: "替换已有的头")])
                SheetField(label: "头名称", prompt: "例如 User-Agent", text: $rewrite.headerName)
                if rewrite.action != "header-del" { SheetField(label: "头内容", prompt: "要追加或替换的值", text: $rewrite.headerValue) }
            case .body:
                ForEach($rewrite.pairs) { $pair in
                    VStack(alignment: .leading, spacing: 8) {
                        SheetField(label: "正文匹配（正则）", prompt: "例如 Example (\\w+)", text: $pair.pattern)
                        SheetField(label: "替换内容", prompt: "支持 $1 等捕获组，可留空", text: $pair.replacement)
                        Button(L("移除此对替换"), role: .destructive) { rewrite.pairs.removeAll { $0.id == pair.id } }.glassButton().disabled(rewrite.pairs.count == 1)
                    }
                    Divider()
                }
                Button(L("添加一对替换")) { rewrite.pairs.append(.init()) }.glassButton()
            case .local:
                SheetPicker(label: "数据类型", selection: $rewrite.dataType, choices: [.init(value: "text", title: "文本"), .init(value: "file", title: "文件或地址"), .init(value: "base64", title: "Base64")])
                SheetField(label: "响应数据", prompt: "填写单行文本、文件路径、地址或 Base64", text: $rewrite.data)
                SheetField(label: "状态码", prompt: "200", text: $rewrite.status)
                SheetField(label: "响应头（可选）", prompt: "Content-Type:text/plain|X-Test:yes", text: $rewrite.headers)
                Text(L("响应头用 | 分隔，不支持覆盖 Content-Length、Transfer-Encoding 或 Connection"))
                    .font(DS.footnote).foregroundStyle(DS.ink2)
            }
            Text(L("HTTPS 主机需要启用 MITM，并让客户端信任证书"))
                .font(DS.footnote).foregroundStyle(DS.ink2)
        }.disabled(busy)
    }
    private func submit() {
        guard !busy else { return }
        let line: String
        if request.section == "Host" {
            host.domain = StructuredConfig.trim(host.domain); host.address = StructuredConfig.trim(host.address)
            if let problem = host.problem { error = problem; return }; line = host.line
        } else if request.section == "DNS Rule" {
            rule.value = StructuredConfig.trim(rule.value); rule.outbound = StructuredConfig.trim(rule.outbound)
            if let problem = rule.problem { error = problem; return }; line = rule.line
        } else {
            if let problem = rewrite.problem { error = problem; return }; line = rewrite.line
        }
        busy = true; error = nil
        Task { error = await save(line); busy = false; if error == nil { dismiss() } }
    }
}
