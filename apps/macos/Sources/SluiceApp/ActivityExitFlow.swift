import SluiceMenuKit
import SwiftUI

/// The activity page's exit flow (docs/design-system.md 7.4): apps on the left, exits on the
/// right, a line for each app leaving through an exit. `ExitFlowTracker` decides what is drawn,
/// once a second (not while drawing); this view only lays it out and draws it.
struct ActivityExitFlowSection: View {
    @Environment(Core.self) private var core
    @Environment(\.pageActive) private var pageActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var guardState = EgressGuardState.shared
    @Binding var selection: ActivitySelection?
    /// The tracker and the model it last built, shared with the inspector.
    let inspection: ActivityInspection
    /// False: draw `inspection` as given, without reading the core (`ActivityView.live`).
    var live = true
    @AppStorage("activity.flow.mode") private var modeRaw = ExitFlowModel.Mode.automatic.rawValue
    @AppStorage("activity.flow.pinned") private var pinnedRaw = ""
    @AppStorage("activity.flow.hidden") private var hiddenRaw = ""
    @State private var compact = false

    var body: some View {
        let model = inspection.model
        let pinned = Self.set(pinnedRaw)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("本机出口").font(DS.heading)
                if !model.exits.isEmpty {
                    Text(verbatim: summary(model)).font(DS.footnote).foregroundStyle(DS.ink2)
                }
                Spacer()
                let modes = [(ExitFlowModel.Mode.automatic.rawValue, L("自动")), (ExitFlowModel.Mode.guardedOnly.rawValue, L("仅显示守护")),
                             (ExitFlowModel.Mode.all.rawValue, L("全部应用"))]
                ThemePicker(title: L("显示"), selection: $modeRaw, choices: modes.map { ThemeChoice(value: $0.0, title: $0.1) }, placeholder: L("自动"))
                .help(L("自动：守护的应用、始终显示的应用及其他若干应用；仅显示守护：其余合并为一行；全部：另外最多 12 个"))
                PrivacyEyeButton(kind: .exitIP)
                if !pinnedRaw.isEmpty || !hiddenRaw.isEmpty {
                    Button(L("恢复默认显示")) { pinnedRaw = ""; hiddenRaw = "" }.controlSize(.small)
                        .help(L("清除“始终显示”和“不再显示”设置"))
                }
            }
            Group {
                if model.apps.isEmpty && model.exits.isEmpty {
                    // Nothing to draw yet: one line, not an empty diagram.
                    Text(emptyText)
                        .font(DS.body).foregroundStyle(DS.ink2)
                        .frame(maxWidth: .infinity, minHeight: 64)
                } else if compact {
                    VStack(alignment: .leading, spacing: 12) {
                        if model.apps.isEmpty { Text(emptyText).font(DS.body).foregroundStyle(DS.ink2) }
                        ExitFlowList(model: model, selection: $selection, showConnections: { core.showPanel(.active) })
                    }
                } else {
                    ExitFlowDiagram(model: model, selection: $selection, active: pageActive && live,
                                    pin: { Self.toggle($0, in: &pinnedRaw) }, hide: { Self.toggle($0, in: &hiddenRaw) },
                                    isPinned: { pinned.contains($0) })
                    // Exits but no app yet (the default route before traffic): say why the left is empty.
                    .overlay(alignment: .leading) {
                        if model.apps.isEmpty {
                            Text(emptyText)
                                .font(DS.body).foregroundStyle(DS.ink2)
                                .frame(width: ExitFlowDiagram.minAppColumn + 90, alignment: .leading)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Lines need room; with hysteresis, so a scroller appearing near the edge does not flip it back and forth.
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
                if width > 0, width < ExitFlowDiagram.minWidth, !compact { compact = true } else if width > ExitFlowDiagram.minWidth + 40, compact { compact = false }
            }
            // Without a guard, say what one is for: a setting, shown with or without traffic. Read
            // with the flow (the same second's guards), so the two never disagree; not before the
            // first read, so it never flashes on a page that has a guard.
            if inspection.guarded == false {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield").foregroundStyle(DS.ink2).accessibilityHidden(true)
                    Text(L("设置出口守护，固定 AI 等服务的出口")).font(DS.footnote).foregroundStyle(DS.ink2)
                    Spacer()
                    Button(L("添加守护…")) { core.requestedPane = .egressGuard }.controlSize(.small)
                }
            }
        }
        .padding(20)
        .activityCard()
        // Esc clears the selection (7.4) and the inspector goes back to this Mac, by the one rule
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
        // about the target); the rows already shown fade by the hold rule (design-notes K1–K4).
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
        core.state == .starting ? L("正在启动…") : core.state == .running ? L("暂无联网的应用") : L("内核运行后显示应用及其出口")
    }

    /// Exits and guarded apps: the app count is the status band's reading, said once (7.4).
    private func summary(_ model: ExitFlowModel) -> String {
        let guarded = model.apps.filter(\.guarded).count
        var parts = [Localization.count("%lld 个出口", model.exits.count)]
        if guarded > 0 { parts.append(Localization.count("守护 %lld 个应用", guarded)) }
        return parts.joined(separator: " · ")
    }

