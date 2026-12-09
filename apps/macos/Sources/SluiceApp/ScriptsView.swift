import SluiceMenuKit
import SwiftUI

struct ScriptsView: View {
    @Environment(Core.self) var core
    @Environment(\.pageWidth) private var pageWidth
    @Environment(\.toolbarShowsText) private var toolbarShowsText
    @State private var error: String?
    @State private var busy = false
    @State private var running: Set<String> = []
    @State private var filter = ""
    @State private var enabled = true
    @State private var switches: [String: Bool] = [:]
    private var shown: [ScriptStatus] {
        core.scriptStatus.filter { filter.isEmpty || [$0.name, $0.type, $0.condition, $0.path].contains { $0.localizedCaseInsensitiveContains(filter) } }
    }
    @State private var selection: Set<ScriptStatus.ID> = []
    /// Scripts in the configuration file (the others come from modules).
    private var configured: Set<String> { Set(ScriptProfile.entries(in: core.readConfig()).map(\.name)) }

    /// One flat table (docs/design-system.md 7.3, the table page): each script's switch, name and
    /// kind, when it runs, its file and its last run; a timed script runs from its row.
    var body: some View {
        let configured = configured
        VStack(spacing: 0) {
            if let error { ErrorText(raw: error).padding(.horizontal, DS.gutter).padding(.vertical, 8) }
            Table(shown, selection: $selection) {
                TableColumn("启用") { script in
                    Toggle(L("启用脚本"), isOn: Binding(get: { switches[script.name] ?? script.enabled }, set: { on in set(script, on: on) }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden().disabled(busy || !core.canChangeProfile)
                        .appHelp(configured.contains(script.name) ? "" : L("来自模块，开关状态在内核重启前有效"))
                }
                .width(52)
                TableColumn("脚本") { script in
                    HStack(spacing: 8) {
                        Text(script.name).lineLimit(1).truncationMode(.tail)
                        RuleTypeTag(type: script.typeLabel, compact: true)
                    }
                    .appHelp(script.hash.map { "BLAKE3 \($0)" } ?? script.name)
                }
                .width(min: 140, ideal: 220)
                TableColumn("条件") { script in
                    Text(script.condition.isEmpty ? DisplayFormat.none : script.condition).font(DS.code).foregroundStyle(DS.ink2)
                        .lineLimit(1).truncationMode(.middle).appHelp(script.condition)
                }
                .width(min: 100, ideal: 200)
                TableColumn("文件") { script in
                    Text(script.path).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle).appHelp(script.path)
                }
                .width(min: 100, ideal: 220)
                TableColumn("上次运行") { script in
                    if let failure = script.lastError {
                        Label(L("失败"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(Verdict.problem.color).lineLimit(1)
                            .appHelp(failure)
                    } else if let date = script.lastDate {
                        HStack(spacing: 4) {
                            Text(DisplayFormat.moment(date)).appHelp(DisplayFormat.dateTime(date))
                            if let run = script.last { Text("· \(DisplayFormat.elapsed(milliseconds: Int64(run.ms))) · \(run.outcomeLabel)") }
                        }
                        .foregroundStyle(DS.ink2).lineLimit(1).monospacedDigit()
                    } else {
                        Text(L("尚未运行")).foregroundStyle(DS.ink2)
                    }
                }
                .width(min: 90, ideal: 160)
                TableColumn("") { script in
                    if script.type == "cron" {
                        Button {
                            running.insert(script.name)
                            Task { error = await core.runScript(script.name); running.remove(script.name) }
                        } label: {
                            HStack(spacing: 4) { if running.contains(script.name) { ProgressView().controlSize(.mini) }; Text(L("运行")) }
                        }
                        .disabled(!script.canRun || !enabled || core.state != .running || running.contains(script.name) || busy)
                    }
                }
                .width(64)
            }
            .font(DS.body)
            .environment(\.defaultMinListRowHeight, DS.tableRowHeight)
            .alternatingRowBackgrounds(shown.isEmpty ? .disabled : .enabled)
            .overlay {
                if shown.isEmpty {
                    EmptyState(icon: "curlybraces", title: filter.isEmpty ? L("暂无脚本") : L("没有匹配的脚本"),
                               detail: filter.isEmpty ? L("在配置文件的 [Script] 中添加脚本，或启用含脚本的模块") : L("尝试其他关键词"))
                }
            }
            Divider()
            HStack {
                Text(L("请求和响应脚本只执行首个匹配项，出错时保留原请求；规则与 DNS 脚本出错时回退"))
                    .lineLimit(1).truncationMode(.tail)
                Spacer()
                Text(verbatim: String(format: L("%lld 个脚本"), shown.count)).monospacedDigit()
            }
            .font(DS.footnote).foregroundStyle(DS.ink2)
            .padding(.horizontal, DS.gutter).frame(height: DashboardRequestsView.edgeHeight)
        }
        .paneHeader {
            PaneHeader(title: Pane.scripts.title, inToolbar: true) {} trailing: {}
                .modifier(PageToolbar(items: toolbarItems))
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { guard !core.reloading else { return }; await refresh() }
        .onPageVisibility { active in if active { Task { await refresh() } } }
    }

    @ToolbarContentBuilder private var toolbarItems: some CustomizableToolbarContent {
        PageItem("scripts.enabled") {
            PageStateButton(title: "启用脚本", symbol: "scroll", on: enabled, help: "启用或停用当前配置的全部脚本") {
                enabled.toggle(); busy = true
                let on = enabled
                Task { error = await core.setScripting(on); enabled = core.scriptingEnabled; busy = false }
            }
            .disabled(busy || !core.canChangeProfile)
        }
        PageItem("scripts.refresh") {
            Button { Task { await refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                .actionHelp("刷新", detail: "重新读取当前配置的脚本状态与执行结果")
                .disabled(busy)
        }
        PageSearch(id: "scripts", prompt: "搜索脚本", text: $filter,
                   full: ToolbarFit(iconsOnly: 760, withText: 860).fits(pageWidth: pageWidth, showsText: toolbarShowsText))
    }
    private func refresh() async { await core.refreshScripts(); enabled = core.scriptingEnabled; switches = [:] }
    private func set(_ script: ScriptStatus, on: Bool) {
        switches[script.name] = on; busy = true
        Task { error = await core.setScript(script.name, enabled: on); switches[script.name] = nil; busy = false }
    }
}
