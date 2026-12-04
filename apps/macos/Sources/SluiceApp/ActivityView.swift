import SluiceMenuKit
import Charts
import SwiftUI

/// The dashboard uses one column grid and one card shell for all four metrics.
struct ActivityView: View {
    @Environment(Core.self) var core
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?
    @State private var topBy = 0

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        ScrollViewReader { _ in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.sectionGap) {
                    // `docs/design-system.md` 9.4: the conclusion (and the setup steps while
                    // unfinished), the route out, then live traffic and who is online. Nothing
                    // here repeats the sidebar, the toolbar or another page.
                    ActivityConclusion(events: core.events, pane: $pane, nodesIntent: $nodesIntent).entrance(0)
                    ExitRouteCard(pane: $pane).entrance(1)
                    // The two blocks carry their own titles; no section title over them.
                    VStack(alignment: .leading, spacing: 12) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: DS.sectionGap) {
                                trafficCard.frame(minWidth: 0, maxWidth: .infinity)
                                connectionsCard.frame(minWidth: 0, maxWidth: .infinity)
                            }
                            .frame(minWidth: 640)
                            VStack(spacing: DS.sectionGap) {
                                trafficCard
                                connectionsCard
                            }
                        }
                    }.entrance(2)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
                // The page is the one surface: blocks sit on it (design-system.md 4.7).
                .environment(\.flatSurfaces, true)
            }
            .paneHeader { PaneHeader(title: "活动", subtitle: Pane.activity.subtitle) }
            // The cards read live per-connection speeds (who is downloading, the proxy share):
            // without this the core was never asked for them here, and they stayed at zero.
            .onPageVisibility { visible in core.observeActiveConnections(visible, source: "activity") }
        }
    }

    private var trafficCard: some View {
        // Who is moving data right now, and how much of it goes through the proxy.
        var byApp: [String: Double] = [:]
        var proxied: Double = 0, direct: Double = 0
        for connection in core.activeConnections where connection.rateDown > 0 || connection.rateUp > 0 {
            let app = AppNames.client(name: connection.process, path: connection.processPath, ownRequest: false, pid: connection.pid)
                ?? connection.process ?? L("未知")
            byApp[app, default: 0] += Double(connection.rateDown)
            if connection.outbound.uppercased() == "DIRECT" { direct += Double(connection.rateDown) + Double(connection.rateUp) }
            else if !connection.outbound.uppercased().hasPrefix("REJECT") { proxied += Double(connection.rateDown) + Double(connection.rateUp) }
        }
        let top = byApp.max { $0.value < $1.value }.flatMap { $0.value > 0 ? $0 : nil }
        return TrafficCard(up: core.displayedRates.up, down: core.displayedRates.down, history: core.rateHistory, running: core.state == .running,
                           waiting: waiting(for: "流量"),
                           totalUp: core.traffic?.up, totalDown: core.traffic?.down,
                           topApp: top.map { ($0.key, $0.value) },
                           proxyShare: proxied + direct > 0 ? Double(proxied) / Double(proxied + direct) : nil)
    }

    /// Why a block has nothing to read yet, or nil when it has: a zero reading means something
    /// only while Sluice runs and carries traffic (`design-system.md` 4.2).
    private func waiting(for what: String) -> String? {
        if core.state != .running { return L(what == "流量" ? "内核运行后显示经过 Sluice 的流量" : "内核运行后显示正在联网的应用") }
        let takingOver = core.displayedSystemProxyOn || core.displayedEnhancedModeOn
        let moved = (core.traffic?.up ?? 0) + (core.traffic?.down ?? 0) > 0 || !core.activeConnections.isEmpty
        if !takingOver && !moved { return L(what == "流量" ? "接管后显示经过 Sluice 的流量" : "接管后显示正在联网的应用") }
        return nil
    }

    /// Who is online right now and how it leaves: the total, one bar split into proxy, direct and
    /// reject, then the apps holding the most connections with their live download speed.
    private var connectionsCard: some View {
        struct App { var count = 0; var down: Double = 0 }
        var byApp: [String: App] = [:]
        var proxied = 0, direct = 0, rejected = 0
        for connection in core.activeConnections {
            let outbound = connection.outbound.uppercased()
            if outbound == "DIRECT" { direct += 1 } else if outbound.hasPrefix("REJECT") { rejected += 1 } else { proxied += 1 }
            let app = AppNames.client(name: connection.process, path: connection.processPath, ownRequest: false, pid: connection.pid)
                ?? connection.process ?? L("未知")
            byApp[app, default: App()].count += 1
            byApp[app, default: App()].down += Double(connection.rateDown)
        }
        let apps = byApp.sorted { $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count }.prefix(3)
        let total = max(core.traffic?.active ?? 0, core.activeConnections.count)
        let routes: [(String, Int, Color)] = [("代理", proxied, DS.accent), ("直连", direct, DS.ok), ("拒绝", rejected, DS.fail)]
        return DashboardCard(title: "活动连接", icon: "point.3.connected.trianglepath.dotted", tint: DS.Hue.teal.color,
                             action: ("在请求页查看", "arrow.up.forward", { pane = .requests })) {
            if let waiting = waiting(for: "连接") {
                Text(waiting).font(DS.small).foregroundStyle(DS.ink2)
            } else if total == 0 {
                Text("暂无活动连接").font(DS.small).foregroundStyle(DS.ink2)
            } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: "\(total)").font(DS.figureMedium).monospacedDigit().liveFigure(Double(total))
                    Text("个连接").font(DS.small).foregroundStyle(DS.ink2)
                }
                Spacer(minLength: 8)
                ForEach(routes, id: \.0) { name, count, color in
                    HStack(spacing: 4) {
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text(L(name)).font(DS.caption).foregroundStyle(DS.ink2)
                        Text(verbatim: "\(count)").font(DS.captionStrong.monospacedDigit()).liveFigure(Double(count))
                    }
                }
            }
            // One bar, three segments: how the live connections leave.
            GeometryReader { g in
                let sum = max(proxied + direct + rejected, 1)
                HStack(spacing: 2) {
                    ForEach(routes.filter { $0.1 > 0 }, id: \.0) { _, count, color in
                        Capsule().fill(color).frame(width: max(4, (g.size.width - 4) * CGFloat(count) / CGFloat(sum)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Capsule().fill(DS.hairline))
                .animation(DS.spring, value: [proxied, direct, rejected])
            }
            .frame(height: 6)
            .accessibilityLabel(L("代理 \(proxied)，直连 \(direct)，拒绝 \(rejected)"))
            VStack(spacing: 0) {
                ForEach(Array(apps.enumerated()), id: \.element.key) { index, app in
                    HStack(spacing: DS.gap) {
                        Image(nsImage: AppNames.icon(app.key)).resizable().frame(width: 18, height: 18)
                        Text(app.key).font(DS.small).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 8)
                        Text(app.value.down > 0 ? "↓ " + formatBytes(Double(app.value.down)) + "/s" : "")
                            .font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3).lineLimit(1)
                        Text("\(app.value.count)").font(DS.smallStrong.monospacedDigit())
                            .frame(minWidth: 24, alignment: .trailing)
                    }
                    .padding(.vertical, 4)
                    if index < apps.count - 1 { Divider().opacity(0.45) }
                }
            }
            }
            // Top-aligned like the traffic block beside it, so the two figures sit on one line.
            Spacer(minLength: 0)
        }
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
                if !note.isEmpty { Text(note).font(DS.caption).monospacedDigit().foregroundStyle(DS.ink3)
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
                Text(waiting).font(DS.small).foregroundStyle(DS.ink2)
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
                        Text("启动后显示实时流量").font(DS.small).foregroundStyle(DS.ink3)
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
                Text(topApp.name).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
                Text("↓ " + formatBytes(Double(topApp.rate)) + "/s").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3).fixedSize()
            } else {
                Text(running ? "当前没有应用在传输" : "启动后显示").font(DS.caption).foregroundStyle(DS.ink3)
            }
        }
    }

    private var routeShares: some View {
        HStack(spacing: 8) {
            if let proxyShare {
                Circle().fill(DS.accent).frame(width: 6, height: 6)
                Text("代理 \(Int((proxyShare * 100).rounded()))%").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink2)
                Circle().fill(DS.ok).frame(width: 6, height: 6).padding(.leading, 4)
                Text("直连 \(100 - Int((proxyShare * 100).rounded()))%").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink2)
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
                Text(number).font(DS.figureMedium).liveFigure(Double(number) ?? 0).fixedSize(horizontal: true, vertical: false)
                Text(unit).font(DS.labelStrong).foregroundStyle(DS.ink2)
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .animation(.easeOut(duration: 0.25), value: number)
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(DS.small).foregroundStyle(DS.ink2)
                if let total {
                    Text("· 本次 " + formatBytes(Double(total))).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                }
            }
            .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

