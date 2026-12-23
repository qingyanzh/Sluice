import SluiceMenuKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The egress guard page: the guard's state, one group per guarded service, then the
/// protection options, as one system grouped form.
struct EgressGuardPage: View {
    var body: some View {
        EgressGuardView()
            .paneHeader {
                // The title alone; the guard's actions are toolbar items declared by the view
                // that owns their state (`EgressGuardView`).
                PaneHeader(title: Pane.egressGuard.title, inToolbar: true, column: DS.formMaxWidth) {} trailing: {}
            }
    }
}

/// The guard's state, the guarded services and the protection switches, as System Settings
/// lays out a pane: groups of rows, the system's switches, status in words. The services are
/// one list under column titles; the selected one's detail is in the window's inspector.

/// What decides the inspector's content: the page on screen, the selection, the services.
private struct GuardInspectorKey: Equatable {
    let active: Bool
    let selected: String?
    let names: [String]
}

struct EgressGuardView: View {
    @Environment(Core.self) private var core
    @ObservedObject private var state = EgressGuardState.shared
    /// The guard being edited and whether it is new, as one value: kept apart, the sheet once
    /// opened a new custom guard as 编辑出口守护 with 保存.
    @State private var editing: GuardEditRequest?
    @State private var removing: EgressGuardSettings.Entry?
    @State private var picking: AddAnchor?
    @State private var adding: AddAnchor?
    @State private var showingMoreInList = false
    @AppStorage(GuardReporter.enabledKey) private var shareFindings = true
    @AppStorage(GuardUsageReporter.enabledKey) private var shareUsage = true
    @State private var error: String?
    @State private var revealReal = false
    /// The service shown in the window's inspector.
    @State private var selected: String?
    @State private var inspection = GuardInspection()
    @AppStorage("guard.inspector") private var showInspector = true
    @Environment(\.windowInspector) private var windowInspector
    @PrivacySetting private var privacy
    @Environment(\.pageActive) private var pageActive
    /// Switch positions shown at once while the change is saved and applied.
    @State private var pending: [String: Bool] = [:]

