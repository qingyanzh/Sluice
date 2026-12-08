import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The egress guard page: protection switches, then one card per guarded service.
struct EgressGuardPage: View {
    @Environment(Core.self) private var core
    @ObservedObject private var state = EgressGuardState.shared

    var body: some View {
        ScrollView {
            EgressGuardView()
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
        }
        .paneHeader {
            if #available(macOS 26.1, *) {
                // The title alone; the guard's actions are toolbar items declared by the view
                // that owns their state (`EgressGuardView`).
                PaneHeader(title: Pane.egressGuard.title, inToolbar: true) {} trailing: {}
            } else {
                PaneHeader(title: Pane.egressGuard.title, subtitle: Pane.egressGuard.subtitle) { EmptyView() } trailing: { EmptyView() }
            }
        }
    }
}

/// Protection switches and the guard cards.
struct EgressGuardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(Core.self) private var core
    @ObservedObject private var state = EgressGuardState.shared
    @State private var editing: EgressGuardSettings.Entry?
    @State private var editingIsNew = false
    @State private var removing: EgressGuardSettings.Entry?
    @State private var pickingFromMenu = false
    @State private var addingFromList = false
    @State private var showingMoreInList = false
    @State private var pickingFromTile = false
    @State private var showingMorePresets = false
    @AppStorage(GuardReporter.enabledKey) private var shareFindings = true
    @AppStorage(GuardUsageReporter.enabledKey) private var shareUsage = true
    @State private var error: String?
    @State private var revealReal = false
    /// Cards showing every allowed exit.
    @State private var expanded: Set<String> = []
    /// Switch positions shown at once while the change is saved and applied.
    @State private var pending: [String: Bool] = [:]

    var body: some View {
        let settings = core.guardSettings
        VStack(alignment: .leading, spacing: DS.sectionGap) {
            if let error {
                Notice(tone: DS.fail, icon: "exclamationmark.triangle", title: L("出口守护未能应用"), detail: error) {
                    Button("关闭") { self.error = nil }.glassButton()
                }
            }
            // The status card below already says what is missing; a separate call-out is only
            // worth its row when it carries the fix (turning on enhanced mode).
            if let gap = core.guardCoverageGap, !core.summary.enhancedMode {
                Notice(tone: DS.warn, icon: "exclamationmark.shield",
                       title: core.strictModeGap != nil ? L("严格模式尚未完全生效") : L("出口守护部分生效"), detail: gap) {
                    Button("开启增强模式") { Task { if let e = await core.setEnhancedMode(true) { error = L(e) } } }.glassButton(prominent: true)
                }
            }
            if let leak = state.recentLeaks.first {
                let more = state.recentLeaks.count - 1
                Notice(tone: DS.fail, icon: "exclamationmark.octagon",
                       title: L("\(leak.displayName) 未经过 Sluice 连接了 \(EgressGuardSettings.Entry(name: leak.guard ?? "").title)"),
                       detail: L("\(leak.remote)（\(leak.network.uppercased())），共 \(leak.count) 次") + (more > 0 ? L("，另有 \(more) 处") : "")
                        + (core.summary.enhancedMode ? L("。该连接绕过了隧道，开启严格模式和断网保护可阻止。") : L("。该程序不使用系统代理，需开启增强模式。"))) {
                    if !core.summary.enhancedMode {
                        Button("开启增强模式") { Task { if let e = await core.setEnhancedMode(true) { error = L(e) } } }.glassButton(prominent: true)
                    }
                }
            }
            if let confirmation = state.confirmation {
                Notice(tone: DS.ok, icon: "checkmark.shield", title: confirmation, detail: L("其全部连接将按该服务守护")) {
                    Button("好") { state.confirmation = nil }.glassButton()
                }
                .transition(.opacity)
            }
            ForEach(state.suspects) { suspect in
                Notice(tone: DS.warn, icon: "questionmark.app.dashed",
                       title: L("\(suspect.displayName) 访问了 \(EgressGuardSettings.Entry(name: suspect.guard).title)，已临时守护"),
                       detail: L("该程序不在守护列表中（\(suspect.path)）。加入后持续守护，不属于该服务时可忽略。")) {
                    Button("忽略") { Task { await core.dismissSuspect(suspect) } }.glassButton()
                    Button("加入守护") { Task { error = await core.confirmSuspect(suspect) } }.glassButton(prominent: true)
                        .disabled(!core.canChangeProfile)
                }
            }
            hero(settings)
            if core.state == .running, let statusError = state.statusError {
                Notice(tone: DS.warn, icon: "exclamationmark.arrow.trianglehead.2.clockwise.rotate", title: L("无法读取守护状态"), detail: statusError) {
                    Button("重试") { Task { await core.refreshGuardStatus() } }.glassButton()
                }
            }
            if let killSwitchError = state.killSwitchError, error == nil {
                Notice(tone: DS.fail, icon: "wifi.exclamationmark", title: L("断网保护未能应用"), detail: killSwitchError) { EmptyView() }
            }
            if state.killSwitchOn && !core.isActive {
                Text("断网保护正在阻断本机流量，关闭下方“断网保护”开关可撤销拦截")
                    .font(DS.body).foregroundStyle(DS.warn).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: DS.gap) {
                if !(finderStyle && settings.entries.isEmpty) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(settings.entries.isEmpty ? L("选择要守护的服务") : L("受守护的服务")).font(DS.heading)
                    if settings.entries.isEmpty {
                        Text("暂无守护的服务，点按服务以设置允许的出口 IP").font(DS.body).foregroundStyle(DS.ink3)
                            .lineLimit(1)
                    }
                    Spacer()
                    if !finderStyle {
                        DesktopCardToggle(kind: .guardStatus)
                        if !settings.entries.isEmpty { addMenu(settings) }
                    }
                }
                }
                if settings.entries.isEmpty && finderStyle {
                    // The services to pick are the toolbar's 添加守护 list: the page only says
                    // there are none yet (docs/design-system.md 9.3).
                    EmptyState(icon: "shield.lefthalf.filled", title: L("尚未守护任何服务"),
                               detail: L("选择服务并指定允许的出口 IP，守护会拦下不合规的连接"),
                               action: (L("添加守护"), { addingFromList = true }))
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                } else if settings.entries.isEmpty { emptyCard } else {
                    LazyVGrid(columns: settings.entries.count == 1 ? [GridItem(.flexible())]
                              : [GridItem(.adaptive(minimum: 380), spacing: DS.gap, alignment: .top)], spacing: DS.gap) {
                        ForEach(settings.entries) { entry in card(entry) }
                    }
                }
            }
            options(settings)
        }
        .modifier(GuardToolbar(owner: self, settings: settings))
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
        .sheet(item: $editing) { entry in
            EgressGuardEditor(entry: entry, isNew: editingIsNew, existing: settings.entries.map(\.name),
                              guardsMail: settings.entries.contains { $0.name == "mail" }) { saved, mail in
                editing = nil
                Task {
                    // The editor holds the guard as it was when opened. If it changed since (the
                    // preset feed added an app or retired a domain), saving that copy would undo
                    // the change: ask to reopen instead.
                    let current = EgressGuardSettings(core.readConfig()).entries.first { $0.name == entry.name }
                    if let current, current != entry {
                        error = L("这个守护刚被自动更新，请重新打开后再修改")
                        return
                    }
                    error = await core.updateGuard { s in
                        if let i = s.entries.firstIndex(where: { $0.name == entry.name }) { s.entries[i] = saved } else { s.entries.append(saved) }
                        // Mail and Safari content follows the same exits as the service it belongs to.
                        // Added once with this service's exits; from then on it is its own card.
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
            Button("取消", role: .cancel) { removing = nil }
            Button("移除", role: .destructive) {
                if let entry = removing { Task { error = await core.updateGuard { $0.entries.removeAll { $0.name == entry.name } } } }
                removing = nil
            }
        } message: { Text("移除后按普通规则转发，可能直连") }
    }

    // MARK: State and switches

    /// Tier 1, as on the activity page: whether the guard is protecting right now, in one line.
    private var finderStyle: Bool { if #available(macOS 26.1, *) { true } else { false } }

    /// 立即检测, 添加守护 and the desktop card, as Finder's toolbar items (docs/design-system.md 9.3).
    @available(macOS 26.1, *)
    @ToolbarContentBuilder fileprivate func toolbarItems(_ settings: EgressGuardSettings) -> some CustomizableToolbarContent {
        PageItem("guard.check") {
            Button { Task { await core.refreshGuardFully() } } label: {
                Label("立即检测", systemImage: state.checking ? "hourglass" : "arrow.clockwise")
            }
            .disabled(settings.entries.isEmpty || core.state != .running || state.checking)
            .actionHelp("立即检测", detail: core.state == .running ? "重新检测每个节点的出口，并刷新断网保护、冲突、泄漏和通知" : "Sluice 运行时才能检测")
        }
        PageItem("guard.add") {
            let open = EgressGuardPreset.all.filter { p in !settings.entries.contains { $0.name == p.id } }
            Button { addingFromList = true } label: { Label("添加守护", systemImage: "plus") }
                .disabled(!core.canChangeProfile)
                .actionHelp("添加守护", detail: "选择要守护的服务或应用，并指定允许的出口")
                .guideAnchor(.addGuard)
                .solidPopover(isPresented: $addingFromList, arrowEdge: .bottom) {
                    AddGuardList(common: open.filter(\.isCommon), more: open.filter { !$0.isCommon }, showsMore: $showingMoreInList,
                                 choose: { preset in addingFromList = false; startAdding(preset) },
                                 pickApp: { addingFromList = false; DispatchQueue.main.async { pickingFromMenu = true } },
                                 custom: { addingFromList = false; startAdding(nil) })
                        .equatable()
                }
                .background {
                    Color.clear.solidPopover(isPresented: $pickingFromMenu, arrowEdge: .bottom) { guardAppPicker(settings) { pickingFromMenu = false } }
                }
        }
        PageItem("guard.card") { DesktopCardToolbarToggle(kind: .guardStatus) }
    }

    private func hero(_ settings: EgressGuardSettings) -> some View {
        let overall = EgressGuardPresentation.overall(settings, core: core, state: state)
        let (title, tone, icon, subline) = (overall.title, overall.tone, overall.icon, overall.subline)
        let summary = HStack(spacing: 12) {
            StateOrb(symbol: icon, tone: tone, pulsing: tone == DS.ok)
            VStack(alignment: .leading, spacing: 4) {
                Text(L(title)).font(DS.display).tracking(-0.2).contentTransition(.opacity).animation(DS.spring, value: title)
                Text(subline).font(DS.body).heroSecondary().lineLimit(2)
            }
        }
        let controls = HStack(spacing: 12) {
            HStack(spacing: 8) {
                Text("本机 IP").font(DS.footnote).heroSecondary(DS.ink3)
                let real = state.status?.real ?? []
                Text(revealReal ? (real.isEmpty ? L("未检测") : real.joined(separator: "  ")) : "••••••••")
                    .font(DS.body.monospacedDigit()).heroSecondary().textSelection(.enabled)
                Button { revealReal.toggle() } label: { Image(systemName: revealReal ? "eye.slash" : "eye") }
                    .buttonStyle(InlineIconStyle()).heroSecondary(DS.ink3).actionHelp(revealReal ? "隐藏" : "本机公网 IP，出口与之相同即为泄漏", detail: "")
            }
            .padding(.horizontal, 12).frame(height: 28).quietPanel(in: Capsule())
            // The state and the one action that refreshes it, side by side (as on the activity page);
            // under Finder's toolbar the action is the toolbar's 立即检测.
            if !finderStyle {
            Button {
                Task { await core.refreshGuardFully() }
            } label: {
                Label {
                    Text("立即检测")
                } icon: {
                    Image(systemName: "arrow.clockwise").opacity(state.checking ? 0 : 1)
                        .overlay { if state.checking { ProgressView().controlSize(.mini) } }
                }
            }
                .glassButton()
                .disabled(settings.entries.isEmpty || core.state != .running || state.checking)
                .appHelp(core.state == .running ? L("重新检测每个节点的出口，并刷新断网保护、冲突、泄漏和通知") : L("Sluice 运行时才能检测"))
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                summary.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                controls.fixedSize()
            }
            VStack(alignment: .leading, spacing: 12) {
                summary
                controls.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        // The conclusion sits on the page under Finder's toolbar (template A).
        .modifier(GuardHeroSurface(card: !finderStyle, style: tone == DS.ok ? .green : tone == DS.fail ? .red : tone == DS.warn ? .orange : .graphite))
    }

    /// Protection rows adapt to the available width.
    private func options(_ settings: EgressGuardSettings) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("保护选项").font(DS.heading)
            // One grouped list, as in System Settings: rows parted by hairlines that start where
            // the words start, never small cards inside the card.
            VStack(spacing: 0) {
                tile("严格模式", icon: "shield.lefthalf.filled", detail: "Sluice 未运行或被绕过时仍拦截，需增强模式",
                     isOn: settings.strict, enabled: true) { s, on in s.strict = on }
                OptionSeparator()
                tile("断网保护", icon: "wifi.slash", detail: "开启后阻止流量直连，关闭后撤销系统断网保护",
                     isOn: settings.killSwitch || state.killSwitchOn, enabled: settings.strict || state.killSwitchOn,
                     trailing: AnyView(killSwitchBadge(settings))) { s, on in s.killSwitch = on }
                OptionSeparator()
                tile("拦截应用内加密 DNS", icon: "lock.shield", detail: "强制使用系统 DNS，确保按域名识别",
                     isOn: settings.blockEncryptedDNS, enabled: settings.strict) { s, on in s.blockEncryptedDNS = on }
                OptionSeparator()
                tile("DNS 本地应答", icon: "network.badge.shield.half.filled", detail: settings.ech ? "地址在本地应答，HTTPS 记录经守护出口查询" : "受守护域名本地解析，不发往上游",
                     isOn: settings.localDNS, enabled: true) { s, on in s.localDNS = on }
                OptionSeparator()
                tile("允许 ECH", icon: "lock.shield", detail: "增强模式下，经已验证出口查询加密握手配置",
                     isOn: settings.ech, enabled: settings.localDNS, trailing: enhancedOnlyBadge(settings.ech)) { s, on in s.ech = on }
                OptionSeparator()
                tile("阻止 IPv6 绕行", icon: "arrow.triangle.merge", detail: "网络无 IPv6 时阻断，防止 IPv6 绕过隧道",
                     isOn: settings.blockIPv6Bypass, enabled: true, trailing: enhancedOnlyBadge(settings.blockIPv6Bypass)) { s, on in s.blockIPv6Bypass = on }
                OptionSeparator()
                tile("防 WebRTC 泄漏", icon: "antenna.radiowaves.left.and.right.slash", detail: "阻止 STUN/TURN 地址探测直连，原生应用同样生效",
                     isOn: settings.blockWebRTCLeak, enabled: true, trailing: enhancedOnlyBadge(settings.blockWebRTCLeak)) { s, on in s.blockWebRTCLeak = on }
                OptionSeparator()
                shareTile
                OptionSeparator()
                usageTile
                OptionSeparator()
                monitorTile
            }
            .glass()
            Text("TCP 特征与延迟由出口链路决定；浏览器指纹和网站存储由浏览器管理")
                .font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
        }
        .disabled((settings.entries.isEmpty && !state.killSwitchOn) || !core.canChangeProfile)
    }

    /// The sweep of every socket on this Mac: always on while a guard exists.
    private var monitorTile: some View {
        let monitor = state.status?.monitor
        let leaks = state.recentLeaks.count
        let others = monitor?.others ?? []
        return HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: "dot.radiowaves.left.and.right", on: monitor != nil, size: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("全机监测").font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                    if monitor != nil {
                        let recentViolations = (monitor?.violations ?? []).filter { Double($0.timeMs) / 1000 > Date().timeIntervalSince1970 - 600 }.count
                        StatusBadge(text: leaks > 0 ? L("\(leaks) 处泄漏") : recentViolations > 0 ? L("已断开 \(recentViolations) 条") : L("未发现泄漏"),
                                    tone: leaks > 0 ? DS.fail : recentViolations > 0 ? DS.warn : DS.ok)
                    }
                }
                Text(monitor.map { m in
                    L("每 4 秒复核 \(m.carried ?? 0) 条连接，断开 \(m.violationTotal ?? 0) 条")
                        + "，" + (others.isEmpty ? L("无程序绕过 Sluice") : L("\(others.count) 个无关程序未经 Sluice"))
                        + (!m.seesOthers ? L("（无法查看其他程序，监测未生效）") : m.seesAll ? "" : L("（仅当前用户的程序）"))
                } ?? L("复核连接是否合规，并检查本机有无程序绕过 Sluice"))
                    .font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .appHelp(others.isEmpty ? "" : others.prefix(12).map { "\($0.displayName) → \($0.remote)" }.joined(separator: "\n"))
    }

    /// Whether found apps and hosts go to the shared list (`GuardReporter`); kept on this Mac.
    private var shareTile: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: "arrow.triangle.2.circlepath", on: shareFindings, size: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text("共享发现").font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                Text("匿名上报新发现的应用与地址，同步到所有设备")
                    .font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Toggle("", isOn: $shareFindings).toggleStyle(.switch).controlSize(.small).labelsHidden().tint(DS.accent)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// Whether the guards in use are counted on the server (`GuardUsageReporter`); kept on this Mac.
    private var usageTile: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: "chart.bar", on: shareUsage, size: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text("共享使用统计").font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                Text("每天匿名上报启用了哪些服务的守护，用于决定预设的维护优先级")
                    .font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Toggle("", isOn: $shareUsage).toggleStyle(.switch).controlSize(.small).labelsHidden().tint(DS.accent)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func tile(_ title: String, icon: String, detail: String, isOn saved: Bool, enabled: Bool, trailing: AnyView? = nil,
                      change: @escaping (inout EgressGuardSettings, Bool) -> Void) -> some View {
        let isOn = pending[title] ?? saved
        return HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: icon, on: enabled && isOn, size: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(L(title)).font(DS.body).foregroundStyle(enabled ? DS.ink : DS.ink3).lineLimit(1)
                    if let trailing { trailing }
                }
                Text(L(detail)).font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Toggle(L(title), isOn: Binding(get: { isOn }, set: { on in
                pending[title] = on
                Task {
                    error = await core.updateGuard { change(&$0, on) }
                    pending[title] = nil
                }
            }))
                .toggleStyle(.switch).controlSize(.small).labelsHidden().tint(DS.accent)
                .disabled(!enabled || pending[title] != nil)
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// IPv6 capture and WebRTC both act on what enters the tunnel: with the system proxy alone a
    /// browser's UDP and any IPv6 leave directly, so say so where the switch is.
    private func enhancedOnlyBadge(_ on: Bool) -> AnyView? {
        guard on, !core.summary.enhancedMode else { return nil }
        return AnyView(StatusBadge(text: L("需增强模式"), tone: DS.warn).fixedSize())
    }

    @ViewBuilder private func killSwitchBadge(_ settings: EgressGuardSettings) -> some View {
        if (!settings.strict || !settings.killSwitch) && !state.killSwitchOn {
            EmptyView()
        } else if core.summary.networkExtension && core.summary.enhancedMode {
            StatusBadge(text: L("由系统隧道提供"), tone: DS.accent)
        } else {
            HStack(spacing: 8) {
                if let other = state.killSwitchConflict, !state.killSwitchOn {
                    StatusBadge(text: L("与 \(other) 冲突"), tone: DS.warn).appHelp(L("将拦截其他代理软件的流量，退出后重新开启增强模式"))
                } else {
                    StatusBadge(text: L(state.killSwitchOn ? "已开启" : "未开启"), tone: state.killSwitchOn ? DS.accent : (core.killSwitchWanted ? DS.warn : .secondary))
                }
            }
        }
    }

    // MARK: Adding

    private var emptyCard: some View {
        let presets = EgressGuardPreset.all
        return VStack(alignment: .leading, spacing: 12) {
            presetGrid {
                ForEach(presets.filter(\.isCommon)) { presetButton($0) }
                otherTiles
            }
            DisclosureGroup(isExpanded: $showingMorePresets) {
                presetGrid { ForEach(presets.filter { !$0.isCommon }) { presetButton($0) } }
                    .padding(.top, 12)
            } label: {
                Text("更多服务").font(DS.bodyStrong).foregroundStyle(DS.ink2)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(DS.spring) { showingMorePresets.toggle() } }
            }
        }
        .disabled(!core.canChangeProfile)
    }

    private func presetGrid<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 224), spacing: 12)], spacing: 12, content: content)
    }

    private func presetButton(_ preset: EgressGuardPreset) -> some View {
        Button { startAdding(preset) } label: {
            presetTile(icon: AnyView(presetIcon(preset, size: 28)), title: L(preset.title), detail: presetDetail(preset))
        }.buttonStyle(TileButtonStyle())
    }

    @ViewBuilder private var otherTiles: some View {
            Button { pickingFromTile = true } label: {
                presetTile(icon: AnyView(symbolTile("app.badge")), title: L("其他应用"), detail: L("从正在运行或已安装的应用中选择"))
            }
            .buttonStyle(TileButtonStyle())
            .solidPopover(isPresented: $pickingFromTile, arrowEdge: .bottom) { guardAppPicker(core.guardSettings) { pickingFromTile = false } }
            Button { startAdding(nil) } label: {
                presetTile(icon: AnyView(symbolTile("square.and.pencil")), title: L("自定义"), detail: L("自定义应用与域名"))
            }.buttonStyle(TileButtonStyle())
    }

    private func presetDetail(_ preset: EgressGuardPreset) -> String {
        let apps = GuardApps(preset.apps).count
        if preset.id == "mail" { return L("邮件中的跟踪像素、图片与链接") }
        return apps > 0 ? L("\(apps) 个应用 · \(preset.domains.count) 个域名") : L("\(preset.domains.count) 个域名")
    }

    private func symbolTile(_ name: String) -> some View {
        IconTile(symbol: name, size: 28)
    }

    private func presetTile(icon: AnyView, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            icon
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                Text(detail).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(DS.footnote).foregroundStyle(DS.ink3)
                .accessibilityHidden(true)
        }
        .padding(12)
        // Tiles in a row share its height, so a two-line description never leaves one taller.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .glass()
        .contentShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
    }

    /// “添加守护”: a list on the sheet surface rather than a system menu. A system menu is
    /// rebuilt whenever this page redraws (every second, with live data), which closed or shook
    /// its “更多服务” submenu, and it is always frosted; this list redraws only when it changes.
    private func addMenu(_ settings: EgressGuardSettings) -> some View {
        let open = EgressGuardPreset.all.filter { p in !settings.entries.contains { $0.name == p.id } }
        return Button { addingFromList = true } label: { Label("添加守护", systemImage: "plus") }
            .buttonStyle(PrimaryCapsuleStyle(chevron: true)).fixedSize()
            .disabled(!core.canChangeProfile)
            .guideAnchor(.addGuard)
            .solidPopover(isPresented: $addingFromList, arrowEdge: .bottom) {
                AddGuardList(common: open.filter(\.isCommon), more: open.filter { !$0.isCommon }, showsMore: $showingMoreInList,
                             choose: { preset in addingFromList = false; startAdding(preset) },
                             pickApp: { addingFromList = false; DispatchQueue.main.async { pickingFromMenu = true } },
                             custom: { addingFromList = false; startAdding(nil) })
                    .equatable()
            }
            .background {
                Color.clear.solidPopover(isPresented: $pickingFromMenu, arrowEdge: .bottom) { guardAppPicker(settings) { pickingFromMenu = false } }
            }
    }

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
        if preset == nil { var n = 1; while names.contains("custom-\(n)") { n += 1 }; entry.name = "custom-\(n)" }
        editingIsNew = true
        editing = entry
    }

    private func startAdding(app: GuardableApp) {
        let names = Set(core.guardSettings.entries.map(\.name))
        // An app a preset covers starts from that preset (its domains and probe come along).
        if let preset = EgressGuardPreset.all.first(where: { $0.apps.contains(app.bundleID) }), !names.contains(preset.id) { return startAdding(preset) }
        editingIsNew = true
        editing = EgressGuardSettings.Entry(name: GuardableApp.entryName(for: app.bundleID, existing: names), apps: [app.bundleID])
    }

    // MARK: Cards

    private func card(_ entry: EgressGuardSettings.Entry) -> some View {
        let status = state.status?.status(of: entry.name)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                GuardIcon(entry: entry, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L(entry.title)).font(DS.heading).lineLimit(1)
                    Text(Self.routeSummary(entry)).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1)
                }
                Spacer(minLength: 8)
                summaryBadge(status)
            }
            if core.state == .running, let node = status?.nodes.first(where: { $0.isProblem && $0.dualStack }), let dual = node.dualStackExit {
                dualStackNotice(entry, node: node.node, dual: dual)
            }
            section("允许的出口", trailing: entry.expect.count > 1 ? L("\(entry.expect.count) 个") : nil) {
                let open = expanded.contains(entry.name)
                let shown = open ? entry.expect : Array(entry.expect.prefix(Self.collapsedExits))
                ForEach(shown, id: \.self) { range in exitRow(range, nodes: status?.nodes ?? []) }
                if entry.expect.count > Self.collapsedExits {
                    Button {
                        withAnimation(DS.spring) { if open { expanded.remove(entry.name) } else { expanded.insert(entry.name) } }
                    } label: {
                        Text(open ? L("收起") : L("展开其余 \(entry.expect.count - Self.collapsedExits) 个"))
                            .font(DS.footnote).foregroundStyle(DS.accent)
                    }.buttonStyle(.plain).padding(.vertical, 4)
                }
            }
            section("协议与隐私") {
                GuardProtocolSummary(mode: entry.udpMode, nodes: status?.nodes ?? [], ech: echSummary)
            }
            section("最近拦截", trailing: status.map { $0.held > 0 ? L("共 \($0.blocked) 次") + " · " + L("另有 \($0.held) 次等待验证出口") : L("共 \($0.blocked) 次") }) {
                BlockFeed(blocks: status?.recent ?? [], running: core.state == .running, network: core.networkVerdict)
            }
            HStack(spacing: 8) {
                let apps = GuardApps(entry.apps)
                let signed = entry.teams.map { L("\(GuardApps.teamVendors[$0] ?? $0) 签名的所有程序") }
                Text(L("覆盖 \(apps.count) 个应用 · \(entry.domains.count) 个域名")).font(DS.footnote).foregroundStyle(DS.ink3)
                    .appHelp((apps.installed.map { $0.parts.isEmpty ? $0.name : "\($0.name)（含\($0.parts.joined(separator: "、"))）" }
                           + apps.tools.map(\.name) + signed + entry.domains).joined(separator: "\n"))
                Spacer()
                Button("检测") { Task { await core.checkGuardNow(entry.name) } }.glassButton()
                    .disabled(core.state != .running || state.checking)
                Button("编辑") { editingIsNew = false; editing = entry }.glassButton().disabled(!core.canChangeProfile)
                Button { removing = entry } label: { Image(systemName: "trash") }.glassButton().actionHelp("移除", detail: "").disabled(!core.canChangeProfile)
            }
        }
        .modifier(WalletCard(tone: HeroTone.brand(entry.name), dark: colorScheme == .dark))
    }

    /// A node whose server left over the address family not allowed: why, and the two fixes.
    private func dualStackNotice(_ entry: EgressGuardSettings.Entry, node: String, dual: DualStackExit) -> some View {
        Notice(tone: DS.warn, icon: "network", title: dual.title(node), detail: dual.detail) {
            Button(dual.forceLabel) { Task { await core.forceExitFamily(guard: entry.name, family: dual.wanted) } }
                .glassButton(prominent: true).disabled(!core.canChangeProfile)
                .appHelp(L("经节点解析目标域名，仅以该版本的 IP 交由节点连接"))
            if let label = dual.allowLabel, let range = dual.other, !entry.expect.contains(range) {
                Button(label) { Task { await core.allowExit(guard: entry.name, range: range) } }
                    .glassButton().disabled(!core.canChangeProfile)
                    .appHelp(L("将 \(range) 加入允许的出口，目标服务将看到该地址"))
            }
        }
    }

    private func section<Content: View>(_ title: String, trailing: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L(title)).font(DS.bodyStrong).foregroundStyle(DS.ink3)
                Spacer()
                if let trailing { Text(trailing).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3) }
            }
            // On the card itself: rows are parted by hairlines, never set in a grey well.
            VStack(alignment: .leading, spacing: 0) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// One allowed exit and the nodes whose checked exit is in it right now.
    private func exitRow(_ range: String, nodes: [GuardStatus.Node]) -> some View {
        let matching = nodes.filter { node in node.allowed && node.ips.contains { EgressGuardSettings.range(range, contains: $0) } }
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Circle().fill(matching.isEmpty ? DS.ink3 : DS.ok).frame(width: 6, height: 6)
            Text(range).font(DS.body.monospacedDigit()).textSelection(.enabled)
            Spacer(minLength: 8)
            Text(matching.isEmpty ? L(core.state != .running ? "Sluice 运行时检测" : state.statusError != nil ? "状态读取失败" : state.checking || nodes.contains(where: \.checking) ? "正在检测" : "暂无已验证节点")
                 : matching.map { subscriptionShortLabel($0.node) }.joined(separator: "、"))
                .font(DS.footnote).foregroundStyle(matching.isEmpty ? DS.ink3 : DS.ink2).lineLimit(1).truncationMode(.tail)
                .appHelp(matching.map { subscriptionNodeLabel($0.node) }.joined(separator: "\n"))
        }
        .padding(.vertical, 4)
    }

    private var echSummary: String {
        guard core.state == .running, let privacy = state.status?.privacy else { return L("运行后显示内核的 ECH 策略") }
        return GuardPrivacyText.ech(privacy.ech)
    }

    private func summaryBadge(_ status: GuardStatus.Guard?) -> some View {
        let (text, tone) = EgressGuardPresentation.badge(status, running: core.state == .running, checking: state.checking, error: state.statusError, network: core.networkVerdict)
        return StatusBadge(text: L(text), tone: tone)
            .appHelp(status?.nodes.compactMap { node in node.error.map { "\(subscriptionShortLabel(node.node)) · \($0)" } }.joined(separator: "\n") ?? "")
    }

    static let collapsedExits = 4

    /// "遵循规则 · 仅验证", or "固定出口节点 · IPEqual 等 2 项".
    static func routeSummary(_ entry: EgressGuardSettings.Entry) -> String {
        guard entry.route else { return L("遵循规则 · 仅验证") }
        guard let first = entry.nodes.first else { return L("指定出口 · 未设置") }
        let name = subscriptionNodeLabel(first)
        return entry.nodes.count == 1 ? L("指定出口 · \(name)") : L("指定出口 · \(name) 等 \(entry.nodes.count) 项")
    }

    @ViewBuilder private func presetIcon(_ preset: EgressGuardPreset, size: CGFloat) -> some View {
        GuardIcon(entry: preset.entry(policy: "", expect: []), size: size)
    }
}

