import AppKit
import SluiceMenuKit
import SwiftUI

/// The scripts page: each script's switch, name and kind,
/// when it runs, its file and its last run; the selected script in the window's inspector.
/// A timed script runs from the toolbar, its menu or the inspector, never from a button in a row.
struct ScriptsView: View {
    @Environment(Core.self) var core
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    @Environment(\.windowInspector) private var windowInspector
    @Environment(\.pageActive) private var pageActive
    @State private var error: String?
    @State private var busy = false
    @State private var running: Set<String> = []
    @State private var filter = ""
    @State private var enabled = true
    @State private var switches: [String: Bool] = [:]
    @State private var selection: Set<ScriptStatus.ID> = []
    @State private var inspection = ScriptsInspection()
    @AppStorage("scripts.inspector") private var showInspector = true
    /// The columns people chose from the header menu, their order and widths (7.2 第 2 条).
    @AppStorage("scripts.columns") private var savedColumns = Data()
    @AppStorage("scripts.columns.width") private var savedColumnsWidth = 0.0
    /// The columns the window is too narrow for (`TableColumnFit`).
    @State private var fitted: Set<String> = []
    @State private var tableWidth: CGFloat = 0
    @State private var settling = false
    @State private var tableGeneration = 0

    private var shown: [ScriptStatus] {
        core.scriptStatus.filter { filter.isEmpty || [$0.name, $0.type, $0.typeLabel, $0.condition, $0.path].contains { $0.localizedCaseInsensitiveContains(filter) } }
    }
    /// Scripts in the configuration file (the others come from modules).
    private var configured: Set<String> { Set(ScriptProfile.entries(in: core.readConfig()).map(\.name)) }

