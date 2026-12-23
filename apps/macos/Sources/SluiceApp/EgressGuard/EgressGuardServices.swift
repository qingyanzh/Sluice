import AppKit
import SluiceMenuKit
import SwiftUI

/// The guard page's services as one list under shared column titles (`RowColumns`): the service,
/// how its traffic is routed, its exit now, what was blocked, and its state. Selecting a row
/// shows its detail in the window's inspector (`GuardInspectorPane`), as the nodes and policy
/// pages do.
struct GuardServicesList: View {
    let core: Core
    let entries: [EgressGuardSettings.Entry]
    @Binding var selected: String?
    let edit: (EgressGuardSettings.Entry) -> Void
    let remove: (EgressGuardSettings.Entry) -> Void
    @ObservedObject private var state = EgressGuardState.shared

    /// The route goes under the service's name instead of its own column. The page's word, known
    /// from the first frame: measuring itself, the list drew the wide columns and then folded them.
    @Environment(\.pageNarrow) private var folded
    @FocusState private var focused: String?
    private var columns: [RowColumns.Column] {
        folded ? [.flex(1.3), .flex(1.3), .fixed(48), .flex(1.1)] : [.flex(1.2), .flex(0.7), .flex(1.3), .fixed(48), .flex(1.1)]
    }

    var body: some View {
        RowColumns(columns: columns) {
            Text("服务")
            if !folded { Text("方式") }
            Text("出口")
            Text("已拦截").frame(maxWidth: .infinity, alignment: .trailing)
            Text("状态")
        }
        .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
        .accessibilityHidden(true)
        ForEach(entries) { entry in row(entry) }
    }