/// The services a new guard can start from, then picking an app or a custom guard. Equatable
/// on the services shown, so the page's live updates leave it alone while it is open.
private struct AddGuardList: View, Equatable {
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
                    } action: { withAnimation(DS.spring) { showsMore.toggle() } }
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
                    if let trailing { Image(systemName: trailing).font(DS.footnote).fontWeight(.bold).foregroundStyle(DS.ink3) }
                }
                .padding(.horizontal, 8)
                .frame(height: AddGuardList.rowHeight)
                .rowHighlight(selected: false, hovering: hovering, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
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

/// The latest refused requests, newest first, in a short scrolling list.
struct BlockFeed: View {
    let blocks: [GuardStatus.Block]
    let running: Bool
    /// The owner's verdict: only layers 1–3 hold unverified connections.
    var network: NetworkVerdictPresentation = .allFine
    private var waiting: String? { network.networkDown ? network.waitingTitle : nil }
    private var networkUnavailable: Bool { waiting != nil }
    @State private var showConnectivityHistory = false
    @State private var open: String?
    private var shownBlocks: [GuardStatus.Block] {
        blocks.filter { !networkUnavailable || showConnectivityHistory || !$0.heldForConnectivity }
    }

    /// Repeats folded into one row with a count; newest first.
    private var rows: [(block: GuardStatus.Block, count: Int)] {
        var order: [String] = [], groups: [String: (GuardStatus.Block, Int)] = [:]
        for block in shownBlocks {
            if let g = groups[block.groupKey] { groups[block.groupKey] = (g.0, g.1 + 1) }
            else { groups[block.groupKey] = (block, 1); order.append(block.groupKey) }
        }
        return order.compactMap { groups[$0] }.map { (block: $0.0, count: $0.1) }
    }

    var body: some View {
        if networkUnavailable {
            HStack(spacing: 8) {
                Text(EgressGuardPresentation.pausedLine(waiting ?? "")).font(DS.footnote).foregroundStyle(DS.ink3)
                Spacer(minLength: 4)
                if blocks.contains(where: \.heldForConnectivity) {
                    Button(showConnectivityHistory ? "收起记录" : "查看记录") { showConnectivityHistory.toggle() }
                        .buttonStyle(.plain).font(DS.footnote).foregroundStyle(DS.accent)
                }
            }.padding(.vertical, 8)
        }
        if shownBlocks.isEmpty && !networkUnavailable {
            HStack(spacing: 8) {
                Image(systemName: running ? "checkmark.shield" : "pause.circle").foregroundStyle(DS.ink3)
                Text(L(running ? "没有被拦截的请求" : "Sluice 运行时显示")).font(DS.body).foregroundStyle(DS.ink3)
            }
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .center)
        } else if !shownBlocks.isEmpty {
            let rows = rows
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.block.id) { index, row in
                        Button { open = row.block.id } label: { line(row.block, count: row.count).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .solidPopover(isPresented: Binding(get: { open == row.block.id }, set: { if !$0 { open = nil } }), arrowEdge: .trailing) {
                                BlockDetail(block: row.block, count: row.count)
                            }
                        if index < rows.count - 1 { Divider().opacity(0.4) }
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: min(CGFloat(rows.count), 3.5) * 46)
            .nestedScroll()
            .animation(.easeOut(duration: 0.2), value: blocks.first?.id)
        }
    }

    private func line(_ block: GuardStatus.Block, count: Int) -> some View {
        HStack(spacing: 12) {
            Group {
                if let url = block.appURL {
                    Image(nsImage: AppLookup.icon(url.path)).resizable()
                } else {
                    Image(systemName: "app.dashed").font(DS.footnote).foregroundStyle(DS.ink3)
                }
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(block.host).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                    if count > 1 {
                        Text("×\(count)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
                            .padding(.horizontal, 4).quietPanel(in: Capsule())
                    }
                }
                detail(block).font(DS.footnote).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text(block.time).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
            Image(systemName: "chevron.right").font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3.opacity(0.7))
        }
        .frame(height: 38)
        .appHelp(ConnectionNote.guardText(block.reason) + (block.node.map { "\n" + subscriptionNodeLabel($0) } ?? ""))
    }

    /// "Safari · 经 HK 01 · 出口 1.2.3.4", or "Safari · UDP 已拦截".
    private func detail(_ block: GuardStatus.Block) -> Text {
        var text = Text(verbatim: block.appName ?? L("未知来源")).foregroundStyle(DS.ink2)
        if let node = block.node {
            text = text + Text(verbatim: " · " + L("经 \(subscriptionShortLabel(node))")).foregroundStyle(DS.ink3)
            if let ip = block.ips.first { text = text + Text(verbatim: " · " + L("出口 ")).foregroundStyle(DS.ink3) + Text(verbatim: ip).foregroundStyle(DS.fail) }
        } else {
            text = text + Text(verbatim: " · " + L(block.short)).foregroundStyle(DS.ink3)
        }
        return text
    }
}

