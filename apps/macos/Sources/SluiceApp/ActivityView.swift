import SluiceMenuKit
import Charts
import SwiftUI

/// The activity page (`docs/design-system.md` 9.4), written the way macOS writes its status
/// pages: a grouped form of sections and rows, every size and surface the system's. Four
/// sections in order of what a proxy user comes for: is it working, where does the default
/// traffic leave, can I reach the services I use, and (smallest) who is using the network.
struct ActivityView: View {
    @Environment(Core.self) var core
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        // The live feed is read here, inside `LiveScope`, and handed down: a section reading it
        // itself would not redraw when it changes.
        let running = core.state == .running
        ActivityColumns(events: core.events, pane: $pane, nodesIntent: $nodesIntent,
                        failing: running ? ActivityFacts.failingTargets(core.connections, now: Date()) : [],
                        rates: core.displayedRates, history: core.rateHistory,
                        connections: core.activeConnections, traffic: core.traffic)
        .paneHeader { PaneHeader(title: "活动", inToolbar: true) {} trailing: {} }
        // The traffic section reads live per-connection speeds: without this the core was never
        // asked for them here, and they stayed at zero.
        .onPageVisibility { visible in core.observeActiveConnections(visible, source: "activity") }
    }
}

/// The page's layout (`design-system.md` 9.4): one column of system groups, or two when the
/// page is wide enough for two groups side by side. In two columns the left one answers "is it
/// working, where does traffic leave" and the right one "can I reach my services, who uses the
/// network"; the setup steps, while unfinished, take the right of a first row beside the
/// status, so exceptions stay first. Columns keep their own heights.
struct ActivityColumns: View {
    @Environment(Core.self) private var core
    @ObservedObject var events: AppEvents
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?
    let failing: [ActivityFacts.FailingTarget]
    let rates: DisplayedRates
    let history: [TrafficRatePoint]
    let connections: [ActiveConnection]
    let traffic: Traffic?
    @AppStorage(GettingStartedStep.hiddenKey) private var setupHidden = false
    @AppStorage(GettingStartedStep.customKey) private var customChosen = false
    @State private var width: CGFloat = 0
    /// Two grouped forms side by side need about this much room; below it, one column.
    static let twoColumnWidth: CGFloat = 1000

