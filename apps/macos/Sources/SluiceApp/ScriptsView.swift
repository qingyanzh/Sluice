import SwiftUI

struct ScriptsView: View {
    @EnvironmentObject var core: Core
    @State private var error: String?
    @State private var busy = false
    @State private var running: Set<String> = []
    @State private var filter = ""
    @State private var enabled = true
    @State private var switches: [String: Bool] = [:]
    private var shown: [ScriptStatus] {
        core.scriptStatus.filter { filter.isEmpty || [$0.name, $0.type, $0.condition, $0.path].contains { $0.localizedCaseInsensitiveContains(filter) } }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.gap) {
                GuideStrip(icon: "curlybraces", text: L("脚本随当前配置运行。请求和响应脚本只执行首个匹配项；出错时保留原请求，规则与 DNS 回退。"))
                if let error { ErrorText(raw: error) }
                if shown.isEmpty {
                    EmptyState(icon: "curlybraces", title: L("没有脚本"), detail: L("在配置文件的 [Script] 中添加脚本，或启用含脚本的模块"), action: nil).frame(height: 180).glass()
                }
                ForEach(shown) { script in
                    VStack(alignment: .leading, spacing: DS.gap) {
                        HStack(spacing: 12) {
                            IconTile(symbol: "curlybraces", on: script.enabled, size: 32)
                            Text(script.name).font(DS.heading)
                            StatusBadge(text: script.typeLabel, tone: DS.ink2)
                            Spacer()
                            if script.type == "cron" {
                                Button {
                                    running.insert(script.name)
                                    Task { error = await core.runScript(script.name); running.remove(script.name) }
                                } label: {
                                    HStack { if running.contains(script.name) { ProgressView().controlSize(.mini) }; Text("运行") }
                                }.glassButton().disabled(!script.canRun || !enabled || core.state != .running || running.contains(script.name) || busy)
                            }
                            Toggle("启用脚本", isOn: Binding(get: { switches[script.name] ?? script.enabled }, set: { on in set(script, on: on) }))
                                .toggleStyle(.switch).controlSize(.small).tint(DS.accent).labelsHidden().disabled(busy || !core.canChangeProfile)
                        }
                        if !script.condition.isEmpty { Text(script.condition).font(DS.codeSmall).foregroundStyle(DS.ink2).textSelection(.enabled) }
                        Text(script.path).font(DS.small).foregroundStyle(DS.ink2).textSelection(.enabled)
                        if let hash = script.hash { Text("BLAKE3 \(hash)").font(DS.codeSmall).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                        if let date = script.lastDate {
                            HStack { Text("上次运行"); Text(date, style: .relative); if let run = script.last { Text("\(run.ms) ms · \(run.outcomeLabel)") } }
                                .font(DS.small).foregroundStyle(DS.ink3)
                        } else { Text("尚未运行").font(DS.small).foregroundStyle(DS.ink3) }
                        if let failure = script.lastError { Text(failure).font(DS.small).foregroundStyle(DS.fail).textSelection(.enabled) }
                        if !ScriptProfile.entries(in: core.readConfig()).contains(where: { $0.name == script.name }) {
                            Text("来自模块；开关在本次内核运行期间保留").font(DS.small).foregroundStyle(DS.ink3)
                        }
                    }
                    .padding(DS.cardPadding).frame(maxWidth: .infinity, alignment: .leading).glass()
                }
            }.padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter).pageScrollContent()
        }
        .paneHeader {
            PaneHeader(title: L("规则"), subtitle: L("脚本的来源、触发条件与执行结果")) {
                HStack { RulesPageSwitch(); SearchField(prompt: L("搜索脚本"), text: $filter, width: 180) }
            } trailing: {
                Toggle("脚本", isOn: Binding(get: { enabled }, set: { on in
                    enabled = on; busy = true
                    Task { error = await core.setScripting(on); enabled = core.scriptingEnabled; busy = false }
                })).toggleStyle(.switch).controlSize(.small).tint(DS.accent).disabled(busy || !core.canChangeProfile)
                Button { Task { await refresh() } } label: { Label(L("刷新"), systemImage: "arrow.clockwise") }.glassButton().disabled(busy)
            }
        }
        .task(id: "\(core.configPath)|\(core.reloading)|\(core.state)") { guard !core.reloading else { return }; await refresh() }
        .onPageVisibility { active in if active { Task { await refresh() } } }
    }
    private func refresh() async { await core.refreshScripts(); enabled = core.scriptingEnabled; switches = [:] }
    private func set(_ script: ScriptStatus, on: Bool) {
        switches[script.name] = on; busy = true
        Task { error = await core.setScript(script.name, enabled: on); switches[script.name] = nil; busy = false }
    }
}
