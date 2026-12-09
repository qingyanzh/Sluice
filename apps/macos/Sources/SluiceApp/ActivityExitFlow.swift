import SluiceMenuKit
import SwiftUI

/// The activity page's exit flow (docs/design-system.md 7.4, 2026-12-09): apps on the left,
/// exits on the right, a line for each app leaving through an exit, as thick as its download.
/// The model (`ExitFlowModel`) decides what is drawn; this view only lays it out and draws it.
struct ActivityExitFlowSection: View {
    @Environment(Core.self) private var core
    @Environment(\.pageActive) private var pageActive
    @ObservedObject private var guardState = EgressGuardState.shared
    let connections: [ActiveConnection]
    @Binding var selection: ActivitySelection?
    /// Where the inspector reads the model drawn here (one model per refresh, not two).
    let inspection: ActivityInspection
    @AppStorage("activity.flow.mode") private var modeRaw = ExitFlowModel.Mode.automatic.rawValue
    @AppStorage("activity.flow.pinned") private var pinnedRaw = ""
    @AppStorage("activity.flow.hidden") private var hiddenRaw = ""
    /// When each app last earned its row. Not observed: writing it must not draw the page again.
    @State private var ranked = RankedApps()
    /// Bumped every half minute, so refusals older than the window go away while nothing else changes.
    @State private var tick = 0
    @State private var compact = false
    static let hold: TimeInterval = 5

    final class RankedApps { var last: [String: Date] = [:] }