    static func set(_ raw: String) -> Set<String> { Set(raw.split(separator: "\n").map(String.init)) }
    static func toggle(_ app: String, in raw: inout String) {
        var set = set(raw)
        if set.contains(app) { set.remove(app) } else { set.insert(app) }
        raw = set.sorted().joined(separator: "\n")
    }
}

/// The diagram: app rows and exit cards, the lines between them drawn from where each sits.
/// The lines are drawn once per refresh; only the moving dots are drawn per frame.
struct ExitFlowDiagram: View {
    @Environment(Core.self) private var core
    @PrivacySetting private var privacy
    let model: ExitFlowModel
    @Binding var selection: ActivitySelection?
    let active: Bool
    let pin: (String) -> Void
    let hide: (String) -> Void
    let isPinned: (String) -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.overlayShown) private var overlayShown
    @State private var emphasis = ExitFlowEmphasis()
    @State private var appY: [String: CGFloat] = [:]
    @State private var exitY: [String: CGFloat] = [:]
    @State private var size: CGSize = .zero
    @State private var onScreen = true
    /// Dots move by time since the diagram appeared, so their phase stays small and continuous.
    @State private var start = Date()

    /// The columns grow with the room there is, and shrink to these before the page falls back
    /// to the list (a default window with the inspector open still draws the diagram).
    static let minAppColumn: CGFloat = 150
    static let minExitColumn: CGFloat = 200
    static let minWidth: CGFloat = 460
    static func columns(_ width: CGFloat) -> (app: CGFloat, exit: CGFloat) {
        guard width > 0 else { return (232, 264) }
        let exit = min(300, max(minExitColumn, width * 0.36))
        let app = min(360, max(minAppColumn, (width - exit) * 0.6))
        return (app, exit)
    }
    /// A row's own height; rows touch (no gap the pointer could fall into between them).
    static let appRow: CGFloat = 44
    static let gap: CGFloat = 8

    /// Hover, or with nothing under the pointer the selection: what stays at full strength. An
    /// app selected and then folded into "其他 N 个" is that row's.
    private var focus: ExitFlowLayout.Focus? {
        emphasis.focus(selected: selection.map { switch $0 { case .app(let id): .app(drawnRow(id)); case .exit(let id): .exit(id) } })
    }
    private func drawnRow(_ id: String) -> String {
        if model.apps.contains(where: { $0.id == id }) { return id }
        return model.apps.first { $0.folded > 0 && $0.foldedIDs.contains(id) }?.id ?? id
    }

    var body: some View {
        let columns = Self.columns(size.width)
        let layout = ExitFlowLayout(model: model, size: size, appY: appY, exitY: exitY, columns: columns)
        let moving = !reduceMotion && active && onScreen && model.flows.contains { $0.rate > 0 && !$0.blocked }
        HStack(alignment: .center, spacing: 0) {
            VStack(spacing: 0) {
                ForEach(model.apps) { app in appRow(app) }
            }
            // The rows' highlight bleeds past the column, so their icons line up with the card's title.
            .padding(.horizontal, -8)
            .frame(width: columns.app)
            Spacer(minLength: 64)
            VStack(spacing: Self.gap) {
                ForEach(model.exits) { exit in exitCard(exit) }
            }
            .frame(width: columns.exit)
        }
        .frame(minHeight: 120)
        .coordinateSpace(.named(ExitFlowLayout.space))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .background {
            ZStack {
                // The lines: drawn again only when the layout or the focus changes.
                Canvas { context, _ in layout.drawLines(in: &context, focus: focus, dark: colorScheme == .dark) }
                if moving {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { time in
                        Canvas { context, _ in layout.drawDots(in: &context, time: time.date.timeIntervalSince(start), focus: focus) }
                    }
                }
            }
            .animation(.easeOut(duration: 0.15), value: focus)
            .accessibilityHidden(true)
        }
        .onScrollVisibilityChange(threshold: 0.05) { onScreen = $0 }
        // The pointer's mark is only good while the pointer reports it: a row gets no "left"
        // when the selection changes from the keyboard (Esc), the inspector or a refresh and the
        // rows move under a still pointer, or when ⌘K covers the page. Kept, it went on fading
        // every card it did not touch after the selection was gone (VM round 19).
        .onChange(of: selection) { emphasis.reset() }
        .onChange(of: overlayShown) { emphasis.reset() }
        .onChange(of: active) { emphasis.reset() }
        // Rows and cards move only when the structure changes (`ActivityInspection.update`
        // animates that one change). Measured places are kept when a row goes: one that comes
        // back where it was reports no new place, and without the old one its line was not drawn.
    }

    private func appRow(_ app: ExitFlowModel.App) -> some View {
        let mine = model.flows.filter { $0.app == app.id }
        let blockedOnly = mine.contains(where: \.blocked) && !mine.contains { !$0.blocked }
        let selected = selection.map { if case .app(let id) = $0 { drawnRow(id) == app.id } else { false } } ?? false
        return Button {
            if app.folded > 0 { core.showPanel(.active) } else { select(.app(app.id)) }
        } label: {
            ExitFlowAppRow(app: app, blockedOnly: blockedOnly, selected: selected, activeWindow: appearsActive)
                .frame(height: Self.appRow)
        }
        .buttonStyle(.plain)
        .contentShape(.focusEffect, RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .opacity(dims(.app(app.id)) ? 0.3 : 1)
        .animation(.easeOut(duration: 0.15), value: dims(.app(app.id)))
        .onHover { inside in onHover(.app(app.id), inside) }
        .contextMenu(app.folded > 0 ? nil : ContextMenu { appMenu(app) })
        .help(help(app, blockedOnly: blockedOnly))
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(ExitFlowLayout.space)).midY } action: { appY[app.id] = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func exitCard(_ exit: ExitFlowModel.Exit) -> some View {
        let selected = selection == .exit(exit.id)
        return Button { select(.exit(exit.id)) } label: {
            ExitFlowCard(exit: exit, selected: selected, activeWindow: appearsActive)
        }
        .buttonStyle(.plain)
        .contentShape(.focusEffect, RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .opacity(dims(.exit(exit.id)) ? 0.3 : 1)
        .animation(.easeOut(duration: 0.15), value: dims(.exit(exit.id)))
        .onHover { inside in onHover(.exit(exit.id), inside) }
        .contextMenu(exit.id == ExitFlowModel.foldedExitsID ? nil : ContextMenu { exitMenu(exit) })
        .help(ExitFlowCard.help(exit))
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(ExitFlowLayout.space)).midY } action: { exitY[exit.id] = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func onHover(_ item: ExitFlowLayout.Focus, _ inside: Bool) {
        emphasis.pointer(item, inside: inside)
    }

    /// Clicking what is selected again clears the selection: the inspector shows the default exit.
    private func select(_ item: ActivitySelection) {
        withAnimation(reduceMotion ? nil : DS.spring) { selection = selection == item ? nil : item }
    }

    /// Faded while something else is in focus and no line links them. A focus that is not drawn
    /// (the selected app has no row at the moment) fades nothing: there is nothing to stand out.
    private func dims(_ item: ExitFlowLayout.Focus) -> Bool {
        guard let focus, focus != item else { return false }
        switch focus {
        case .app(let id) where !model.apps.contains(where: { $0.id == id }): return false
        case .exit(let id) where !model.exits.contains(where: { $0.id == id }): return false
        default: break
        }
        return !model.flows.contains { flow in
            ExitFlowLayout.related(flow, focus) && (item == .app(flow.app) || item == .exit(flow.exit))
        }
    }

    private func help(_ app: ExitFlowModel.App, blockedOnly: Bool) -> String {
        if app.folded > 0 {
            return app.foldedIDs.prefix(8).map { $0 == ExitFlowModel.unknownApp ? L("未知应用") : AppNames.display($0) }
                .joined(separator: L("、")) + "\n" + L("点按在面板中查看全部连接")
        }
        let name = app.id == ExitFlowModel.unknownApp ? L("未知应用") : AppNames.display(app.id)
        return blockedOnly ? name + "\n" + L("出口守护已拦截其请求：出口未通过核实。详情见检查器") : name
    }

    @ViewBuilder private func appMenu(_ app: ExitFlowModel.App) -> some View {
        Button(L("在面板中查看连接")) { core.showPanel(.active) }
        if app.guarded {
            Button(L("打开出口守护")) { core.requestedPane = .egressGuard }
        } else if app.id != ExitFlowModel.unknownApp {
            Divider()
            Button(isPinned(app.id) ? L("取消始终显示") : L("始终显示")) { pin(app.id) }
            Button(L("不再显示")) { hide(app.id) }
        }
    }

    @ViewBuilder private func exitMenu(_ exit: ExitFlowModel.Exit) -> some View {
        // One copy rule (`PrivacyDisplay`): a hidden kind is not copied, the item says why.
        if let ip = exit.ip {
            if privacy.isHidden(.exitIP) { Button(L("拷贝出口 IP（出口 IP 已隐藏）")) {}.disabled(true) }
            else { Button(L("拷贝出口 IP")) { copyText(ip) } }
        }
        // The default exit is the page's own lookup; any other one is looked up through its node.
        if exit.isDefault {
            Button(L("重新检测出口")) { Task { await core.refreshIPInfo(force: true) } }
        } else if exit.id != ExitFlowModel.foldedExitsID {
            Button(L("重新检测出口")) { Task { await ExitLookups.shared.load(exit.id == ExitFlowModel.directID ? "DIRECT" : exit.node, core: core, force: true) } }
        }
        if case .guarded = exit.kind {
            Button(L("打开出口守护")) { core.requestedPane = .egressGuard }
        }
        if exit.id != ExitFlowModel.directID, exit.id != ExitFlowModel.foldedExitsID {
            Button(L("在策略页打开")) { core.requestedPane = .policy }
        }
    }
}

/// What the exit flow draws at full strength (the rest fades): the row or card under the
/// pointer, else the selection. The one owner of the pointer's part, which is transient: any
/// change of selection, an overlay over the page or the page leaving view resets it, so a
/// selection cleared by Esc leaves nothing faded.
struct ExitFlowEmphasis: Equatable {
    private(set) var hover: ExitFlowLayout.Focus?

    /// Leaving one row clears the hover only when it is still that row's: the next row's enter
    /// may come first (otherwise the lines flash back to full strength between rows).
    mutating func pointer(_ item: ExitFlowLayout.Focus, inside: Bool) {
        if inside { hover = item } else if hover == item { hover = nil }
    }

    mutating func reset() { hover = nil }

    func focus(selected: ExitFlowLayout.Focus?) -> ExitFlowLayout.Focus? { hover ?? selected }
}

/// The lines, from where the rows and cards sit (measured), worked out once per refresh.
struct ExitFlowLayout {
    enum Focus: Equatable { case app(String), exit(String) }
    static let space = "exit-flow"

    enum Tone { case guarded, mismatch, plain, blocked }
    struct Line {
        let flow: ExitFlowModel.Flow
        let path: Path
        let width: CGFloat
        let tone: Tone
        /// Points along the line at equal distances, so the dots keep one speed through the bends.
        let samples: [CGPoint]
        /// The dots' speed and number, in three steps: a rate that wobbles does not move them.
        let speed: Double
        let count: Int
        /// Some of this app's requests to this exit were refused: a red mark where the line
        /// ends, instead of a second, broken line over it (review 12-17).
        var refused = false
        var end: CGPoint = .zero
    }
    let lines: [Line]

    static func related(_ flow: ExitFlowModel.Flow, _ focus: Focus?) -> Bool {
        switch focus {
        case nil: true
        case .app(let id)?: flow.app == id
        case .exit(let id)?: flow.exit == id
        }
    }

    /// A line's width: the square root of its traffic both ways (an upload is traffic too), so one
    /// busy app does not swamp the rest, and never wider than the guard's lines need to stay first.
    /// In steps (the smoothed rate still wobbles a little; a width that followed it would too).
    static func width(_ flow: ExitFlowModel.Flow) -> CGFloat {
        flow.blocked ? 1.5 : [1.5, 2.5, 4, 6, 8][band(flow.rate)]
    }
    /// The rate's band, 0–4 (1 KB/s, 100 KB/s, 1 MB/s, 5 MB/s): line widths and orderings by rate.
    static func band(_ rate: UInt64) -> Int {
        switch rate {
        case ..<1_000: 0
        case ..<100_000: 1
        case ..<1_000_000: 2
        case ..<5_000_000: 3
        default: 4
        }
    }

    init(model: ExitFlowModel, size: CGSize, appY: [String: CGFloat], exitY: [String: CGFloat],
         columns: (app: CGFloat, exit: CGFloat)) {
        guard size.width > 0 else { lines = []; return }
        let appIndex = Dictionary(uniqueKeysWithValues: model.apps.enumerated().map { ($1.id, $0) })
        let exitIndex = Dictionary(uniqueKeysWithValues: model.exits.enumerated().map { ($1.id, $0) })
        let mismatched = Set(model.exits.filter { if case .guarded(_, let verdict?) = $0.kind { verdict.isMismatch } else { false } }.map(\.id))
        // From a little past the rates to the card's edge: no line touches the text or hangs in the air.
        let x0 = columns.app + 12, x1 = size.width - columns.exit
        func stack(_ list: [ExitFlowModel.Flow], center: CGFloat, gap: CGFloat) -> [String: CGFloat] {
            let total = list.reduce(0) { $0 + Self.width($1) + gap } - gap
            var y = center - total / 2, out: [String: CGFloat] = [:]
            for f in list { let w = Self.width(f); out[f.id] = y + w / 2; y += w + gap }
            return out
        }
        var starts: [String: CGFloat] = [:], ends: [String: CGFloat] = [:]
        for (app, list) in Dictionary(grouping: model.flows, by: \.app) {
            guard let y = appY[app] else { continue }
            starts.merge(stack(list.sorted { (exitIndex[$0.exit] ?? 0) < (exitIndex[$1.exit] ?? 0) }, center: y, gap: 2)) { a, _ in a }
        }
        for (exit, list) in Dictionary(grouping: model.flows, by: \.exit) {
            guard let y = exitY[exit] else { continue }
            ends.merge(stack(list.sorted { (appIndex[$0.app] ?? 0) < (appIndex[$1.app] ?? 0) }, center: y, gap: 3)) { a, _ in a }
        }
        // One line per app and exit: a refusal beside traffic that passed is a mark on that line;
        // a refusal alone keeps its broken red line, which shows where it was going.
        let passed = Set(model.flows.filter { !$0.blocked }.map { "\($0.app)→\($0.exit)" })
        let refused = Set(model.flows.filter(\.blocked).map { "\($0.app)→\($0.exit)" })
        lines = model.flows.compactMap { f in
            let pair = "\(f.app)→\(f.exit)"
            if f.blocked && passed.contains(pair) { return nil }
            guard let y0 = starts[f.id], let y1 = ends[f.id] else { return nil }
            let from = CGPoint(x: x0, y: y0), to = CGPoint(x: x1, y: y1), mx = (x0 + x1) / 2
            var path = Path()
            path.move(to: from)
            path.addCurve(to: to, control1: CGPoint(x: mx, y: y0), control2: CGPoint(x: mx, y: y1))
            let tone: Tone = f.blocked ? .blocked : !f.guarded ? .plain : mismatched.contains(f.exit) ? .mismatch : .guarded
            let megabytes = Double(f.rate) / 1_000_000
            let step = megabytes < 0.1 ? 0 : megabytes < 1 ? 1 : 2
            return Line(flow: f, path: path, width: Self.width(f), tone: tone,
                        samples: Self.samples(from: from, to: to, mx: mx), speed: [0.08, 0.13, 0.2][step], count: [1, 2, 4][step],
                        refused: !f.blocked && refused.contains(pair), end: to)
        }
    }

    private static func name(_ exit: ExitFlowModel.Exit) -> String {
        if case .guarded(let name, _) = exit.kind { return name }
        return ""
    }

    /// 33 points at equal arc length along the curve (from a finer walk of its parameter).
    static func samples(from: CGPoint, to: CGPoint, mx: CGFloat) -> [CGPoint] {
        func point(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u * u * u * from.x + 3 * u * u * t * mx + 3 * u * t * t * mx + t * t * t * to.x,
                           y: u * u * u * from.y + 3 * u * u * t * from.y + 3 * u * t * t * to.y + t * t * t * to.y)
        }
        let fine = (0...128).map { point(CGFloat($0) / 128) }
        var lengths: [CGFloat] = [0]
        for i in 1..<fine.count { lengths.append(lengths[i - 1] + hypot(fine[i].x - fine[i - 1].x, fine[i].y - fine[i - 1].y)) }
        let total = max(lengths.last ?? 1, 1)
        var out: [CGPoint] = [], j = 0
        for k in 0...32 {
            let target = total * CGFloat(k) / 32
            while j < lengths.count - 1 && lengths[j + 1] < target { j += 1 }
            out.append(fine[min(j, fine.count - 1)])
        }
        return out
    }

    private static func ink(_ tone: Tone) -> Color {
        switch tone {
        case .guarded: AccentRole.guarded.color
        case .mismatch, .blocked: Verdict.problem.color
        case .plain: DS.ink2
        }
    }

    /// `dark`: the plain lines are grey on a dark grey card there; at the light mode's strength a
    /// small flow all but vanished (12-10 in the VM).
    func drawLines(in context: inout GraphicsContext, focus: Focus?, dark: Bool = false) {
        for line in lines {
            let alpha: Double = Self.related(line.flow, focus) ? 1 : 0.25
            switch line.tone {
            case .blocked:
                // The refusal is said on the app's row; the line only shows where it was going.
                context.stroke(line.path, with: .color(Self.ink(.blocked).opacity(0.7 * alpha)),
                               style: StrokeStyle(lineWidth: line.width, lineCap: .round, dash: [4, 4]))
            case .guarded, .mismatch:
                context.stroke(line.path, with: .color(Self.ink(line.tone).opacity(0.45 * alpha)), style: StrokeStyle(lineWidth: line.width, lineCap: .butt))
            case .plain:
                context.stroke(line.path, with: .color(Self.ink(.plain).opacity((dark ? 0.34 : 0.16) * alpha)), style: StrokeStyle(lineWidth: line.width, lineCap: .butt))
            }
            if line.refused {
                let mark = CGRect(x: line.end.x - 4, y: line.end.y - 4, width: 8, height: 8)
                context.fill(Path(ellipseIn: mark), with: .color(Self.ink(.blocked).opacity(alpha)))
            }
        }
    }

    /// Dots along the lines with traffic, by time since the diagram appeared.
    func drawDots(in context: inout GraphicsContext, time: TimeInterval, focus: Focus?) {
        for line in lines where line.tone != .blocked && line.flow.rate > 0 {
            let alpha: Double = Self.related(line.flow, focus) ? 1 : 0.25
            let radius = min(3, 1.5 + line.width / 6)
            let last = CGFloat(line.samples.count - 1)
            for k in 0..<line.count {
                let t = (time * line.speed + Double(k) / Double(line.count)).truncatingRemainder(dividingBy: 1)
                let position = CGFloat(t) * last
                let i = Int(position), f = position - CGFloat(i)
                let a = line.samples[i], b = line.samples[min(i + 1, line.samples.count - 1)]
                let p = CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
                context.fill(Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)),
                             with: .color(Self.ink(line.tone).opacity(0.5 * sin(t * .pi) * alpha)))
            }
        }
    }
}

