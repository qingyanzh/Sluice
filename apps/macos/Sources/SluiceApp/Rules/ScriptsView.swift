import AppKit
import SluiceMenuKit
import SwiftUI

/// The scripts page: each script's switch, name and kind,
/// when it runs, its file and its last run; the selected script in the window's inspector.
/// Double-click opens the editor (`ScriptEditorSheet`), where a script is written and tried.
/// A timed script runs from the toolbar, its menu or the inspector, never from a button in a row.
struct ScriptsView: View {
    @Environment(Core.self) var core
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
    @State private var editing: ScriptEditorRequest?
    @State private var scrollTarget: ScriptStatus.ID?
    @AppStorage("scripts.inspector") private var showInspector = true
    /// The columns people chose from the header menu, their order and widths.
    @StoredData("scripts.columns") private var savedColumns

    private var shown: [ScriptStatus] {
        core.scriptStatus.filter { filter.isEmpty || [$0.name, $0.type, $0.typeLabel, $0.condition, $0.path].contains { $0.localizedCaseInsensitiveContains(filter) } }
    }
    /// Scripts in the configuration file (the others come from modules).
    private var configured: Set<String> { Set(ScriptProfile.entries(in: text).map(\.name)) }
    /// The profile as last read with the scripts: menus and drags ask it many times. Whatever
    /// writes reads the file itself.
    @State private var profile: String?
    private var text: String { profile ?? core.readConfig() }

    var body: some View {
        let configured = configured
        let rows = shown
        VStack(spacing: 0) {
            if !enabled, !core.scriptStatus.isEmpty { allOff }
            if let error { ErrorText(raw: error).padding(.horizontal, DS.pageMargin).padding(.vertical, DS.gap) }
            table(rows, configured: configured)
                .overlay { if rows.isEmpty { emptyState } }
                .tablePage { activity } count: { count(shown: rows.count) }
        }
        .background(PageSurface())
        .paneHeader {
            PaneHeader(title: Pane.scripts.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
                // The page's search, in the field at the top of the sidebar.
                .background(PageSearch(id: "scripts", prompt: "搜索脚本", text: $filter))
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { guard !core.reloading else { return }; await refresh() }
        .onPageVisibility { active in if active { Task { await refresh() } } }
        .escapeClearsSelection(!selection.isEmpty) { selection = [] }
        .focusedSceneValue(\.pageCommands, pageCommands)
        .sheet(item: $editing, onDismiss: { Task { await refresh() }; openRequested() }) { request in
            ScriptEditorSheet(request: request, services: .live(core))
        }
        .onChange(of: core.requestedScript, initial: true) { openRequested() }
        // An undo or a redo wrote the profile back.
        .onChange(of: core.configRevision) { Task { await refresh() } }
        // Runs are recorded by the core as they happen.
        .task(id: "\(pageActive)|\(core.state)") {
            guard pageActive, core.state == .running else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                if !core.reloading, !busy { await core.refreshScripts(quietly: true) }
            }
        }
        // A script the search hides is no longer selected.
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
            inspection.open = { script, run in edit(script, run: run) }
        }
        .onDisappear { windowInspector?.detach("scripts") }
    }

