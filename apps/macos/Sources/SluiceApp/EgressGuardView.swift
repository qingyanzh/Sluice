import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The egress guard page: protection switches, then one card per guarded service.
struct EgressGuardPage: View {
    @EnvironmentObject private var core: Core
    @ObservedObject private var state = EgressGuardState.shared

    var body: some View {
        ScrollView {
            EgressGuardView()
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
        }
        .fadeScrollTop()
        .paneHeader { PaneHeader(title: Pane.egressGuard.title, subtitle: Pane.egressGuard.subtitle) }
    }
}

/// Protection switches and the guard cards.
struct EgressGuardView: View {
    @EnvironmentObject private var core: Core
    @ObservedObject private var state = EgressGuardState.shared
    @State private var editing: EgressGuardSettings.Entry?
    @State private var editingIsNew = false
    @State private var removing: EgressGuardSettings.Entry?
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
                Notice(tone: DS.fail, icon: "exclamationmark.triangle", title: L("出口守护没有保存"), detail: error) {
                    Button("关闭") { self.error = nil }.glassButton()
                }
            }
            if let gap = core.strictModeGap {
                Notice(tone: DS.warn, icon: "exclamationmark.shield", title: L("严格模式尚未完全生效"), detail: gap) {
                    if !core.summary.enhancedMode {
                        Button("开启增强模式") { Task { if let e = await core.setEnhancedMode(true) { error = L(e) } } }.glassButton(prominent: true)
                    }
                }
            }
            hero(settings)
            options(settings)
            VStack(alignment: .leading, spacing: DS.gap) {
                HStack {
                    Text("受守护的服务").font(DS.heading)
                    Spacer()
                    if !settings.entries.isEmpty { addMenu(settings) }
                }
                if settings.entries.isEmpty { emptyCard } else {
                    SavedAccountsGrid { ForEach(settings.entries) { entry in card(entry) } }
                }
            }
        }
        .task(id: core.state) {
            await core.refreshKillSwitchStatus()
            while !Task.isCancelled {
                await core.refreshGuardStatus()
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .sheet(item: $editing) { entry in
            EgressGuardEditor(entry: entry, isNew: editingIsNew, existing: settings.entries.map(\.name),
                              guardsMail: settings.entries.contains { $0.name == "mail" }) { saved, mail in
                editing = nil
                Task {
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
            .environmentObject(core)
        }
        .alert(String(format: L("移除 %@ 的出口守护？"), removing?.title ?? ""), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("取消", role: .cancel) { removing = nil }
            Button("移除", role: .destructive) {
                if let entry = removing { Task { error = await core.updateGuard { $0.entries.removeAll { $0.name == entry.name } } } }
                removing = nil
            }
        } message: { Text("移除后，它的流量按普通规则分流，可能直接连接") }
    }

    // MARK: State and switches

    /// Tier 1, as on the activity page: whether the guard is protecting right now, in one line.
    private func hero(_ settings: EgressGuardSettings) -> some View {
        let guards = state.status?.guards ?? []
        let blocked = guards.reduce(0) { $0 + $1.blocked }
        let problem = guards.contains { g in !g.nodes.contains(where: \.allowed) && g.nodes.contains { $0.isProblem || $0.state == "failed" } }
        let (title, tone, icon): (String, Color, String) =
            settings.entries.isEmpty ? ("未设置守护", DS.ink3, "lock.shield")
            : core.state != .running ? ("未运行", DS.ink3, "lock.shield")
            : problem ? ("出口异常", DS.fail, "exclamationmark.shield.fill")
            : core.strictModeGap != nil ? ("部分生效", DS.warn, "lock.shield")
            : ("守护中", DS.ok, "lock.shield.fill")
        let killSwitch = !settings.strict || !settings.killSwitch ? "断网保护已关闭"
            : core.summary.networkExtension && core.summary.enhancedMode ? "断网保护由系统隧道提供"
            : state.killSwitchOn ? "断网保护已开启" : "断网保护未开启"
        let subline = settings.entries.isEmpty ? L("选择要守护的服务，指定它必须使用的出口 IP")
            : [L("\(settings.entries.count) 个服务"), L("已拦截 \(blocked) 次"), L(killSwitch)].joined(separator: " · ")
        return AdaptiveToolbar(spacing: 14) {
            Image(systemName: icon).font(.system(size: 19, weight: .semibold)).foregroundStyle(tone)
                .frame(width: 44, height: 44).background(tone.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                Text(L(title)).font(DS.display).tracking(-0.2).contentTransition(.opacity).animation(DS.spring, value: title)
                Text(subline).font(DS.small).foregroundStyle(DS.ink2).lineLimit(2)
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                Text("本机 IP").font(DS.caption).foregroundStyle(DS.ink3)
                let real = state.status?.real ?? []
                Text(revealReal ? (real.isEmpty ? L("未检测") : real.joined(separator: "  ")) : "••••••••")
                    .font(DS.small.monospacedDigit()).foregroundStyle(DS.ink2).textSelection(.enabled)
                Button { revealReal.toggle() } label: { Image(systemName: revealReal ? "eye.slash" : "eye") }
                    .buttonStyle(.plain).foregroundStyle(DS.ink3).help(L(revealReal ? "隐藏" : "显示本机公网地址：出口与它相同即视为泄漏"))
            }
            .padding(.horizontal, 10).frame(height: 28).background(DS.well, in: Capsule())
            // The state and the one action that refreshes it, side by side (as on the activity page).
            Button {
                Task { await core.checkGuardNow() }
            } label: {
                if state.checking { ProgressView().controlSize(.mini) } else { Label("立即检测", systemImage: "arrow.clockwise") }
            }
                .glassButton()
                .disabled(settings.entries.isEmpty || core.state != .running || state.checking)
                .help(core.state == .running ? L("重新检测每个节点的出口") : L("Sluice 运行时才能检测"))
        }
        .card()
    }

    /// The four switches as tiles, two per row.
    private func options(_ settings: EgressGuardSettings) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("保护选项").font(DS.heading)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10, alignment: .top), GridItem(.flexible(), alignment: .top)], spacing: 10) {
                tile("严格模式", icon: "shield.lefthalf.filled", detail: "Sluice 不运行或应用绕开它时也不放行；需要增强模式",
                     isOn: settings.strict, enabled: true) { s, on in s.strict = on }
                tile("断网保护", icon: "wifi.slash", detail: "Sluice 停止或崩溃时，本机应用不能直接联网",
                     isOn: settings.killSwitch, enabled: settings.strict, trailing: AnyView(killSwitchBadge(settings))) { s, on in s.killSwitch = on }
                tile("拦截应用自带的加密 DNS", icon: "lock.doc", detail: "浏览器的安全 DNS 改用系统 DNS，受守护的域名才认得出",
                     isOn: settings.blockEncryptedDNS, enabled: settings.strict) { s, on in s.blockEncryptedDNS = on }
                tile("DNS 本地回答", icon: "text.bubble", detail: "受守护域名的查询由 Sluice 回答，不发给上游",
                     isOn: settings.localDNS, enabled: true) { s, on in s.localDNS = on }
            }
        }
        .disabled(settings.entries.isEmpty || !core.canChangeProfile)
    }

    private func tile(_ title: String, icon: String, detail: String, isOn saved: Bool, enabled: Bool, trailing: AnyView? = nil,
                      change: @escaping (inout EgressGuardSettings, Bool) -> Void) -> some View {
        let isOn = pending[title] ?? saved
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.system(size: 13, weight: .semibold)).foregroundStyle(enabled && isOn ? DS.accent : DS.ink3)
                .frame(width: 28, height: 28).background((enabled && isOn ? DS.accent : DS.ink3).opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(L(title)).font(DS.label).foregroundStyle(enabled ? DS.ink : DS.ink3).lineLimit(1)
                    if let trailing { trailing }
                }
                Text(L(detail)).font(DS.caption).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Toggle("", isOn: Binding(get: { isOn }, set: { on in
                pending[title] = on
                Task {
                    error = await core.updateGuard { change(&$0, on) }
                    pending[title] = nil
                }
            }))
                .toggleStyle(.switch).controlSize(.small).labelsHidden().tint(DS.accent).disabled(!enabled)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glass()
    }

    @ViewBuilder private func killSwitchBadge(_ settings: EgressGuardSettings) -> some View {
        if !settings.strict || !settings.killSwitch {
            EmptyView()
        } else if core.summary.networkExtension && core.summary.enhancedMode {
            StatusBadge(text: L("由系统隧道提供"), tone: DS.ok)
        } else {
            HStack(spacing: 6) {
                if let other = state.killSwitchConflict, !state.killSwitchOn {
                    StatusBadge(text: L("与 \(other) 冲突"), tone: DS.warn).help(L("断网保护会拦下其他代理软件自己的流量；退出它后重新开启增强模式"))
                } else {
                    StatusBadge(text: L(state.killSwitchOn ? "已开启" : "未开启"), tone: state.killSwitchOn ? DS.ok : (core.killSwitchWanted ? DS.warn : DS.ink3))
                }
                if state.killSwitchOn && !core.isActive {
                    Button("解除") { Task { await core.releaseKillSwitch() } }.glassButton()
                        .help(L("Sluice 未运行，本机应用现在都无法联网；解除后恢复直接联网"))
                }
            }
        }
    }

    // MARK: Adding

    private var emptyCard: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 168), spacing: 10)], spacing: 10) {
            ForEach(EgressGuardPreset.all) { preset in
                Button { startAdding(preset) } label: {
                    presetTile(icon: AnyView(presetIcon(preset, size: 28)), title: L(preset.title), detail: presetDetail(preset))
                }.buttonStyle(.plain)
            }
            Menu {
                ForEach(GuardableApp.running()) { app in
                    Button { startAdding(app: app) } label: {
                        Label { Text(verbatim: app.name) } icon: { Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)) }
                    }
                }
                Divider()
                Button("选择其他应用…") { if let app = Self.pickApp() { startAdding(app: app) } }
            } label: {
                presetTile(icon: AnyView(symbolTile("app.badge")), title: L("其他应用"), detail: L("从正在运行的应用中选择"))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            Button { startAdding(nil) } label: {
                presetTile(icon: AnyView(symbolTile("plus")), title: L("自定义"), detail: L("自己填写应用和域名"))
            }.buttonStyle(.plain)
        }
        .disabled(!core.canChangeProfile)
    }

    private func presetDetail(_ preset: EgressGuardPreset) -> String {
        let apps = GuardApps(preset.apps).installed.count
        if preset.id == "mail" { return L("邮件里的像素、图片和链接") }
        return apps > 0 ? L("\(apps) 个应用 · \(preset.domains.count) 个域名") : L("\(preset.domains.count) 个域名")
    }

    private func symbolTile(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 13, weight: .semibold)).foregroundStyle(DS.ink2)
            .frame(width: 28, height: 28).background(DS.wellStrong, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func presetTile(icon: AnyView, title: String, detail: String) -> some View {
        HStack(spacing: 10) {
            icon
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(DS.label).foregroundStyle(DS.ink).lineLimit(1)
                Text(detail).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
        .contentShape(RoundedRectangle(cornerRadius: DS.radius, style: .continuous))
    }

    private func addMenu(_ settings: EgressGuardSettings) -> some View {
        Menu {
            Section(L("服务")) {
                ForEach(EgressGuardPreset.all.filter { p in !settings.entries.contains { $0.name == p.id } }) { preset in
                    Button(L(preset.title)) { startAdding(preset) }
                }
            }
            Section(L("应用")) {
                Menu("正在运行的应用") {
                    ForEach(GuardableApp.running().filter { app in !settings.entries.contains { $0.apps.contains(app.bundleID) } }) { app in
                        Button(app.name) { startAdding(app: app) }
                    }
                }
                Button("选择其他应用…") { if let app = Self.pickApp() { startAdding(app: app) } }
            }
            Divider()
            Button("自定义…") { startAdding(nil) }
        } label: { Label("添加守护", systemImage: "plus") }
            .menuStyle(.button).fixedSize().disabled(!core.canChangeProfile)
    }

    static func pickApp() -> GuardableApp? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier?.lowercased() else { return nil }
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
            HStack(spacing: 10) {
                GuardIcon(entry: entry, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L(entry.title)).font(DS.heading).lineLimit(1)
                    Text(Self.routeSummary(entry)).font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                }
                Spacer(minLength: 8)
                summaryBadge(status)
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
                            .font(DS.caption).foregroundStyle(DS.accent)
                    }.buttonStyle(.plain).padding(.vertical, 5)
                }
            }
            section("最近拦截", trailing: status.map { L("共 \($0.blocked) 次") }) {
                BlockFeed(blocks: status?.recent ?? [], running: core.state == .running)
            }
            HStack(spacing: 8) {
                let apps = GuardApps(entry.apps)
                Text(L("覆盖 \(apps.installed.count) 个应用 · \(entry.domains.count) 个域名")).font(DS.caption).foregroundStyle(DS.ink3)
                    .help((apps.installed.map(\.name) + entry.domains).joined(separator: "\n"))
                Spacer()
                Button("检测") { Task { await core.checkGuardNow(entry.name) } }.glassButton()
                    .disabled(core.state != .running || state.checking)
                Button("编辑") { editingIsNew = false; editing = entry }.glassButton().disabled(!core.canChangeProfile)
                Button { removing = entry } label: { Image(systemName: "trash") }.glassButton().help(L("移除")).disabled(!core.canChangeProfile)
            }
        }
        .padding(DS.cardPadding).glass()
    }

    private func section<Content: View>(_ title: String, trailing: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L(title)).font(DS.smallStrong).foregroundStyle(DS.ink3)
                Spacer()
                if let trailing { Text(trailing).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3) }
            }
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    /// One allowed exit and the nodes whose checked exit is in it right now.
    private func exitRow(_ range: String, nodes: [GuardStatus.Node]) -> some View {
        let matching = nodes.filter { node in node.allowed && node.ips.contains { EgressGuardSettings.range(range, contains: $0) } }
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(matching.isEmpty ? DS.ink3.opacity(0.5) : DS.ok).frame(width: 6, height: 6)
            Text(range).font(DS.small.monospacedDigit()).textSelection(.enabled)
            Spacer(minLength: 8)
            Text(matching.isEmpty ? L(core.state == .running ? "暂无节点出口相符" : "Sluice 运行时检测")
                 : matching.map { subscriptionShortLabel($0.node) }.joined(separator: "、"))
                .font(DS.caption).foregroundStyle(matching.isEmpty ? DS.ink3 : DS.ink2).lineLimit(1).truncationMode(.tail)
                .help(matching.map { subscriptionNodeLabel($0.node) }.joined(separator: "\n"))
        }
        .padding(.vertical, 5)
    }

    private func summaryBadge(_ status: GuardStatus.Guard?) -> some View {
        let nodes = status?.nodes ?? []
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let latest: Int64? = status?.recent.first?.timeMs
        let refusing: Bool = latest.map { now - $0 < 60_000 } ?? false
        let (text, tone): (String, Color) = core.state != .running ? ("未运行", DS.ink3)
            : refusing ? ("正在拦截", DS.warn)
            : nodes.contains(where: \.allowed) ? ("出口相符", DS.ok)
            : nodes.contains(where: { $0.isProblem || $0.state == "failed" }) ? ("请求已拦截", DS.fail)
            : ("等待检测", DS.ink3)
        return StatusBadge(text: L(text), tone: tone)
    }

    static let collapsedExits = 4

    /// "按规则分流 · 只守护", or "固定出口节点 · IPEqual 等 2 项".
    static func routeSummary(_ entry: EgressGuardSettings.Entry) -> String {
        guard entry.route else { return L("按规则分流 · 只守护") }
        guard let first = entry.nodes.first else { return L("固定出口节点 · 未设置") }
        let name = subscriptionNodeLabel(first)
        return entry.nodes.count == 1 ? L("固定出口节点 · \(name)") : L("固定出口节点 · \(name) 等 \(entry.nodes.count) 项")
    }

    @ViewBuilder private func presetIcon(_ preset: EgressGuardPreset, size: CGFloat) -> some View {
        GuardIcon(entry: preset.entry(policy: "", expect: []), size: size)
    }
}