    private func row(_ entry: EgressGuardSettings.Entry) -> some View {
        let status = state.status?.status(of: entry.name)
        let isSelected = selected == entry.name
        let route = Text(entry.route ? L("指定出口") : L("遵循规则")).foregroundStyle(DS.ink2).lineLimit(1)
        let exit = Self.exit(entry, core: core)
        // Refused and held both count (`GuardStatus.Guard.refusals`); the help says how many were held.
        let stopped = status.map { Int(clamping: $0.refusals) } ?? 0
        return RowColumns(columns: columns) {
            HStack(spacing: DS.inline) {
                GuardIcon(entry: entry, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L(entry.title)).font(DS.bodyStrong).lineLimit(1).truncationMode(.tail)
                    if folded { route.font(DS.footnote) }
                }
            }
            if !folded { route }
            // The node's name gives way first; "等 N 个" always shows whole.
            HStack(spacing: 4) {
                Text(exit.name).lineLimit(1).truncationMode(.tail).foregroundStyle(exit.known ? DS.ink : DS.ink2)
                if let more = exit.more { Text(more).foregroundStyle(DS.ink2).fixedSize() }
            }
            .appHelp(Self.routeHelp(entry, core: core))
            Text(stopped > 0 ? DisplayFormat.count(stopped) : DisplayFormat.none)
                .font(DS.bodyStrong).monospacedDigit().foregroundStyle(stopped > 0 ? DS.ink : DS.inkFaint)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .appHelp(status.flatMap { GuardStatus.heldDetail($0.held) } ?? "")
            GuardServiceDetail.badge(status, core: core, state: state)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        // The selection as it is when the click ends, not as the row was drawn: the click's
        // mouse-down focused the row, and focus used to select it, so the tap then took the
        // selection away again; the inspector flashed and stayed only for a press held past the
        // tap.
        .onTapGesture { selected = selected == entry.name ? nil : entry.name; focused = entry.name }
        // A list for the keyboard too: Tab reaches it, the arrows move the selection, ↩ edits and ⌫
        // removes what is chosen. `.edit`: a click gives it the keyboard whatever the system's
        // 键盘导航 setting, as a table's.
        .focusable(interactions: .edit).focused($focused, equals: entry.name).focusEffectDisabled()
        // Only focus from the keyboard (Tab) selects; a click selects through the tap alone.
        .onChange(of: focused) { _, now in
            if now == entry.name, selected == nil, Self.focusFromKeyboard(NSApp.currentEvent?.type) { selected = entry.name }
        }
        .onKeyPress(.upArrow) { move(-1, from: entry) }
        .onKeyPress(.downArrow) { move(1, from: entry) }
        .onKeyPress(.space) { selected = selected == entry.name ? nil : entry.name; return .handled }
        .onKeyPress(.return) { run(.edit, on: entry) }
        // The ⌫ key sends U+007F; `.delete` alone is U+0008 and never came.
        .onKeyPress(keys: [.delete, "\u{7F}", .deleteForward], phases: .down) { _ in run(.removeGuard, on: entry) }
        // The form's rows take no row background: the selection is drawn behind the row, in the
        // system's colour for a selection whose list is not focused.
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: DS.controlRadius, style: .continuous)
                    .fill(Color(nsColor: .unemphasizedSelectedContentBackgroundColor))
                    .padding(.horizontal, -8).padding(.vertical, -4)
            }
        }
        .contextMenu { ContextCommands(Self.rowMenu, commands(entry)) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
        // A tap gesture is not pressed by VoiceOver once the row is one element.
        .accessibilityAction { selected = selected == entry.name ? nil : entry.name }
    }

    /// A key's command on the service chosen; the focused row may be one a second click let go.
    private func run(_ command: AppCommand, on entry: EgressGuardSettings.Entry) -> KeyPress.Result {
        guard selected == entry.name, let action = commands(entry)[command] else { return .ignored }
        if action.enabled { action.perform() }
        return .handled
    }

    private func move(_ step: Int, from entry: EgressGuardSettings.Entry) -> KeyPress.Result {
        guard let next = Self.neighbour(of: entry.name, step: step, in: entries.map(\.name)) else { return .ignored }
        selected = next; focused = next
        return .handled
    }
    /// Whether a focus change came from the keyboard: a click's focus must not select, or the
    /// tap that follows it reads the row as selected and clears it.
    static func focusFromKeyboard(_ event: NSEvent.EventType?) -> Bool { event == .keyDown }
    /// The service `step` rows away; nil past either end.
    static func neighbour(of name: String, step: Int, in names: [String]) -> String? {
        guard let index = names.firstIndex(of: name), names.indices.contains(index + step) else { return nil }
        return names[index + step]
    }

    static let rowMenu: [CommandEntry] = [.command(.checkService), .command(.edit), .separator, .command(.copyAllowedExits), .separator, .command(.removeGuard)]

    /// A service's commands: its right-click menu and its inspector buttons are this one set.
    @MainActor func commands(_ entry: EgressGuardSettings.Entry) -> CommandSet {
        var set = CommandSet()
        set.set(.checkService, enabled: core.state == .running && !state.checking) { Task { await core.checkGuardNow(entry.name) } }
        set.set(.edit, enabled: core.canChangeProfile) { edit(entry) }
        set.set(.copyAllowedExits, enabled: !entry.expect.isEmpty) { copyText(entry.expect.joined(separator: "\n")) }
        // The page's own alert confirms the removal (移除后按普通规则转发，可能直连).
        set.set(.removeGuard, enabled: core.canChangeProfile, confirm: .sheet) { remove(entry) }
        return set
    }

    /// The exit the service's traffic takes now: the specified node (or the first and how many),
    /// or, following the rules, the node its policy group has selected.
    static func exit(_ entry: EgressGuardSettings.Entry, core: Core) -> (name: String, more: String?, known: Bool) {
        if entry.route {
            guard let first = entry.nodes.first else { return (L("未设置"), nil, false) }
            return (subscriptionShortLabel(first), entry.nodes.count > 1 ? L("等 \(entry.nodes.count) 个") : nil, true)
        }
        guard let facts = core.groupFacts(named: entry.policy), !facts.selected.isEmpty else {
            return (entry.policy.isEmpty ? DisplayFormat.none : subscriptionShortLabel(entry.policy), nil, false)
        }
        return (facts.current, L("· 当前"), true)
    }

    /// The group by the policy page's name (`PolicyGroupFacts.title`), never its reference.
    static func routeHelp(_ entry: EgressGuardSettings.Entry, core: Core) -> String {
        entry.route ? entry.nodes.map(subscriptionNodeLabel).joined(separator: "\n")
            : (entry.policy.isEmpty ? "" : L("策略组 \(core.groupFacts(named: entry.policy)?.title ?? subscriptionShortLabel(entry.policy))"))
    }
}