/// The flow in a narrow window: each exit with the apps leaving through it, no lines.
struct ExitFlowList: View {
    let model: ExitFlowModel
    @Binding var selection: ActivitySelection?
    let showConnections: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.exits) { exit in
                VStack(alignment: .leading, spacing: 0) {
                    Button { pick(.exit(exit.id)) } label: {
                        ExitFlowCard(exit: exit, selected: selection == .exit(exit.id), activeWindow: appearsActive)
                    }
                    .buttonStyle(.plain)
                    .help(ExitFlowCard.help(exit))
                    // One row per app, its traffic and a refusal together.
                    ForEach(apps(of: exit), id: \.app.id) { item in
                        Button {
                            if item.app.folded > 0 { showConnections() } else { pick(.app(item.app.id)) }
                        } label: {
                            ExitFlowAppRow(app: item.app, blockedOnly: item.blockedOnly, selected: selection == .app(item.app.id),
                                           activeWindow: appearsActive, rate: (item.down, item.up),
                                           folded: item.app.folded > 0 ? exit.foldedApps : nil)
                                .frame(height: ExitFlowDiagram.appRow)
                        }
                        .buttonStyle(.plain)
                        .help(ExitFlowAppRow.fullName(item.app, folded: item.app.folded > 0 ? exit.foldedApps : nil))
                        .padding(.leading, 12)
                    }
                }
            }
        }
    }

    private func apps(of exit: ExitFlowModel.Exit) -> [(app: ExitFlowModel.App, down: UInt64, up: UInt64, blockedOnly: Bool)] {
        let flows = model.flows.filter { $0.exit == exit.id }
        return model.apps.compactMap { app in
            let mine = flows.filter { $0.app == app.id }
            guard !mine.isEmpty else { return nil }
            let passed = mine.filter { !$0.blocked }
            return (app, passed.reduce(UInt64(0)) { $0 &+ $1.rateDown }, passed.reduce(UInt64(0)) { $0 &+ $1.rateUp }, mine.allSatisfy(\.blocked))
        }
    }

    private func pick(_ item: ActivitySelection) {
        withAnimation(reduceMotion ? nil : DS.spring) { selection = selection == item ? nil : item }
    }
}