    var body: some View {
        let setup = !setupHidden && GettingStartedStep.current(core, customChosen: customChosen).contains { !$0.done }
        Group {
            if width >= Self.twoColumnWidth {
                ScrollView {
                    VStack(spacing: 0) {
                        // Every row is two columns, so the groups' edges line up (a grouped form
                        // spanning the page keeps the system's narrower reading width). The status
                        // with its exceptions always opens the left column.
                        if setup {
                            HStack(alignment: .top, spacing: 0) {
                                column { conclusion(.status) }
                                column { conclusion(.setup) }
                            }
                        }
                        HStack(alignment: .top, spacing: 0) {
                            column {
                                if !setup { conclusion(.status) }
                                ExitRouteCard(pane: $pane)
                            }
                            column {
                                ActivityServicesSection(pane: $pane)
                                trafficSection
                            }
                        }
                    }
                }
                // One surface under both columns, as the single grouped form has: columns of
                // different heights then end on the same colour, not on the page backdrop.
                .background(Color(nsColor: .windowBackgroundColor))
            } else {
                Form {
                    conclusion(.both)
                    ExitRouteCard(pane: $pane)
                    ActivityServicesSection(pane: $pane)
                    trafficSection
                }
                .formStyle(.grouped)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { if width != $0 { width = $0 } }
    }

    private func conclusion(_ part: ActivityConclusion.Part) -> some View {
        ActivityConclusion(events: events, pane: $pane, nodesIntent: $nodesIntent, failing: failing, part: part)
    }

    private var trafficSection: some View {
        ActivityTrafficSection(pane: $pane, rates: rates, history: history, connections: connections, traffic: traffic)
    }

    /// A system grouped form sized to its content, so columns scroll together in the page.
    private func column<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Form { content() }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A section's title: the category's coloured line symbol and the name, in the system's section
/// header style (`design-system.md` 7: the coloured line icons stay; no filled tiles), with
/// the section's one action on the right.
struct FormSectionTitle<Trailing: View>: View {
    let text: String
    let icon: String
    var tint: Color
    var trailing: Trailing

    init(text: String, icon: String, tint: Color, @ViewBuilder trailing: () -> Trailing) {
        self.text = text; self.icon = icon; self.tint = tint; self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Label {
                Text(L(text))
            } icon: {
                Image(systemName: icon).foregroundStyle(tint).frame(width: 18)
            }
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension FormSectionTitle where Trailing == EmptyView {
    init(text: String, icon: String, tint: Color) {
        self.text = text; self.icon = icon; self.tint = tint; self.trailing = EmptyView()
    }
}

/// The services the user cares about (9.4 section 3): the guarded ones and those with an account
/// in Sluice, each with the line its traffic actually takes (`/v1/route`) and whether it is
/// guarded. No reachability probe yet: that is the core's job (K3), so a row never pretends.
struct ActivityServicesSection: View {
    @Environment(\.pageActive) private var pageActive
    @Environment(Core.self) private var core
    @ObservedObject private var chatGPT = CodexExtensionManager.shared
    @ObservedObject private var claude = CodexExtensionManager.claude
    @Binding var pane: Pane?
    /// Each service's route as worded and whether the core refuses it, by entry name; nil while
    /// it is being looked up. Starts from the last answers, so a section rebuilt (the page
    /// switching between one and two columns) keeps them instead of showing 查询中 again.
    @State private var routes: [String: (words: String, held: Bool)] = Self.lastRoutes
    @MainActor private static var lastRoutes: [String: (words: String, held: Bool)] = [:]

    private var services: [(entry: EgressGuardSettings.Entry, guarded: Bool)] {
        let guarded = core.guardSettings.entries
        var out = guarded.map { ($0, true) }
        for (id, accounts) in [("chatgpt", chatGPT.snapshot?.accounts.count ?? 0), ("claude", claude.snapshot?.accounts.count ?? 0)]
        where accounts > 0 && !guarded.contains(where: { $0.name == id }) {
            if let preset = EgressGuardPreset.all.first(where: { $0.id == id }) { out.append((preset.entry(policy: "", expect: []), false)) }
        }
        return out
    }

    var body: some View {
        let services = services
        Section {
            if services.isEmpty {
                Button { pane = .egressGuard } label: {
                    HStack {
                        Text("添加要守护的服务").font(DS.body)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink3)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            ForEach(services, id: \.entry.name) { service in
                LabeledContent {
                    let route = core.state == .running ? routes[service.entry.name] : nil
                    let held = route?.held == true
                    HStack(spacing: 8) {
                        Text(core.state == .running ? route?.words ?? L("查询中") : "—")
                            .font(DS.body).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.middle)
                        // A guarded service the core refuses is the guard holding it until its exit
                        // passes the check (mismatched or not yet verified), not a rule's REJECT.
                        // Only that exception is coloured.
                        if service.guarded {
                            Text(held ? L("出口未通过核实，已拦截") : L("守护中")).font(DS.footnote).foregroundStyle(held ? DS.fail : DS.ink2)
                        }
                    }
                } label: {
                    Label {
                        Text(verbatim: L(service.entry.title)).font(DS.body).lineLimit(1)
                    } icon: {
                        GuardIcon(entry: service.entry, size: 18)
                    }
                }
            }
        } header: {
            FormSectionTitle(text: "服务", icon: "checkmark.shield", tint: DS.Hue.violet.color)
        }
        .task(id: "\(pageActive)|\(core.ipInfoRouteKey)|\(services.map(\.entry.name).joined(separator: ","))") {
            guard pageActive, core.state == .running else { return }
            var next: [String: (words: String, held: Bool)] = [:]
            for service in services {
                guard let domain = service.entry.domains.first(where: { !$0.contains("*") }) else { continue }
                if let route = try? await core.route("\(domain):443") {
                    next[service.entry.name] = (Self.words(route), route.outbound.uppercased().hasPrefix("REJECT"))
                }
                // A replaced or hidden page's partial answers must not overwrite the current ones.
                if Task.isCancelled { return }
            }
            routes = next
            Self.lastRoutes = next
        }
    }

    /// "直连", "经 Proxy", or "经 AI › 美国 02" when a group picked the node.
    static func words(_ route: RouteResult) -> String {
        let outbound = route.outbound.uppercased()
        if outbound == "DIRECT" { return L("直连") }
        if outbound.hasPrefix("REJECT") {
            let policy = route.policy.components(separatedBy: " → ").first ?? route.policy
            return policy.isEmpty || policy.uppercased().hasPrefix("REJECT") ? L("已拒绝") : String(format: L("经 %@"), policy)
        }
        let node = subscriptionNodeLabel(route.outbound)
        let policy = route.policy.components(separatedBy: " → ").first ?? route.policy
        return policy.isEmpty || policy == route.outbound ? String(format: L("经 %@"), node) : String(format: L("经 %@ › %@"), policy, node)
    }
}

/// Live traffic, the smallest section (9.4 section 4): the two rates, a low chart of the last
/// minute with the system's axes, the three busiest apps with where their traffic goes, and
/// the way to every connection.
struct ActivityTrafficSection: View {
    @Environment(Core.self) private var core
    @Binding var pane: Pane?
    let rates: DisplayedRates
    let history: [TrafficRatePoint]
    let connections: [ActiveConnection]
    let traffic: Traffic?
    @State private var calmRates = DashboardRateSampler()

    private var waiting: String? {
        if core.state != .running { return L("内核运行后显示经过 Sluice 的流量") }
        let takingOver = core.displayedSystemProxyOn || core.displayedEnhancedModeOn
        // Manual use through the ports counts too: whatever the last minute's rates show.
        let moved = (traffic?.up ?? 0) + (traffic?.down ?? 0) > 0 || !connections.isEmpty
            || history.contains { $0.up + $0.down > 0 }
        return !takingOver && !moved ? L("接管后显示经过 Sluice 的流量") : nil
    }

    var body: some View {
        Section {
            if let waiting {
                Text(waiting).font(DS.body).foregroundStyle(DS.ink2)
            } else {
                HStack(spacing: 16) {
                    rate("↓", calmRates.rates.down, color: DS.trafficDown)
                    rate("↑", calmRates.rates.up, color: DS.trafficUp)
                    Spacer(minLength: 0)
                }
                chart(history)
                ForEach(apps, id: \.app) { use in
                    LabeledContent {
                        HStack(spacing: 12) {
                            Text("↓ " + formatBytes(use.rate) + "/s").font(DS.body.monospacedDigit()).foregroundStyle(DS.ink2)
                            Text(Self.word(use.route)).font(DS.footnote).foregroundStyle(Self.tone(use.route))
                                .frame(minWidth: 28, alignment: .trailing)
                        }
                    } label: {
                        Label {
                            Text(use.app).font(DS.body).lineLimit(1).truncationMode(.tail)
                        } icon: {
                            Image(nsImage: AppNames.icon(use.app)).resizable().frame(width: 18, height: 18)
                        }
                    }
                }
                Button { core.showPanel(.active) } label: {
                    HStack {
                        Text(String(format: L("在面板中查看全部 %lld 个连接"), max(traffic?.active ?? 0, connections.count))).font(DS.body)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(DS.footnote.weight(.semibold)).foregroundStyle(DS.ink3)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            FormSectionTitle(text: "流量", icon: "waveform.path", tint: DS.Hue.sapphire.color)
        }
        .onChange(of: history.last?.time, initial: true) {
            if let sample = history.last { calmRates.record(up: sample.up, down: sample.down, at: sample.time) }
        }
        .onChange(of: core.state == .running) { _, running in if !running { calmRates = DashboardRateSampler() } }
    }

    private var apps: [ActivityFacts.AppUse] {
        ActivityFacts.busiestApps(connections.map { connection in
            let app = AppNames.client(name: connection.process, path: connection.processPath, ownRequest: false, pid: connection.pid)
                ?? connection.process ?? L("未知")
            return .init(app: app, outbound: connection.outbound, rate: Double(connection.rateDown) + Double(connection.rateUp))
        }).filter { $0.rate > 0 }
    }

    static func word(_ route: ActivityFacts.Route) -> String {
        switch route {
        case .proxy: L("代理")
        case .direct: L("直连")
        case .mixed: L("混合")
        }
    }

    /// The outbound category colours (`Semantic`); both at once has no category of its own.
    static func tone(_ route: ActivityFacts.Route) -> Color {
        switch route {
        case .proxy: Semantic.outbound("PROXY")
        case .direct: Semantic.outbound("DIRECT")
        case .mixed: DS.ink2
        }
    }

    private func rate(_ arrow: String, _ value: DisplayedRate, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(arrow + " " + value.formatted.number + " " + value.formatted.unit + "/s").font(DS.bodyStrong.monospacedDigit())
                .liveFigure(value.value)
        }
    }

    private func chart(_ history: [TrafficRatePoint]) -> some View {
        let last = history.last?.time ?? Date()
        let start = last.addingTimeInterval(-60)
        let recent = history.filter { $0.time >= start }
        let peak = recent.map { max($0.up, $0.down) }.max() ?? 0
        return Chart {
            ForEach(recent) { value in
                AreaMark(x: .value("时间", value.time), y: .value("速率", value.down), series: .value("方向", "下载"))
                    .foregroundStyle(LinearGradient(colors: [DS.trafficDown.opacity(0.24), DS.trafficDown.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    .interpolationMethod(.monotone)
                LineMark(x: .value("时间", value.time), y: .value("速率", value.down), series: .value("方向", "下载"))
                    .foregroundStyle(DS.trafficDown).interpolationMethod(.monotone)
                LineMark(x: .value("时间", value.time), y: .value("速率", value.up), series: .value("方向", "上传"))
                    .foregroundStyle(DS.trafficUp).interpolationMethod(.monotone)
            }
        }
        .chartXScale(domain: start...last, range: .plotDimension(padding: 0))
        .chartYScale(domain: 0...max(peak * 1.15, 1024))
        .chartXAxis {
            AxisMarks(values: [start, last]) { value in
                AxisValueLabel(anchor: value.index == 0 ? .topLeading : .topTrailing) {
                    Text(value.index == 0 ? L("60 秒前") : L("现在"))
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 2)) { value in
                AxisGridLine()
                AxisValueLabel { if let rate = value.as(Double.self) { Text(formatBytes(rate) + "/s") } }
            }
        }
        .frame(height: 80)
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("最近 60 秒的流量")
        .accessibilityValue("下载每秒 \(rates.down.formatted.text)，上传每秒 \(rates.up.formatted.text)")
    }
}

/// A single header, inset, height and baseline rhythm for dashboard cards.
private struct DashboardRouteLayout: Layout {
    private func widths(_ width: CGFloat) -> [CGFloat] {
        let available = max(0, width - 2)
        return [available / 3, 1, available / 3, 1, available / 3]
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 900
        let heights = zip(subviews, widths(width)).map { $0.sizeThatFits(.init(width: $1, height: nil)).height }
        return CGSize(width: width, height: heights.max() ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(bounds.width)) {
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: .init(width: width, height: bounds.height))
            x += width
        }
    }
}

struct DashboardCard<Content: View>: View {
    let title: String
    let icon: String
    var tint: Color?
    var note = ""
    var action: (title: String, icon: String, perform: () -> Void)? = nil
    var actionEnabled = true
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                CardTitle(text: title, icon: icon, tint: tint)
                Spacer(minLength: 8)
                if !note.isEmpty { Text(note).font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink3)
                    .fixedSize(horizontal: false, vertical: true) }
                if let action {
                    Button(L(action.title), systemImage: action.icon, action: action.perform)
                        .inlineLink()
                        .disabled(!actionEnabled).fixedSize().appHelp(action.title)
                }
            }
            // Content sits in the middle of the space under the title, so a short card has even
            // margins above and below instead of an empty band at the bottom.
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .modifier(DashboardSurface())
    }
}

/// A dashboard block's surface: a card, or on a flat page a block under a hairline.
private struct DashboardSurface: ViewModifier {
    @Environment(\.flatSurfaces) private var flat
    func body(content: Content) -> some View {
        if flat {
            content.frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: DS.dashboardCardHeight - DS.cardPadding, alignment: .topLeading)
                .flatBlock()
        } else {
            content.padding(DS.cardPadding)
                .frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: DS.dashboardCardHeight, alignment: .topLeading)
                .glass()
        }
    }
}

struct TrafficCard: View {
    let up: DisplayedRate
    let down: DisplayedRate
    let history: [TrafficRatePoint]
    var running = true
    /// Shown alone when there is nothing to read (not running, or nothing goes through Sluice).
    var waiting: String? = nil
    /// Bytes moved since the core started.
    var totalUp: UInt64?
    var totalDown: UInt64?
    /// The app downloading fastest now, and the share of current traffic through the proxy.
    var topApp: (name: String, rate: Double)?
    var proxyShare: Double?
    @State private var calmRates = DashboardRateSampler()
    @State private var peakFormatter = RateUnitFormatter()
    @State private var peakText = "0 B/s"

    var body: some View {
        let peak = history.map { max($0.up, $0.down) }.max() ?? 0
        DashboardCard(title: "实时流量", icon: "waveform.path", tint: DS.Hue.sapphire.color, note: waiting == nil && peak > 0 ? String(format: L("峰值 %@"), peakText) : "") {
            if let waiting {
                Text(waiting).font(DS.body).foregroundStyle(DS.ink2)
                Spacer(minLength: 0)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    rate("下载", value: calmRates.rates.down, color: DS.trafficDown, total: totalDown)
                    rate("上传", value: calmRates.rates.up, color: DS.trafficUp, total: totalUp)
                }
                Chart {
                    ForEach(history) { value in
                        let position = value.time
                        AreaMark(x: .value("采样", position), y: .value("速率", value.down), series: .value("方向", "下载"))
                            .foregroundStyle(LinearGradient(colors: [DS.trafficDown.opacity(0.16), DS.trafficDown.opacity(0.02)], startPoint: .top, endPoint: .bottom)).interpolationMethod(.monotone)
                        LineMark(x: .value("采样", position), y: .value("速率", value.down), series: .value("方向", "下载"))
                            .foregroundStyle(DS.trafficDown).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round)).interpolationMethod(.monotone)
                        LineMark(x: .value("采样", position), y: .value("速率", value.up), series: .value("方向", "上传"))
                            .foregroundStyle(DS.trafficUp).lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round)).interpolationMethod(.monotone)
                    }
                }
                .chartXScale(domain: chartStart...(history.last?.time ?? Date())).chartYScale(domain: 0...max(peak * 1.2, 1024))
                .chartXAxis(.hidden).chartYAxis(.hidden)
                .chartBackground { _ in
                    if running && peak > 0 {
                        VStack(spacing: 0) {
                            ForEach(0..<3) { _ in
                                Spacer()
                                Rectangle().fill(DS.hairline).frame(height: 0.5)
                            }
                        }
                    }
                }
                .overlay {
                    // While running, the line under the chart already says nothing is moving.
                    if !running {
                        Text("启动后显示实时流量").font(DS.body).foregroundStyle(DS.ink3)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("最近 60 次流量采样")
                .accessibilityValue("下载每秒 \(down.formatted.text)，上传每秒 \(up.formatted.text)")
                .frame(maxHeight: .infinity)
                // Keep both facts inside the card; narrow cards give the route shares their own row.
                if running {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { transferSource; Spacer(minLength: 8); routeShares }
                        VStack(alignment: .leading, spacing: 4) {
                            transferSource
                            routeShares
                        }
                    }
                }
            }
        }
        .onChange(of: history.last?.time, initial: true) {
            if let sample = history.last { calmRates.record(up: sample.up, down: sample.down, at: sample.time) }
        }
        .onChange(of: running) { if !running { calmRates = DashboardRateSampler() } }
        .onChange(of: peak, initial: true) { peakText = peakFormatter.format(peak).text }
    }

    private var transferSource: some View {
        HStack(spacing: 8) {
            if let topApp {
                Image(nsImage: AppNames.icon(topApp.name)).resizable().frame(width: 14, height: 14)
                Text(topApp.name).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
                Text("↓ " + formatBytes(Double(topApp.rate)) + "/s").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3).fixedSize()
            } else {
                Text(running ? "当前没有应用在传输" : "启动后显示").font(DS.footnote).foregroundStyle(DS.ink3)
            }
        }
    }