    var body: some View {
        let settings = core.guardSettings
        // One column (`WideForm`): the state card (the conclusion, then each exception as a row
        // of it with its fix: a notice card above the state card said the same
        // thing twice), the services table, then the options.
        WideForm {
            Section {
                conclusion(settings)
                notices
                LabeledContent("本机 IP") { realAddress }
                statusProblems
            }
            if settings.entries.isEmpty {
                // The services to pick are the toolbar's 添加守护 list: the page only says there
                // are none yet.
                Section {
                    ContentUnavailableView {
                        // Inks set on each text: in a grouped form the system draws the empty
                        // state's title and description in its translucent greys.
                        EmptyLabel(L("尚未守护任何服务"), "checkmark.shield")
                    } description: {
                        Text(L("选择服务并指定允许的出口 IP，出口守护将拦截不合规的连接")).foregroundStyle(DS.ink2)
                    } actions: {
                        Button(L("添加守护…")) { adding = .page }.disabled(!core.canChangeProfile)
                            .background { addPopovers(settings, from: .page) }
                    }
                    // Centred in the card: a row is laid out from its leading edge (the
                    // empty state sat in the left third of a wide window).
                    .frame(maxWidth: .infinity)
                }
            } else {
                Section {
                    GuardServicesList(core: core, entries: settings.entries, selected: $selected,
                                      edit: { editing = GuardEditRequest(entry: $0, isNew: false) }, remove: { removing = $0 })
                } header: {
                    Text(L("服务 · \(settings.entries.count)"))
                }
            }
            // They act on guarded services: with none there is nothing to set, and a page of
            // switches that cannot be turned said nothing of why.
            if !settings.entries.isEmpty || state.killSwitchOn { options(settings) }
        }
        .modifier(GuardToolbar(owner: self, settings: settings))
        // The selected service's detail in the window's inspector: one view for as long as the
        // page shows, only the selection changes (a new view resizes the column, see the nodes page).
        .onChange(of: GuardInspectorKey(active: pageActive, selected: selected, names: settings.entries.map(\.name)), initial: true) { _, key in
            guard let inspector = windowInspector else { return }
            // Nothing guarded, nothing to inspect: no empty column beside the page.
            guard key.active, !key.names.isEmpty else { inspector.detach("guard"); return }
            if inspector.owner != "guard" {
                inspector.attach("guard", shown: showInspector, help: "在右侧显示选中服务的出口检测与最近拦截") { showInspector = $0 }
                inspector.show("guard", GuardInspectorPane(model: inspection))
            }
            if let name = key.selected, !key.names.contains(name) { selected = nil }
            inspection.name = selected
            inspection.edit = { editing = GuardEditRequest(entry: $0, isNew: false) }
            inspection.remove = { removing = $0 }
        }
        // Leaving the page takes its inspector with it, whether the page is kept or not.
        .onDisappear { windowInspector?.detach("guard") }
        // A guard rule's link (the request inspector): that service selected.
        .onChange(of: core.requestedGuardService, initial: true) { _, service in
            guard let service else { return }
            if settings.entries.contains(where: { $0.name == service }) { selected = service }
            core.requestedGuardService = nil
        }
        .escapeClearsSelection(selected != nil) { selected = nil }
        .task(id: core.state) {
            await core.refreshKillSwitchStatus()
            var tick = 0
            while !Task.isCancelled {
                await core.refreshGuardStatus()
                if tick % 3 == 2 { await core.reconcileKillSwitch() }
                tick += 1
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .sheet(item: $editing) { request in
            let entry = request.entry
            EgressGuardEditor(entry: entry, isNew: request.isNew, existing: settings.entries.map(\.name),
                              guardsMail: settings.entries.contains { $0.name == "mail" }) { saved, mail in
                editing = nil
                Task {
                    // The editor holds the guard as it was when opened. If it changed since (the
                    // preset feed added an app or retired a domain), saving that copy would undo
                    // the change: ask to reopen instead.
                    let current = EgressGuardSettings(core.readConfig()).entries.first { $0.name == entry.name }
                    if let current, current != entry {
                        error = L("此守护已自动更新，重新打开后修改")
                        return
                    }
                    error = await core.updateGuard { s in
                        if let i = s.entries.firstIndex(where: { $0.name == entry.name }) { s.entries[i] = saved } else { s.entries.append(saved) }
                        // Mail and Safari content follows the same exits as the service it belongs to.
                        // Added once with this service's exits; from then on it is its own group.
                        if mail == true, saved.name != "mail", !s.entries.contains(where: { $0.name == "mail" }),
                           let preset = EgressGuardPreset.all.first(where: { $0.id == "mail" }) {
                            var mailEntry = preset.entry(policy: saved.policy, expect: saved.expect)
                            mailEntry.route = saved.route; mailEntry.nodes = saved.nodes
                            s.entries.append(mailEntry)
                        }
                    }
                    await core.refreshGuardStatus()
                }
            } cancel: { editing = nil }
            .environment(core)
        }
        .alert(String(format: L("移除 %@ 的出口守护"), removing?.title ?? ""), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("移除", role: .destructive) {
                if let entry = removing { Task { error = await core.updateGuard { $0.entries.removeAll { $0.name == entry.name } } } }
                removing = nil
            }
            Button("取消", role: .cancel) { removing = nil }
        } message: { Text("移除后按普通规则转发，可能直连") }
    }

    // MARK: State

    /// What needs doing before anything else, each a row of the state card with its fix (the
    /// colour on the symbol only).
    @ViewBuilder private var notices: some View {
        if let error {
            FormNotice(verdict: .problem, icon: "exclamationmark.triangle", title: L("出口守护未能应用"), detail: NoticeCatalog.sentence(error)) {
                if NoticeCatalog.peopleLines(error).contains("\n") {
                    Button("拷贝详情") { copyText(privacy.redact(NoticeCatalog.peopleLines(error))) }
                }
                Button("关闭") { self.error = nil }
            }
        }
        // What is missing for full cover and its fix are the state card's own line and button
        // (`conclusion`): a warning row of its own under it said the state twice.
        if let leak = state.recentLeaks.first {
            let more = state.recentLeaks.count - 1
            FormNotice(verdict: .problem, icon: "exclamationmark.octagon",
                       title: L("\(leak.displayName) 未经 Sluice 连接 \(EgressGuardSettings.Entry(name: leak.guard ?? "").title)"),
                       detail: L("\(leak.remote)（\(leak.network.uppercased())），共 \(leak.count) 次") + (more > 0 ? L("，另有 \(more) 处") : "")
                        + (core.summary.enhancedMode ? L("。该连接绕过了隧道，开启严格模式和断网保护可阻止。") : L("。该程序不使用系统代理，需开启增强模式。"))) {
                if !core.summary.enhancedMode {
                    Button("开启增强模式") { Task { if let e = await core.setEnhancedMode(true) { error = L(e) } } }
                }
            }
        }
        if let confirmation = state.confirmation {
            FormNotice(verdict: .ok, icon: "checkmark.shield", title: confirmation, detail: L("其全部连接将按该服务守护")) {
                Button("好") { state.confirmation = nil }
            }
        }
        ForEach(state.suspects) { suspect in
            FormNotice(verdict: .attention, icon: "questionmark.app.dashed",
                       title: L("\(suspect.displayName) 访问 \(EgressGuardSettings.Entry(name: suspect.guard).title)，已临时守护"),
                       detail: L("该程序不在守护列表中（\(suspect.path)）。加入后持续守护，不属于该服务时可忽略")) {
                Button("忽略") { Task { await core.dismissSuspect(suspect) } }
                Button("加入守护") { Task { error = await core.confirmSuspect(suspect) } }
                    .disabled(!core.canChangeProfile)
            }
        }
    }

    /// Tier 1, as on the activity page: whether the guard is protecting right now, in two lines,
    /// the one fix (enhanced mode, where cover is short of it) at their right.
    private func conclusion(_ settings: EgressGuardSettings) -> some View {
        let overall = EgressGuardPresentation.overall(settings, core: core, state: state)
        let gap = core.summary.enhancedMode ? nil : core.guardCoverageGap
        let short = gap.map { _ in core.strictModeGap != nil ? L("严格模式尚未完全生效") : L("出口守护部分生效") }
        return HStack(alignment: .center, spacing: 16) {
            // The activity page's lead: the same mark and title size (`LeadMark`, `DS.display`).
            LeadMark(symbol: overall.icon, verdict: overall.verdict)
            VStack(alignment: .leading, spacing: 4) {
                Text(L(overall.title)).font(DS.display).contentTransition(.opacity).motion(DS.spring, value: overall.title)
                // Two lines, as the activity card: what stands, then what falls short in a word in
                // the attention colour, its whole reason on hover and in the 拦截 options' notes.
                (Text(verbatim: overall.subline).foregroundStyle(DS.ink2)
                 + Text(verbatim: short.map { " · " + $0 } ?? "").foregroundStyle(Verdict.attention.color))
                    .font(DS.body).fixedSize(horizontal: false, vertical: true)
                    .help(gap ?? "")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if gap != nil {
                Button("开启增强模式") { Task { if let e = await core.setEnhancedMode(true) { error = L(e) } } }
                    .fixedSize().actionHelp("开启增强模式", detail: gap ?? "")
            }
        }
        .padding(.vertical, 4)
    }

    /// This Mac's public address, hidden until asked: an exit equal to it is a leak.
    private var realAddress: some View {
        let real = state.status?.real ?? []
        return HStack(spacing: DS.inline) {
            Text(revealReal ? (real.isEmpty ? L("未检测") : real.joined(separator: "  ")) : "••••••••")
                .monospacedDigit().textSelection(.enabled)
            Button { revealReal.toggle() } label: { Image(systemName: revealReal ? "eye.slash" : "eye") }
                .buttonStyle(.borderless).foregroundStyle(DS.ink2)
                .actionHelp(revealReal ? "隐藏" : "显示", detail: "本机公网 IP，出口与之相同即为泄漏")
                .accessibilityLabel(revealReal ? L("隐藏") : L("显示"))
        }
    }

    /// Problems of the guard itself, under its state.
    @ViewBuilder private var statusProblems: some View {
        if core.state == .running, let statusError = state.statusError {
            FormNotice(verdict: .attention, icon: "exclamationmark.arrow.trianglehead.2.clockwise.rotate", title: L("无法读取守护状态"), detail: NoticeCatalog.sentence(statusError)) {
                Button("重试") { Task { await core.refreshGuardStatus() } }
            }
        }
        if let killSwitchError = state.killSwitchError, error == nil {
            FormNotice(verdict: .problem, icon: "wifi.exclamationmark", title: L("断网保护未能应用"), detail: NoticeCatalog.sentence(killSwitchError)) { EmptyView() }
        }
        if state.killSwitchOn && !core.isActive {
            FormNotice(verdict: .attention, icon: "wifi.slash", title: L("断网保护正在阻断本机流量"),
                       detail: L("关闭下方“断网保护”开关可撤销拦截")) { EmptyView() }
        }
    }

    /// 重新检测 and 添加守护, as Finder's toolbar items.
    @ViewBuilder fileprivate func toolbarItems(_ settings: EgressGuardSettings) -> some View {
        PageItem("guard.check") {
            Button { Task { await core.refreshGuardFully() } } label: {
                Label("重新检测", systemImage: state.checking ? "hourglass" : "arrow.clockwise")
            }
            .disabled(settings.entries.isEmpty || core.state != .running || state.checking)
            .actionHelp("重新检测", detail: core.state == .running ? "重新检测每个节点的出口，并刷新断网保护、冲突、泄漏和通知" : "仅在 Sluice 运行时可检测")
        }
        PageItem("guard.add") {
            Button { adding = .toolbar } label: { Label("添加守护", systemImage: "plus") }
                .disabled(!core.canChangeProfile)
                .actionHelp("添加守护", detail: "选择要守护的服务或应用，并指定允许的出口")
                .background { addPopovers(settings, from: .toolbar) }
        }
    }

    /// The button 添加守护 was chosen from: its lists open there, not from the other one.
    enum AddAnchor { case toolbar, page }

    /// What 添加守护 opens under its button: the services, then an app picked from the list.
    private func addPopovers(_ settings: EgressGuardSettings, from anchor: AddAnchor) -> some View {
        func shown(_ state: Binding<AddAnchor?>) -> Binding<Bool> {
            Binding(get: { state.wrappedValue == anchor }, set: { if !$0, state.wrappedValue == anchor { state.wrappedValue = nil } })
        }
        let open = EgressGuardPreset.all.filter { p in !settings.entries.contains { $0.name == p.id } }
        return ZStack {
            Color.clear.solidPopover(isPresented: shown($adding), arrowEdge: .bottom) {
                AddGuardList(common: open.filter(\.isCommon), more: open.filter { !$0.isCommon }, showsMore: $showingMoreInList,
                             choose: { preset in adding = nil; startAdding(preset) },
                             pickApp: { adding = nil; DispatchQueue.main.async { picking = anchor } },
                             custom: { adding = nil; startAdding(nil) })
                    .equatable()
            }
            Color.clear.solidPopover(isPresented: shown($picking), arrowEdge: .bottom) { guardAppPicker(settings) { picking = nil } }
        }
    }

    // MARK: Options

    /// The protection switches in three groups by what they guard: interception, DNS, and
    /// watching and sharing. One switch to a row, as every settings row (two to a row wrapped
    /// every description), each with what it does under its name; a switch that needs another
    /// stays in that switch's group.
    @ViewBuilder private func options(_ settings: EgressGuardSettings) -> some View {
        let locked = (settings.entries.isEmpty && !state.killSwitchOn) || !core.canChangeProfile
        Section {
            option("严格模式", detail: "Sluice 未运行或被绕过时仍拦截，需增强模式",
                   isOn: settings.strict, enabled: true) { s, on in s.strict = on }
            option("断网保护", detail: "开启后阻止流量直连，关闭后撤销系统断网保护",
                   isOn: settings.killSwitch || state.killSwitchOn, enabled: settings.strict || state.killSwitchOn,
                   status: killSwitchStatus(settings)) { s, on in s.killSwitch = on }
            option("阻止 IPv6 绕行", detail: "网络无 IPv6 时阻断，防止 IPv6 绕过隧道",
                   isOn: settings.blockIPv6Bypass, enabled: true, status: enhancedOnly(settings.blockIPv6Bypass)) { s, on in s.blockIPv6Bypass = on }
            option("防 WebRTC 泄漏", detail: "阻止 STUN/TURN 地址探测直连，原生应用同样生效",
                   isOn: settings.blockWebRTCLeak, enabled: true, status: enhancedOnly(settings.blockWebRTCLeak)) { s, on in s.blockWebRTCLeak = on }
        } header: {
            Text("拦截")
        }
        .disabled(locked)
        Section {
            option("拦截应用内加密 DNS", detail: "强制使用系统 DNS，确保按域名识别",
                   isOn: settings.blockEncryptedDNS, enabled: settings.strict,
                   status: needs("严格模式", settings.strict)) { s, on in s.blockEncryptedDNS = on }
            option("DNS 本地应答", detail: settings.ech ? "地址在本地应答，HTTPS 记录经守护出口查询" : "受守护域名本地解析，不发往上游",
                   isOn: settings.localDNS, enabled: true) { s, on in s.localDNS = on }
            option("允许 ECH", detail: "增强模式下，经已验证出口查询加密握手配置",
                   isOn: settings.ech, enabled: settings.localDNS,
                   status: needs("DNS 本地应答", settings.localDNS) ?? enhancedOnly(settings.ech)) { s, on in s.ech = on }
        } header: {
            Text("DNS")
        }
        .disabled(locked)
        Section {
            monitorRow
            Toggle(isOn: $shareFindings) {
                Text("共享发现")
                Text("匿名上报新发现的应用与地址，同步到所有设备")
            }
            Toggle(isOn: $shareUsage) {
                Text("共享使用统计")
                Text("每天匿名上报已启用守护的服务，用于确定预设的维护优先级")
            }
        } header: {
            Text("监测与共享")
        } footer: {
            Text("TCP 特征与延迟由出口链路决定；浏览器指纹和网站存储由浏览器管理")
        }
        .disabled(locked)
    }

    /// A status said next to a switch: its words, coloured only when it asks for attention.
    private struct OptionStatus { let text: String; let verdict: Verdict }

    private func option(_ title: String, detail: String, isOn saved: Bool, enabled: Bool, status: OptionStatus? = nil,
                        change: @escaping (inout EgressGuardSettings, Bool) -> Void) -> some View {
        let isOn = pending[title] ?? saved
        return Toggle(isOn: Binding(get: { isOn }, set: { on in
            pending[title] = on
            Task {
                error = await core.updateGuard { change(&$0, on) }
                pending[title] = nil
            }
        })) {
            Text(L(title))
            if let status {
                Text("\(Text(verbatim: status.text).foregroundStyle(status.verdict == .neutral ? DS.ink2 : status.verdict.color)) · \(Text(verbatim: L(detail)))" as LocalizedStringKey)
            } else {
                Text(L(detail))
            }
        }
        .disabled(!enabled || pending[title] != nil)
    }

    /// IPv6 capture and WebRTC both act on what enters the tunnel: with the system proxy alone a
    /// browser's UDP and any IPv6 leave directly, so say so where the switch is.
    private func enhancedOnly(_ on: Bool) -> OptionStatus? {
        guard on, !core.summary.enhancedMode else { return nil }
        return OptionStatus(text: L("需增强模式"), verdict: .attention)
    }

    /// The switch another one waits for, named where it is greyed out.
    private func needs(_ option: String, _ on: Bool) -> OptionStatus? {
        on ? nil : OptionStatus(text: String(format: L("需先开启“%@”"), L(option)), verdict: .neutral)
    }

    private func killSwitchStatus(_ settings: EgressGuardSettings) -> OptionStatus? {
        if !settings.strict && !state.killSwitchOn { return needs("严格模式", false) }
        if (!settings.strict || !settings.killSwitch) && !state.killSwitchOn { return nil }
        if core.summary.networkExtension && core.summary.enhancedMode { return OptionStatus(text: L("由系统隧道提供"), verdict: .neutral) }
        if let other = state.killSwitchConflict, !state.killSwitchOn { return OptionStatus(text: L("与 \(other) 冲突"), verdict: .attention) }
        // Wanted but not in force yet: “未生效”, never “未开启” beside a switch that is on.
        return OptionStatus(text: L(state.killSwitchOn ? "已开启" : "未生效"), verdict: state.killSwitchOn || !core.killSwitchWanted ? .neutral : .attention)
    }

    /// The sweep of every socket on this Mac: always on while a guard exists.
    private var monitorRow: some View {
        let monitor = state.status?.monitor
        let leaks = state.recentLeaks.count
        let others = monitor?.others ?? []
        let recentViolations = (monitor?.violations ?? []).filter { Double($0.timeMs) / 1000 > Date().timeIntervalSince1970 - 600 }.count
        return LabeledContent {
            if let reading = monitor?.reading(leaks: leaks, recentViolations: recentViolations) {
                HStack(spacing: 4) {
                    Circle().fill(reading.verdict.fill).frame(width: 7, height: 7)
                    Text(verbatim: reading.word).foregroundStyle(DS.ink2)
                }
                // The verdict stays on one line; the label's detail wraps instead.
                .fixedSize()
            }
        } label: {
            Text("全机监测")
            Text(monitor?.reading(leaks: leaks, recentViolations: recentViolations).detail ?? L("复核连接是否合规，并检查本机是否有程序绕过 Sluice"))
        }
        .appHelp(others.isEmpty ? "" : others.prefix(12).map { "\($0.displayName) → \($0.remote)" }.joined(separator: "\n"))
    }

    // MARK: Adding

    /// Picks one app to start a guard from; apps already guarded are shown as taken.
    private func guardAppPicker(_ settings: EgressGuardSettings, close: @escaping () -> Void) -> some View {
        AppPicker(title: "选择要守护的应用", taken: Set(settings.entries.flatMap(\.apps))) { apps in
            close()
            if let app = apps.first { startAdding(app: app) }
        }
    }

    static func pickApp() -> GuardableApp? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        // A helper picked from inside another app stands for that app, as the core sees it.
        guard panel.runModal() == .OK, let picked = panel.url, let url = GuardableApp.outermostApp(picked),
              let id = GuardableApp.bundleID(ofApp: url) else { return nil }
        return GuardableApp(bundleID: id, name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""), path: url.path)
    }

    private func startAdding(_ preset: EgressGuardPreset?) {
        let names = Set(core.guardSettings.entries.map(\.name))
        var entry = preset?.entry(policy: "", expect: []) ?? EgressGuardSettings.Entry(name: "custom")
        // In the interface's language (“自定义-1”), as the presets' names are.
        if preset == nil { let base = L("自定义"); var n = 1; while names.contains("\(base)-\(n)") { n += 1 }; entry.name = "\(base)-\(n)" }
        editing = GuardEditRequest(entry: entry, isNew: true)
    }

    private func startAdding(app: GuardableApp) {
        let names = Set(core.guardSettings.entries.map(\.name))
        // An app a preset covers starts from that preset (its domains and probe come along).
        if let preset = EgressGuardPreset.all.first(where: { $0.apps.contains(app.bundleID) }), !names.contains(preset.id) { return startAdding(preset) }
        editing = GuardEditRequest(entry: EgressGuardSettings.Entry(name: GuardableApp.entryName(for: app.bundleID, existing: names), apps: [app.bundleID]), isNew: true)
    }

    // MARK: Guarded services

    /// "遵循规则 · 仅验证", or "固定出口节点 · IPEqual 等 2 项".
    static func routeSummary(_ entry: EgressGuardSettings.Entry) -> String {
        guard entry.route else { return L("遵循规则 · 仅验证") }
        guard let first = entry.nodes.first else { return L("指定出口 · 未设置") }
        let name = subscriptionNodeLabel(first)
        return entry.nodes.count == 1 ? L("指定出口 · \(name)") : L("指定出口 · \(name) 等 \(entry.nodes.count) 项")
    }

}

/// The services a new guard can start from, then picking an app or a custom guard. Equatable
/// on the services shown, so the page's live updates leave it alone while it is open.
private struct AddGuardList: View, @MainActor Equatable {
    let common: [EgressGuardPreset]
    let more: [EgressGuardPreset]
    @Binding var showsMore: Bool
    let choose: (EgressGuardPreset) -> Void
    let pickApp: () -> Void
    let custom: () -> Void