/// An app on the left: its icon, name and download rate (or, refused, that it was blocked).
struct ExitFlowAppRow: View {
    let app: ExitFlowModel.App
    var blockedOnly = false
    var selected = false
    var activeWindow = true
    /// The rates to show, when they are one exit's share rather than the app's whole traffic.
    var rate: (down: UInt64, up: UInt64)?
    /// The folded row's count, when it is one exit's share ("其他 N 个" under that exit).
    var folded: Int?

    private var name: String { Self.fullName(app, folded: folded) }
    /// The row's name, also its help where the row cuts it.
    static func fullName(_ app: ExitFlowModel.App, folded: Int? = nil) -> String {
        app.folded > 0 ? Localization.count("其他 %lld 个", folded ?? app.folded)
            : app.id == ExitFlowModel.unknownApp ? L("未知应用") : AppNames.display(app.id)
    }
    private var reading: String { flowReading(rate?.down ?? app.rateDown, rate?.up ?? app.rateUp) }
    /// Wide enough for "↓ 999.9 KB/s" and "无流量" / "No traffic" at the footnote size.
    static let readingWidth: CGFloat = 76

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if app.folded > 0 {
                    Image(systemName: "ellipsis.circle").font(DS.body).imageScale(.large).foregroundStyle(DS.ink2)
                } else {
                    Image(nsImage: AppNames.icon(app.id == ExitFlowModel.unknownApp ? nil : app.id)).resizable()
                }
            }
            .frame(width: 22, height: 22)
            // The name gives way, from the middle (both ends of "Google Chrome Helper" say something);
            // the rate keeps its unit on one line.
            // Changed text is replaced, not cross-faded: two counts fading over each other read as one smudge.
            // An idle row is drawn quietly: still there, in its place, until it is gone a minute.
            // A count (“12 others”) is never cut: it keeps its width and the name side gives way.
            Text(verbatim: name).font(DS.body).foregroundStyle(app.folded > 0 || app.idle ? DS.ink2 : DS.ink).lineLimit(1).truncationMode(.middle)
                .fixedSize(horizontal: app.folded > 0, vertical: false)
                .contentTransition(.identity)
            Spacer(minLength: 4)
            if blockedOnly {
                Text(L("已拦截")).font(DS.footnote).foregroundStyle(Verdict.problem.color)
            } else {
                // A fixed width for the reading: as its digits changed, the room left for the name
                // changed with them, and a cut name changed every second.
                Text(verbatim: reading).font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2)
                    .lineLimit(1).frame(width: Self.readingWidth, alignment: .trailing)
                    .contentTransition(.identity)
            }
        }
        .padding(.horizontal, 8)
        .frame(maxHeight: .infinity)
        .background {
            if selected { ExitFlowSelection(activeWindow: activeWindow) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(blockedOnly ? "\(name)，\(L("已拦截"))" : "\(name)，\(reading)")
    }
}