/// What the inspector shows: the selected service, and the page's commands on it.
@Observable @MainActor final class GuardInspection {
    var name: String?
    @ObservationIgnored var edit: (EgressGuardSettings.Entry) -> Void = { _ in }
    @ObservationIgnored var remove: (EgressGuardSettings.Entry) -> Void = { _ in }
}

/// The guard page's inspector: the selected service's detail, or what to do to see one.
struct GuardInspectorPane: View {
    @Environment(Core.self) private var core
    let model: GuardInspection

    var body: some View {
        if let name = model.name, let entry = core.guardSettings.entries.first(where: { $0.name == name }) {
            Form { GuardServiceDetail(core: core, entry: entry, edit: model.edit, remove: model.remove) }
                .formStyle(.cards)
        } else if core.guardSettings.entries.isEmpty {
            // The page's own empty state says what to do (two empty states side by side).
            Color.clear
        } else {
            EmptyState.noSelection("未选择服务", detail: "选择服务以查看出口检测与最近拦截")
        }
    }
}

/// One guarded service in full: its name and route, the nodes' checks (problems first), the
/// allowed exits and which nodes are in each, a dual-stack fix, how it handles UDP and ECH,
/// what it refused lately, what it covers, and its commands.
struct GuardServiceDetail: View {
    let core: Core
    let entry: EgressGuardSettings.Entry
    let edit: (EgressGuardSettings.Entry) -> Void
    let remove: (EgressGuardSettings.Entry) -> Void
    @ObservedObject private var state = EgressGuardState.shared
    @PrivacySetting private var privacy
    @State private var allExits = false
    @State private var allNodes = false

    static let collapsed = 4

    init(core: Core, entry: EgressGuardSettings.Entry, edit: @escaping (EgressGuardSettings.Entry) -> Void,
         remove: @escaping (EgressGuardSettings.Entry) -> Void) {
        self.core = core; self.entry = entry; self.edit = edit; self.remove = remove
    }