    var body: some View {
        let _ = tick
        let pinned = Self.set(pinnedRaw), hidden = Self.set(hiddenRaw)
        let now = Date()
        let mode = ExitFlowModel.Mode(rawValue: modeRaw) ?? .automatic
        let model = ExitFlowModel.live(core: core, guardStatus: guardState.status, connections: connections, mode: mode,
                                       pinned: pinned, hidden: hidden,
                                       keep: Set(ranked.last.filter { now.timeIntervalSince($0.value) < Self.hold }.keys), now: now)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("本机出口").font(DS.heading)
                if !model.exits.isEmpty {
                    Text(verbatim: summary(model)).font(DS.footnote).foregroundStyle(DS.ink3)
                }
                Spacer()
                Picker(L("显示"), selection: $modeRaw) {
                    Text(L("自动")).tag(ExitFlowModel.Mode.automatic.rawValue)
                    Text(L("只看守护")).tag(ExitFlowModel.Mode.guardedOnly.rawValue)
                    Text(L("全部应用")).tag(ExitFlowModel.Mode.all.rawValue)
                }
                .pickerStyle(.menu).tint(nil).labelsHidden().controlSize(.small).fixedSize()
                .help(L("自动：守护的应用和流量最大的几个；只看守护：其余合成一行；全部：最多 12 个"))
                if !pinnedRaw.isEmpty || !hiddenRaw.isEmpty {
                    Button(L("恢复默认显示")) { pinnedRaw = ""; hiddenRaw = "" }.controlSize(.small)
                        .help(L("清除“总是显示”和“不再显示”的选择"))
                }
            }
            Group {
                if model.apps.isEmpty && model.exits.isEmpty {
                    // Nothing to draw yet: one line, not an empty diagram.
                    Text(core.state == .starting ? L("正在启动…") : core.state == .running ? L("暂无联网的应用") : L("内核运行后显示应用和它们的出口"))
                        .font(DS.body).foregroundStyle(DS.ink3)
                        .frame(maxWidth: .infinity, minHeight: 64)
                } else if compact {
                    ExitFlowList(model: model, selection: $selection, showConnections: { core.showPanel(.active) })
                } else {
                    ExitFlowDiagram(model: model, selection: $selection, active: pageActive,
                                    pin: { Self.toggle($0, in: &pinnedRaw) }, hide: { Self.toggle($0, in: &hiddenRaw) },
                                    isPinned: { pinned.contains($0) })
                    // Exits but no app yet (the default route before traffic): say why the left is empty.
                    .overlay(alignment: .leading) {
                        if model.apps.isEmpty {
                            Text(core.state == .starting ? L("正在启动…") : core.state == .running ? L("暂无联网的应用") : L("内核运行后显示应用和它们的出口"))
                                .font(DS.body).foregroundStyle(DS.ink3)
                                .frame(width: ExitFlowDiagram.appColumn, alignment: .leading)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Lines need room; with hysteresis, so a scroller appearing near the edge does not flip it back and forth.
            .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { width in
                if width > 0, width < 600, !compact { compact = true } else if width > 640, compact { compact = false }
            }
            if guardState.status?.guards.isEmpty ?? true, !model.apps.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield").foregroundStyle(DS.ink3).accessibilityHidden(true)
                    Text(L("设置出口守护，固定 AI 等服务的出口")).font(DS.footnote).foregroundStyle(DS.ink2)
                    Spacer()
                    Button(L("添加守护…")) { core.requestedPane = .egressGuard }.controlSize(.small)
                }
            }
        }
        .padding(20)
        .activityCard()
        .onExitCommand { selection = nil }
        .onChange(of: model, initial: true) { _, model in
            let now = Date()
            for id in model.ranked { ranked.last[id] = now }
            ranked.last = ranked.last.filter { now.timeIntervalSince($0.value) < Self.hold * 4 }
            inspection.model = model
            // A selection whose app or exit is gone: the inspector goes back to the default exit.
            switch selection {
            case .app(let id)? where !model.apps.contains(where: { $0.id == id }) && !connections.contains(where: { $0.process == id }): selection = nil
            case .exit(let id)? where !model.exits.contains(where: { $0.id == id }): selection = nil
            default: break
            }
        }
        .task(id: pageActive) {
            while pageActive, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                tick &+= 1
            }
        }
    }

    /// Exits and guarded apps: the app count is the status band's reading, said once (7.4).
    private func summary(_ model: ExitFlowModel) -> String {
        let guarded = model.apps.filter(\.guarded).count
        var parts = [String(format: L("%lld 个出口"), model.exits.count)]
        if guarded > 0 { parts.append(String(format: L("守护 %lld 个应用"), guarded)) }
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
    let model: ExitFlowModel
    @Binding var selection: ActivitySelection?
    let active: Bool
    let pin: (String) -> Void
    let hide: (String) -> Void
    let isPinned: (String) -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive
    @State private var hover: ExitFlowLayout.Focus?
    @State private var appY: [String: CGFloat] = [:]
    @State private var exitY: [String: CGFloat] = [:]
    @State private var size: CGSize = .zero
    @State private var onScreen = true
    /// Dots move by time since the diagram appeared, so their phase stays small and continuous.
    @State private var start = Date()

    static let appColumn: CGFloat = 232
    static let exitColumn: CGFloat = 264
    /// A row's own height; rows touch (no gap the pointer could fall into between them).
    static let appRow: CGFloat = 44
    static let gap: CGFloat = 8

    /// Hover, or with nothing under the pointer the selection: what stays at full strength.
    private var focus: ExitFlowLayout.Focus? {
        hover ?? selection.map { switch $0 { case .app(let id): .app(id); case .exit(let id): .exit(id) } }
    }

    var body: some View {
        let layout = ExitFlowLayout(model: model, size: size, appY: appY, exitY: exitY)
        let moving = !reduceMotion && active && onScreen && model.flows.contains { $0.rateDown > 0 && !$0.blocked }
        HStack(alignment: .center, spacing: 0) {
            VStack(spacing: 0) {
                ForEach(model.apps) { app in appRow(app) }
            }
            // The rows' highlight bleeds past the column, so their icons line up with the card's title.
            .padding(.horizontal, -8)
            .frame(width: Self.appColumn)
            Spacer(minLength: 96)
            VStack(spacing: Self.gap) {
                ForEach(model.exits) { exit in exitCard(exit) }
            }
            .frame(width: Self.exitColumn)
        }
        .frame(minHeight: 120)
        .coordinateSpace(.named(ExitFlowLayout.space))
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .background {
            ZStack {
                // The lines: drawn again only when the layout or the focus changes.
                Canvas { context, _ in layout.drawLines(in: &context, focus: focus) }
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
        .animation(reduceMotion ? nil : DS.spring, value: model.apps.map(\.id))
        .animation(reduceMotion ? nil : DS.spring, value: model.exits.map(\.id))
        .onChange(of: model.apps.map(\.id)) { _, ids in appY = appY.filter { ids.contains($0.key) } }
        .onChange(of: model.exits.map(\.id)) { _, ids in exitY = exitY.filter { ids.contains($0.key) } }
    }

    private func appRow(_ app: ExitFlowModel.App) -> some View {
        let mine = model.flows.filter { $0.app == app.id }
        let blockedOnly = mine.contains(where: \.blocked) && !mine.contains { !$0.blocked }
        let selected = selection == .app(app.id)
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
        .contextMenu { appMenu(app) }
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
        .contextMenu { exitMenu(exit) }
        .help(ExitFlowCard.help(exit))
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(ExitFlowLayout.space)).midY } action: { exitY[exit.id] = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Leaving one row clears the hover only when it is still that row's: the next row's enter
    /// may come first (otherwise the lines flash back to full strength between rows).
    private func onHover(_ item: ExitFlowLayout.Focus, _ inside: Bool) {
        if inside { hover = item } else if hover == item { hover = nil }
    }

    /// Clicking what is selected again clears the selection: the inspector shows the default exit.
    private func select(_ item: ActivitySelection) {
        withAnimation(reduceMotion ? nil : DS.spring) { selection = selection == item ? nil : item }
    }

    /// Faded while something else is in focus and no line links them.
    private func dims(_ item: ExitFlowLayout.Focus) -> Bool {
        guard let focus, focus != item else { return false }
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
        return blockedOnly ? name + "\n" + L("出口守护拦下了它的请求：出口未通过核实。详情在检查器") : name
    }

    @ViewBuilder private func appMenu(_ app: ExitFlowModel.App) -> some View {
        if app.folded == 0 {
            Button(L("在面板中查看连接")) { core.showPanel(.active) }
            if app.guarded {
                Button(L("打开出口守护")) { core.requestedPane = .egressGuard }
            } else if app.id != ExitFlowModel.unknownApp {
                Divider()
                Button(isPinned(app.id) ? L("取消总是显示") : L("总是显示")) { pin(app.id) }
                Button(L("不再显示")) { hide(app.id) }
            }
        }
    }

    @ViewBuilder private func exitMenu(_ exit: ExitFlowModel.Exit) -> some View {
        if let ip = exit.ip {
            Button(L("拷贝出口 IP")) { copyText(ip) }
        }
        Button(L("重新检测出口")) { Task { await core.refreshIPInfo(force: true) } }
        if case .guarded = exit.kind {
            Button(L("打开出口守护")) { core.requestedPane = .egressGuard }
        }
        if exit.id != ExitFlowModel.directID, exit.id != ExitFlowModel.foldedExitsID {
            Button(L("在策略页显示")) { core.requestedPane = .policy }
        }
    }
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
    }
    let lines: [Line]

    static func related(_ flow: ExitFlowModel.Flow, _ focus: Focus?) -> Bool {
        switch focus {
        case nil: true
        case .app(let id)?: flow.app == id
        case .exit(let id)?: flow.exit == id
        }
    }

    /// A line's width: the square root of its download (the figure written beside it), so one busy
    /// app does not swamp the rest, and never wider than the guard's lines need to stay first.
    static func width(_ flow: ExitFlowModel.Flow) -> CGFloat {
        flow.blocked ? 1.5 : max(1.5, min(8, (Double(flow.rateDown) / 1_000_000).squareRoot() * 5))
    }

    init(model: ExitFlowModel, size: CGSize, appY: [String: CGFloat], exitY: [String: CGFloat]) {
        guard size.width > 0 else { lines = []; return }
        let appIndex = Dictionary(uniqueKeysWithValues: model.apps.enumerated().map { ($1.id, $0) })
        let exitIndex = Dictionary(uniqueKeysWithValues: model.exits.enumerated().map { ($1.id, $0) })
        let mismatched = Set(model.exits.filter { $0.kind == .guarded(name: Self.name($0), verified: false) }.map(\.id))
        // From a little past the rates to the card's edge: no line touches the text or hangs in the air.
        let x0 = ExitFlowDiagram.appColumn + 12, x1 = size.width - ExitFlowDiagram.exitColumn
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
        lines = model.flows.compactMap { f in
            guard let y0 = starts[f.id], let y1 = ends[f.id] else { return nil }
            let from = CGPoint(x: x0, y: y0), to = CGPoint(x: x1, y: y1), mx = (x0 + x1) / 2
            var path = Path()
            path.move(to: from)
            path.addCurve(to: to, control1: CGPoint(x: mx, y: y0), control2: CGPoint(x: mx, y: y1))
            let tone: Tone = f.blocked ? .blocked : !f.guarded ? .plain : mismatched.contains(f.exit) ? .mismatch : .guarded
            let megabytes = Double(f.rateDown) / 1_000_000
            let step = megabytes < 0.1 ? 0 : megabytes < 1 ? 1 : 2
            return Line(flow: f, path: path, width: Self.width(f), tone: tone,
                        samples: Self.samples(from: from, to: to, mx: mx), speed: [0.08, 0.13, 0.2][step], count: [1, 2, 4][step])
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
        case .guarded: DS.accent
        case .mismatch, .blocked: Verdict.problem.color
        case .plain: DS.ink3
        }
    }

    func drawLines(in context: inout GraphicsContext, focus: Focus?) {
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
                context.stroke(line.path, with: .color(Self.ink(.plain).opacity(0.16 * alpha)), style: StrokeStyle(lineWidth: line.width, lineCap: .butt))
            }
        }
    }

    /// Dots along the lines with traffic, by time since the diagram appeared.
    func drawDots(in context: inout GraphicsContext, time: TimeInterval, focus: Focus?) {
        for line in lines where line.tone != .blocked && line.flow.rateDown > 0 {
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
                                           activeWindow: appearsActive, rate: item.down)
                                .frame(height: ExitFlowDiagram.appRow)
                        }
                        .buttonStyle(.plain)
                        .padding(.leading, 12)
                    }
                }
            }
        }
    }

    private func apps(of exit: ExitFlowModel.Exit) -> [(app: ExitFlowModel.App, down: UInt64, blockedOnly: Bool)] {
        let flows = model.flows.filter { $0.exit == exit.id }
        return model.apps.compactMap { app in
            let mine = flows.filter { $0.app == app.id }
            guard !mine.isEmpty else { return nil }
            let down = mine.filter { !$0.blocked }.reduce(UInt64(0)) { $0 &+ $1.rateDown }
            return (app, down, mine.allSatisfy(\.blocked))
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
    /// The rate to show, when it is one exit's share rather than the app's whole traffic.
    var rate: UInt64?

    private var name: String {
        app.folded > 0 ? String(format: L("其他 %lld 个"), app.folded)
            : app.id == ExitFlowModel.unknownApp ? L("未知应用") : AppNames.display(app.id)
    }
    private var down: UInt64 { rate ?? app.rateDown }
    private var reading: String { down == 0 ? L("无流量") : "↓ " + DisplayFormat.rate(Double(down)) }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if app.folded > 0 {
                    Image(systemName: "ellipsis.circle").font(DS.body).imageScale(.large).foregroundStyle(DS.ink3)
                } else {
                    Image(nsImage: AppNames.icon(app.id == ExitFlowModel.unknownApp ? nil : app.id)).resizable()
                }
            }
            .frame(width: 22, height: 22)
            Text(verbatim: name).font(DS.body).foregroundStyle(app.folded > 0 ? DS.ink2 : DS.ink).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            if blockedOnly {
                Text(L("已拦截")).font(DS.footnote).foregroundStyle(Verdict.problem.color)
            } else {
                Text(verbatim: reading).font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink3)
            }
        }
        .padding(.horizontal, 8)
        .frame(maxHeight: .infinity)
        .background {
            if selected { ExitFlowSelection(activeWindow: activeWindow) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(blockedOnly ? "\(name)，\(L("已拦截"))" : "\(name)，\(down == 0 ? L("无流量") : L("下载") + " " + DisplayFormat.rate(Double(down)))")
    }
}