/// One way to write a rate on this page: the larger direction with its arrow ("↓ 1.3 MB/s",
/// "↑ 384 KB/s" for an app that only uploads), "无流量" when there is none either way.
func flowReading(_ down: UInt64, _ up: UInt64) -> String {
    if down == 0 && up == 0 { return L("无流量") }
    return unbroken(down >= up ? "↓ " + DisplayFormat.rate(Double(down)) : "↑ " + DisplayFormat.rate(Double(up)))
}

/// One reading kept on one line ("↑ 377.2 MB" never splits before "MB"): its spaces made
/// non-breaking, so a narrow column wraps between readings, not inside one. The way to keep a
/// reading whole without fixing the column's width to it (a fixed width widened the inspector).
func unbroken(_ text: String) -> String { text.replacingOccurrences(of: " ", with: "\u{00A0}") }

/// Readings joined by " · ", each kept whole: a narrow column breaks only at the dots.
func readingLine(_ parts: [String?]) -> String { parts.compactMap { $0 }.map(unbroken).joined(separator: " · ") }

/// The chosen row or card: the accent's "on" as an edge (a hand-drawn choice, design-system.md
/// 6.4), grey while the window is not in front.
struct ExitFlowSelection: View {
    let activeWindow: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
            .strokeBorder(activeWindow ? AnyShapeStyle(AccentRole.on.color) : AnyShapeStyle(.secondary), lineWidth: 2)
    }
}

