import AppKit
import SluiceMenuKit
import SwiftUI

/// Adds or edits one rewrite. Self-contained: whoever has a `RewriteEdit` shows it as a sheet, and it
/// saves into the profile the edit was opened from.
struct RewriteEditorSheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var edit: RewriteEdit
    @State private var scope = RewriteAddress.Scope.path
    @State private var error: String?
    @State private var busy = false
    @State private var testing = false
    private let opened: String
    private let saved: () -> Void

    init(edit: RewriteEdit, saved: @escaping () -> Void = {}) {
        _edit = State(initialValue: edit)
        opened = edit.entry.line
        self.saved = saved
    }

    private var title: String {
        if edit.remote { return "远程映射" }
        return switch edit.entry.kind { case .url: "URL 重写"; case .header: "头重写"; case .body: "正文重写"; case .local: "本地映射" }
    }
    private var detail: String {
        if edit.remote { return "匹配的请求改为发往另一个地址，客户端看到的地址不变" }
        return switch edit.entry.kind {
        case .url: "重定向、拒绝匹配的请求，或改写它的地址"
        case .header: "追加、删除或替换匹配请求或响应的头"
        case .body: "用正则或 jq 改写匹配请求或响应的正文"
        case .local: "匹配的请求不发往服务器，直接用本地内容应答"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: edit.entry.kind == .local ? AppCommand.mapLocal.icon : edit.remote ? AppCommand.mapRemote.icon : "pencil.line", title: title, detail: detail)
            VStack(alignment: .leading, spacing: 12) {
                if edit.remote, edit.address != nil {
                    SheetPicker(label: "匹配范围", selection: $scope, choices: [.init(value: .path, title: "仅此路径"), .init(value: .host, title: "此主机的所有路径")])
                        .onChange(of: scope) { _, scope in edit.rescope(scope) }
                }
                SheetField(label: "URL 正则", prompt: "例如 ^https://example\\.com/", text: $edit.entry.pattern, startsFocused: !edit.remote || edit.address == nil)
                fields
                if edit.awaitsAddress { Text(L("将替换 URL 改为新的地址")).font(DS.footnote).foregroundStyle(DS.ink2) }
                HStack(spacing: 8) {
                    Text(L("HTTPS 主机需启用 MITM，且客户端须信任证书")).font(DS.footnote).foregroundStyle(DS.ink2)
                    Spacer(minLength: 8)
                    Button(L(AppCommand.testRewrite.title)) { testing = true }.glassButton()
                        .disabled(edit.problem != nil || core.state != .running)
                        .appHelp(core.state == .running ? L("保存前查看这条重写的结果") : L("启动 Sluice 后可测试"))
                }
            }
            .disabled(busy)
            // An entry from a request that people made unusable says why; one not touched yet has no error.
            SheetFooter(error: error ?? (edit.address != nil && !edit.awaitsAddress ? edit.problem : nil), primary: busy ? L("正在保存…") : L("保存"),
                        enabled: !busy && EditedForm.canSave(edit.entry.line, opened: opened, isNew: edit.line == nil, valid: edit.problem == nil && core.canChangeProfile),
                        cancelEnabled: !busy, cancel: { dismiss() }, action: submit)
        }
        .fittedSheet(width: 620).interactiveDismissDisabled(busy)
        .sheet(isPresented: $testing) { RewriteTestSheet(sample: edit.sample.trying(edit.draft)) }
    }

    @ViewBuilder private var fields: some View {
        switch edit.entry.kind {
        case .url: urlFields
        case .header: headerFields
        case .body: bodyFields
        case .local: localFields
        }
    }

    private func direction(_ response: Binding<Bool>) -> some View {
        SheetPicker(label: "方向", selection: response, choices: [.init(value: false, title: "请求"), .init(value: true, title: "响应")])
    }

    @ViewBuilder private var urlFields: some View {
        if !edit.remote {
            SheetPicker(label: "操作", selection: $edit.entry.action, choices: [
                .init(value: "header", title: "内部改写 URL"), .init(value: "302", title: "302 重定向"), .init(value: "307", title: "307 重定向"),
                .init(value: "reject", title: "拒绝请求（404）"), .init(value: "reject-200", title: "拒绝：空响应"), .init(value: "reject-dict", title: "拒绝：空 JSON 对象"),
                .init(value: "reject-array", title: "拒绝：空 JSON 数组"), .init(value: "reject-img", title: "拒绝：透明图片"),
            ])
        }
        if !edit.entry.action.hasPrefix("reject") {
            SheetField(label: "替换 URL", prompt: "支持 $1 等捕获组", text: $edit.entry.replacement, startsFocused: edit.remote && edit.address != nil)
        }
    }

    @ViewBuilder private var headerFields: some View {
        direction($edit.entry.response)
        SheetPicker(label: "操作", selection: $edit.entry.action, choices: [.init(value: "header-add", title: "追加"), .init(value: "header-del", title: "删除"), .init(value: "header-replace", title: "替换已有的头"), .init(value: "header-replace-regex", title: "用正则替换头的一部分")])
        SheetField(label: "头名称", prompt: "例如 User-Agent", text: $edit.entry.headerName)
        if edit.entry.action == "header-replace-regex" { SheetField(label: "头内容匹配（正则）", prompt: "例如 Safari/(\\d+)", text: $edit.entry.headerPattern) }
        if edit.entry.action != "header-del" { SheetField(label: "头内容", prompt: edit.entry.action == "header-replace-regex" ? "支持 $1 等捕获组，可留空" : "要追加或替换的值", text: $edit.entry.headerValue) }
    }

    @ViewBuilder private var bodyFields: some View {
        direction($edit.entry.response)
        SheetPicker(label: "方式", selection: $edit.entry.action, choices: [.init(value: "regex", title: "正则替换"), .init(value: "jq", title: "jq 过滤器")])
        if edit.entry.action == "jq" {
            SheetField(label: "jq 过滤器", prompt: "例如 del(.data.ads)", text: $edit.entry.filter)
            Text(L("仅处理 JSON 正文，一秒内未完成或出错时保留原正文。使用网络扩展时不可用")).font(DS.footnote).foregroundStyle(DS.ink2)
        } else {
            pairFields
        }
    }

    @ViewBuilder private var pairFields: some View {
        ForEach($edit.entry.pairs) { $pair in
            VStack(alignment: .leading, spacing: 8) {
                SheetField(label: "正文匹配（正则）", prompt: "例如 Example (\\w+)", text: $pair.pattern)
                SheetField(label: "替换内容", prompt: "支持 $1 等捕获组，可留空", text: $pair.replacement)
                Button(L("移除此对替换"), role: .destructive) { edit.entry.pairs.removeAll { $0.id == pair.id } }.glassButton().disabled(edit.entry.pairs.count == 1)
            }
            Divider()
        }
        Button(L("添加一对替换")) { edit.entry.pairs.append(.init()) }.glassButton()
    }

    @ViewBuilder private var localFields: some View {
        if let notice = edit.notice { Text(verbatim: notice).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true) }
        if let recorded = edit.recorded {
            VStack(alignment: .leading, spacing: 8) {
                SheetLabel("响应数据")
                HStack(spacing: 8) {
                    Text(verbatim: "\(RewriteFiles.folder)/\(recorded.name)").font(DS.code).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: DisplayFormat.bytes(Int64(recorded.data.count), precision: .detail)).font(DS.footnote).foregroundStyle(DS.ink2)
                    Spacer(minLength: 8)
                    Button(L("改用其他内容")) { edit.recorded = nil; edit.entry.dataType = "text" }.glassButton()
                }
                Text(verbatim: String(format: L("保存时将记录的响应正文写入 %@，同名文件不会被覆盖。其中可能含令牌等私密内容"), directory))
                    .font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        } else {
            SheetPicker(label: "数据类型", selection: $edit.entry.dataType, choices: [.init(value: "text", title: "文本"), .init(value: "file", title: "文件或地址"), .init(value: "base64", title: "Base64"), .init(value: "tiny-gif", title: "透明图片")])
            if edit.entry.dataType != "tiny-gif" {
                HStack(alignment: .bottom, spacing: 8) {
                    SheetField(label: "响应数据", prompt: "填写单行文本、文件路径、地址或 Base64", text: $edit.entry.data)
                    if edit.entry.dataType == "file" { Button(L("选择文件…"), action: choose).glassButton() }
                }
            }
        }
        if edit.entry.dataType == "file" {
            Text(L("文件在载入配置时读取，修改文件后需重载配置")).font(DS.footnote).foregroundStyle(DS.ink2)
        }
        if edit.entry.dataType == "file", edit.entry.data.hasPrefix("http") {
            SheetField(label: "更新间隔（秒，可选）", prompt: "86400，负数表示不再更新", text: $edit.entry.updateInterval)
        }
        SheetField(label: "状态码", prompt: "200", text: $edit.entry.status)
        SheetField(label: "响应头（可选）", prompt: "Content-Type:text/plain|X-Test:yes", text: $edit.entry.headers)
        Text(L("响应头用 | 分隔，不支持覆盖 Content-Length、Transfer-Encoding 或 Connection"))
            .font(DS.footnote).foregroundStyle(DS.ink2)
    }

    private var directory: String {
        (URL(fileURLWithPath: edit.path).deletingLastPathComponent().appendingPathComponent(RewriteFiles.folder).path as NSString).abbreviatingWithTildeInPath
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { edit.entry.data = url.path }
    }

    private func submit() {
        guard !busy, edit.problem == nil else { return }
        busy = true; error = nil
        Task {
            error = await core.saveRewrite(edit)
            busy = false
            if error == nil { saved(); dismiss() }
        }
    }
}