/// Everything known about one refused request: when, which app and process, where to, through
/// what, and why.
struct BlockDetail: View {
    let block: GuardStatus.Block
    let count: Int
    @Environment(Core.self) private var core
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if let url = block.appURL {
                    Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 32, height: 32)
                } else {
                    Image(systemName: "app.dashed").font(DS.toolbarTitle).foregroundStyle(DS.ink3).frame(width: 32, height: 32)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(block.host).font(DS.heading).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Text(ConnectionNote.guardText(block.reason)).font(DS.body).foregroundStyle(DS.fail).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                row("时间", block.date.formatted(date: .abbreviated, time: .standard) + (count > 1 ? L("（最近一次，共 \(count) 次）") : ""))
                row("应用", block.appName ?? L("未知"))
                row("进程", [block.process, block.pid.map { "PID \($0)" }].compactMap { $0 }.joined(separator: " · "))
                if let path = block.processPath { row("路径", path, code: true) }
                row("目标", block.target, code: true)
                if let network = block.network { row("协议", network) }
                row("节点", block.node.map(subscriptionNodeLabel) ?? "—")
                row("出口 IP", block.ips.isEmpty ? "—" : block.ips.joined(separator: ", "), code: true, tone: block.ips.isEmpty ? nil : DS.fail)
            }
            .padding(.horizontal, 12).padding(.vertical, 4)
            .quietPanel(in: RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous))
            HStack {
                Button("在面板中显示") {
                    core.requestFocus = RequestFocus(requestID: block.requestID, host: block.host)
                    core.showPanel(.recent)
                }
                .glassButton()
                .appHelp(L(block.requestID == nil ? "在面板的最近请求里搜索这个主机" : "打开面板，选中最近请求里的这一条"))
                Spacer()
                Button("拷贝详情") { copyText(summary) }.glassButton()
            }
        }
        .padding(16).frame(width: 420)
    }

    private var summary: String {
        [L("时间：\(block.date.formatted(date: .abbreviated, time: .standard))"), L("应用：\(block.appName ?? "—")"),
         L("进程：\(block.process ?? "—")\(block.pid.map { " (PID \($0))" } ?? "")"), L("路径：\(block.processPath ?? "—")"),
         L("目标：\(block.target)"), L("协议：\(block.network ?? "—")"), L("节点：\(block.node.map(subscriptionNodeLabel) ?? "—")"),
         L("出口 IP：\(block.ips.joined(separator: ", "))"), L("原因：\(ConnectionNote.guardText(block.reason))")].joined(separator: "\n")
    }

    private func row(_ label: String, _ value: String, code: Bool = false, tone: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(L(label)).font(DS.body).foregroundStyle(DS.ink3).frame(width: 56, alignment: .leading)
            Text(value.isEmpty ? "—" : value).font(code ? DS.code : DS.body).foregroundStyle(tone ?? DS.ink)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
    }
}