    static func == (a: Self, b: Self) -> Bool { a.common.map(\.id) == b.common.map(\.id) && a.more.map(\.id) == b.more.map(\.id) && a.showsMore == b.showsMore }

    private static let rowHeight: CGFloat = 32

    var body: some View {
        let rows = common.count + (more.isEmpty ? 0 : 1 + (showsMore ? more.count : 0)) + 2
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(common) { preset in
                    ListRow(title: L(preset.title)) { GuardIcon(entry: preset.entry(policy: "", expect: []), size: 20) } action: { choose(preset) }
                }
                if !more.isEmpty {
                    Divider().padding(.vertical, 4)
                    ListRow(title: L("更多服务"), trailing: showsMore ? "chevron.up" : "chevron.down", secondary: true) {
                        Image(systemName: "square.grid.2x2").font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2).frame(width: 20, height: 20)
                    } action: { withMotion(DS.spring) { showsMore.toggle() } }
                    if showsMore {
                        ForEach(more) { preset in
                            ListRow(title: L(preset.title)) { GuardIcon(entry: preset.entry(policy: "", expect: []), size: 20) } action: { choose(preset) }
                        }
                    }
                }
                Divider().padding(.vertical, 4)
                ListRow(title: L("选择应用…")) {
                    Image(systemName: "app.badge").font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2).frame(width: 20, height: 20)
                } action: { pickApp() }
                ListRow(title: L("自定义…")) {
                    Image(systemName: "plus").font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2).frame(width: 20, height: 20)
                } action: { custom() }
            }
            .padding(8)
        }
        .nestedScroll()
        .frame(width: 240, height: min(CGFloat(rows) * Self.rowHeight + 34, 470))
    }

    /// One choice: icon, title, an optional trailing symbol; lifted under the pointer.
    private struct ListRow<Icon: View>: View {
        let title: String
        var trailing: String? = nil
        var secondary = false
        @ViewBuilder let icon: Icon
        let action: () -> Void
        @State private var hovering = false
        var body: some View {
            Button(action: action) {
                HStack(spacing: 12) {
                    icon
                    Text(title).font(DS.body).foregroundStyle(secondary ? DS.ink2 : DS.ink).lineLimit(1)
                    Spacer(minLength: 6)
                    if let trailing { Image(systemName: trailing).font(DS.footnote).fontWeight(.bold).foregroundStyle(DS.ink2) }
                }
                .padding(.horizontal, 8)
                .frame(height: AddGuardList.rowHeight)
                .rowHighlight(selected: false, hovering: hovering, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
        }
    }
}

/// A guard's icon: its app's, else a quiet globe.
struct GuardIcon: View {
    let entry: EgressGuardSettings.Entry
    let size: CGFloat
    var body: some View {
        if let url = (entry.preset?.applicationURL ?? entry.apps.lazy.compactMap { AppLookup.url(for: $0) }.first) {
            Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: "globe").font(.system(size: size * 0.55, weight: .semibold)).foregroundStyle(DS.iconRest)
                .frame(width: size, height: size)
        }
    }
}

/// The guard's toolbar items, from macOS 26.1; nothing before (the actions stay in the page).
private struct GuardToolbar: ViewModifier {
    let owner: EgressGuardView
    let settings: EgressGuardSettings
    @ViewBuilder func body(content: Content) -> some View {
        content.modifier(PageToolbar(items: owner.toolbarItems(settings)))
    }
}
