import AppKit
import SluiceMenuKit
import SwiftUI
import UniformTypeIdentifiers

/// The script editor: when the script runs and its sample on the left, the source and what trying
/// it shows on the right. Saving keeps it open: a script is written by turns of edit and run.
struct ScriptEditorSheet: View {
    @Environment(Core.self) private var core
    @Environment(\.dismiss) private var dismiss
    @State private var model: ScriptEditorModel
    @State private var place = ScriptPlace()
    @State private var finding = false
    @State private var side = Side.options
    @State private var output: Output
    @State private var runs: [ScriptRunStatus] = []
    @State private var chosenRun: UInt64?
    @State private var asking = false

    enum Side: Hashable { case options, sample }
    enum Output: Hashable { case result, console, runs }

    init(request: ScriptEditorRequest, services: ScriptEditorServices) {
        let model = ScriptEditorModel(request, services: services)
        _model = State(initialValue: model)
        _output = State(initialValue: request.run == nil ? .result : .runs)
        _chosenRun = State(initialValue: request.run)
    }
    /// Visual review: a model that has been through something already.
    init(model: ScriptEditorModel, output: Output = .result, side: Side = .options, runs: [ScriptRunStatus] = []) {
        _model = State(initialValue: model)
        _output = State(initialValue: output)
        _side = State(initialValue: side)
        _runs = State(initialValue: runs)
        _chosenRun = State(initialValue: runs.first?.key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(icon: "curlybraces", title: model.isModule ? "查看脚本" : model.isNew ? "新建脚本" : "编辑脚本",
                        detail: model.script.kind.detail, trailing: standing)
            notices
            HStack(alignment: .top, spacing: DS.gap) {
                VStack(spacing: DS.gap) {
                    GlassSegmented(options: [(Side.options, L("设置"), nil), (.sample, L("样例"), nil)], selection: $side)
                        .frame(maxWidth: .infinity, alignment: .leading).accessibilityLabel(L("脚本设置或试运行样例"))
                    ScrollView {
                        Group { if side == .options { ScriptOptionsForm(model: model) } else { ScriptSampleForm(model: model) } }
                            .padding(DS.gap).frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .formCardSurface()
                }
                .frame(width: 292)
                GeometryReader { room in
                    VStack(spacing: DS.gap) {
                        sourceCard
                        outputCard.frame(height: max(168, room.size.height * 0.38))
                    }
                }
            }
            footer
        }
        .padding(DS.sheetInset)
        .resizableSheet(width: 1040, minWidth: 820, minHeight: 560, idealHeight: 700, inset: false)
        .interactiveDismissDisabled(model.dirty || model.saving)
        .task { await model.load() }
        .task(id: model.checked) {
            // While the script is typed, not on every key.
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            await model.runCheck()
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                model.compareWithDisk()
            }
        }
        .task(id: RunsKey(shown: output == .runs, name: model.saved?.name ?? model.script.name, running: core.state == .running)) { await followRuns() }
        .onDisappear { model.stopTrial() }
        .onChange(of: model.trying) { _, trying in if trying { output = .result } }
        .alert(L("放弃未保存的修改"), isPresented: $asking) {
            Button(L("放弃"), role: .destructive) { dismiss() }
            Button(L("取消"), role: .cancel) {}
        } message: { Text(L("源码和设置的修改将丢失")) }
    }

    private struct RunsKey: Equatable { let shown: Bool; let name: String; let running: Bool }