    var body: some View {
        let status = state.status?.status(of: entry.name)
        let nodes = Self.ordered(status?.nodes ?? [], current: currentNode)
        Section {
            HStack(spacing: DS.inline) {
                GuardIcon(entry: entry, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: L(entry.title)).font(DS.heading).lineLimit(1)
                    Text(EgressGuardView.routeSummary(entry)).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
                }
                Spacer(minLength: DS.inline)
                Self.badge(status, core: core, state: state)
            }
        }
        if core.state == .running, let node = status?.nodes.first(where: { $0.isProblem && $0.dualStack }), let dual = node.dualStackExit {
            Section { dualStackNotice(node: node.node, dual: dual) }
        }
        Section {
            let shown = allNodes ? nodes : Array(nodes.prefix(Self.collapsed))
            if nodes.isEmpty {
                Text(core.state != .running ? L("Sluice 运行后检测") : L("暂无可检测节点")).foregroundStyle(DS.ink2)
            }
            ForEach(shown) { node in nodeRow(node) }
            if nodes.count > Self.collapsed {
                Button(allNodes ? L("收起") : L("显示其余 \(nodes.count - Self.collapsed) 个节点")) {
                    withMotion(DS.spring) { allNodes.toggle() }
                }
            }
        } header: {
            HStack {
                Text("出口检测")
                Spacer()
                let passed = nodes.filter(\.allowed).count
                if !nodes.isEmpty { Text(L("\(passed) / \(nodes.count) 已验证")).monospacedDigit().foregroundStyle(DS.ink2) }
                PrivacyEyeButton(kind: .exitIP)
            }
        }
        Section {
            if entry.expect.isEmpty {
                Text("未设置，无法验证出口").foregroundStyle(DS.ink2)
            }
            let shown = allExits ? entry.expect : Array(entry.expect.prefix(Self.collapsed))
            ForEach(shown, id: \.self) { range in exitRow(range, nodes: status?.nodes ?? []) }
            if entry.expect.count > Self.collapsed {
                Button(allExits ? L("收起") : L("显示其余 \(entry.expect.count - Self.collapsed) 个出口")) {
                    withMotion(DS.spring) { allExits.toggle() }
                }
            }
        } header: {
            HStack {
                Text("允许的出口")
                Spacer()
                Text(L(entry.exitFamily == "ipv4" ? "仅 IPv4" : entry.exitFamily == "ipv6" ? "仅 IPv6" : "IPv4 与 IPv6")).foregroundStyle(DS.ink2)
            }
        }
        Section {
            let recent = status?.recent ?? []
            LabeledContent("最近拦截") {
                Text(core.state != .running ? L("Sluice 运行后显示")
                     : recent.isEmpty && (status?.refusals ?? 0) == 0 ? L("暂无被拦截的请求")
                     : String(format: L("共 %@ 次"), DisplayFormat.count(Int(clamping: status?.refusals ?? 0))))
                    .monospacedDigit()
            }
            if core.state == .running, let held = status.flatMap({ GuardStatus.heldDetail($0.held, total: $0.refusals) }) {
                Text(held).font(DS.footnote).foregroundStyle(DS.ink2)
            }
            if !recent.isEmpty || core.networkVerdict.networkDown {
                BlockFeed(blocks: recent, running: core.state == .running, network: core.networkVerdict)
            }
        }
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("协议与隐私")
                GuardProtocolSummary(mode: entry.udpMode, nodes: status?.nodes ?? [], ech: echSummary, alignment: .leading)
                    .font(DS.footnote).foregroundStyle(DS.ink2)
            }
            let apps = GuardApps(entry.apps)
            let signed = entry.teams.map { L("\(GuardApps.teamVendors[$0] ?? $0) 签名的所有程序") }
            LabeledContent("覆盖") { Text(L("\(apps.count) 个已安装应用 · \(entry.domains.count) 个域名")).monospacedDigit() }
                .appHelp((apps.installed.map { $0.parts.isEmpty ? $0.name : "\($0.name)（含\($0.parts.joined(separator: "、"))）" }
                          + apps.tools.map(\.name) + signed + entry.domains).joined(separator: "\n"))
            HStack(spacing: DS.inline) {
                Button("检测") { Task { await core.checkGuardNow(entry.name) } }
                    .disabled(core.state != .running || state.checking)
                Button("编辑…") { edit(entry) }.disabled(!core.canChangeProfile)
                Spacer()
                Button("移除", role: .destructive) { remove(entry) }.disabled(!core.canChangeProfile)
            }
        }
    }

    /// The node the service's traffic takes now, when following the rules (its group's choice).
    private var currentNode: String? {
        guard !entry.route else { return nil }
        return core.guardCurrentNode(policy: entry.policy)
    }

    /// Problems first, then the node in use, then the rest in the core's order.
    static func ordered(_ nodes: [GuardStatus.Node], current: String?) -> [GuardStatus.Node] {
        func rank(_ node: GuardStatus.Node) -> Int { node.isProblem ? 0 : node.node == current ? 1 : node.state == "failed" ? 2 : 3 }
        return nodes.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    /// A node and its check: the exit addresses and the verdict in words, the colour on the
    /// words only when it is an exception.
    private func nodeRow(_ node: GuardStatus.Node) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 2) {
                if !node.ips.isEmpty {
                    Text(verbatim: node.ips.map(privacy.exitIP).joined(separator: "  ")).font(DS.code).monospacedDigit().textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text(node.checking ? node.verdict.word : node.error.map { node.verdict.word + " · " + L($0) } ?? node.verdict.word)
                    .font(DS.footnote)
                    .foregroundStyle(node.verdict.ink)
                    .lineLimit(1).truncationMode(.tail).appHelp(node.error.map { L($0) } ?? "")
            }
        } label: {
            Text(verbatim: subscriptionShortLabel(node.node) + (node.node == currentNode ? L(" · 当前") : ""))
                .lineLimit(1).truncationMode(.middle).appHelp(subscriptionNodeLabel(node.node))
        }
    }

    /// One allowed exit and the nodes whose checked exit is in it right now.
    private func exitRow(_ range: String, nodes: [GuardStatus.Node]) -> some View {
        let matching = nodes.filter { node in node.allowed && node.ips.contains { EgressGuardSettings.range(range, contains: $0) } }
        return LabeledContent {
            Text(matching.isEmpty ? L(core.state != .running ? "Sluice 运行后检测" : state.statusError != nil ? "状态读取失败" : state.checking || nodes.contains(where: \.checking) ? "检测中" : "暂无已验证节点")
                 : matching.map { subscriptionShortLabel($0.node) }.joined(separator: "、"))
                .font(DS.footnote).foregroundStyle(matching.isEmpty ? DS.inkFaint : DS.ink2).lineLimit(1).truncationMode(.tail)
                .appHelp(matching.map { subscriptionNodeLabel($0.node) }.joined(separator: "\n"))
        } label: {
            // A single address (what the exit finder adds) is an exit IP: masked while hidden. Whole
            // on one line, the nodes beside it giving way (it broke as “…116/3” over “2”).
            Text(verbatim: privacy.exitRange(range)).font(DS.code).monospacedDigit().textSelection(.enabled)
                .lineLimit(1).fixedSize().layoutPriority(1)
        }
    }

    /// A node whose server left over the address family not allowed: why, and the two fixes.
    private func dualStackNotice(node: String, dual: DualStackExit) -> some View {
        FormNotice(verdict: .attention, icon: "network", title: dual.title(node), detail: dual.detail(privacy)) {
            Button(dual.forceLabel) { Task { await core.forceExitFamily(guard: entry.name, family: dual.wanted) } }
                .disabled(!core.canChangeProfile)
                .appHelp(L("经节点解析目标域名，仅以该版本的 IP 交由节点连接"))
            if let label = dual.allowLabel, let range = dual.other, !entry.expect.contains(range) {
                Button(label) { Task { await core.allowExit(guard: entry.name, range: range) } }
                    .disabled(!core.canChangeProfile)
                    .appHelp(L("将 \(privacy.exitIP(range)) 加入允许的出口，目标服务将看到该地址"))
            }
        }
    }

    private var echSummary: String {
        guard core.state == .running, let privacy = state.status?.privacy else { return L("Sluice 运行后显示 ECH 策略") }
        return GuardPrivacyText.ech(privacy.ech)
    }

    /// The service's state in words, its colour on the dot only.
    @MainActor static func badge(_ status: GuardStatus.Guard?, core: Core, state: EgressGuardState) -> some View {
        let guarded = core.guardState(status, guards: state)
        return HStack(spacing: 4) {
            if guarded.verdict != .neutral {
                Image(systemName: guarded.verdict.mark).font(DS.statLabel).foregroundStyle(guarded.verdict.fill).accessibilityHidden(true)
            }
            Text(verbatim: guarded.word).foregroundStyle(guarded.verdict == .neutral ? DS.ink2 : DS.ink).lineLimit(1)
        }
        .appHelp(([guarded.consequence] + (status?.nodes.compactMap { node in node.error.map { "\(subscriptionShortLabel(node.node)) · \($0)" } } ?? []))
            .compactMap { $0 }.joined(separator: "\n"))
    }
}
