import SluiceMenuKit
import SwiftUI

/// The activity page's exits (`ExitList`). `ExitFlowTracker` decides what is listed, once a second
/// (not while drawing); this view feeds it and holds the page's choices.
struct ActivityExitFlowSection: View {
    @Environment(Core.self) private var core
    @Environment(\.pageActive) private var pageActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var guardState = EgressGuardState.shared
    @Binding var selection: ActivitySelection?
    /// The tracker and the model it last built, shared with the inspector.
    let inspection: ActivityInspection
    var stats: TrafficStats?
    /// The page's search.
    var filter = ""
    /// False: draw `inspection` as given, without reading the core (`ActivityView.live`).
    var live = true
    @AppStorage("activity.flow.mode") private var modeRaw = ExitFlowModel.Mode.automatic.rawValue
    @AppStorage("activity.flow.pinned") private var pinnedRaw = ""
    @AppStorage("activity.flow.hidden") private var hiddenRaw = ""

    var body: some View {
        let model = inspection.model
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if model.apps.isEmpty && model.exits.isEmpty {
                    // Nothing to draw yet: one line, not an empty diagram.
                    Text(emptyText)
                        .font(DS.body).foregroundStyle(DS.ink2)
                        .frame(maxWidth: .infinity, minHeight: 64)
                } else {
                    ExitList(model: model, stats: stats, selection: $selection, filter: filter) { core.showPanel(.active) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Esc clears the selection and the inspector goes back to this Mac, by the one rule
        // the table pages use (`escapeClearsSelection`: wherever the focus is in the window; not
        // while text is edited, a sheet or the command palette is up, or the page is hidden).
        .escapeClearsSelection(selection != nil) { selection = nil }
        // Once a second while the page shows; at once when the person changes what is shown.
        .task(id: pageActive) {
            // The choices as they are when the page shows (no first second drawn with defaults).
            inspection.display = (ExitFlowModel.Mode(rawValue: modeRaw) ?? .automatic, Self.set(pinnedRaw), Self.set(hiddenRaw))
            while live, pageActive, !Task.isCancelled {
                refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onChange(of: pageActive) { _, active in if !active, live { inspection.pause() } }
        // The choices go to the inspection (the loop reads them there) and take effect at once.
        .onChange(of: [modeRaw, pinnedRaw, hiddenRaw], initial: true) {
            inspection.display = (ExitFlowModel.Mode(rawValue: modeRaw) ?? .automatic, Self.set(pinnedRaw), Self.set(hiddenRaw))
            if live { refresh() }
        }
    }

    /// Reads only references (core, the guard's state, the inspection, the selection's binding):
    /// it is called from a task that keeps the view value it started with.
    private func refresh() {
        let display = inspection.display
        let selected: String? = if case .app(let id)? = selection { id } else { nil }
        var input = ExitFlowTracker.Input.live(core: core, guardStatus: guardState.status,
                                               mode: display.mode, pinned: display.pinned, hidden: display.hidden)
        input.selected = selected
        // While the network is unproven or down no new target joins (its failures say nothing
        // about the target); the rows already shown fade by the hold rule.
        let failing = ActivityFacts.failingNow(core.connections, running: core.state == .running,
                                               networkWorks: core.networkVerdict.networkWorks, now: input.now)
        inspection.update(input, failing: failing, animated: !reduceMotion)
        // K3 at each look: a service just added, or one whose route now leads elsewhere (no request
        // otherwise; `ServiceChecks.due`).
        Task { await core.checkServices(.look) }
        // A selection the tracker no longer knows (quiet past the minute, or gone): back to this Mac.
        let model = inspection.model
        switch selection {
        case .app(let id)? where model.rates[id] == nil && !model.apps.contains(where: { $0.id == id }): selection = nil
        case .exit(let id)? where !model.exits.contains(where: { $0.id == id }) && model.uses[id] == nil: selection = nil
        default: break
        }
    }

    private var emptyText: String {
        core.state == .starting ? L("正在启动…") : core.state == .running ? L("暂无联网的应用") : L("Sluice 运行后显示应用及其出口")
    }

    static func set(_ raw: String) -> Set<String> { Set(raw.split(separator: "\n").map(String.init)) }
    static func toggle(_ app: String, in raw: inout String) {
        var set = set(raw)
        if set.contains(app) { set.remove(app) } else { set.insert(app) }
        raw = set.sorted().joined(separator: "\n")
    }
}

/// An app as the exit list and the inspector name it.
enum ExitApp {
    static func name(_ app: ExitFlowModel.App) -> String {
        app.folded > 0 ? Localization.count("其他 %lld 个", app.folded)
            : app.id == ExitFlowModel.unknownApp ? L("未知应用") : AppNames.display(app.id)
    }
}

/// One way to write a rate on this page: the larger direction with its arrow ("↓ 1.3 MB/s",
/// "↑ 384 KB/s" for an app that only uploads), "无流量" when there is none either way.
func flowReading(_ down: UInt64, _ up: UInt64) -> String {
    // No reading is “—”: “无流量” on every quiet row said the same words seven times on one
    // page.
    if down == 0 && up == 0 { return DisplayFormat.none }
    return unbroken(down >= up ? "↓ " + DisplayFormat.rate(Double(down)) : "↑ " + DisplayFormat.rate(Double(up)))
}

/// One reading kept on one line ("↑ 377.2 MB" never splits before "MB"): its spaces made
/// non-breaking, so a narrow column wraps between readings, not inside one. The way to keep a
/// reading whole without fixing the column's width to it (a fixed width widened the inspector).
func unbroken(_ text: String) -> String { text.replacingOccurrences(of: " ", with: "\u{00A0}") }

/// Readings joined by " · ", each kept whole: a narrow column breaks only at the dots.
func readingLine(_ parts: [String?]) -> String { parts.compactMap { $0 }.map(unbroken).joined(separator: " · ") }

/// What the pages say of an exit: where it is, its part, its route, what is out of the ordinary.
enum ExitReading {
    /// The node's own name without a leading flag ("🇭🇰 香港 01" → "香港 01"): the flag is drawn apart.
    static func nodeName(_ exit: ExitFlowModel.Exit) -> String {
        ExitInspector.withoutFlag(exit.name.isEmpty ? subscriptionShortLabel(exit.node) : exit.name)
    }
    /// Where the exit is: the region ("香港"), or the node's name where none is known.
    static func title(_ exit: ExitFlowModel.Exit) -> String {
        switch exit.kind {
        case .direct: L("直连")
        case .folded(let n): Localization.count("其他 %lld 个出口", n)
        default: region(exit).map(NodeRegionFilter.name) ?? nodeName(exit)
        }
    }
    static func region(_ exit: ExitFlowModel.Exit) -> String? {
        switch exit.kind {
        case .direct, .folded: nil
        default: NodeRegion.code(for: exit.name.isEmpty ? subscriptionShortLabel(exit.node) : exit.name)
        }
    }
    /// The card's tag, also the inspector header's: the guard's verdict, or 默认.
    static func tag(_ exit: ExitFlowModel.Exit) -> (String, Color)? {
        switch exit.kind {
        // The guard's state in the words every page uses (`Exit.guardWord`): only an exception
        // takes its verdict colour; 已核实 is neutral like the role tags.
        case .guarded:
            exit.guardWord.map { state in
                (String(format: L("守护 · %@"), state.word),
                 state.verdict == .problem || state.verdict == .attention ? state.verdict.color : DS.ink2)
            }
        case .default: (L("默认"), DS.ink2)
        case .direct: exit.isDefault ? (L("默认"), DS.ink2) : nil
        case .policy, .folded: nil
        }
    }
    /// "策略组 › 节点"; the node alone when no group is known, "默认 · " first when the
    /// default route takes a guarded exit.
    static func route(_ exit: ExitFlowModel.Exit) -> String? {
        let base: String? = switch exit.kind {
        case .direct: nil
        case .folded: L("流量较小的出口")
        default:
            // The group and the node, once when they share a name ("JP Manual", not "JP Manual › JP Manual").
            region(exit) == nil ? exit.group.map(subscriptionShortLabel)
                : [exit.group.map(subscriptionShortLabel), nodeName(exit)].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                    .map(unbroken)
                    .joined(separator: " › ")
        }
        if exit.isDefault, case .guarded = exit.kind { return [L("默认"), base].compactMap { $0 }.joined(separator: " · ") }
        return base
    }
    /// The refusals since the core started, said once here; the records are in the inspector.
    static func refusals(_ exit: ExitFlowModel.Exit) -> String? {
        exit.blockedTotal > 0 ? String(format: L("本次拦截 %lld 次"), Int(clamping: exit.blockedTotal)) : nil
    }
    static func help(_ exit: ExitFlowModel.Exit) -> String {
        var lines = [title(exit)]
        if case .folded = exit.kind {
            lines.append(exit.foldedIDs.prefix(8).map { subscriptionShortLabel($0) }.joined(separator: L("、")))
        }
        if let consequence = exit.guardWord?.consequence { lines.append(consequence) }
        // The guard's word is in its consequence above; the rest of what the row only names.
        lines += told(exit).filter { $0.text != exit.guardWord?.word && $0.text != refusals(exit) }.map(\.text)
        if exit.blockedTotal > 0 { lines.append(String(format: L("本次拦截 %lld 次，原因与记录见检查器"), Int(clamping: exit.blockedTotal))) }
        lines.append(L("点按在检查器中查看详情"))
        return lines.joined(separator: "\n")
    }

    /// Line 1's tag: what the exit is to the user (默认, 守护, both), in neutral words; how the
    /// guard's check went is line 3's, never a coloured tag.
    static func role(_ exit: ExitFlowModel.Exit) -> String? {
        let guarded: Bool = if case .guarded = exit.kind { true } else { false }
        let isDefault: Bool = switch exit.kind {
        case .default: true
        case .direct: exit.isDefault
        case .guarded: exit.isDefault
        case .policy, .folded: false
        }
        // An exit already named 默认 does not say 默认 again (“默认 （默认）”).
        // A display decision on purpose: the same word is not shown twice in one line.
        let defaultWord = L("默认")
        let words = [isDefault && title(exit) != defaultWord ? defaultWord : nil, guarded ? L("守护") : nil].compactMap { $0 }
        return words.isEmpty ? nil : words.joined(separator: " · ")
    }
    /// Line 2: “策略组 › 节点 · 出口 IP” as one line, cut in the middle when it does not fit; the
    /// address masked while 出口 IP is hidden (`PrivacyDisplay`).
    static func place(_ exit: ExitFlowModel.Exit, privacy: PrivacyDisplay) -> String? {
        let route: String? = switch exit.kind {
        case .direct: nil
        case .folded: L("流量较小的出口")
        default:
            region(exit) == nil ? exit.group.map(subscriptionShortLabel)
                : [exit.group.map(subscriptionShortLabel), nodeName(exit)].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                    .joined(separator: " › ")
        }
        let line = [route, exit.ip.map(privacy.exitIP)].compactMap { $0 }.joined(separator: " · ")
        return line.isEmpty ? nil : line
    }
    /// The list's second line: “策略组 › 节点”; its part is the tag beside the name, and its
    /// address the inspector's.
    static func line(_ exit: ExitFlowModel.Exit) -> String {
        switch exit.kind {
        case .direct: return L("不经过代理节点")
        case .folded: return L("流量较小的出口")
        default:
            var plain = exit
            plain.isDefault = false
            return route(plain) ?? nodeName(exit)
        }
    }
    /// `line` where it adds to the name: an exit known only by its node's name is not named twice.
    static func subtitle(_ exit: ExitFlowModel.Exit) -> String? {
        let line = line(exit)
        // Compared with the same spaces: a route's are unbreakable, a title's are not.
        return unbroken(line) == unbroken(title(exit)) ? nil : line
    }
    /// The core's names for what this row stands for: its node, or every folded one.
    static func nodes(_ exit: ExitFlowModel.Exit) -> [String] {
        if case .folded = exit.kind { exit.foldedIDs } else { [exit.id] }
    }
    /// Where a node is, by its name alone (an app's main exit): the region, 直连, or the name.
    static func place(node: String, name: String?) -> String {
        if Outbound.isDirect(node) { return L("直连") }
        let name = name ?? subscriptionShortLabel(node)
        return NodeRegion.code(for: name).map(NodeRegionFilter.name) ?? ExitInspector.withoutFlag(name)
    }

    /// The page's search: an exit by where it is, its node or group, or an app leaving through it.
    static func matches(_ exit: ExitFlowModel.Exit, apps: [ExitFlowModel.App], filter: String) -> Bool {
        found(filter, in: [title(exit), line(exit), nodeName(exit)] + exit.foldedIDs.map { subscriptionShortLabel($0) } + apps.map(ExitApp.name))
    }
    static func found(_ filter: String, in words: [String]) -> Bool {
        let wanted = filter.trimmingCharacters(in: .whitespaces)
        return wanted.isEmpty || words.contains { $0.localizedStandardContains(wanted) }
    }
    static func spoken(_ exit: ExitFlowModel.Exit, privacy: PrivacyDisplay) -> String {
        ([title(exit), role(exit), place(exit, privacy: privacy), flowReading(exit.rateDown, exit.rateUp)]
            + exceptions(exit).map(\.0)).compactMap { $0 }.joined(separator: "，")
    }
    /// Line 3, only when something is out of the ordinary, in this order: the exit layer's
    /// reason, the guard's state (a check that could not run: attention; a wrong exit), the
    /// refusals, the node's real connections (K1), the services through it (K3).
    static func exceptions(_ exit: ExitFlowModel.Exit) -> [(String, Verdict)] { told(exit).map { ($0.text, $0.verdict) } }

    /// The same as words beside the exit's name, the worst first.
    static func flags(_ exit: ExitFlowModel.Exit) -> [(short: String, verdict: Verdict)] {
        told(exit).enumerated().sorted { ($0.element.verdict.weight, $0.offset) < ($1.element.verdict.weight, $1.offset) }
            .map { ($0.element.short, $0.element.verdict) }
    }

    private static func told(_ exit: ExitFlowModel.Exit) -> [(short: String, text: String, verdict: Verdict)] {
        var out: [(short: String, text: String, verdict: Verdict)] = []
        if let problem = exit.problem { out.append((problem, problem, .problem)) }
        // The guard's state whenever it is not verified, neutral words in grey (“守护 · 检测中”
        // before the first check), so it agrees with the desktop card, which reads the same
        // `Core.guardState`.
        if let state = exit.guardWord, state.verdict != .ok {
            out.append((state.word, state.word, state.verdict))
        }
        if let refusals = refusals(exit) { out.append((String(format: L("拦截 %lld 次"), Int(clamping: exit.blockedTotal)), refusals, .problem)) }
        // K1: the core judged this node's real connections attention or problem.
        if let quality = exit.quality?.exception(isDirect: exit.kind == .direct, exitFailed: exit.problem != nil) {
            out.append((L("质量异常"), quality.0, quality.1))
        }
        // K3: the services checked through this node that failed.
        if let services = ServiceCheckReading.exception(exit.services) { out.append((L("服务异常"), services.text, .problem)) }
        return out
    }

    /// The region's flag before the name (content): the node's own leading
    /// flag, or one from its name; nil where there is no region (direct, an unknown one).
    static func flag(_ exit: ExitFlowModel.Exit) -> String? {
        switch exit.kind {
        case .direct, .folded: nil
        default:
            NodeRegion.flag(for: exit.name.isEmpty ? subscriptionShortLabel(exit.node) : exit.name)
        }
    }

    /// An SF Symbol where there is no flag: direct
    /// is the app's direct symbol (`arrow.left.and.right`, as the outbound mode and the policy
    /// flow), a node of no known region a globe.
    static func symbol(_ exit: ExitFlowModel.Exit) -> String? {
        switch exit.kind {
        case .direct: Symbols.direct
        case .folded: nil
        default: flag(exit) == nil ? Symbols.unknownRegion : nil
        }
    }
}

/// What is selected in the exit flow; nil shows the default exit in the inspector.
enum ActivitySelection: Hashable {
    case app(String)
    case exit(String)
}

extension ExitFlowTracker.Input {
    /// When each node last had a connection attempt (opened, ended or failed), from the core's
    /// recent connections; DIRECT and REJECT are no node.
    static func attempts(_ connections: [Connection], now: Date) -> [String: Date] {
        var out: [String: Date] = [:]
        for c in connections where !Outbound.isDirect(c.outbound) && Outbound.leaves(c.outbound) {
            let at = Date(timeIntervalSince1970: Double(c.endMs ?? c.startMs) / 1000)
            guard now.timeIntervalSince(at) < ExitFlowTracker.leaveAfter else { continue }
            out[c.outbound] = max(out[c.outbound] ?? .distantPast, min(at, now))
        }
        return out
    }

    /// What the tracker reads each second: the open connections and those closed lately, the guard's
    /// status and the routing. The default exit is the configured route's, drawn even while the core
    /// is stopped.
    @MainActor static func live(core: Core, guardStatus: GuardStatus?, mode: ExitFlowModel.Mode,
                                pinned: Set<String>, hidden: Set<String>, now: Date = Date()) -> Self {
        let lookup = core.latencyLookup
        let guards = (guardStatus?.guards ?? []).map { g in
            ExitFlowModel.Guard(name: g.name, policy: g.policy,
                  // The node the group uses now; nothing while the group is not resolved yet (no catalog).
                  currentNode: lookup.leaf(g.policy).flatMap { $0 == g.policy ? nil : $0 },
                  exitIPs: Dictionary(g.nodes.map { ($0.node, $0.ips) }, uniquingKeysWith: { a, _ in a }),
                  // Judged only once checked: the core reports a node not checked yet as not allowed,
                  // which read as "出口不符" before the first check finished.
                  verdicts: Dictionary(g.nodes.map { ($0.node, $0.verdict) }, uniquingKeysWith: { a, _ in a }),
                  failed: Dictionary(g.nodes.filter { $0.verdict.kind == .failed }.map { ($0.node, $0.error) }, uniquingKeysWith: { a, _ in a }),
                  recent: g.recent.map { .init(app: $0.process, node: $0.node, time: $0.date, reason: $0.reason) },
                  total: g.refusals,
                  state: core.guardState(g, guards: EgressGuardState.shared))
        }
        // The core's exit layer, when it failed: on which node and why, in a few words.
        let verdict = core.networkVerdict
        let exitFailure = verdict.conclusion == .exitFailed ? verdict.evidence.first { $0.layer == .exit && $0.state == .failed } : nil
        let defaultNode = core.currentOutboundReference
        let policy = core.currentPolicyReference
        func connection(_ c: ActiveConnection) -> ExitFlowTracker.Connection {
            .init(id: c.id, app: c.process, policy: c.policy, chain: c.chain, outbound: c.outbound, up: c.up, down: c.down,
                  opened: Date(timeIntervalSince1970: Double(c.startMs) / 1000))
        }
        return Self(now: now, measuredAt: core.activeConnectionsAt,
                    connections: core.activeConnections.map(connection), closed: core.closedConnections.map(connection),
                    guards: guards,
                    defaultNode: defaultNode.isEmpty ? nil : defaultNode, defaultIP: core.publicIPAddresses[.ipv4]?.ip,
                    defaultGroup: policy.isEmpty || policy == "DIRECT" ? nil : policy,
                    names: Dictionary(core.catalogNodes.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }),
                    exitProblem: exitFailure.map { e in (node: e.node, reason: e.code.map(NetworkVerdictPresentation.reasonText) ?? L("连接失败")) },
                    quality: core.stats?.quality ?? [:], networkJudged: verdict.networkWorks,
                    services: core.serviceChecks.problems(core.checkedServices),
                    attempts: Self.attempts(core.connections, now: now),
                    mode: mode, pinned: pinned, hidden: hidden)
    }
}

/// Calls `action` on Esc pressed in this view's window while `active`, wherever the focus is,
/// except while text is being edited or a sheet is shown (Esc is theirs then).
struct EscapeKey: NSViewRepresentable {
    let active: Bool
    let action: () -> Void

    final class Monitor: NSView {
        var active = false
        var action: () -> Void = {}
        private var token: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NSEvent.removeMonitor(token); self.token = nil }
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window,
                      EscapeKey.handles(keyCode: event.keyCode, active: self.active, sameWindow: event.window === window,
                                        sheetShown: window.attachedSheet != nil, editingText: window.firstResponder is NSText)
                else { return event }
                self.action()
                return nil
            }
        }
        isolated deinit { if let token { NSEvent.removeMonitor(token) } }
    }