    /// The record while it is looked at; a new or renamed script has none yet.
    private func followRuns() async {
        guard output == .runs, core.state == .running, let api = core.api, let name = model.saved?.name ?? (model.isModule ? model.script.name : nil) else { return }
        while !Task.isCancelled {
            if let read = try? await api.scriptRuns(name), read != runs {
                runs = read
                if chosenRun == nil || !read.contains(where: { $0.key == chosenRun }) { chosenRun = read.first?.key }
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private var standing: String? {
        if model.saving { return L("正在保存…") }
        if model.sourceReadOnly, model.state == .ready { return L("源码只读") }
        return model.dirty ? L("未保存") : nil
    }

    // MARK: notices

    @ViewBuilder private var notices: some View {
        if let conflict = model.conflict {
            FormNotice(verdict: .attention,
                       title: conflict == .changed ? L("脚本文件已在别处修改") : L("此位置已有其他文件"),
                       detail: L("保存不会覆盖它，除非选择保留这里的内容")) {
                Button(L("载入文件内容")) { model.takeDisk() }.glassButton()
                Button(L("保留这里的内容")) { model.keepEdits() }.glassButton()
            }
        }
        if model.isModule || model.script.isRemote {
            FormNotice(verdict: .neutral, icon: "lock.fill", title: model.isModule ? L("来自模块") : L("远程脚本"),
                       detail: model.isModule ? L("模块的脚本只能查看，复制后可修改") : L("由内核下载并定期更新，存为本地副本后可修改")) {
                Button(L("存为本地副本")) { model.makeLocalCopy() }.glassButton().disabled(model.state != .ready || model.isNew)
            }
        }
        if let note = model.note { Label(note, systemImage: "info.circle").font(DS.body).foregroundStyle(DS.ink2) }
        if let failure = model.failure ?? model.otherProblem { ErrorText(raw: failure) }
    }

    // MARK: source

    private var sourceCard: some View {
        VStack(spacing: 0) {
            switch model.state {
            case .loading: ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unavailable(let reason):
                EmptyState(icon: Symbols.unreadable, title: "无法显示源码", detail: reason)
            case .ready where model.isNew && model.script.isRemote:
                EmptyState(icon: Symbols.update, title: "远程脚本", detail: "保存后由内核下载，随后可在此查看")
            case .ready:
                ScriptCodeEditor(text: $model.source, editable: !model.sourceReadOnly, errorLine: model.errorLine, jump: model.jump, place: $place, finding: $finding)
            }
            Divider()
            HStack(spacing: DS.inline) {
                if let syntax = model.check?.syntax {
                    Button { if let line = syntax.line { model.go(to: line) } } label: {
                        Label {
                            Text(verbatim: (syntax.line.map { String(format: L("第 %lld 行"), $0) + " · " } ?? "") + syntax.error).lineLimit(1).truncationMode(.tail)
                        } icon: { Image(systemName: Verdict.problem.mark) }
                        .foregroundStyle(Verdict.problem.color)
                    }
                    .buttonStyle(.plain).appHelp(syntax.error)
                }
                Spacer(minLength: 0)
                Text(verbatim: String(format: L("行 %lld，列 %lld"), place.line, place.column)).monospacedDigit().foregroundStyle(DS.ink2)
            }
            .font(DS.footnote).padding(.horizontal, DS.gap).padding(.vertical, 4)
        }
        .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
        .formCardSurface()
    }

    // MARK: output

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.inline) {
                GlassSegmented(options: [(Output.result, L("结果"), nil), (.console, consoleTitle, nil), (.runs, L("运行记录"), nil)], selection: $output)
                    .frame(width: 280, alignment: .leading).accessibilityLabel(L("输出"))
                Spacer(minLength: 0)
                if model.trying { ProgressView().controlSize(.small) }
                else if output != .runs, let run = model.trial?.run { ScriptRunSummary(run: run) }
            }
            .padding(DS.inline)
            Divider()
            Group {
                switch output {
                case .result: ScriptResultPane(model: model)
                case .console: ScriptConsolePane(run: model.trial?.run, placeholder: L("试运行后显示 console 输出"))
                case .runs: ScriptRunsPane(runs: runs, chosen: $chosenRun, recorded: !model.isNew, running: core.state == .running) { model.go(to: $0) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .clipShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
        .formCardSurface()
    }
    private var consoleTitle: String {
        let count = model.trial?.run.console?.count ?? 0
        return count > 0 ? String(format: L("控制台 %lld"), count) : L("控制台")
    }

    // MARK: footer

    private var footer: some View {
        HStack(spacing: DS.inline) {
            if model.trying {
                Button(L("停止")) { model.stopTrial() }.glassButton()
            } else {
                Button(L("试运行")) { model.tryOut() }.glassButton().disabled(!model.canTry)
                    .keyboardShortcut(.return, modifiers: .command)
                    .actionHelp("试运行", detail: "用样例运行当前源码，无需保存（⌘↩）。不写入持久存储，不发送通知，不切换策略")
            }
            TrialNetworkToggle(model: model)
            // One line, for one thing at a time: why the save stopped, or what a trial touches.
            if !model.stoppedAtSyntax {
                Text(model.network ? L("网络请求将真实发出，其余不影响真实数据") : L("试运行不影响真实数据")).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
            }
            Spacer()
            if model.stoppedAtSyntax {
                Text(L("有语法错误，尚未保存；仍然保存时，脚本运行会失败")).font(DS.footnote).foregroundStyle(Verdict.problem.color)
                    .lineLimit(2).multilineTextAlignment(.trailing)
            }
            Button(L("关闭")) { if model.dirty { asking = true } else { dismiss() } }.glassButton()
                .keyboardShortcut(finding ? nil : .cancelAction).disabled(model.saving)
            if model.stoppedAtSyntax {
                // In place of 保存, without its key: ⌘S pressed again does not save a broken script.
                Button(L("仍然保存")) { Task { await model.save(despiteSyntax: true) } }.glassButton()
                    .disabled(!model.canSave || !core.canChangeProfile)
            } else if !model.isModule {
                Button(L("保存")) { Task { await model.save() } }.glassButton(prominent: true)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!model.canSave || !core.canChangeProfile)
                    .appHelp(core.canChangeProfile ? "保存源码和设置并应用（⌘S）" : "Sluice 正在启动或应用配置，完成后可保存")
            }
        }
    }
}

// MARK: - The form

/// A field with its name above and what is wrong with it below.
struct ScriptField<Content: View>: View {
    let label: String
    var problem: String?
    var hint: String?
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SheetLabel(label)
            content.sheetInvalid(problem != nil)
            if let problem {
                Text(verbatim: problem).font(DS.footnote).foregroundStyle(Verdict.problem.color).fixedSize(horizontal: false, vertical: true)
            } else if let hint {
                Text(verbatim: hint).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ScriptOptionsForm: View {
    @Bindable var model: ScriptEditorModel

    private func text(_ option: String) -> Binding<String> {
        Binding(get: { model.script[option] ?? "" }, set: { model.script[option] = $0 })
    }
    private func on(_ option: String, unless fallback: Bool = false) -> Binding<Bool> {
        Binding(get: { model.script.isOn(option, unless: fallback) }, set: { model.script.set(option, $0, fallback: fallback) })
    }
    private func field(_ label: String, _ option: String, prompt: String, hint: String? = nil) -> some View {
        ScriptField(label: label, problem: model.problem(option), hint: hint) {
            // A long pattern or argument wraps instead of hiding its end.
            TextField(L(label), text: text(option), prompt: Text(verbatim: prompt).foregroundStyle(DS.ink2), axis: .vertical).accessibilityLabel(L(label))
                .labelsHidden().lineLimit(1...5).textFieldStyle(.sheetCode)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.gap) {
            ScriptField(label: "名称", problem: model.isModule ? nil : model.nameProblem) {
                TextField(L("名称"), text: $model.script.name, prompt: Text(L("脚本名称")).foregroundStyle(DS.ink2)).accessibilityLabel(L("名称"))
                    .labelsHidden().textFieldStyle(.sheet)
            }
            ScriptField(label: "类型") {
                ThemePicker(title: L("类型"), selection: Binding(get: { model.script.kind }, set: { model.setKind($0) }),
                            choices: ScriptKind.allCases.map { ThemeChoice(value: $0, title: $0.title, help: $0.detail) }, placeholder: L("类型"))
            }
            condition
            location
            if model.script.kind.isHTTP {
                toggle("读取正文", "requires-body", detail: "关闭时脚本拿不到正文，也不能修改正文")
                if model.script.isOn("requires-body") {
                    field("正文上限（字节）", "max-size", prompt: String(ScriptDefinition.defaultMaxSize), hint: largestBody)
                    toggle("以字节提供正文", "binary-body-mode", detail: "body 为 Uint8Array，用于图片等二进制内容")
                }
                toggle("请求头和响应头保留多个值", "full-header-mode", detail: "每个头的值为数组")
            }
            field("时间上限（秒）", "timeout", prompt: "5", hint: L("超过后停止脚本，试运行使用同一上限"))
            field("参数", "argument", prompt: "key=value", hint: L("脚本中读作 $argument"))
            if model.script.isRemote { field("更新间隔（秒）", "script-update-interval", prompt: String(ScriptDefinition.defaultUpdateInterval)) }
            toggle("在请求详情中显示输出", "debug", detail: "将 console 输出附到请求详情")
            toggle("启用", "enabled", fallback: true, detail: "停用后仍可试运行")
        }
        .disabled(model.isModule)
    }

    private func toggle(_ title: String, _ option: String, fallback: Bool = false, detail: String) -> some View {
        Toggle(isOn: on(option, unless: fallback)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L(title)).font(DS.body)
                Text(L(detail)).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.checkbox)
    }
    private var largestBody: String {
        let size = Int(model.script["max-size"] ?? "") ?? ScriptDefinition.defaultMaxSize
        return String(format: L("%@，超过时不运行此脚本"), DisplayFormat.bytes(Int64(size)))
    }

    @ViewBuilder private var condition: some View {
        switch model.script.kind {
        case .httpRequest, .httpResponse:
            field("网址匹配（正则表达式）", "pattern", prompt: #"^https://example\.com/"#, hint: L("仅运行首个匹配的脚本"))
        case .cron:
            field("计划", "cronexp", prompt: "0 9 * * *", hint: model.check?.next.map { String(format: L("下次运行：%@"), DisplayFormat.dateTime($0)) } ?? L("分 时 日 月 周"))
        case .event:
            ScriptField(label: "事件", problem: model.problem("event-name")) {
                ThemePicker(title: L("事件"), selection: text("event-name"), choices: Self.events.map { ThemeChoice(value: $0.0, title: L($0.1), help: $0.0) },
                            placeholder: L("选择事件"))
            }
        case .rule, .dns: EmptyView()
        }
    }
    static let events = [("network-changed", "网络变化"), ("engine-started", "内核启动"), ("profile-reloaded", "配置重载"), ("notification", "收到通知")]

    private var location: some View {
        ScriptField(label: "文件或网址", problem: model.problem("script-path"),
                    hint: model.script.path.isEmpty ? L("留空时在配置文件夹的 scripts 中新建文件") : nil) {
            HStack(spacing: DS.inline) {
                TextField(L("文件或网址"), text: text("script-path"), prompt: Text(L("自动新建")).foregroundStyle(DS.ink2)).accessibilityLabel(L("文件或网址"))
                    .labelsHidden().textFieldStyle(.sheetCode)
                Button(L("选择…")) { choose() }.glassButton().appHelp("使用这台 Mac 上已有的脚本文件")
            }
        }
        .alert(L("放弃未保存的源码"), isPresented: Binding(get: { model.replacement != nil }, set: { if !$0 { model.answerReplacement(false) } })) {
            Button(L("放弃并载入"), role: .destructive) { model.answerReplacement(true) }
            Button(L("取消"), role: .cancel) { model.answerReplacement(false) }
        } message: { Text(String(format: L("将载入“%@”，编辑器中未保存的源码将丢失"), model.replacement?.lastPathComponent ?? "")) }
    }
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.javaScript, .plainText]
        if panel.runModal() == .OK, let url = panel.url { model.use(file: url) }
    }
}

// MARK: - The sample

struct ScriptSampleForm: View {
    @Bindable var model: ScriptEditorModel

    var body: some View {
        let kind = model.script.kind, problem = model.sample.problem(for: kind)
        VStack(alignment: .leading, spacing: DS.gap) {
            switch kind {
            case .httpRequest, .httpResponse:
                line("地址", $model.sample.url, prompt: "https://example.com/")
                line("方法", $model.sample.method, prompt: "GET")
                block("请求头", $model.sample.headers, prompt: "Accept: */*", problem: problem == .headers ? L("每行一个，格式为 名称: 值") : nil)
                if kind == .httpRequest {
                    bodyField("请求正文", $model.sample.body)
                } else {
                    line("状态码", $model.sample.status, prompt: "200", problem: problem == .status ? L("输入 100 到 599") : nil)
                    block("响应头", $model.sample.responseHeaders, prompt: "Content-Type: application/json", problem: problem == .responseHeaders ? L("每行一个，格式为 名称: 值") : nil)
                    bodyField("响应正文", $model.sample.responseBody)
                }
            case .rule:
                line("主机", $model.sample.host, prompt: "example.com")
                line("端口", $model.sample.port, prompt: "443", problem: problem == .port ? L("输入 1 到 65535") : nil)
                line("协议", $model.sample.protocolName, prompt: "HTTPS")
                line("程序路径", $model.sample.process, prompt: "/Applications/Safari.app/Contents/MacOS/Safari")
                line("解析到的地址", $model.sample.address, prompt: "192.0.2.1")
            case .dns:
                line("域名", $model.sample.host, prompt: "example.com")
            case .event:
                block("事件数据（JSON）", $model.sample.data, prompt: "{}", problem: problem == .data ? L("不是有效的 JSON") : nil)
            case .cron:
                Text(L("定时脚本没有输入，可直接试运行")).font(DS.body).foregroundStyle(DS.ink2)
            }
        }
    }

    private func line(_ label: String, _ text: Binding<String>, prompt: String, problem: String? = nil) -> some View {
        ScriptField(label: label, problem: problem) {
            TextField(L(label), text: text, prompt: Text(verbatim: prompt).foregroundStyle(DS.ink2)).accessibilityLabel(L(label))
                .labelsHidden().textFieldStyle(.sheetCode)
        }
    }
    private func block(_ label: String, _ text: Binding<String>, prompt: String, problem: String? = nil, hint: String? = nil) -> some View {
        ScriptField(label: label, problem: problem, hint: hint) {
            TextField(L(label), text: text, prompt: Text(verbatim: prompt).foregroundStyle(DS.ink2), axis: .vertical).accessibilityLabel(L(label))
                .labelsHidden().lineLimit(3...10).textFieldStyle(.sheetCode)
        }
    }
    @ViewBuilder private func bodyField(_ label: String, _ content: Binding<ScriptSampleBody>) -> some View {
        let hint = model.script.isOn("requires-body") ? nil : L("未开启“读取正文”，脚本拿不到此内容")
        if let bytes = content.wrappedValue.bytes {
            ScriptField(label: label, hint: hint) {
                HStack {
                    Text(verbatim: ScriptSampleBody.binary(bytes)).font(DS.body)
                    Spacer(minLength: 0)
                    Button(L("改为文本")) { content.wrappedValue = ScriptSampleBody() }.glassButton()
                }
            }
        } else {
            block(label, content.text, prompt: "{\"name\":\"value\"}", hint: hint)
        }
    }
}

/// Whether a trial's requests go out. A view of its own: the rest of the footer is drawn again as the
/// source is checked, a moment after typing, and a click on the box then was now and then lost.
private struct TrialNetworkToggle: View {
    @Environment(Core.self) private var core
    @Bindable var model: ScriptEditorModel
    var body: some View {
        Toggle(L("允许联网"), isOn: $model.network).toggleStyle(.checkbox).disabled(core.state != .running)
            .appHelp(core.state == .running ? "开启后，试运行中的 $httpClient 请求会真实发出" : "Sluice 未运行时，试运行无法访问网络、策略组和已保存的数据")
    }
}