    /// The profile's one switch over all scripts is off: said above them, since each keeps its own.
    private var allOff: some View {
        HStack(spacing: 12) {
            Image(systemName: "pause.circle").font(DS.heading).foregroundStyle(DS.ink2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("全部脚本已停用")).font(DS.bodyStrong).foregroundStyle(DS.ink)
                Text(L("所有脚本均不运行，包括来自模块的脚本。各脚本的开关保留，启用后按开关运行"))
                    .font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if busy { ProgressView().controlSize(.small) }
            Button(L("启用全部脚本")) { setAll(on: true) }.glassButton().disabled(busy || !core.canChangeProfile)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .formCardSurface()
        .padding(.horizontal, DS.pageMargin).padding(.vertical, 12)
    }
    private func setAll(on: Bool) {
        enabled = on; busy = true
        Task { error = await core.setScripting(on); enabled = core.scriptingEnabled; busy = false }
    }

    /// On a narrow page the file goes and the condition is cut short; the switch, the script and its last
    /// run stay (上次运行 ran off the table at 900 pt with the inspector open).
    private func columns(_ configured: Set<String>) -> [CardColumn<ScriptStatus>] {
        // What does not run is drawn back, whatever its own switch says.
        let ink = enabled ? 1 : 0.5
        return [
            CardColumn("enabled", "启用", width: 72, min: 72, max: 72, interactive: true) { script in
                Toggle(L("启用脚本"), isOn: Binding(get: { switches[script.name] ?? script.enabled }, set: { on in set([script], on: on) }))
                    .sluiceSwitch().labelsHidden().disabled(busy || !core.canChangeProfile).opacity(ink)
                    .appHelp(configured.contains(script.name) ? "" : L("来自模块，开关状态在内核重启前有效"))
            },
            CardColumn("name", "名称", width: 200, min: 190, fills: true) { script in
                HStack(spacing: 8) {
                    Text(verbatim: script.name).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.tail)
                    RuleTypeTag(type: script.typeLabel, compact: true)
                }
                .opacity(ink).appHelp(script.name)
            },
            CardColumn("condition", "条件", width: 240, min: 80) { script in
                Text(verbatim: script.condition.isEmpty ? DisplayFormat.none : script.condition).font(DS.code).foregroundStyle(script.condition.isEmpty ? DS.inkFaint : DS.ink2)
                    .lineLimit(1).truncationMode(.middle).opacity(ink).appHelp(script.condition)
            },
            CardColumn("file", "文件", width: 200, min: 90, hide: 1) { script in
                Text(verbatim: script.path).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle).opacity(ink).appHelp(script.path)
            },
            CardColumn("lastRun", "上次运行", width: 180, min: 144, max: 260) { script in ScriptLastRunCell(script: script, running: running.contains(script.name)).opacity(ink) },
        ]
    }

    private func table(_ rows: [ScriptStatus], configured: Set<String>) -> some View {
        CardTable(name: "scripts", label: "脚本", rows: rows, columns: columns(configured), selection: $selection, savedColumns: $savedColumns, active: pageActive,
                  scrollTarget: $scrollTarget,
                  // The first HTTP script that matches runs, so their order is theirs to set; a
                  // module's come before the profile's own and stay there.
                  move: CardRowMove(canDrag: { filter.isEmpty && !busy && core.canChangeProfile && configured.contains($0) },
                                    text: { $0 },
                                    accepts: { moved($0, to: $1) != nil },
                                    drop: { ids, gap in move(ids, to: gap) }),
                  typeSelect: { $0.name },
                  menu: { ids in
                      ids.isEmpty ? ([.command(.addScript)], .one(.addScript) { add() })
                          : (Self.rowMenu, commands(core.scriptStatus.filter { ids.contains($0.id) }))
                  },
                  open: { ids in if ids.count == 1, let script = core.scriptStatus.first(where: { ids.contains($0.id) }) { edit(script) } },
                  delete: { commands(core.scriptStatus.filter { selection.contains($0.id) })[.delete].map { if $0.enabled { $0.perform() } } })
            .appHelp(L("双击或按 Return 编辑脚本，拖动排序。请求和响应脚本仅执行首个匹配项，出错时保留原请求；规则与 DNS 脚本出错时回退"))
    }

    @ViewBuilder private var emptyState: some View {
        if !filter.isEmpty {
            EmptyState.noSearchMatch("无匹配的脚本") { filter = "" }
        } else {
            EmptyState(icon: "curlybraces", title: "暂无脚本", detail: "脚本可修改请求和响应、决定规则与 DNS 结果，或按计划运行") {
                Button { add() } label: { CommandLabel(.addScript) }.disabled(!core.canChangeProfile)
                Button(L("前往模块")) { core.requestedPane = .modules }
                Button(L("打开配置文件")) { NSWorkspace.shared.open(URL(fileURLWithPath: core.configPath)) }
            }
        }
    }

    /// The status line: what is under way or partial on the left; the count and failures on the right.
    @ViewBuilder private var activity: some View {
        if let name = running.first {
            ProgressView().controlSize(.mini)
            Text(verbatim: String(format: L("正在运行「%@」"), name)).lineLimit(1)
        } else if core.state != .running {
            Text(L("Sluice 未运行，仅显示配置文件中的脚本"))
        }
    }

    private func count(shown: Int) -> some View {
        let total = core.scriptStatus.count
        let failed = core.scriptStatus.filter { $0.lastError != nil }.count
        return Text(verbatim: (shown == total || filter.isEmpty
            ? String(format: L("%@ 个脚本"), DisplayFormat.count(total))
            : String(format: L("显示 %@ / %@ 个脚本"), DisplayFormat.count(shown), DisplayFormat.count(total)))
            + (failed > 0 ? " · " + String(format: L("%@ 个失败"), DisplayFormat.count(failed)) : "")).monospacedDigit()
    }

    @ViewBuilder private var toolbarItems: some View {
        PageItem("scripts.enabled") {
            PageStateButton(title: "启用脚本", symbol: "scroll", on: enabled, help: "启用或停用当前配置的全部脚本") {
                setAll(on: !enabled)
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
        PageItem("scripts.refresh", gap: false) {
            Button { Task { await refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                .actionHelp("刷新", detail: "重新读取当前配置的脚本状态与执行结果")
                .disabled(busy)
        }
        PageItem("scripts.add") {
            Button { add() } label: { CommandLabel(.addScript) }
                .disabled(!core.canChangeProfile)
                .actionHelp(AppCommand.addScript.shortTitle, detail: "从模板新建脚本，试运行后保存")
        }
    }

    /// A script's menu, in groups.
    static let rowMenu: [CommandEntry] = [
        .command(.runScript), .separator,
        .command(.edit), .command(.toggleEnabled), .separator,
        .command(.moveUp), .command(.moveDown), .separator,
        .command(.revealInFinder), .command(.copyPath), .separator,
        .command(.delete),
    ]

    /// What the menu, the toolbar and the inspector can do with `chosen`: run one timed script,
    /// edit or move one, turn them all on or off, show or copy their files, delete the profile's.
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
        let configured = configured, editable = !busy && core.canChangeProfile
        let ours = chosen.filter { configured.contains($0.name) }
        if chosen.count == 1, let script = chosen.first {
            set.set(.edit, title: ours.isEmpty ? L("查看…") : nil) { edit(script) }
            for (command, step) in [(AppCommand.moveUp, -1), (.moveDown, 2)] {
                let gap = core.scriptStatus.firstIndex { $0.id == script.id }.map { $0 + step } ?? -1
                set.set(command, enabled: editable && filter.isEmpty && moved([script.id], to: gap) != nil) { move([script.id], to: gap) }
            }
        }
        deletion(ours, of: chosen, enabled: editable, in: &set)
        let files = chosen.compactMap { Self.fileURL($0.path, profile: core.configPath) }
        set.set(.revealInFinder, enabled: !files.isEmpty) { NSWorkspace.shared.activateFileViewerSelecting(files) }
        set.set(.copyPath) { copyText(chosen.map(\.path).joined(separator: "\n")) }
        return set
    }

    /// Deleting takes the entry out of the profile and leaves the file, so an undo is whole.
    private func deletion(_ ours: [ScriptStatus], of chosen: [ScriptStatus], enabled: Bool, in set: inout CommandSet) {
        guard ours.count == chosen.count, !ours.isEmpty else {
            set.set(.delete, enabled: false, title: L("删除（来自模块）"), confirm: .undoable) {}
            return
        }
        let text = text
        guard !ours.contains(where: { !ScriptProfile.uses(of: $0.name, in: text).isEmpty }) else {
            set.set(.delete, enabled: false, title: L("删除（仍被规则或 Host 使用）"), confirm: .undoable) {}
            return
        }
        if ours.count == 1 {
            set.set(.delete, enabled: enabled, confirm: .undoable) { delete(ours) }
        } else {
            let question = Confirmation.Question(title: String(format: L("删除 %lld 个脚本"), ours.count),
                                                 message: L("将从当前配置中删除所选脚本，脚本文件保留。可通过“编辑 > 撤销”恢复"), button: L("删除"))
            set.set(.delete, enabled: enabled, title: String(format: L("删除 %lld 个脚本"), ours.count), confirm: .alert(question)) { delete(ours) }
        }
    }

    /// The main menu's: 新建 makes a script, the rest act on the one selected.
    private var pageCommands: CommandSet {
        var set = selection.count == 1 ? commands(core.scriptStatus.filter { selection.contains($0.id) }) : CommandSet()
        set[.delete] = nil // 编辑 → 删除 (⌫) deletes the selection
        set.set(.newItem, enabled: core.canChangeProfile, title: L(AppCommand.addScript.title)) { add() }
        return set
    }

    private func add() { editing = ScriptEditorRequest(subject: .new(.httpRequest)) }
    private func edit(_ script: ScriptStatus, run: ScriptRunStatus? = nil) {
        editing = ScriptEditorRequest(subject: configured.contains(script.name) ? .profile(script.name) : .module(script), run: run?.key, line: run?.line)
    }
    /// What another window asked for, once no other script is open: its edits are not dropped.
    private func openRequested() {
        guard editing == nil, let request = core.requestedScript else { return }
        core.requestedScript = nil
        editing = request
    }

    /// The profile with `ids` moved to the table's gap; nil when nothing moves or a module's
    /// script is in the way.
    private func moved(_ ids: Set<String>, to gap: Int) -> String? {
        Self.moved(ids, to: gap, rows: core.scriptStatus.map(\.name), in: text)
    }
    static func moved(_ ids: Set<String>, to gap: Int, rows: [String], in text: String) -> String? {
        let ours = Set(ScriptProfile.entries(in: text).map(\.name))
        guard ids.isSubset(of: ours), (0...rows.count).contains(gap) else { return nil }
        let above = rows[..<gap].filter(ours.contains).count
        guard above == gap - rows.filter({ !ours.contains($0) }).count else { return nil }
        return ScriptProfile.moving(ids, to: above, in: text)
    }
    private func move(_ ids: Set<String>, to gap: Int) {
        let text = core.readConfig()
        guard let updated = Self.moved(ids, to: gap, rows: core.scriptStatus.map(\.name), in: text) else { return }
        save(updated, of: text, undo: "移动脚本") { scrollTarget = ids.first }
    }
    private func delete(_ scripts: [ScriptStatus]) {
        let text = core.readConfig(), names = Set(scripts.map(\.name))
        let after = ScriptProfile.removing(names, from: text)
        save(after, of: text, undo: "删除脚本") {
            core.offerUndo(scripts.count == 1 ? String(format: L("已删除脚本 %@"), scripts[0].name) : String(format: L("已删除 %lld 个脚本"), scripts.count), after: after)
        }
    }
    private func save(_ updated: String, of text: String, undo: String, then done: @escaping () -> Void) {
        busy = true
        Task {
            error = await core.editScripts(updated, of: text, undo: undo)
            await refresh()
            busy = false
            if error == nil { done() }
        }
    }

    /// A script's file on this Mac; a remote script has none.
    static func fileURL(_ path: String, profile: String) -> URL? {
        ScriptFiles.url(path, beside: profile).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    private func run(_ script: ScriptStatus) {
        running.insert(script.name)
        Task { error = await core.runScript(script.name); running.remove(script.name) }
    }

    private func refresh() async { profile = core.readConfig(); await core.refreshScripts(); enabled = core.scriptingEnabled; switches = [:] }

    private func set(_ scripts: [ScriptStatus], on: Bool) {
        for script in scripts { switches[script.name] = on }
        busy = true
        Task {
            error = await core.setScripts(scripts.map(\.name), enabled: on)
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
            if let failure = script.last?.reason ?? script.error {
                HStack(spacing: 4) {
                    Circle().fill(Verdict.problem.fill).frame(width: 7, height: 7)
                    Text(L("失败")).cellForeground(Verdict.problem.color)
                    if let date = script.lastDate { Text(verbatim: "· " + DisplayFormat.moment(date)).cellForeground(DS.ink2) }
                }
                .lineLimit(1).appHelp(failure)
            } else if let date = script.lastDate {
                // Narrow: how long it took gives way (the inspector has it), how it ended stays.
                let moment = DisplayFormat.moment(date), ended = script.last.map { " · " + $0.outcomeLabel } ?? ""
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: moment + (script.last.map { " · " + DisplayFormat.elapsed(milliseconds: Int64($0.ms)) } ?? "") + ended)
                    Text(verbatim: moment + ended)
                }
                .cellForeground(DS.ink2).lineLimit(1).monospacedDigit().appHelp(DisplayFormat.dateTime(date))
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
    /// Opens the editor, at a run's record and the line it failed at when one is given.
    @ObservationIgnored var open: (ScriptStatus, ScriptRunStatus?) -> Void = { _, _ in }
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
            // more (two empty states side by side).
            Color.clear
        } else {
            EmptyState.noSelection("未选择脚本", detail: "选择脚本以查看条件、文件与最近一次运行")
        }
    }

    /// Whether it runs: its own switch counts only while scripts run at all.
    static func state(of script: ScriptStatus, scripting: Bool) -> String {
        !scripting ? L("全部脚本已停用") : script.enabled ? L("已启用") : L("已停用")
    }

    private func single(_ script: ScriptStatus, commands: CommandSet) -> some View {
        Form {
            Section {
                HStack(spacing: DS.gap) {
                    ObjectSymbol(symbol: "curlybraces", header: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: script.name).font(DS.display).foregroundStyle(DS.ink).lineLimit(2)
                        Text(verbatim: [script.typeLabel, Self.state(of: script, scripting: core.scriptingEnabled)].joined(separator: " · "))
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
                    LabeledContent("BLAKE3") { Text(verbatim: hash).font(DS.codeSmall).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }.appHelp(hash)
                }
            }
            Section("最近一次运行") {
                if let run = script.last {
                    LabeledContent("时间", value: DisplayFormat.dateTime(Date(timeIntervalSince1970: Double(run.time_ms) / 1000)))
                    LabeledContent("耗时", value: DisplayFormat.elapsed(milliseconds: Int64(clamping: run.ms)))
                    LabeledContent("结果") {
                        Text(verbatim: run.outcomeLabel).foregroundStyle(run.error != nil ? Verdict.problem.color : DS.ink2)
                    }
                    if let trigger = run.trigger {
                        LabeledContent("触发") {
                            Text(verbatim: privacy.redact(trigger)).font(DS.codeSmall).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                        }
                    }
                    ScriptFailure(run: run) { _ in model.open(script, run) }
                    if core.state == .running {
                        Button(L("查看输出")) { model.open(script, run) }.inlineLink().appHelp("在编辑器中查看此次运行的 console 输出")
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
            let earlier = script.earlierRuns
            if !earlier.isEmpty {
                Section(L("更早的运行")) {
                    ForEach(Array(earlier.enumerated()), id: \.offset) { _, run in
                        LabeledContent {
                            HStack(spacing: 8) {
                                ScriptRunSummary(run: run)
                                Button { model.open(script, run) } label: { Image(systemName: "chevron.right") }.buttonStyle(.borderless)
                                    .actionHelp("查看此次运行", detail: "显示触发来源、console 输出和错误")
                            }
                        } label: {
                            Text(verbatim: DisplayFormat.moment(run.date)).monospacedDigit()
                        }
                        .appHelp(run.reason.map { privacy.redact($0) } ?? run.trigger.map { privacy.redact($0) } ?? "")
                    }
                }
            }
            Section {
                HStack {
                    if let edit = commands[.edit] {
                        Button(L(edit.title ?? AppCommand.edit.title)) { edit.perform() }.disabled(!edit.enabled)
                    }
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
            Label(title, systemImage: Verdict.problem.mark).font(DS.bodyStrong).foregroundStyle(Verdict.problem.color)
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