    /// Whether a key press is this monitor's: Esc (key code 53) in its own window while it is
    /// active, and not while a sheet is up or text is being edited (Esc is theirs then).
    static func handles(keyCode: UInt16, active: Bool, sameWindow: Bool, sheetShown: Bool, editingText: Bool) -> Bool {
        keyCode == 53 && active && sameWindow && !sheetShown && !editingText
    }

    /// Whether a page's Esc is armed: something is selected, the page is the one showing (kept-
    /// alive pages stay in the window while hidden), and no overlay (the command palette) is up.
    static func armed(selected: Bool, pageActive: Bool, overlayShown: Bool) -> Bool {
        selected && pageActive && !overlayShown
    }

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.active = active; view.action = action }
}

/// Esc clears a page's table selection: one rule for every table page,
/// through `EscapeKey`, so it works wherever the focus is in the window.
private struct EscapeClearsSelection: ViewModifier {
    let selected: Bool
    let clear: () -> Void
    @Environment(\.pageActive) private var pageActive
    @Environment(\.overlayShown) private var overlayShown
    func body(content: Content) -> some View {
        content.background(EscapeKey(active: EscapeKey.armed(selected: selected, pageActive: pageActive, overlayShown: overlayShown), action: clear))
    }
}

extension View {
    func escapeClearsSelection(_ selected: Bool, clear: @escaping () -> Void) -> some View {
        modifier(EscapeClearsSelection(selected: selected, clear: clear))
    }
}