/// The selected row or card: the selection colour as an edge, grey while the window is not in front.
struct ExitFlowSelection: View {
    let activeWindow: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous)
            .strokeBorder(activeWindow ? AnyShapeStyle(DS.accent) : AnyShapeStyle(.secondary), lineWidth: 2)
    }
}

/// An exit on the right: where it is, its address, the group, its traffic, the guard.
struct ExitFlowCard: View {
    let exit: ExitFlowModel.Exit
    var selected = false
    var activeWindow = true

    static func title(_ exit: ExitFlowModel.Exit) -> String {
        switch exit.kind {
        case .direct: L("直连")
        case .folded(let n): String(format: L("其他 %lld 个出口"), n)
        default: exit.node
        }
    }
    private var tag: (String, Color)? { Self.tag(exit) }
    /// The card's tag, also the inspector header's: the guard's verdict, or 默认.
    static func tag(_ exit: ExitFlowModel.Exit) -> (String, Color)? {
        switch exit.kind {
        case .guarded(_, let verified?): verified ? (L("守护 · 已核实"), DS.accent) : (L("守护 · 出口不符"), Verdict.problem.color)
        case .guarded: (L("守护 · 检测中"), DS.ink3)
        case .default: (L("默认"), DS.ink3)
        case .direct: exit.isDefault ? (L("默认"), DS.ink3) : nil
        case .policy, .folded: nil
        }
    }
    /// The group it leaves through; "默认 · " first when the default route takes a guarded exit.
    static func route(_ exit: ExitFlowModel.Exit) -> String? {
        let base: String? = switch exit.kind {
        case .direct: nil
        case .folded: L("流量较小的出口")
        default: exit.group.map { String(format: L("经%@"), $0) }
        }
        if exit.isDefault, case .guarded = exit.kind { return [L("默认"), base].compactMap { $0 }.joined(separator: " · ") }
        return base
    }
    static func help(_ exit: ExitFlowModel.Exit) -> String {
        var lines = [title(exit)]
        if case .guarded(_, let verified) = exit.kind {
            lines.append(verified == true ? L("出口已通过出口守护核实") : verified == false ? L("出口不在允许范围内：经它的守护请求会被拦截") : L("出口守护正在检测这个出口"))
        }
        if exit.blocked > 0 { lines.append(String(format: L("近 10 分钟拦截 %lld 次，原因与记录在检查器"), exit.blocked)) }
        lines.append(L("点按在检查器中查看详情"))
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let flag = Self.flag(exit) { Text(verbatim: flag).font(DS.body).frame(width: 20, alignment: .leading) }
                else if let symbol = Self.symbol(exit) {
                    Image(systemName: symbol).font(DS.body).foregroundStyle(DS.ink2).frame(width: 20, alignment: .leading).accessibilityHidden(true)
                }
                Text(verbatim: Self.title(exit)).font(DS.bodyStrong).foregroundStyle(DS.ink).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if let tag { Text(verbatim: tag.0).font(DS.footnote).foregroundStyle(tag.1).lineLimit(1) }
            }
            // The checked address where there is one; other exits are named by their node until
            // the core checks every exit (7.4, step ④).
            if let ip = exit.ip {
                Text(verbatim: ip).font(DS.code).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let route = Self.route(exit) {
                    Text(verbatim: route).font(DS.footnote).foregroundStyle(DS.ink3).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(verbatim: exit.rateDown == 0 ? L("无流量") : "↓ " + DisplayFormat.rate(Double(exit.rateDown)))
                    .font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink3)
            }
            if exit.blocked > 0 {
                Text(String(format: L("近 10 分钟拦截 %lld 次"), exit.blocked)).font(DS.footnote).foregroundStyle(Verdict.problem.color)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A tile inside the card, the system's fill (no second card of the same colour, no edge).
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .overlay { if selected { ExitFlowSelection(activeWindow: activeWindow) } }
        .contentShape(RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([Self.title(exit), tag?.0, exit.ip, Self.route(exit),
                             exit.rateDown == 0 ? L("无流量") : "\(L("下载")) \(DisplayFormat.rate(Double(exit.rateDown)))",
                             exit.blocked > 0 ? String(format: L("近 10 分钟拦截 %lld 次"), exit.blocked) : nil].compactMap { $0 }.joined(separator: "，"))
    }

    /// The region's flag before the name (content, design-system.md 6.5), unless the node's own
    /// name already starts with one; nil where there is no region (direct, an unknown one).
    static func flag(_ exit: ExitFlowModel.Exit) -> String? {
        switch exit.kind {
        case .direct, .folded: nil
        default:
            exit.node.unicodeScalars.first.map { (0x1F1E6...0x1F1FF).contains($0.value) } == true ? nil : NodeRegion.flag(for: exit.node)
        }
    }

    /// An SF Symbol where there is no flag (design-system.md 6.5: symbols only, no emoji): direct
    /// is the app's direct symbol (`arrow.left.and.right`, as the outbound mode and the policy
    /// flow), a node of no known region a globe. Nil when a flag is drawn or the name has one.
    static func symbol(_ exit: ExitFlowModel.Exit) -> String? {
        switch exit.kind {
        case .direct: "arrow.left.and.right"
        case .folded: nil
        default: flag(exit) == nil && exit.node.unicodeScalars.first.map { (0x1F1E6...0x1F1FF).contains($0.value) } != true ? "globe" : nil
        }
    }
}

/// What is selected in the exit flow; nil shows the default exit in the inspector.
enum ActivitySelection: Hashable {
    case app(String)
    case exit(String)
}

extension ExitFlowModel {
    /// The model from the live state: the connections, the guard's status and the routing. The
    /// default exit is the configured route's, drawn even while the core is stopped (7.4).
    @MainActor static func live(core: Core, guardStatus: GuardStatus?, connections: [ActiveConnection], mode: Mode = .automatic,
                                pinned: Set<String> = [], hidden: Set<String> = [], keep: Set<String> = [], now: Date = Date()) -> ExitFlowModel {
        let lookup = core.latencyLookup
        let guards = (guardStatus?.guards ?? []).map { g in
            Guard(name: g.name, policy: g.policy,
                  // The node the group uses now; nothing while the group is not resolved yet (no catalog).
                  currentNode: lookup.leaf(g.policy).flatMap { $0 == g.policy ? nil : $0 },
                  exitIPs: Dictionary(g.nodes.map { ($0.node, $0.ips) }, uniquingKeysWith: { a, _ in a }),
                  verified: Dictionary(g.nodes.map { ($0.node, $0.allowed) }, uniquingKeysWith: { a, _ in a }),
                  recent: g.recent.map { .init(app: $0.process, node: $0.node, time: $0.date, reason: $0.reason) })
        }
        let flows = connections.map {
            Connection(app: $0.process, policy: $0.policy, chain: $0.chain, outbound: $0.outbound, rateDown: $0.rateDown, rateUp: $0.rateUp)
        }
        let defaultNode = core.currentOutboundReference
        return make(connections: flows, guards: guards, defaultNode: defaultNode.isEmpty ? nil : defaultNode,
                    defaultIP: core.publicIPAddresses[.ipv4]?.ip, mode: mode, pinned: pinned, hidden: hidden, keep: keep, now: now)
    }
}