    private var routeShares: some View {
        HStack(spacing: 8) {
            if let proxyShare {
                Circle().fill(DS.accent).frame(width: 6, height: 6)
                Text("代理 \(Int((proxyShare * 100).rounded()))%").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
                Circle().fill(DS.ok).frame(width: 6, height: 6).padding(.leading, 4)
                Text("直连 \(100 - Int((proxyShare * 100).rounded()))%").font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// Up to the last 60 s; a short history fills the width instead of hugging the right edge.
    private var chartStart: Date {
        let last = history.last?.time ?? Date()
        let window = last.addingTimeInterval(-59)
        let lower = max(history.first?.time ?? window, window)
        return lower < last ? lower : window
    }

    private func rate(_ title: String, value: DisplayedRate, color: Color, total: UInt64?) -> some View {
        let number = value.formatted.number, unit = value.formatted.unit + "/s"
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(number).font(DS.figure).liveFigure(Double(number) ?? 0).fixedSize(horizontal: true, vertical: false)
                Text(unit).font(DS.bodyStrong).foregroundStyle(DS.ink2)
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .animation(.easeOut(duration: 0.25), value: number)
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(DS.body).foregroundStyle(DS.ink2)
                if let total {
                    Text("· 本次 " + formatBytes(Double(total))).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink3)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