/// An exit on the right: where it is, its address, the group, its traffic, the guard.
struct ExitFlowCard: View {
    let exit: ExitFlowModel.Exit
    var selected = false
    var activeWindow = true
    @PrivacySetting private var privacy

    private var titleText: some View { Text(verbatim: Self.title(exit)).font(DS.bodyStrong).foregroundStyle(DS.ink) }
    private func routeText(_ route: String) -> some View { Text(verbatim: route).font(DS.footnote).foregroundStyle(DS.ink2) }
    private var rateText: some View {
        Text(verbatim: flowReading(exit.rateDown, exit.rateUp)).font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink2).fixedSize()
    }
    private func tagText(_ tag: (String, Color)) -> some View {
        Text(verbatim: tag.0).font(DS.footnote).foregroundStyle(tag.1).lineLimit(1).fixedSize()
    }

    /// The node's own name without a leading flag ("🇭🇰 香港 01" → "香港 01"): the flag is drawn apart.
    static func nodeName(_ exit: ExitFlowModel.Exit) -> String {
        ExitInspector.withoutFlag(exit.name.isEmpty ? subscriptionShortLabel(exit.node) : exit.name)
    }
    /// Where the exit is (7.4): the region ("香港"), or the node's name where none is known.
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
    private var tag: (String, Color)? { Self.tag(exit) }
    /// The card's tag, also the inspector header's: the guard's verdict, or 默认.
    static func tag(_ exit: ExitFlowModel.Exit) -> (String, Color)? {
        switch exit.kind {
        // The guard's state in the words every page uses (`Exit.guardWord`): only an exception
        // takes its verdict colour; 已核实 is neutral like the role tags (6.4, 7.4).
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
    /// "策略组 › 节点" (7.4); the node alone when no group is known, "默认 · " first when the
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
        if exit.blockedTotal > 0 { lines.append(String(format: L("本次拦截 %lld 次，原因与记录见检查器"), Int(clamping: exit.blockedTotal))) }
        lines.append(L("点按在检查器中查看详情"))
        return lines.joined(separator: "\n")
    }

    /// Line 1's tag: what the exit is to the user (默认, 守护, both), in neutral words; how the
    /// guard's check went is line 3's, never a coloured tag (7.4, 12-12).
    static func role(_ exit: ExitFlowModel.Exit) -> String? {
        let guarded: Bool = if case .guarded = exit.kind { true } else { false }
        let isDefault: Bool = switch exit.kind {
        case .default: true
        case .direct: exit.isDefault
        case .guarded: exit.isDefault
        case .policy, .folded: false
        }
        let words = [isDefault ? L("默认") : nil, guarded ? L("守护") : nil].compactMap { $0 }
        return words.isEmpty ? nil : words.joined(separator: " · ")
    }
    private func roleTag(_ role: String) -> some View {
        Text(verbatim: role).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 2)
            .overlay(Capsule().strokeBorder(DS.ink2, lineWidth: 1))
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
    /// Line 3, only when something is out of the ordinary, in this order (7.4): the exit layer's
    /// reason, the guard's state (a check that could not run: attention; a wrong exit), the
    /// refusals, the node's real connections (K1), the services through it (K3).
    static func exceptions(_ exit: ExitFlowModel.Exit) -> [(String, Verdict)] {
        var out: [(String, Verdict)] = []
        if let problem = exit.problem { out.append((problem, .problem)) }
        // The guard's state whenever it is not verified, neutral words in grey (7.4: “守护 · 检测中”
        // before the first check): VM round 15 saw 本次拦截 4 次 alone while the desktop card
        // read 正在检测出口 from the same `Core.guardState`.
        if let state = exit.guardWord, state.verdict != .ok {
            out.append((state.word, state.verdict))
        }
        if let refusals = refusals(exit) { out.append((refusals, .problem)) }
        // K1: the core judged this node's real connections attention or problem.
        if let quality = exit.quality?.exception(isDirect: exit.kind == .direct, exitFailed: exit.problem != nil) {
            out.append(quality)
        }
        // K3: the services checked through this node that failed.
        if let services = ServiceCheckReading.exception(exit.services) { out.append((services.text, .problem)) }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // ① where, its role, its rate.
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let flag = Self.flag(exit) { Text(verbatim: flag).font(DS.body).frame(width: 20, alignment: .leading) }
                else if let symbol = Self.symbol(exit) {
                    Image(systemName: symbol).font(DS.body).foregroundStyle(DS.ink2).frame(width: 20, alignment: .leading).accessibilityHidden(true)
                }
                // The region keeps its whole name (VM 12-12: “U…” beside the tag at 1180 pt); the
                // tag gives way when the three do not fit, the role is in the inspector and help.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        titleText.fixedSize()
                        if let role = Self.role(exit) { roleTag(role) }
                        Spacer(minLength: 4)
                        rateText
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        titleText.fixedSize()
                        Spacer(minLength: 4)
                        rateText
                    }
                    // Narrower still (English names, “3 other exits”): the name wraps, whole, and
                    // the rate keeps its line (7.4: names are not cut).
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        titleText.fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        rateText
                    }
                }
            }
            // ② the route and the checked address, one line.
            if let place = Self.place(exit, privacy: privacy) {
                Text(verbatim: place).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                    .help(place)
            }
            // ③ exceptions only.
            let exceptions = Self.exceptions(exit)
            // Each one whole on as many lines as they need: side by side they cut the count off
            // in English (“Exit mismatch · 12 refused th…”).
            if !exceptions.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { exceptionItems(exceptions) }
                    VStack(alignment: .leading, spacing: 2) { exceptionItems(exceptions) }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A tile inside the card, the system's fill (no second card of the same colour, no edge).
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .overlay {
            if selected { ExitFlowSelection(activeWindow: activeWindow) }
            else if exit.problem != nil {
                RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous).strokeBorder(Verdict.problem.color.opacity(0.6), lineWidth: 1)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([Self.title(exit), Self.role(exit), Self.place(exit, privacy: privacy), flowReading(exit.rateDown, exit.rateUp)]
                             + Self.exceptions(exit).map(\.0)).compactMap { $0 }.joined(separator: "，"))
    }

    private func exceptionItems(_ exceptions: [(String, Verdict)]) -> some View {
        // The services' item names each one on hover (“2 个服务异常”).
        let services = ServiceCheckReading.exception(exit.services)
        let quality = exit.quality?.exception(isDirect: exit.kind == .direct, exitFailed: exit.problem != nil)
        return ForEach(Array(exceptions.enumerated()), id: \.offset) { _, item in
            HStack(spacing: 4) {
                Circle().fill(item.1.color).frame(width: 6, height: 6)
                Text(verbatim: item.0).font(DS.footnote).foregroundStyle(item.1.color).fixedSize(horizontal: false, vertical: true)
            }
            .help(item.0 == services?.text ? services?.help ?? "" : item.0 == quality?.0 ? exit.quality?.help ?? "" : "")
        }
    }

    /// The region's flag before the name (content, design-system.md 6.5): the node's own leading
    /// flag, or one from its name; nil where there is no region (direct, an unknown one).
    static func flag(_ exit: ExitFlowModel.Exit) -> String? {
        switch exit.kind {
        case .direct, .folded: nil
        default:
            NodeRegion.flag(for: exit.name.isEmpty ? subscriptionShortLabel(exit.node) : exit.name)
        }
    }

    /// An SF Symbol where there is no flag (design-system.md 6.5: symbols only, no emoji): direct
    /// is the app's direct symbol (`arrow.left.and.right`, as the outbound mode and the policy
    /// flow), a node of no known region a globe.
    static func symbol(_ exit: ExitFlowModel.Exit) -> String? {
        switch exit.kind {
        case .direct: "arrow.left.and.right"
        case .folded: nil
        default: flag(exit) == nil ? "globe" : nil
        }
    }
}

/// What is selected in the exit flow; nil shows the default exit in the inspector.
enum ActivitySelection: Hashable {
    case app(String)
    case exit(String)
}

extension ExitFlowTracker.Input {
    /// What the tracker reads each second: the open connections, the core's per-app counters,
    /// the guard's status and the routing. The default exit is the configured route's, drawn
    /// even while the core is stopped (7.4).
    /// When each node last had a connection attempt (opened, ended or failed), from the core's
    /// recent connections; DIRECT and REJECT are no node.
    static func attempts(_ connections: [Connection], now: Date) -> [String: Date] {
        var out: [String: Date] = [:]
        for c in connections where !Outbound.isDirect(c.outbound) && !Outbound.isReject(c.outbound) {
            let at = Date(timeIntervalSince1970: Double(c.endMs ?? c.startMs) / 1000)
            guard now.timeIntervalSince(at) < ExitFlowTracker.leaveAfter else { continue }
            out[c.outbound] = max(out[c.outbound] ?? .distantPast, min(at, now))
        }
        return out
    }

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
        deinit { if let token { NSEvent.removeMonitor(token) } }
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

/// Esc clears a page's table selection (design-system.md 6.9 键盘): one rule for every table page,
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