/// A guard's icon: its app's, else a quiet globe.
struct GuardIcon: View {
    let entry: EgressGuardSettings.Entry
    let size: CGFloat
    var body: some View {
        if let url = (entry.preset?.applicationURL ?? entry.apps.lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: size, height: size)
        } else {
            Image(systemName: "globe").font(.system(size: size * 0.45, weight: .medium)).foregroundStyle(DS.ink2)
                .frame(width: size, height: size).background(DS.well, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
        }
    }
}

/// The latest refused requests, newest first, in a short scrolling list.
struct BlockFeed: View {
    let blocks: [GuardStatus.Block]
    let running: Bool
    @State private var open: String?

    /// Repeats folded into one row with a count; newest first.
    private var rows: [(block: GuardStatus.Block, count: Int)] {
        var order: [String] = [], groups: [String: (GuardStatus.Block, Int)] = [:]
        for block in blocks {
            if let g = groups[block.groupKey] { groups[block.groupKey] = (g.0, g.1 + 1) }
            else { groups[block.groupKey] = (block, 1); order.append(block.groupKey) }
        }
        return order.compactMap { groups[$0] }.map { (block: $0.0, count: $0.1) }
    }

    var body: some View {
        if blocks.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: running ? "checkmark.shield" : "pause.circle").foregroundStyle(DS.ink3)
                Text(L(running ? "没有被拦截的请求" : "Sluice 运行时显示")).font(DS.small).foregroundStyle(DS.ink3)
            }
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .center)
        } else {
            let rows = rows
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.block.id) { index, row in
                        Button { open = row.block.id } label: { line(row.block, count: row.count).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .popover(isPresented: Binding(get: { open == row.block.id }, set: { if !$0 { open = nil } }), arrowEdge: .trailing) {
                                BlockDetail(block: row.block, count: row.count)
                            }
                        if index < rows.count - 1 { Divider().opacity(0.35) }
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: min(CGFloat(rows.count), 3.5) * 46)
            .animation(.easeOut(duration: 0.2), value: blocks.first?.id)
        }
    }

    private func line(_ block: GuardStatus.Block, count: Int) -> some View {
        HStack(spacing: 10) {
            Group {
                if let url = block.appURL {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
                } else {
                    Image(systemName: "app.dashed").font(.system(size: 13)).foregroundStyle(DS.ink3)
                }
            }
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(block.host).font(DS.smallStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                    if count > 1 {
                        Text("×\(count)").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                            .padding(.horizontal, 5).background(DS.wellStrong, in: Capsule())
                    }
                }
                detail(block).font(DS.caption).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Text(block.time).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(DS.ink3.opacity(0.7))
        }
        .frame(height: 46)
        .help(ConnectionNote.guardText(block.reason) + (block.node.map { "\n" + subscriptionNodeLabel($0) } ?? ""))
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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if let url = block.appURL {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 32, height: 32)
                } else {
                    Image(systemName: "app.dashed").font(.system(size: 18)).foregroundStyle(DS.ink3).frame(width: 32, height: 32)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(block.host).font(DS.heading).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Text(ConnectionNote.guardText(block.reason)).font(DS.small).foregroundStyle(DS.fail).fixedSize(horizontal: false, vertical: true)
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
            .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack {
                if let url = block.appURL {
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.glassButton()
                }
                Spacer()
                Button("复制详情") { copyText(summary) }.glassButton()
            }
        }
        .padding(18).frame(width: 420)
    }

    private var summary: String {
        [L("时间：\(block.date.formatted(date: .abbreviated, time: .standard))"), L("应用：\(block.appName ?? "—")"),
         L("进程：\(block.process ?? "—")\(block.pid.map { " (PID \($0))" } ?? "")"), L("路径：\(block.processPath ?? "—")"),
         L("目标：\(block.target)"), L("协议：\(block.network ?? "—")"), L("节点：\(block.node ?? "—")"),
         L("出口 IP：\(block.ips.joined(separator: ", "))"), L("原因：\(ConnectionNote.guardText(block.reason))")].joined(separator: "\n")
    }

    private func row(_ label: String, _ value: String, code: Bool = false, tone: Color? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(L(label)).font(DS.small).foregroundStyle(DS.ink3).frame(width: 56, alignment: .leading)
            Text(value.isEmpty ? "—" : value).font(code ? DS.code : DS.small).foregroundStyle(tone ?? DS.ink)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
    }
}