/// Adds or edits one guard: what it covers, the exits it allows, and where its traffic goes.
struct EgressGuardEditor: View {
    @Environment(Core.self) private var core
    @State var entry: EgressGuardSettings.Entry
    let isNew: Bool
    let existing: [String]
    /// Whether the companion mail guard exists now.
    let guardsMail: Bool
    /// The entry, and whether mail and Safari content should be guarded alongside (nil: unchanged).
    let save: (EgressGuardSettings.Entry, Bool?) -> Void
    let cancel: () -> Void
    @State private var includeMail = false
    @State private var newExit = ""
    @State private var newDomain = ""
    @State private var probeText = ""
    @State private var portsText = ""
    @State private var advanced = false
    @State private var pickingApps = false
    @State private var findingExits = false
    @State private var pickingNodes = false
    /// Where route-mode traffic leaves (nil until read from the saved entry).
    @State private var exitChoice: ExitChoice?
    private enum ExitChoice: Equatable { case custom, group(String) }
    /// Nodes picked here, kept as this guard's own group.
    @State private var customNodes: [String] = []
    @State private var customType = "fallback"
    /// The custom group's name, editable; starts as "<服务>-出口".
    @State private var customName = ""
    @State private var saving = false
    @State private var saveError: String?
    /// Whether the exit family was picked by hand; until then a new guard follows its allowed exits.
    @State private var familyPicked = false