    /// The order columns give way on a narrow window (7.2 第 3 条; VM 12-12: at 900 pt with the
    /// inspector open, 上次运行 ran off the table): the file, then the condition; the switch, the
    /// script and its last run stay.
    static let columns = TableColumnFit(columns: [
        .init(id: "enabled", ideal: 52),
        .init(id: "name", ideal: 200),
        .init(id: "condition", ideal: 180, hide: 2),
        .init(id: "file", ideal: 200, hide: 1),
        .init(id: "lastRun", ideal: 170),
    ])
    private var fittedColumns: FittedColumns<ScriptStatus> {
        FittedColumns(stored: FittedColumns.decode(savedColumns), fitted: fitted)
    }
    private var columnCustomization: Binding<TableColumnCustomization<ScriptStatus>> {
        Binding(get: { fittedColumns.shown },
                set: { if !settling { savedColumns = FittedColumns.encode(fittedColumns.receiving($0)); savedColumnsWidth = tableWidth } })
    }
    private func dropStaleWidths() {
        guard tableWidth > 0, FittedColumns<ScriptStatus>.isStale(recordedAt: savedColumnsWidth, width: tableWidth) else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(FittedColumns<ScriptStatus>.decode(savedColumns), ids: Self.columns.columns.map(\.id)))
        savedColumnsWidth = tableWidth
        tableGeneration += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }
    private func refit() {
        guard tableWidth > 0 else { return }
        let stored = FittedColumns<ScriptStatus>.decode(savedColumns)
        let next = Self.columns.hidden(width: tableWidth) { stored[visibility: $0] }
        guard next != fitted else { return }
        settling = true
        savedColumns = FittedColumns.encode(FittedColumns.visibilityOnly(stored, ids: Self.columns.columns.map(\.id)))
        fitted = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settling = false }
    }

    var body: some View {
        let configured = configured
        let rows = shown
        VStack(spacing: 0) {
            if let error { ErrorText(raw: error).padding(.horizontal, DS.gutter).padding(.vertical, 8) }
            Group {
                if tableWidth > 0 { table(rows, configured: configured) } else { Color.clear }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onTableWidthChange { width in tableWidth = width; refit() }
            .task(id: tableWidth) { try? await Task.sleep(for: .milliseconds(400)); if !Task.isCancelled { dropStaleWidths() } }
            .onChange(of: savedColumns) { refit() }
            Divider()
            footer(shown: rows.count)
        }
        .paneHeader {
            PaneHeader(title: Pane.scripts.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "scripts", prompt: "搜索脚本", text: $filter))
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { guard !core.reloading else { return }; await refresh() }
        .onPageVisibility { active in if active { Task { await refresh() } } }
        .escapeClearsSelection(!selection.isEmpty) { selection = [] }
        // A script the search hides is no longer selected (6.9 选中).
        .onChange(of: rows.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .onChange(of: ScriptsInspectorKey(active: pageActive, selection: selection, scripts: core.scriptStatus,
                                          configured: configured, running: running, busy: busy), initial: true) { _, key in
            guard let inspector = windowInspector else { return }
            // The file's scripts are known before the core answers: the inspector comes with the
            // page, not a moment later (a second layout of the whole page).
            let hasScripts = !key.scripts.isEmpty || !key.configured.isEmpty
            guard key.active, hasScripts else { inspector.detach("scripts"); return }
            if inspector.owner != "scripts" {
                inspector.attach("scripts", shown: showInspector, help: "在右侧显示选中脚本的条件、文件与最近一次运行") { showInspector = $0 }
                inspector.show("scripts", ScriptsInspectorPane(model: inspection))
            }
            inspection.scripts = key.scripts.filter { key.selection.contains($0.id) }
            inspection.hasScripts = hasScripts
            inspection.configured = key.configured
            inspection.running = key.running
            inspection.commands = { commands($0) }
        }
        .onDisappear { windowInspector?.detach("scripts") }
    }

    private func table(_ rows: [ScriptStatus], configured: Set<String>) -> some View {
        Table(rows, selection: $selection, columnCustomization: columnCustomization) {
            TableColumn("启用") { script in
                Toggle(L("启用脚本"), isOn: Binding(get: { switches[script.name] ?? script.enabled }, set: { on in set([script], on: on) }))
                    .sluiceSwitch().labelsHidden().disabled(busy || !core.canChangeProfile)
                    .appHelp(configured.contains(script.name) ? "" : L("来自模块，开关状态在内核重启前有效"))
            }
            .width(52).customizationID("enabled")
            TableColumn("名称") { script in
                HStack(spacing: 8) {
                    Text(verbatim: script.name).cellForeground(DS.ink).lineLimit(1).truncationMode(.tail)
                    RuleTypeTag(type: script.typeLabel, compact: true)
                }
                .appHelp(script.name)
            }
            .width(min: 120, ideal: fittedColumns.filling("name", in: Self.columns, width: tableWidth)).customizationID("name").disabledCustomizationBehavior(.visibility)
            TableColumn("条件") { script in
                Text(verbatim: script.condition.isEmpty ? DisplayFormat.none : script.condition).font(DS.code).cellForeground(script.condition.isEmpty ? DS.inkFaint : DS.ink2)
                    .lineLimit(1).truncationMode(.middle).appHelp(script.condition)
            }
            .width(min: 90, ideal: 180).customizationID("condition")
            TableColumn("文件") { script in
                Text(verbatim: script.path).cellForeground(DS.ink2).lineLimit(1).truncationMode(.middle).appHelp(script.path)
            }
            .width(min: 90, ideal: 200).customizationID("file")
            TableColumn("上次运行") { script in ScriptLastRunCell(script: script, running: running.contains(script.name)) }
                .width(min: 110, ideal: 170).customizationID("lastRun").disabledCustomizationBehavior(.visibility)
        }
        .font(DS.body)
        .environment(\.defaultMinListRowHeight, DS.tableRowHeight)
        .alternatingRowBackgrounds(TableStripes.shown(rows.count))
        .contextMenu(forSelectionType: ScriptStatus.ID.self) { ids in
            if !ids.isEmpty {
                ContextCommands(Self.rowMenu, commands(core.scriptStatus.filter { ids.contains($0.id) }))
            }
        }
        .appHelp(L("请求和响应脚本仅执行首个匹配项，出错时保留原请求；规则与 DNS 脚本出错时回退"))
        .overlay { if rows.isEmpty { emptyState } }
        // A new set of fitted columns builds a new table (see `DashboardRequestsView.table`).
        .id(TableIdentity(fitted: fitted, generation: tableGeneration))
    }

    @ViewBuilder private var emptyState: some View {
        if !filter.isEmpty {
            ContentUnavailableView {
                EmptyLabel(L("暂无匹配的脚本"), "magnifyingglass")
            } description: {
                Text(L("尝试其他关键词，或清除搜索")).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("清除搜索")) { filter = "" }
            }
        } else {
            ContentUnavailableView {
                EmptyLabel(L("暂无脚本"), "curlybraces")
            } description: {
                Text(L("在配置文件的 [Script] 中添加脚本，或启用含脚本的模块")).foregroundStyle(DS.ink2)
            } actions: {
                Button(L("前往模块")) { core.requestedPane = .modules }
                Button(L("打开配置文件")) { NSWorkspace.shared.open(URL(fileURLWithPath: core.configPath)) }
            }
        }
    }

    /// The status line: what is under way or partial on the left; the count and failures on the right.
    private func footer(shown: Int) -> some View {
        let total = core.scriptStatus.count
        let failed = core.scriptStatus.filter { $0.lastError != nil }.count
        var count = shown == total || filter.isEmpty
            ? String(format: L("%@ 个脚本"), DisplayFormat.count(total))
            : String(format: L("显示 %@ / %@ 个脚本"), DisplayFormat.count(shown), DisplayFormat.count(total))
        if failed > 0 { count += " · " + String(format: L("%@ 个失败"), DisplayFormat.count(failed)) }
        return HStack(spacing: 8) {
            if let name = running.first {
                ProgressView().controlSize(.mini)
                Text(verbatim: String(format: L("正在运行「%@」"), name)).lineLimit(1)
            } else if core.state != .running {
                Text(L("Sluice 未运行，仅显示配置文件中的脚本"))
            }
            Spacer()
            Text(verbatim: count).monospacedDigit()
        }
        .font(DS.footnote).foregroundStyle(DS.ink2)
        .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
    }

    @ViewBuilder private var toolbarItems: some View {
        PageItem("scripts.enabled") {
            PageStateButton(title: "启用脚本", symbol: "scroll", on: enabled, help: "启用或停用当前配置的全部脚本") {
                enabled.toggle(); busy = true
                let on = enabled
                Task { error = await core.setScripting(on); enabled = core.scriptingEnabled; busy = false }
            }
            .disabled(busy || !core.canChangeProfile)
        }
        PageItem("scripts.run") {
            let chosen = core.scriptStatus.filter { selection.contains($0.id) }
            let run = commands(chosen)[.runScript]
            Button { run?.perform() } label: { Label(L("运行"), systemImage: AppCommand.runScript.icon) }
                .disabled(!(run?.enabled ?? false))
                .actionHelp("运行", detail: run?.title ?? "选中一个定时脚本后立即运行")
        }
        PageItem("scripts.refresh") {
            Button { Task { await refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                .actionHelp("刷新", detail: "重新读取当前配置的脚本状态与执行结果")
                .disabled(busy)
        }
    }

    /// A script's menu, in groups (3.4).
    static let rowMenu: [CommandEntry] = [
        .command(.runScript), .command(.toggleEnabled), .separator,
        .command(.revealInFinder), .command(.copyPath),
    ]

    /// What the menu, the toolbar and the inspector can do with `chosen`: run one timed script,
    /// turn them all on or off, show or copy their files.
    private func commands(_ chosen: [ScriptStatus]) -> CommandSet {
        var set = CommandSet()
        guard !chosen.isEmpty else { return set }
        if chosen.count == 1, let script = chosen.first, script.type == "cron" {
            let why: String? = core.state != .running ? L("运行（Sluice 未运行）")
                : !enabled ? L("运行（脚本已停用）")
                : !script.enabled ? L("运行（此脚本已停用）")
                : running.contains(script.name) ? L("正在运行…") : nil
            set.set(.runScript, enabled: why == nil && !busy, title: why ?? L("运行")) { run(script) }
        }
        let allOn = chosen.allSatisfy { switches[$0.name] ?? $0.enabled }
        let title = chosen.count > 1
            ? String(format: L(allOn ? "停用 %lld 个脚本" : "启用 %lld 个脚本"), chosen.count)
            : L(allOn ? "停用" : "启用")
        set.set(.toggleEnabled, enabled: !busy && core.canChangeProfile, title: title) { self.set(chosen, on: !allOn) }
        let files = chosen.compactMap { Self.fileURL($0.path, profile: core.configPath) }
        set.set(.revealInFinder, enabled: !files.isEmpty) { NSWorkspace.shared.activateFileViewerSelecting(files) }
        set.set(.copyPath) { copyText(chosen.map(\.path).joined(separator: "\n")) }
        return set
    }

    /// A script's file on this Mac: relative paths are read next to the profile; a remote script
    /// has none.
    static func fileURL(_ path: String, profile: String) -> URL? {
        if let url = URL(string: path), url.scheme == "http" || url.scheme == "https" { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        let url = expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded)
            : URL(fileURLWithPath: profile).deletingLastPathComponent().appendingPathComponent(expanded)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func run(_ script: ScriptStatus) {
        running.insert(script.name)
        Task { error = await core.runScript(script.name); running.remove(script.name) }
    }

    private func refresh() async { await core.refreshScripts(); enabled = core.scriptingEnabled; switches = [:] }

    private func set(_ scripts: [ScriptStatus], on: Bool) {
        for script in scripts { switches[script.name] = on }
        busy = true
        Task {
            var failure: String?
            for script in scripts { if let e = await core.setScript(script.name, enabled: on) { failure = e } }
            error = failure
            for script in scripts { switches[script.name] = nil }
            busy = false
        }
    }
}

/// A script's last run in the table: its time, how long it took and how it ended; a failure in
/// the error red with its reason on hover; while it runs, the last run stays, dimmed.
struct ScriptLastRunCell: View {
    let script: ScriptStatus
    let running: Bool

    var body: some View {
        Group {
            if let failure = script.lastError {
                HStack(spacing: 4) {
                    Circle().fill(Verdict.problem.color).frame(width: 7, height: 7)
                    Text(L("失败")).cellForeground(Verdict.problem.color)
                    if let date = script.lastDate { Text(verbatim: "· " + DisplayFormat.moment(date)).cellForeground(DS.ink2) }
                }
                .lineLimit(1).appHelp(failure)
            } else if let date = script.lastDate {
                HStack(spacing: 4) {
                    Text(verbatim: DisplayFormat.moment(date)).appHelp(DisplayFormat.dateTime(date))
                    if let run = script.last { Text(verbatim: "· \(DisplayFormat.elapsed(milliseconds: Int64(run.ms))) · \(run.outcomeLabel)") }
                }
                .cellForeground(DS.ink2).lineLimit(1).monospacedDigit()
            } else {
                Text(L("尚未运行")).cellForeground(DS.ink2)
            }
        }
        .opacity(running ? 0.55 : 1)
    }
}

/// What the scripts page shows in the window's inspector; the page sets it.
@Observable @MainActor final class ScriptsInspection {
    var scripts: [ScriptStatus] = []
    var hasScripts = false
    var configured: Set<String> = []
    var running: Set<String> = []
    @ObservationIgnored var commands: ([ScriptStatus]) -> CommandSet = { _ in CommandSet() }
}

struct ScriptsInspectorKey: Equatable {
    let active: Bool
    let selection: Set<String>
    let scripts: [ScriptStatus]
    let configured: Set<String>
    let running: Set<String>
    let busy: Bool
}

/// The scripts page's inspector: one script (when it runs, its file and source, its hash, a load
/// error apart from a run's, its last run), several (how many, on and off), or what to do.
struct ScriptsInspectorPane: View {
    /// A script's failure names hosts and addresses: masked as everywhere (`PrivacyDisplay.redact`).
    @PrivacySetting private var privacy
    @Environment(Core.self) private var core
    let model: ScriptsInspection

    var body: some View {
        if model.scripts.count == 1, let script = model.scripts.first {
            single(script, commands: model.commands([script]))
        } else if model.scripts.count > 1 {
            several(model.scripts, commands: model.commands(model.scripts))
        } else if core.scriptStatus.isEmpty {
            // The page says there are no scripts; a second empty state beside it said nothing
            // more (user 12-17: two empty states side by side).
            Color.clear
        } else {
            ContentUnavailableView {
                EmptyLabel(L("未选择脚本"), "sidebar.right")
            } description: {
                Text(L("选择脚本以查看条件、文件与最近一次运行")).foregroundStyle(DS.ink2)
            }
        }
    }

    private func single(_ script: ScriptStatus, commands: CommandSet) -> some View {
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    ObjectSymbol(symbol: "curlybraces", header: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: script.name).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                        Text(verbatim: [script.typeLabel, script.enabled ? L("已启用") : L("已停用")].joined(separator: " · "))
                            .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                    }
                }
                .padding(.vertical, 4)
                // A script that could not be loaded never runs: apart from a run's failure.
                if let load = script.error, script.last?.error == nil {
                    problem(L("无法载入"), detail: load)
                }
            }
            Section("运行条件") {
                LabeledContent(Self.conditionTitle(script.type)) {
                    Text(verbatim: script.condition.isEmpty ? DisplayFormat.none : script.condition).font(DS.code).textSelection(.enabled)
                }
            }
            Section("文件") {
                LabeledContent("路径") {
                    Text(verbatim: script.path).font(DS.codeSmall).lineLimit(4).truncationMode(.middle).textSelection(.enabled)
                }
                LabeledContent("来源", value: model.configured.contains(script.name) ? L("配置文件") : L("来自模块"))
                    .appHelp(model.configured.contains(script.name) ? "" : L("来自模块，开关状态在内核重启前有效"))
                if let hash = script.hash {
                    LabeledContent("BLAKE3") { Text(verbatim: hash).font(DS.codeSmall).lineLimit(2).truncationMode(.middle).textSelection(.enabled) }
                }
            }
            Section("最近一次运行") {
                if let run = script.last {
                    LabeledContent("时间", value: DisplayFormat.dateTime(Date(timeIntervalSince1970: Double(run.time_ms) / 1000)))
                    LabeledContent("耗时", value: DisplayFormat.elapsed(milliseconds: Int64(clamping: run.ms)))
                    LabeledContent("结果") {
                        Text(verbatim: run.outcomeLabel).foregroundStyle(run.error != nil ? Verdict.problem.color : DS.ink2)
                    }
                    if let failure = run.error {
                        Text(verbatim: privacy.redact(failure)).font(DS.codeSmall).foregroundStyle(DS.ink2).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(run.notes.enumerated()), id: \.offset) { _, note in
                        Text(verbatim: note).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(L("尚未运行")).foregroundStyle(DS.ink2)
                }
            }
            // The runs before the last, newest first: when, how long, how it ended; a failure's
            // words on hover (the last run's are above).
            if let earlier = script.history.map({ Array($0.dropFirst()) }), !earlier.isEmpty {
                Section(L("运行记录")) {
                    ForEach(Array(earlier.enumerated()), id: \.offset) { _, run in
                        LabeledContent {
                            HStack(spacing: 8) {
                                Text(verbatim: DisplayFormat.elapsed(milliseconds: Int64(clamping: run.ms))).monospacedDigit().foregroundStyle(DS.ink2)
                                Text(verbatim: run.outcomeLabel).foregroundStyle(run.error != nil ? Verdict.problem.color : DS.ink2)
                            }
                        } label: {
                            Text(verbatim: DisplayFormat.dateTime(Date(timeIntervalSince1970: Double(run.time_ms) / 1000))).monospacedDigit()
                        }
                        .appHelp(run.error.map { privacy.redact($0) } ?? "")
                    }
                }
            }
            Section {
                HStack {
                    if let run = commands[.runScript] {
                        Button(L("运行")) { run.perform() }.disabled(!run.enabled).appHelp(run.title ?? "")
                    }
                    if let toggle = commands[.toggleEnabled] {
                        Button(toggle.title ?? L(AppCommand.toggleEnabled.title)) { toggle.perform() }.disabled(!toggle.enabled)
                    }
                    Spacer()
                    if let reveal = commands[.revealInFinder] {
                        Button(L(AppCommand.revealInFinder.title)) { reveal.perform() }.disabled(!reveal.enabled)
                    }
                }
            }
        }
        .formStyle(.cards)
    }

    private func several(_ scripts: [ScriptStatus], commands: CommandSet) -> some View {
        let on = scripts.filter(\.enabled).count
        let failed = scripts.filter { $0.lastError != nil }.count
        return Form {
            Section {
                Text(verbatim: String(format: L("已选择 %@ 个脚本"), DisplayFormat.count(scripts.count))).font(DS.display).foregroundStyle(DS.ink)
                    .padding(.vertical, 4)
            }
            Section {
                LabeledContent("已启用", value: L("\(DisplayFormat.count(on)) 个"))
                if scripts.count - on > 0 { LabeledContent("已停用", value: L("\(DisplayFormat.count(scripts.count - on)) 个")) }
                if failed > 0 { NodeCountRow(title: "失败", count: failed, verdict: .problem) }
            }
            Section {
                HStack {
                    if let toggle = commands[.toggleEnabled] {
                        Button(toggle.title ?? L(AppCommand.toggleEnabled.title)) { toggle.perform() }.disabled(!toggle.enabled)
                    }
                    Spacer()
                    if let copy = commands[.copyPath] { Button(L(AppCommand.copyPath.title)) { copy.perform() } }
                }
            }
        }
        .formStyle(.cards)
    }

    private func problem(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: "xmark.octagon.fill").font(DS.bodyStrong).foregroundStyle(Verdict.problem.color)
            Text(verbatim: detail).font(DS.codeSmall).foregroundStyle(DS.ink2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// What the condition is for each kind: a URL pattern, a schedule, an event.
    static func conditionTitle(_ type: String) -> String {
        switch type {
        case "cron": L("计划")
        case "event": L("事件")
        case "http-request", "http-response": L("网址匹配")
        default: L("条件")
        }
    }
}