/// Adds or edits one guard: what it covers, the exits it allows, and where its traffic goes.
struct EgressGuardEditor: View {
    @EnvironmentObject private var core: Core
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
    @State private var measuring: String?
    @State private var measureError: String?
    @State private var measureNote: String?
    @State private var advanced = false

    init(entry: EgressGuardSettings.Entry, isNew: Bool, existing: [String], guardsMail: Bool = false,
         save: @escaping (EgressGuardSettings.Entry, Bool?) -> Void, cancel: @escaping () -> Void) {
        _entry = State(initialValue: entry)
        self.isNew = isNew; self.existing = existing; self.guardsMail = guardsMail; self.save = save; self.cancel = cancel
        _includeMail = State(initialValue: false)
        _probeText = State(initialValue: entry.probe ?? "")
        _portsText = State(initialValue: entry.ports.map(String.init).joined(separator: ", "))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    exitsSection
                    routingSection
                    coverageSection
                    advancedSection
                }
                .padding(DS.gutter)
            }
            Divider()
            footer
        }
        .frame(width: 600, height: 680)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            GuardIcon(entry: entry, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(L(isNew ? "添加出口守护" : "编辑出口守护")).font(DS.caption).foregroundStyle(DS.ink3)
                if entry.preset == nil && isNew {
                    TextField(L("名称"), text: $entry.name).textFieldStyle(.plain).font(DS.sheetTitle)
                        .help(L("字母、数字、短横线和下划线"))
                } else {
                    Text(verbatim: L(entry.title)).font(DS.sheetTitle)
                }
            }
            Spacer()
        }
        .padding(.horizontal, DS.gutter).padding(.vertical, 16)
    }

    // MARK: Exits

    private var exitsSection: some View {
        group("允许的出口 IP", hint: "只有出口在这里的节点能承载它的流量。可以填写多个 IP 或网段") {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(entry.expect, id: \.self) { range in
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark.shield").foregroundStyle(DS.ok).font(.system(size: 12, weight: .semibold))
                                Text(range).font(DS.code).textSelection(.enabled)
                                Spacer()
                                Button { entry.expect.removeAll { $0 == range } } label: { Image(systemName: "minus.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(DS.ink3).help(L("移除"))
                            }
                            .padding(.vertical, 8)
                            Divider().opacity(0.4)
                        }
                    }
                }
                .frame(height: entry.expect.isEmpty ? 0 : min(CGFloat(entry.expect.count) * 32, 224))
                if entry.expect.count > 1 {
                    HStack {
                        Text(L("共 \(entry.expect.count) 个出口")).font(DS.caption).foregroundStyle(DS.ink3)
                        Spacer()
                        Button(L("全部清除")) { entry.expect = [] }.buttonStyle(.plain).font(DS.caption).foregroundStyle(DS.ink3)
                    }.padding(.top, 6)
                }
                HStack(spacing: 8) {
                    TextField(L("IP 或网段，如 203.0.113.7"), text: $newExit)
                        .textFieldStyle(.plain).font(DS.code).onSubmit(addExit)
                    Button("添加", action: addExit).glassButton().disabled(normalisedExit == nil)
                    Menu {
                        if !entry.domains.isEmpty { Button(L("规则当前使用的出口")) { Task { await measure(nil) } } }
                        if entry.route, !entry.nodes.isEmpty { Button(L("出口节点的全部出口")) { Task { await measureAll(entry.nodes) } } }
                        Section(L("策略组")) {
                            ForEach(groupChoices, id: \.group) { group in
                                Menu(subscriptionNodeLabel(group.group)) {
                                    Button(L("组内全部节点（\(group.nodes.count) 个）")) { Task { await measureAll([group.group]) } }
                                    Divider()
                                    ForEach(group.nodes, id: \.self) { n in Button(subscriptionNodeLabel(n)) { Task { await measureAll([n]) } } }
                                }
                            }
                        }
                        if !looseNodes.isEmpty {
                            Section(L("其他节点")) { ForEach(looseNodes, id: \.self) { n in Button(subscriptionNodeLabel(n)) { Task { await measureAll([n]) } } } }
                        }
                    } label: { Label(measuring == nil ? L("从节点获取") : L("检测中…"), systemImage: "scope") }
                        .menuStyle(.button).fixedSize().disabled(measuring != nil || core.state != .running)
                        .help(core.state == .running ? L("经所选节点实测出口 IP，加入列表") : L("Sluice 运行时才能实测"))
                }
                .padding(.vertical, 8)
                if let newExitProblem { Text(newExitProblem).font(DS.caption).foregroundStyle(DS.warn) }
                if let measureNote { Text(measureNote).font(DS.caption).foregroundStyle(DS.ink2).padding(.bottom, 6) }
                if let measureError { Text(measureError).font(DS.caption).foregroundStyle(DS.fail).padding(.bottom, 6) }
            }
            .padding(.horizontal, 12)
            .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private var normalisedExit: String? {
        let t = newExit.trimmingCharacters(in: .whitespaces)
        return EgressGuardSettings.isAddressOrRange(t) && !entry.expect.contains(t) ? t : nil
    }
    private var newExitProblem: String? {
        let t = newExit.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return nil }
        if entry.expect.contains(t) { return L("已经在列表里") }
        return EgressGuardSettings.isAddressOrRange(t) ? nil : L("不是有效的 IP 或网段")
    }
    private func addExit() { if let e = normalisedExit { entry.expect.append(e); newExit = "" } }

    /// The profile's own strategy groups, for when the core is not running.
    private var configGroups: [StructuredConfig.Group] { StructuredConfig(core.readConfig()).strategyGroups.map(\.value) }

    /// Policy groups and their proxy nodes (nested groups and built-ins left out): the core's
    /// live list while it runs (subscription members included), the profile's otherwise.
    private var groupChoices: [(group: String, nodes: [String])] {
        if !core.policyGroups.isEmpty {
            let groups = Set(core.policyGroups.map(\.group))
            return core.strategyGroups.map { g in (g.group, g.options.map(\.name).filter { !["DIRECT", "REJECT"].contains($0) && !groups.contains($0) }) }
                .filter { !$0.nodes.isEmpty }
        }
        let groups = configGroups, names = Set(groups.map(\.name))
        return groups.map { g in (g.name, g.members.filter { !["DIRECT", "REJECT"].contains($0) && !names.contains($0) }) }.filter { !$0.nodes.isEmpty }
    }
    /// Nodes that no strategy group lists.
    private var looseNodes: [String] {
        let grouped = Set(groupChoices.flatMap(\.nodes)), groups = Set(core.policyGroups.map(\.group))
        var seen = Set<String>()
        return core.policyGroups.flatMap { $0.options.map(\.name) }
            .filter { !["DIRECT", "REJECT"].contains($0) && !groups.contains($0) && !grouped.contains($0) && seen.insert($0).inserted }
    }

    /// Measures every node of each group or node in `sources` and adds the exits not listed yet.
    private func measureAll(_ sources: [String]) async {
        guard let api = core.api else { return }
        measuring = sources.first ?? ""; measureError = nil; measureNote = nil
        defer { measuring = nil }
        var added = 0, failed = 0, measured = 0
        for source in sources {
            do {
                for exit in try await api.measureExits(policy: source) {
                    measured += 1
                    guard let ip = exit.ip else { failed += 1; continue }
                    let range = ip.contains(":") ? "\(ip)/128" : "\(ip)/32"
                    if !entry.expect.contains(range) { entry.expect.append(range); added += 1 }
                }
            } catch { measureError = L("没有取得出口：\(error.localizedDescription)") }
        }
        if measured > 0 {
            measureNote = failed == 0 ? L("检测了 \(measured) 个节点，新增 \(added) 个出口")
                : L("检测了 \(measured) 个节点，新增 \(added) 个出口，\(failed) 个节点没有取得出口")
        }
    }

    /// Measures the exit through `policy` (nil: what the rules use for the first domain) and adds it.
    private func measure(_ policy: String?) async {
        guard let api = core.api else { return }
        measuring = policy ?? ""; measureError = nil; measureNote = nil
        defer { measuring = nil }
        do {
            var through = policy ?? ""
            if policy == nil, let domain = entry.domains.first { through = try await api.route("\(domain):443").policy }
            let info = try await api.ipInfo(policy: through, family: .ipv4, language: Localization.isEnglish ? "en" : "zh-CN")
            let range = info.ip.contains(":") ? "\(info.ip)/128" : "\(info.ip)/32"
            if !entry.expect.contains(range) { entry.expect.append(range) }
        } catch { measureError = L("没有取得出口：\(error.localizedDescription)") }
    }

    // MARK: Routing

    private var routingSection: some View {
        group("流量走向", hint: nil) {
            HStack(alignment: .top, spacing: 10) {
                choice(selected: !entry.route, icon: "eye", title: "按规则分流",
                       detail: "只守护：路径由你的规则和出站模式决定，看门狗只检查选中的节点，出口不符就拦截，从不改道") { entry.route = false }
                choice(selected: entry.route, icon: "point.3.connected.trianglepath.dotted", title: "固定出口节点",
                       detail: "接管路由：不看规则，只用下面列出的节点；按顺序使用第一个出口相符的节点") { entry.route = true }
            }
            if entry.route { exitNodes }
        }
    }

    /// Route mode's own node list: groups (following their members and current choice) and single nodes.
    private var exitNodes: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(entry.nodes.enumerated()), id: \.element) { index, name in
                let group = core.policyGroups.first { $0.group == name }
                let configured = configGroups.first { $0.name == name }
                HStack(spacing: 10) {
                    Text("\(index + 1)").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3).frame(width: 14)
                    Image(systemName: group == nil && configured == nil ? "circle.hexagongrid" : "square.stack.3d.up")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(DS.ink2).frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(subscriptionNodeLabel(name)).font(DS.small).lineLimit(1).truncationMode(.middle)
                        Text(group.map { L("策略组 · \($0.options.count) 个选项，当前 \(subscriptionShortLabel($0.selected))") }
                             ?? configured.map { $0.members.isEmpty ? L("策略组") : L("策略组 · \($0.members.count) 个选项") } ?? L("单个节点"))
                            .font(DS.caption).foregroundStyle(DS.ink3).lineLimit(1)
                    }
                    Spacer()
                    Button { move(index, by: -1) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.plain).foregroundStyle(DS.ink3).disabled(index == 0).help(L("优先使用"))
                    Button { move(index, by: 1) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.plain).foregroundStyle(DS.ink3).disabled(index == entry.nodes.count - 1).help(L("靠后使用"))
                    Button { entry.nodes.remove(at: index) } label: { Image(systemName: "minus.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(DS.ink3).help(L("移除"))
                }
                .padding(.vertical, 7)
                Divider().opacity(0.4)
            }
            HStack(spacing: 8) {
                Menu {
                    ForEach(groupChoices, id: \.group) { g in
                        Button(L("\(subscriptionNodeLabel(g.group))（\(g.nodes.count) 个节点）")) { add(g.group) }.disabled(entry.nodes.contains(g.group))
                    }
                } label: { Label("加入策略组", systemImage: "square.stack.3d.up") }.menuStyle(.button).fixedSize()
                Menu {
                    ForEach(groupChoices, id: \.group) { g in
                        Menu(subscriptionNodeLabel(g.group)) {
                            ForEach(g.nodes, id: \.self) { n in Button(subscriptionNodeLabel(n)) { add(n) }.disabled(entry.nodes.contains(n)) }
                        }
                    }
                    if !looseNodes.isEmpty {
                        Section(L("其他节点")) { ForEach(looseNodes, id: \.self) { n in Button(subscriptionNodeLabel(n)) { add(n) }.disabled(entry.nodes.contains(n)) } }
                    }
                } label: { Label("加入单个节点", systemImage: "circle.hexagongrid") }.menuStyle(.button).fixedSize()
                Spacer()
                if !entry.nodes.isEmpty {
                    Button(L("用它们的出口填写")) { Task { await measureAll(entry.nodes) } }
                        .buttonStyle(.plain).font(DS.caption).foregroundStyle(DS.accent)
                        .disabled(measuring != nil || core.state != .running)
                        .help(L("实测这些节点的出口，加入允许的出口 IP"))
                }
            }
            .padding(.vertical, 8)
            Text("加入策略组时，跟随组内成员和当前选中的节点；组里不能含有 DIRECT").font(DS.caption).foregroundStyle(DS.ink3).padding(.bottom, 8)
        }
        .padding(.horizontal, 12)
        .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.top, 2)
    }

    private func add(_ name: String) { if !entry.nodes.contains(name) { entry.nodes.append(name) } }
    private func move(_ index: Int, by step: Int) {
        let target = index + step
        guard entry.nodes.indices.contains(target) else { return }
        entry.nodes.swapAt(index, target)
    }

    private func choice(selected: Bool, icon: String, title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(selected ? DS.accent : DS.ink2)
                    Text(L(title)).font(DS.labelStrong).foregroundStyle(DS.ink)
                    Spacer()
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle").foregroundStyle(selected ? DS.accent : DS.ink3)
                }
                Text(L(detail)).font(DS.caption).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .background(selected ? DS.accentWash : DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? DS.accent.opacity(0.45) : DS.hairline, lineWidth: selected ? 1 : 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Coverage

    private var coverageSection: some View {
        group("保护对象", hint: "应用的全部连接（含辅助进程）和这些域名（含子域名）都受守护") {
            VStack(alignment: .leading, spacing: 0) {
                let apps = GuardApps(entry.apps)
                ForEach(apps.installed) { app in
                    HStack(spacing: 10) {
                        if let url = app.url { Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 22, height: 22) }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: app.name).font(DS.small)
                            Text(app.id).font(DS.caption).foregroundStyle(DS.ink3)
                        }
                        Spacer()
                        Button { entry.apps.removeAll { $0 == app.id } } label: { Image(systemName: "minus.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(DS.ink3).help(L("移除"))
                    }
                    .padding(.vertical, 7)
                    Divider().opacity(0.4)
                }
                if !apps.missing.isEmpty {
                    // Other editions of the same app a preset lists, not installed here: matched if they ever are.
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(L(apps.installed.isEmpty ? "本机未安装：" : "也匹配未安装的版本：")).font(DS.caption).foregroundStyle(DS.ink3)
                        FlowLayout(spacing: 6) {
                            ForEach(apps.missing, id: \.self) { id in
                                HStack(spacing: 3) {
                                    Text(id).font(DS.caption).foregroundStyle(DS.ink3)
                                    Button { entry.apps.removeAll { $0 == id } } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                                        .buttonStyle(.plain).foregroundStyle(DS.ink3).help(L("移除"))
                                }
                            }
                        }
                    }
                    .padding(.vertical, 8)
                    Divider().opacity(0.4)
                }
                HStack(spacing: 8) {
                    Menu {
                        ForEach(GuardableApp.running().filter { !entry.apps.contains($0.bundleID) }) { app in
                            Button(app.name) { entry.apps.append(app.bundleID) }
                        }
                    } label: { Label("添加正在运行的应用", systemImage: "app.badge") }.menuStyle(.button).fixedSize()
                    Button { chooseApp() } label: { Label("选择其他应用…", systemImage: "plus") }.glassButton()
                    Spacer()
                }
                .padding(.vertical, 8)
            }
            .padding(.horizontal, 12)
            .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                if !entry.domains.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(entry.domains, id: \.self) { domain in
                            HStack(spacing: 4) {
                                Text(domain).font(DS.code).lineLimit(1)
                                Button { entry.domains.removeAll { $0 == domain } } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                                    .buttonStyle(.plain).foregroundStyle(DS.ink3).help(L("移除"))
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
            }
            .padding(12)
            .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if entry.name != "mail" {
                // Mail and Safari content is one guard of its own; this only shows it and offers it,
                // so two cards never quietly overwrite each other's exits.
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "envelope").font(.system(size: 13, weight: .medium)).foregroundStyle(DS.ink2).frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("邮件与 Safari 网页内容").font(DS.small)
                        Text(L(guardsMail ? "已由单独的卡片守护，出口在那张卡片里设置"
                               : includeMail ? "保存后添加，先使用这里的出口，之后在它自己的卡片里修改"
                               : "邮件里的跟踪像素、图片和链接也可能暴露真实 IP，可以单独守护"))
                            .font(DS.caption).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if !guardsMail {
                        Button(L(includeMail ? "撤销" : "一并添加")) { includeMail.toggle() }.glassButton()
                    }
                }
                .padding(12)
                .background(DS.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let id = Bundle(url: url)?.bundleIdentifier?.lowercased(), !entry.apps.contains(id) { entry.apps.append(id) }
        }
    }

    // MARK: Advanced

    private var advancedSection: some View {
        DisclosureGroup(isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 14) {
                field("检测地址", hint: "返回访问者 IP 的 https 地址；用服务自己的接入点最准确，留空使用 ipify") {
                    TextField(EgressGuardSettings.defaultProbe, text: $probeText).textFieldStyle(.roundedBorder).font(DS.code)
                }
                field("应用端口", hint: "只守护应用发往这些端口的连接，如 80, 443；留空表示全部端口。域名不受此限") {
                    TextField(L("全部端口"), text: $portsText).textFieldStyle(.roundedBorder).font(DS.code)
                }
                Toggle(isOn: $entry.udp) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许 UDP（QUIC、语音通话）").font(DS.small)
                        Text("默认拦截 UDP，应用会改用 TCP。只在节点的 UDP 出口与 TCP 相同时开启").font(DS.caption).foregroundStyle(DS.ink3)
                    }
                }.toggleStyle(.switch).controlSize(.small).tint(DS.accent)
            }
            .padding(.top, 10)
        } label: { Text("高级").font(DS.smallStrong).foregroundStyle(DS.ink2) }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 10) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle").font(DS.small).foregroundStyle(DS.warn).lineLimit(2)
            }
            Spacer()
            Button("取消", action: cancel).glassButton().keyboardShortcut(.cancelAction)
            Button(isNew ? "添加" : "保存") { save(result, entry.name != "mail" && !guardsMail && includeMail ? true : nil) }
                .glassButton(prominent: true).keyboardShortcut(.defaultAction).disabled(problem != nil)
        }
        .padding(.horizontal, DS.gutter).padding(.vertical, 14)
    }

    private var result: EgressGuardSettings.Entry {
        var e = entry
        if let pending = normalisedExit { e.expect.append(pending) }
        if let pending = normalisedDomain { e.domains.append(pending) }
        // Watch mode needs no policy or nodes: the rules choose; the core checks what they chose.
        e.policy = ""
        if !e.route { e.nodes = [] }
        let probe = probeText.trimmingCharacters(in: .whitespaces)
        e.probe = probe.isEmpty ? nil : probe
        e.ports = portsText.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Int($0) }
        return e
    }

    private var problem: String? {
        let r = result
        if r.name.isEmpty || r.name.contains(where: { !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) { return L("名称只能包含字母、数字、短横线和下划线") }
        if isNew, existing.contains(r.name) { return L("已有同名的出口守护") }
        if r.expect.isEmpty { return L("请添加至少一个允许的出口 IP") }
        if r.route, r.nodes.isEmpty { return L("固定出口节点需要至少加入一个策略组或节点") }
        if r.apps.isEmpty && r.domains.isEmpty { return L("至少添加一个应用或域名") }
        if let probe = r.probe, !probe.hasPrefix("https://") { return L("检测地址必须是 https 地址") }
        let portItems = portsText.split(whereSeparator: { $0 == "," || $0 == " " })
        if portItems.contains(where: { Int($0).map { !(1...65535).contains($0) } ?? true }) { return L("端口必须是 1–65535 的数字") }
        if !r.ports.isEmpty, r.apps.isEmpty { return L("端口只限定应用，请先添加应用") }
        return nil
    }

    // MARK: Parts

    private func group<Content: View>(_ title: String, hint: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L(title)).font(DS.labelStrong)
                if let hint { Text(L(hint)).font(DS.caption).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true) }
            }
            content()
        }
    }

    private func field<Content: View>(_ title: String, hint: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L(title)).font(DS.smallStrong)
            content()
            Text(L(hint)).font(DS.caption).foregroundStyle(DS.ink3).fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension EgressGuardSettings {
    static let defaultProbe = "https://api.ipify.org/?format=json"

    /// An IPv4 or IPv6 address, optionally with a prefix length (never /0).
    static func isAddressOrRange(_ text: String) -> Bool {
        let parts = text.split(separator: "/", maxSplits: 1).map(String.init)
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
        let parts = range.split(separator: "/", maxSplits: 1).map(String.init)
        guard let base = parts.first, let a = bytes(address), let b = bytes(base), a.count == b.count else { return false }
        let bits = parts.count == 2 ? Int(parts[1]) ?? a.count * 8 : a.count * 8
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