    init(entry: EgressGuardSettings.Entry, isNew: Bool, existing: [String], guardsMail: Bool = false,
         save: @escaping (EgressGuardSettings.Entry, Bool?) -> Void, cancel: @escaping () -> Void) {
        var entry = entry
        // Not chosen yet (new, or saved before the choice existed): the family the allowed
        // exits are all in, as recommended; mixed exits leave it to the node.
        if entry.exitFamily == nil { entry.exitFamily = entry.allowedFamily ?? "any" }
        _entry = State(initialValue: entry)
        _advanced = State(initialValue: entry.udp)
        self.isNew = isNew; self.existing = existing; self.guardsMail = guardsMail; self.save = save; self.cancel = cancel
        _includeMail = State(initialValue: false)
        _probeText = State(initialValue: entry.probe ?? "")
        _portsText = State(initialValue: entry.ports.map(String.init).joined(separator: ", "))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    exitsSection
                    if !entry.expect.isEmpty { familySection.transition(.opacity) }
                    routingSection
                    coverageSection
                    advancedSection
                }
                .padding(.horizontal, DS.sheetInset).padding(.vertical, 12)
            }
            footer
        }
        .frame(width: 620, height: 740)
        .background(DS.sheet).environment(\.onCard, true)
        .animation(DS.spring, value: entry.expect.isEmpty)
        // A new guard whose allowed exits are all of one family leaves over that family, until
        // the choice is made by hand.
        .onChange(of: entry.expect) { _, _ in
            if !familyPicked { entry.exitFamily = entry.allowedFamily ?? "any" }
            // A family none of the allowed exits is in cannot be kept (the core refuses it).
            if let family = entry.exitFamily, family != "any", !entry.expect.contains(where: { $0.contains(":") == (family == "ipv6") }) { entry.exitFamily = "any" }
        }
    }

    // MARK: Exit family

    /// Which address the node leaves from when its server has both (`exit-family=`). All three
    /// choices always show; a family none of the allowed exits is in cannot be picked.
    private var familySection: some View {
        let has4 = entry.expect.contains { !$0.contains(":") }, has6 = entry.expect.contains { $0.contains(":") }
        let recommended = entry.allowedFamily
        return group("出口 IP 版本", hint: "节点为双栈（同时具备 IPv4 与 IPv6）时，连接目标服务所用的版本") {
            HStack(alignment: .top, spacing: 12) {
                choice(selected: entry.exitFamily == "ipv4", icon: "square.2.layers.3d.bottom.filled", title: "仅 IPv4",
                       detail: has4 ? "经节点解析 A 记录，以 IPv4 出站" : "允许的出口中无 IPv4 地址",
                       badge: recommended == "ipv4" ? "推荐" : nil, enabled: has4) { pickFamily("ipv4") }
                choice(selected: entry.exitFamily == "ipv6", icon: "square.2.layers.3d.top.filled", title: "仅 IPv6",
                       detail: has6 ? "经节点解析 AAAA 记录，以 IPv6 出站" : "允许的出口中无 IPv6 地址",
                       badge: recommended == "ipv6" ? "推荐" : nil, enabled: has6) { pickFamily("ipv6") }
                choice(selected: entry.exitFamily == "any", icon: "square.2.layers.3d", title: "自动",
                       detail: "由节点选择版本，双栈节点可能不匹配") { pickFamily("any") }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func pickFamily(_ family: String) {
        familyPicked = true
        withAnimation(DS.spring) { entry.exitFamily = family }
    }

    // MARK: Header

    private var header: some View {
        // One compact line, so the scrolling part gets the height.
        // As every sheet's header (SheetHeader), with the service's own icon in the tile's place.
        HStack(alignment: .top, spacing: 12) {
            GuardIcon(entry: entry, size: 36)
            VStack(alignment: .leading, spacing: 4) {
                if entry.preset == nil && isNew {
                    TextField(L("名称"), text: $entry.name).textFieldStyle(.plain).font(DS.toolbarTitle)
                        .appHelp(L("字母、数字、短横线和下划线"))
                } else {
                    Text(verbatim: L(entry.title)).font(DS.toolbarTitle)
                }
                Text(L(isNew ? "添加出口守护" : "编辑出口守护")).font(DS.body).foregroundStyle(DS.ink2)
            }
            Spacer()
        }
        .padding(.horizontal, DS.sheetInset).padding(.top, 16).padding(.bottom, 4)
    }

    // MARK: Exits

    private var exitsSection: some View {
        group("允许的出口 IP", hint: "出口须在以下 IP 或网段内") {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(entry.expect, id: \.self) { range in
                            HStack(spacing: 12) {
                                Image(systemName: "checkmark.shield").foregroundStyle(DS.ok).font(DS.footnote).fontWeight(.semibold)
                                Text(range).font(DS.code).textSelection(.enabled)
                                Spacer()
                                Button { entry.expect.removeAll { $0 == range } } label: { Image(systemName: "minus.circle.fill") }
                                    .buttonStyle(InlineIconStyle()).foregroundStyle(DS.ink3).actionHelp("移除", detail: "")
                            }
                            .padding(.vertical, 8)
                            Divider().opacity(0.4)
                        }
                    }
                }.scrollBarRoom()
                .frame(height: entry.expect.isEmpty ? 0 : min(CGFloat(entry.expect.count) * 32, 224))
                .nestedScroll()
                if entry.expect.count > 1 {
                    HStack {
                        Text(L("共 \(entry.expect.count) 个出口")).font(DS.footnote).foregroundStyle(DS.ink3)
                        Spacer()
                        Button(L("全部清除")) { entry.expect = [] }.buttonStyle(.plain).font(DS.footnote).foregroundStyle(DS.ink3)
                    }.padding(.top, 8)
                }
                HStack(spacing: 8) {
                    TextField(L("IP 或网段，如 203.0.113.7"), text: $newExit)
                        .textFieldStyle(.plain).font(DS.code).onSubmit(addExit)
                    Button("添加", action: addExit).glassButton().disabled(normalisedExit == nil)
                    Button { findingExits = true } label: { Label("检测出口 IP…", systemImage: "network") }
                        .glassButton().disabled(core.state != .running)
                        .appHelp(core.state == .running ? L("实测所选节点的出口 IP") : L("需在 Sluice 运行时检测"))
                        .solidPopover(isPresented: $findingExits, arrowEdge: .bottom) {
                            let catalog = core.nodeCatalog
                            ExitFinder(catalog: catalog, ownNodes: entry.route ? catalog.expand(currentExit == .custom ? customNodes : entry.nodes) : [],
                                       domain: entry.domains.first, allowed: entry.expect,
                                       guardName: isNew ? nil : entry.name, family: entry.exitFamily) { ranges in
                                findingExits = false
                                withAnimation(DS.spring) { for range in ranges where !entry.expect.contains(range) { entry.expect.append(range) } }
                            }
                            .environment(core)
                        }
                }
                .padding(.vertical, 8)
                if let newExitProblem { Text(newExitProblem).font(DS.footnote).foregroundStyle(DS.warn) }
            }
            .padding(.horizontal, 12)
            .groupedCard()
        }
    }

    private var normalisedExit: String? {
        let t = newExit.trimmingCharacters(in: .whitespaces)
        return EgressGuardSettings.isAddressOrRange(t) && !entry.expect.contains(t) ? t : nil
    }
    private var newExitProblem: String? {
        let t = newExit.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        if entry.expect.contains(t) { return L("已在列表中") }
        return EgressGuardSettings.isAddressOrRange(t) ? nil : L("不是有效的 IP 或网段")
    }
    private func addExit() { if let e = normalisedExit { entry.expect.append(e); newExit = "" } }

    // MARK: Routing

    private var currentExit: ExitChoice { exitChoice ?? .custom }

    /// The default name of the group this guard keeps for nodes picked here: "ChatGPT-出口".
    private var defaultGroupName: String { "\(L(entry.title))-出口" }
    /// Where the name of this guard's own group is remembered (it may have been renamed).
    private var ownGroupKey: String { "guard.ownGroup.\(entry.name)" }
    /// The guard's own group as last saved: the remembered name, else the default.
    private var savedOwnGroup: String { UserDefaults.standard.string(forKey: ownGroupKey) ?? defaultGroupName }
    /// Whether the saved group is really this guard's: an existing guard that routes through it.
    /// A new guard, or a name that only matches by chance, owns nothing and must not take
    /// over (rewrite the members of) a group the user made for something else.
    private var ownsSavedGroup: Bool { !isNew && entry.nodes == [savedOwnGroup] && configGroup(savedOwnGroup) != nil }
    /// The name the group will be saved under.
    private var ownGroupName: String {
        let name = customName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? defaultGroupName : name
    }

    private func configGroup(_ name: String) -> StructuredConfig.Group? {
        StructuredConfig(core.readConfig()).groups.first { $0.value.name == name }?.value
    }

    /// Reads the saved route back as a choice: the guard's own group is "自定义节点组" with its
    /// members, another group is that group, a plain list of nodes is "自定义节点组".
    private func deriveExitChoice() {
        guard exitChoice == nil else { return }
        if customName.isEmpty { customName = savedOwnGroup }
        if entry.nodes.count == 1, let group = configGroup(entry.nodes[0]) ?? (core.nodeCatalog.isGroup(entry.nodes[0]) ? StructuredConfig.Group() : nil) {
            if entry.nodes[0] == savedOwnGroup {
                exitChoice = .custom
                customNodes = group.members.filter { !["DIRECT", "REJECT"].contains($0) }
                customType = ["fallback", "url-test", "select"].contains(group.type) ? group.type : "fallback"
            } else {
                exitChoice = .group(entry.nodes[0])
            }
        } else {
            exitChoice = .custom
            customNodes = entry.nodes
        }
    }

    private var routingSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            group("路由方式", hint: nil) {
                HStack(alignment: .top, spacing: 12) {
                    choice(selected: !entry.route, icon: "arrow.triangle.branch", title: "遵循规则",
                           detail: "按现有规则转发，出口不匹配时拦截") { entry.route = false }
                    choice(selected: entry.route, icon: "point.3.connected.trianglepath.dotted", title: "指定出口",
                           detail: "仅经所选出口转发，自动跳过出口不匹配的节点") {
                        entry.route = true
                        deriveExitChoice()
                    }
                }
            }
            if entry.route {
                group("出口", hint: "跳过出口不匹配的节点，均不匹配时拦截") { exitPanel }
                    .transition(.reveal)
            }
        }
        .animation(DS.spring, value: entry.route)
        .onAppear { deriveExitChoice() }
    }

    /// Where route-mode traffic leaves: one list to choose from (a group of nodes picked
    /// here, or a policy group), then the picked group's own settings on a card of its own.
    private var exitPanel: some View {
        let catalog = core.nodeCatalog
        let groups = catalog.groups.filter { $0.name != savedOwnGroup && $0.name != ownGroupName }
        return VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) {
                exitOption(selected: currentExit == .custom, icon: "rectangle.stack.badge.plus", title: L("自定义节点组"),
                           detail: customNodes.isEmpty ? L("选择节点与调度方式") : L("\(customNodes.count) 项 · \(PolicyGroupKind.label(customType))")) {
                    withAnimation(DS.spring) { exitChoice = .custom }
                }
                ForEach(groups) { g in
                    Divider().padding(.leading, 32).opacity(0.6)
                    exitOption(selected: currentExit == .group(g.name), icon: "square.stack.3d.up", title: subscriptionNodeLabel(g.name),
                               detail: [L(PolicyGroupKind.label(g.type)), L("\(g.nodes.count) 个节点"), g.current.map { L("当前 \(subscriptionShortLabel($0))") }]
                                .compactMap { $0 }.joined(separator: " · "),
                               badge: g.hasDirect ? L("含直连") : nil) {
                        withAnimation(DS.spring) { exitChoice = .group(g.name); entry.nodes = [g.name] }
                    }
                }
            }
            .padding(.horizontal, 12)
            .groupedCard()
            if currentExit == .custom {
                customEditor(catalog).transition(.opacity)
            }
        }
    }

    private func exitOption(selected: Bool, icon: String, title: String, detail: String, badge: String? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(DS.body).foregroundStyle(selected ? DS.accent : DS.ink3.opacity(0.7)).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Image(systemName: icon).font(DS.footnote).fontWeight(.medium).foregroundStyle(selected ? DS.accent : DS.ink3)
                        Text(verbatim: title).font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                    }
                    Text(verbatim: detail).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1)
                }
                Spacer(minLength: 6)
                if let badge { StatusBadge(text: badge, tone: DS.warn) }
            }
            .padding(.vertical, 12).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The custom group as settings rows: its nodes in order, how it picks, its name.
    private var ordered: Bool { customType == "fallback" }

    private func customEditor(_ catalog: NodeCatalog) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("节点").font(DS.bodyStrong)
                if !customNodes.isEmpty { Text(L("\(customNodes.count) 项")).font(DS.footnote).foregroundStyle(DS.ink3) }
                Spacer()
                Button { pickingNodes = true } label: { Label("添加节点", systemImage: "plus") }
                    .tintedButton()
                    .solidPopover(isPresented: $pickingNodes, arrowEdge: .bottom) {
                        RouteNodePicker(catalog: catalog, taken: Set(customNodes)) { names in
                            pickingNodes = false
                            withAnimation(DS.spring) { for name in names where !customNodes.contains(name) { customNodes.append(name) } }
                        }
                    }
            }
            .padding(.vertical, 12)
            ForEach(Array(customNodes.enumerated()), id: \.element) { index, name in
                let group = catalog.groups.first { $0.name == name }
                Divider().opacity(0.6)
                HStack(spacing: 12) {
                    // The order only matters for 故障转移; the other ways pick among them.
                    if ordered { Text("\(index + 1)").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3).frame(width: 14) }
                    Image(systemName: group == nil ? "circle.hexagongrid" : "square.stack.3d.up")
                        .font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2).frame(width: 16)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(subscriptionNodeLabel(name)).font(DS.body).lineLimit(2).truncationMode(.middle)
                        if let group { Text(L("策略组 · \(group.nodes.count) 个节点")).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1) }
                    }
                    Spacer()
                    HStack(spacing: 12) {
                        if ordered {
                            Button { moveCustom(index, by: -1) } label: { Image(systemName: "chevron.up") }
                                .disabled(index == 0).actionHelp("优先使用", detail: "")
                            Button { moveCustom(index, by: 1) } label: { Image(systemName: "chevron.down") }
                                .disabled(index == customNodes.count - 1).actionHelp("靠后使用", detail: "")
                        }
                        Button { customNodes.remove(at: index) } label: { Image(systemName: "minus.circle") }.actionHelp("移除", detail: "")
                    }
                    .buttonStyle(InlineIconStyle()).font(DS.footnote).fontWeight(.semibold).foregroundStyle(DS.ink3)
                }
                .padding(.vertical, 8)
            }
            if customNodes.isEmpty {
                Divider().opacity(0.6)
                Text("暂无节点").font(DS.body).foregroundStyle(DS.ink3).padding(.vertical, 12)
            }
            Divider().opacity(0.6)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("调度方式").font(DS.bodyStrong)
                    Text(L(customType == "fallback" ? "按顺序选用首个已验证节点" : customType == "url-test" ? "定时测速，选用延迟最低的已验证节点" : "在策略页手动选择，出口不匹配时顺延至下一节点"))
                        .font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1)
                }
                Spacer(minLength: 8)
                GlassSegmented(options: [("fallback", L("故障转移"), nil), ("url-test", L("自动测试"), nil), ("select", L("手动选择"), nil)],
                               selection: $customType)
                    .frame(width: 236)
            }
            .padding(.vertical, 12)
            Divider().opacity(0.6)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("组名").font(DS.bodyStrong)
                    Text("写入配置，可在策略页查看").font(DS.footnote).foregroundStyle(DS.ink3)
                }
                Spacer(minLength: 8)
                TextField(defaultGroupName, text: $customName)
                    .textFieldStyle(.sheet).frame(width: 236)
            }
            .padding(.vertical, 12)
        }
        .padding(.horizontal, 12)
        .groupedCard()
    }

    private func moveCustom(_ index: Int, by step: Int) {
        let target = index + step
        guard customNodes.indices.contains(target) else { return }
        customNodes.swapAt(index, target)
    }

    /// Writes the guard's own group for nodes picked here, then saves the guard through it.
    private func commit() async {
        var r = result
        saveError = nil
        if r.route, currentExit == .custom {
            saving = true
            defer { saving = false }
            // A renamed group keeps its place: rename the one saved before rather than add another.
            let previous = savedOwnGroup
            let owned = ownsSavedGroup
            let renaming = owned && previous != ownGroupName
            let existing = renaming ? configGroup(previous) : (owned ? configGroup(ownGroupName) : nil)
            var group = existing ?? StructuredConfig.Group()
            group.name = ownGroupName
            group.type = customType
            group.members = customNodes
            if customType != "select" {
                if group.url.isEmpty { group.url = "http://www.gstatic.com/generate_204" }
                if group.interval.isEmpty { group.interval = "300" }
            }
            if existing != group || renaming, let message = await core.savePolicyGroup(group, originalName: existing == nil ? nil : (renaming ? previous : ownGroupName),
                                                                           usage: PolicyGroupUse(), path: core.configPath,
                                                                           expected: core.readConfig(), knownGroups: core.policyGroups) {
                saveError = message
                return
            }
            r.nodes = [ownGroupName]
            UserDefaults.standard.set(ownGroupName, forKey: ownGroupKey)
        }
        save(r, entry.name != "mail" && !guardsMail && includeMail ? true : nil)
    }


    private func choice(selected: Bool, icon: String?, title: String, detail: String, badge: String? = nil, enabled: Bool = true,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if let icon { Image(systemName: icon).font(DS.footnote).fontWeight(.semibold).foregroundStyle(selected ? DS.accent : DS.ink2) }
                    Text(L(title)).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1)
                    if let badge { Text(L(badge)).font(DS.footnote).foregroundStyle(DS.accent) }
                    Spacer(minLength: 4)
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle").foregroundStyle(selected ? DS.accent : DS.ink3)
                }
                Text(L(detail)).font(DS.footnote).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            // Side by side, the cards share the tallest one's height.
            .frame(maxWidth: .infinity, minHeight: 56, maxHeight: .infinity, alignment: .topLeading)
            .groupedCard()
            .overlay(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(DS.accent.opacity(selected ? 0.5 : 0), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled).opacity(enabled ? 1 : 0.45)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Coverage

    private var coverageSection: some View {
        group("保护对象", hint: "应用（含辅助进程）与域名（含子域名）") {
            VStack(alignment: .leading, spacing: 0) {
                let apps = GuardApps(entry.apps)
                ForEach(apps.installed) { app in
                    HStack(spacing: 12) {
                        if let url = app.url { Image(nsImage: AppLookup.icon(url.path)).resizable().frame(width: 22, height: 22) }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: app.name).font(DS.body)
                            Text(app.id).font(DS.footnote).foregroundStyle(DS.ink3)
                            if !app.parts.isEmpty {
                                Text(L("一并守护：\(app.parts.joined(separator: "、"))")).font(DS.footnote).foregroundStyle(DS.ink3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                        Button { entry.apps.removeAll { $0 == app.id } } label: { Image(systemName: "minus.circle.fill") }
                            .buttonStyle(InlineIconStyle()).foregroundStyle(DS.ink3).actionHelp("移除", detail: "")
                    }
                    .padding(.vertical, 8)
                    Divider().opacity(0.4)
                }
                ForEach(apps.tools) { tool in
                    HStack(spacing: 12) {
                        Image(systemName: "terminal").font(DS.footnote).foregroundStyle(DS.ink2).frame(width: 22, height: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: tool.name).font(DS.body)
                            Text("\(tool.id) · \(tool.how)").font(DS.footnote).foregroundStyle(DS.ink3)
                        }
                        Spacer()
                        Button { entry.apps.removeAll { $0 == tool.id } } label: { Image(systemName: "minus.circle.fill") }
                            .buttonStyle(InlineIconStyle()).foregroundStyle(DS.ink3).actionHelp("移除", detail: "")
                    }
                    .padding(.vertical, 8)
                    Divider().opacity(0.4)
                }
                ForEach(entry.teams, id: \.self) { team in
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.seal").font(DS.footnote).foregroundStyle(DS.ink2).frame(width: 22, height: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("\(GuardApps.teamVendors[team] ?? team) 签名的所有程序")).font(DS.body)
                            Text(L("开发者 Team ID \(team) · 含清单里还没有的新工具")).font(DS.footnote).foregroundStyle(DS.ink3)
                        }
                        Spacer()
                    }
                    .padding(.vertical, 8)
                    Divider().opacity(0.4)
                }
                if !apps.missing.isEmpty {
                    // Other editions of the same app a preset lists, not installed here: matched if they ever are.
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(L(apps.installed.isEmpty ? "本机未安装：" : "也匹配未安装的版本：")).font(DS.footnote).foregroundStyle(DS.ink3)
                        FlowLayout(spacing: 8) {
                            ForEach(apps.missing, id: \.self) { id in
                                HStack(spacing: 4) {
                                    Text(id).font(DS.footnote).foregroundStyle(DS.ink3)
                                    Button { entry.apps.removeAll { $0 == id } } label: { Image(systemName: "xmark").font(DS.footnote).fontWeight(.bold) }
                                        .buttonStyle(InlineIconStyle()).foregroundStyle(DS.ink3).actionHelp("移除", detail: "")
                                }
                            }
                        }
                    }
                    .padding(.vertical, 8)
                    Divider().opacity(0.4)
                }
                HStack(spacing: 8) {
                    Button { pickingApps = true } label: { Label("添加应用…", systemImage: "plus") }.glassButton()
                        .solidPopover(isPresented: $pickingApps, arrowEdge: .bottom) {
                            AppPicker(title: "添加要守护的应用", multiple: true, taken: Set(entry.apps)) { apps in
                                pickingApps = false
                                withAnimation(DS.spring) { for app in apps where !entry.apps.contains(app.bundleID) { entry.apps.append(app.bundleID) } }
                            }
                        }
                    Spacer()
                }
                .padding(.vertical, 8)
            }
            .padding(.horizontal, 12)
            .groupedCard()

            VStack(alignment: .leading, spacing: 8) {
                if !entry.domains.isEmpty {
                    FlowLayout(spacing: 8) {
                        ForEach(entry.domains, id: \.self) { domain in
                            HStack(spacing: 4) {
                                Text(domain).font(DS.code).lineLimit(1)
                                Button { entry.domains.removeAll { $0 == domain } } label: { Image(systemName: "xmark").font(DS.footnote).fontWeight(.bold) }
                                    .buttonStyle(InlineIconStyle()).foregroundStyle(DS.ink3).actionHelp("移除", detail: "")
                            }
                            .padding(.horizontal, 8).frame(height: 24).background(DS.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(DS.hairline, lineWidth: 0.5))
                        }
                    }
                }
                HStack(spacing: 8) {
                    TextField(L("添加域名，如 openai.com"), text: $newDomain).textFieldStyle(.plain).font(DS.code).onSubmit(addDomain)
                    Button("添加", action: addDomain).glassButton().disabled(normalisedDomain == nil)
                }
                // A guard made from an older preset: offer the apps and domains it learned since.
                if let missing = entry.preset?.missingApps(in: entry), !missing.isEmpty {
                    HStack(spacing: 8) {
                        Text(L("建议同时守护 \(missing.count) 个应用：") + missing.map { id in
                            AppLookup.url(for: id).map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
                        }.joined(separator: "、"))
                            .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        Button(L("全部加入")) { withAnimation(DS.spring) { entry.apps += missing } }
                            .buttonStyle(.plain).font(DS.footnote).foregroundStyle(DS.accent)
                    }
                }
                if let missing = entry.preset?.missingDomains(in: entry), !missing.isEmpty {
                    HStack(spacing: 8) {
                        Text(L("建议同时守护 \(missing.count) 个域名：") + missing.joined(separator: "、"))
                            .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        Button(L("全部加入")) { withAnimation(DS.spring) { entry.domains += missing } }
                            .buttonStyle(.plain).font(DS.footnote).foregroundStyle(DS.accent)
                    }
                }
            }
            .padding(12)
            .groupedCard()

            if entry.name != "mail" {
                // Mail and Safari content is one guard of its own; this only shows it and offers it,
                // so two cards never quietly overwrite each other's exits.
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "envelope").font(DS.footnote).fontWeight(.medium).foregroundStyle(DS.ink2).frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("邮件与 Safari 网页内容").font(DS.body)
                        Text(L(guardsMail ? "已单独守护"
                               : includeMail ? "保存后添加，沿用当前出口"
                               : "邮件中的图片与链接也可能暴露真实 IP"))
                            .font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if !guardsMail {
                        Button(L(includeMail ? "撤销" : "一并添加")) { includeMail.toggle() }.glassButton()
                    }
                }
                .padding(12)
                .groupedCard()
            }
        }
    }

    private var normalisedDomain: String? {
        var d = newDomain.trimmingCharacters(in: .whitespaces).lowercased()
        if let host = URL(string: d.contains("://") ? d : "https://" + d)?.host { d = host }
        d = d.trimmingCharacters(in: CharacterSet(charactersIn: "*."))
        return d.contains(".") && !d.contains(" ") && !entry.domains.contains(d) ? d : nil
    }
    private func addDomain() { if let d = normalisedDomain { entry.domains.append(d); newDomain = "" } }

    // MARK: Advanced

    private var advancedSection: some View {
        DisclosureGroup(isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 12) {
                field("检测地址", hint: "返回调用方 IP 的 HTTPS URL，留空使用 ipify") {
                    TextField(EgressGuardSettings.defaultProbe, text: $probeText).textFieldStyle(.sheetCode)
                }
                field("应用端口", hint: "仅守护发往这些端口的连接，留空为全部") {
                    TextField(L("全部端口"), text: $portsText).textFieldStyle(.sheetCode)
                }
                field("UDP 与 HTTP/3", hint: "UDP 出口独立验证，与 TCP 不一致时拦截") {
                    GuardUDPModePicker(mode: $entry.udpMode)
                }
            }
            .padding(.top, 12)
        } label: { Text("高级").font(DS.bodyStrong).foregroundStyle(DS.ink2) }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if let message = saveError ?? problem {
                Label(L(message), systemImage: "exclamationmark.circle").font(DS.body).foregroundStyle(saveError == nil ? DS.warn : DS.fail).lineLimit(2)
            }
            Spacer()
            Button("取消", action: cancel).glassButton().keyboardShortcut(.cancelAction)
            Button(saving ? L("正在保存…") : L(isNew ? "添加" : "保存")) { Task { await commit() } }
                .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(problem != nil || saving)
        }
        .padding(.horizontal, DS.sheetInset).padding(.top, 8).padding(.bottom, 12)
    }

    private var result: EgressGuardSettings.Entry {
        var e = entry
        if let pending = normalisedExit { e.expect.append(pending) }
        if let pending = normalisedDomain { e.domains.append(pending) }
        // Watch mode needs no policy or nodes: the rules choose; the core checks what they chose.
        e.policy = ""
        if !e.route { e.nodes = [] }
        else if case .group(let name)? = exitChoice { e.nodes = [name] }
        else { e.nodes = customNodes }
        let probe = probeText.trimmingCharacters(in: .whitespaces)
        e.probe = probe.isEmpty ? nil : probe
        e.ports = portsText.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Int($0) }
        return e
    }

    private var problem: String? {
        let r = result
        if let problem = r.problem { return problem }
        if r.name.isEmpty || r.name.contains(where: { !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) { return L("名称只能包含字母、数字、短横线和下划线") }
        if isNew, existing.contains(r.name) { return L("已有同名的出口守护") }
        if r.expect.isEmpty { return L("请添加至少一个允许的出口 IP") }
        if r.route, r.nodes.isEmpty { return L(currentExit == .custom ? "指定出口需至少选择一个节点" : "指定出口需选择一个策略组") }
        if r.route, currentExit == .custom {
            if ownGroupName.contains(where: { ",=[]#\n".contains($0) }) { return L("组名不能包含逗号、等号、方括号或 #") }
            if ownGroupName != savedOwnGroup || !ownsSavedGroup, core.nodeCatalog.isGroup(ownGroupName) || configGroup(ownGroupName) != nil { return L("已有同名的策略组") }
        }
        if r.apps.isEmpty && r.domains.isEmpty { return L("至少添加一个应用或域名") }
        if let probe = r.probe, !probe.hasPrefix("https://") { return L("检测地址须为 HTTPS URL") }
        let portItems = portsText.split(whereSeparator: { $0 == "," || $0 == " " })
        if portItems.contains(where: { Int($0).map { !(1...65535).contains($0) } ?? true }) { return L("端口必须是 1–65535 的数字") }
        if !r.ports.isEmpty, r.apps.isEmpty { return L("端口只限定应用，请先添加应用") }
        return nil
    }

    // MARK: Parts

    private func group<Content: View>(_ title: String, hint: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L(title)).font(DS.bodyStrong)
                if let hint { Text(L(hint)).font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true) }
            }
            content()
        }
    }

    private func field<Content: View>(_ title: String, hint: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L(title)).font(DS.bodyStrong)
            content()
            Text(L(hint)).font(DS.footnote).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension EgressGuardSettings {
    static let defaultProbe = "https://api.ipify.org/?format=json"

    /// An IPv4 or IPv6 address, optionally with a prefix length (never /0).
    static func isAddressOrRange(_ text: String) -> Bool {
        let parts = text.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let address = parts.first else { return false }
        var v4 = in_addr(), v6 = in6_addr()
        let isV4 = inet_pton(AF_INET, address, &v4) == 1
        let isV6 = !isV4 && inet_pton(AF_INET6, address, &v6) == 1
        guard isV4 || isV6 else { return false }
        guard parts.count == 2 else { return true }
        guard let prefix = Int(parts[1]) else { return false }
        return (1...(isV4 ? 32 : 128)).contains(prefix)
    }

    /// Whether `address` is inside `range` (an address, or address/prefix).
    static func range(_ range: String, contains address: String) -> Bool {
        let parts = range.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let base = parts.first, let a = bytes(address), let b = bytes(base), a.count == b.count else { return false }
        let bits: Int
        if parts.count == 2 {
            guard let prefix = Int(parts[1]), (1...a.count * 8).contains(prefix) else { return false }
            bits = prefix
        } else { bits = a.count * 8 }
        for i in 0..<a.count {
            let take = min(8, max(0, bits - i * 8))
            if take == 0 { break }
            let mask: UInt8 = take == 8 ? 0xFF : UInt8(0xFF << (8 - take) & 0xFF)
            if a[i] & mask != b[i] & mask { return false }
        }
        return true
    }

    private static func bytes(_ text: String) -> [UInt8]? {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        if inet_pton(AF_INET6, text, &v6) == 1 { return withUnsafeBytes(of: &v6) { Array($0) } }
        return nil
    }
}

/// A hairline between grouped-list rows, starting where the row's words start (after the icon).
private struct OptionSeparator: View {
    var body: some View { Rectangle().fill(DS.hairline).frame(height: 1).padding(.leading, 32) }
}

/// The guard's toolbar items, from macOS 26.1; nothing before (the actions stay in the page).
private struct GuardToolbar: ViewModifier {
    let owner: EgressGuardView
    let settings: EgressGuardSettings
    @ViewBuilder func body(content: Content) -> some View {
        if #available(macOS 26.1, *) { content.modifier(PageToolbar(items: owner.toolbarItems(settings))) } else { content }
    }
}

/// The guard's conclusion: a hero card before macOS 26.1, the page itself after.
private struct GuardHeroSurface: ViewModifier {
    let card: Bool
    let style: HeroTone
    @ViewBuilder func body(content: Content) -> some View {
        if card { content.heroCard(style) } else { content.padding(.vertical, 4) }
    }
}