/// What the exit list shows, beside the list's title: it acts on the list alone, so it is not one
/// of the window's toolbar items. The list writes no address,
/// so the eye that hides them is the inspector's, beside the addresses.
struct ExitListOptions: View {
    @AppStorage("activity.flow.mode") private var modeRaw = ExitFlowModel.Mode.automatic.rawValue
    @AppStorage("activity.flow.pinned") private var pinnedRaw = ""
    @AppStorage("activity.flow.hidden") private var hiddenRaw = ""
    var body: some View {
        Menu {
            Picker(L("显示"), selection: $modeRaw) {
                Text(L("自动")).tag(ExitFlowModel.Mode.automatic.rawValue)
                Text(L("仅显示守护")).tag(ExitFlowModel.Mode.guardedOnly.rawValue)
                Text(L("全部应用")).tag(ExitFlowModel.Mode.all.rawValue)
            }
            .pickerStyle(.inline).labelsHidden()
            if !pinnedRaw.isEmpty || !hiddenRaw.isEmpty {
                Divider()
                Button(L("恢复默认显示")) { pinnedRaw = ""; hiddenRaw = "" }
            }
        } label: {
            Text(L(ExitFlowModel.Mode(rawValue: modeRaw)?.title ?? "自动"))
        }
        .menuStyle(.button).buttonStyle(.borderless).fixedSize()
        .actionHelp("显示", detail: L("自动：守护的应用、始终显示的应用及其他若干应用；仅显示守护：其余合并为一行；全部：另外最多 12 个"))
        .font(DS.footnote)
    }
}

extension ExitFlowModel.Mode {
    var title: String {
        switch self {
        case .automatic: "自动"
        case .guardedOnly: "仅显示守护"
        case .all: "全部应用"
        }
    }
}
