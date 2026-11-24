import SluiceMenuKit
import Charts
import SwiftUI

/// The dashboard uses one column grid and one card shell for all four metrics.
struct ActivityView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject var core: Core
    @Binding var pane: Pane?
    @Binding var nodesIntent: NodesIntent?
    @State private var topBy = 0

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: DS.sectionGap) {
                    hero.entrance(0)
                    routeCard.entrance(1)
                    IPInfoCard().entrance(1)
                    ProxyChainCard().entrance(1)
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("流量与请求").font(DS.heading)
                            Spacer()
                            Text("本次运行").font(DS.small).foregroundStyle(DS.ink3)
                        }
                        ViewThatFits(in: .horizontal) {
                            dashboardGrid.frame(minWidth: 640)
                            VStack(spacing: DS.gap) {
                                trafficCard
                                connectionsCard
                                SubscriptionTrafficCard()
                                topCard
                            }
                        }
                    }.entrance(2)
                    TrafficStatsView().entrance(3).id("stats")
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DS.gutter).padding(.bottom, DS.gutter)
                .pageScrollContent()
            }
            .paneHeader { PaneHeader(title: "活动", subtitle: Pane.activity.subtitle) }
            .task {
                if E2ELaunch.current?.destination == "stats" {
                    try? await Task.sleep(for: .seconds(2))
                    scroll.scrollTo("stats", anchor: .top)
                }
            }
        }
    }

    private var dashboardGrid: some View {
        VStack(spacing: DS.gap) {
            HStack(alignment: .top, spacing: DS.gap) {
                trafficCard.frame(maxWidth: .infinity)
                connectionsCard.frame(maxWidth: .infinity)
            }
            HStack(alignment: .top, spacing: DS.gap) {
                SubscriptionTrafficCard().frame(maxWidth: .infinity)
                topCard.frame(maxWidth: .infinity)
            }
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
                           totalUp: core.traffic?.up, totalDown: core.traffic?.down,
                           topApp: top.map { ($0.key, $0.value) },
                           proxyShare: proxied + direct > 0 ? Double(proxied) / Double(proxied + direct) : nil)
    }

    private func port(_ listen: String) -> String { String(listen.split(separator: ":").last ?? "") }

    /// The one card that answers "is it working, and how is traffic going out?"
    private var hero: some View {
        let subline: String = {
            if case .failed(let why) = core.state { return why }
            if core.state == .stopped { return "打开系统代理或增强模式开始接管流量 · \(URL(fileURLWithPath: core.configPath).deletingPathExtension().lastPathComponent)" }
            let ports = [core.summary.httpListen.map { "HTTP \(port($0))" }, core.summary.socksListen.map { "SOCKS5 \(port($0))" }]
                .compactMap { $0 }.joined(separator: " · ")
            let profile = URL(fileURLWithPath: core.configPath).deletingPathExtension().lastPathComponent
            return [profile, ports, core.privileged ? "增强模式" : nil].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }()
        // Tier 1: the state and the one action that changes it. Reload and restart stay small.
        return VStack(alignment: .leading, spacing: 14) {
            AdaptiveToolbar(spacing: 14) {
                StatusOrb(state: core.state)
                VStack(alignment: .leading, spacing: 5) {
                    Text(core.state.label).font(DS.display).tracking(-0.2)
                        .contentTransition(.opacity).animation(DS.spring, value: core.state.label)
                    Text(subline).font(DS.small)
                        .heroSecondary(core.state.isFailed ? DS.fail : DS.ink2)
                        .lineLimit(2).textSelection(.enabled)
                }
                Spacer(minLength: 12)
                HStack(spacing: 8) {
                    Button { core.reload() } label: {
                        if core.reloading { ProgressView().controlSize(.mini) }
                        else { Label("重载配置", systemImage: "arrow.triangle.2.circlepath") }
                    }
                        .glassButton()
                        .adaptiveAction("重载配置", help: core.state == .running ? "重新读取配置并应用到正在运行的内核" : "内核未运行，无法重载")
                        .disabled(core.state != .running || core.reloading || core.takeoverBusy)
                    // The colour follows the same state as the label: blue while it offers to
                    // turn the proxy on, white once it offers to turn it off. (Following the core
                    // process instead made it flicker whenever the core started or stopped.)
                    SystemProxyButton()
                        .buttonStyle(core.displayedSystemProxyOn ? AnyButtonStyle(SecondaryCapsuleStyle(large: true)) : AnyButtonStyle(PrimaryCapsuleStyle(large: true)))
                        .padding(.leading, 4)
                }
            }
            if !core.hasNodes {
                Notice(tone: DS.info, icon: "globe.asia.australia", title: "尚未添加代理节点",
                       detail: "当前所有流量都会直连，添加订阅可以批量导入，也可以粘贴单个节点链接") {
                    Button("添加节点") { nodesIntent = .node; pane = .nodes }.glassButton()
                    Button("添加订阅") { nodesIntent = .subscription; pane = .nodes }.glassButton(prominent: true)
                }
            }
        }
        .heroCard(core.state.isFailed ? .red : core.state == .running ? .violet : .graphite)
    }

    /// Tier 2: how traffic leaves — mode, node, system proxy. Each fact opens the pane that changes it.
    /// Dark Cards: three cards of their own, each in its colour, as the tiles under a wallet's balance.
    @ViewBuilder private var routeCard: some View {
        if colorScheme == .dark {
            // Side by side at every width the window allows; the node's name truncates first.
            HStack(spacing: DS.gap) { routeTiles }.fixedSize(horizontal: false, vertical: true)
        } else {
            plainRouteCard
        }
    }

    @ViewBuilder private var routeTiles: some View {
        fact("出站模式", OutboundMode(rawValue: core.mode)?.title ?? core.mode, icon: OutboundMode(rawValue: core.mode)?.icon ?? "arrow.triangle.branch",
             tone: nil, hue: .violet) { pane = .policy }
            .heroCard(.teal, padding: 4).frame(minWidth: 0, maxWidth: .infinity)
        fact("当前节点", currentNode, icon: "globe.asia.australia", tone: nil, hue: .teal) { pane = core.hasNodes ? .policy : .nodes }
            .heroCard(.blue, padding: 4).frame(minWidth: 0, maxWidth: .infinity)
        if proxyWithoutCore {
            fact("系统代理", "已开启 · 内核未运行", icon: "network", tone: DS.warn) { pane = .overview }
                .heroCard(.orange, padding: 4).frame(minWidth: 0, maxWidth: .infinity)
        } else {
            fact("系统代理", core.systemProxyOn ? "已接管" : "未接管", icon: "network", tone: nil) { pane = .overview }
                .heroCard(core.systemProxyOn ? .green : .graphite, padding: 4).frame(minWidth: 0, maxWidth: .infinity)
        }
    }

    private var plainRouteCard: some View {
        DashboardRouteLayout {
            fact("出站模式", OutboundMode(rawValue: core.mode)?.title ?? core.mode,
                 note: nil,
                 icon: OutboundMode(rawValue: core.mode)?.icon ?? "arrow.triangle.branch",
                 tone: nil, hue: .violet) { pane = .policy }
            Divider().frame(height: 32)
            fact("当前节点", currentNode, icon: "globe.asia.australia",
                 tone: nil, hue: .teal) { pane = core.hasNodes ? .policy : .nodes }
            Divider().frame(height: 32)
            if proxyWithoutCore {
                fact("系统代理", "已开启 · 内核未运行", icon: "network", tone: DS.warn) { pane = .overview }
            } else {
                fact("系统代理", core.systemProxyOn ? "已接管" : "未接管", icon: "network",
                     tone: core.systemProxyOn ? DS.accent : nil) { pane = .overview }
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass()
    }

    /// The system proxy points at Sluice while nothing is listening: the user's network is broken.
    private var proxyWithoutCore: Bool { core.systemProxyOn && core.state != .running && core.state != .starting }

    private var currentNode: String {
        if core.mode == "direct" { return "直连" }
        if !core.hasNodes { return "无 · 直连" }
        guard core.state == .running else { return "启动后显示" }
        let selected = core.currentOutboundReference
        // The node's own name; its subscription is one click away and would push the name out.
        let label = subscriptionNodeLabel(selected)
        return selected == "DIRECT" ? "直连" : label.components(separatedBy: " / ").last ?? label
    }

    /// One fact: its tile is coloured by the state grammar (nil = grey, off or no data).
    private func fact(_ label: String, _ value: String, note: String? = nil, icon: String, tone: Color? = nil,
                      hue: DS.Hue? = nil, open: @escaping () -> Void) -> some View {
        // A state colour (tone) wins; otherwise the fact's category hue; grey when it has neither.
        let tint = tone ?? hue?.color
        return Button(action: open) {
            HStack(spacing: 12) {
                ThemedGlyph(symbol: icon, tint: tint, size: (colorScheme == .dark) ? 30 : 24)
                    .frame(height: 32)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Text(label).font(DS.caption).foregroundStyle(DS.ink2)
                        if let note { Text("· \(note)").font(DS.caption).foregroundStyle(DS.warn) }
                    }
                    Text(value).font(DS.labelStrong).foregroundStyle(tone == DS.warn ? DS.warn : Color.primary)
                        .lineLimit(1).truncationMode(.middle)
                        .contentTransition(.opacity).animation(DS.spring, value: value)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(DS.ink3)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .frame(maxWidth: .infinity, alignment: .leading)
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
        return DashboardCard(title: "活动连接", icon: "point.3.connected.trianglepath.dotted", tint: DS.Hue.teal.color, note: "实时") {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    AnimatedMetricNumber(value: Double(total)).font(DS.figureMedium).monospacedDigit()
                    Text("个连接").font(DS.small).foregroundStyle(DS.ink2)
                }
                Spacer(minLength: 8)
                ForEach(routes, id: \.0) { name, count, color in
                    HStack(spacing: 5) {
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text(L(name)).font(DS.caption).foregroundStyle(DS.ink2)
                        Text("\(count)").font(DS.captionStrong.monospacedDigit())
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
                if apps.isEmpty {
                    Text(core.state == .running ? "暂无活动连接" : "启动后显示正在联网的应用")
                        .font(DS.small).foregroundStyle(DS.ink3).frame(maxWidth: .infinity).padding(.vertical, 24)
                }
                ForEach(Array(apps.enumerated()), id: \.element.key) { index, app in
                    HStack(spacing: 10) {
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
    }

    private var topCard: some View {
        // One pass over up to 2000 requests on every redraw: count directly, and take the host as
        // what precedes the last colon instead of splitting each target into an array.
        var counts: [String: Int] = [:]
        var apps: [String: String] = [:]
        for connection in core.connections {
            let name: String
            if topBy == 0 {
                let target = connection.target
                name = target.lastIndex(of: ":").map { String(target[..<$0]) }.flatMap { $0.isEmpty ? nil : $0 } ?? target
            } else {
                name = connection.policy
            }
            counts[name, default: 0] += 1
            if topBy == 0, apps[name] == nil {
                apps[name] = AppNames.client(name: connection.process, path: connection.processPath, ownRequest: false, pid: connection.pid) ?? connection.process
            }
        }
        let rows = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(3)
        return DashboardCard(title: "请求排行", icon: "list.number", tint: DS.Hue.magenta.color, note: "前 3 项") {
            HStack(spacing: 0) {
                rankTab("域名", value: 0)
                rankTab("策略", value: 1)
                Spacer()
                Button { pane = .requests } label: {
                    HStack(spacing: 4) {
                        Text("全部请求")
                        Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .medium))
                    }
                }.buttonStyle(.plain).font(DS.small).foregroundStyle(DS.ink2).appHelp("查看全部请求")
            }
            if rows.isEmpty {
                VStack(spacing: 6) {
                    Text("暂无请求").font(DS.label).foregroundStyle(DS.ink2)
                    Text("经过 Sluice 的连接会出现在这里").font(DS.small).foregroundStyle(DS.ink3)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // A quiet ranked list: a small grey rank number, the app's icon for a domain, the count
                // as the figure and its share after it.
                let all = max(core.connections.count, 1)
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.key) { index, row in
                        HStack(spacing: 10) {
                            Text("\(index + 1)").font(DS.captionStrong.monospacedDigit()).foregroundStyle(DS.ink3)
                                .frame(width: 14, alignment: .leading)
                            if topBy == 0 {
                                Image(nsImage: AppNames.icon(apps[row.key])).resizable().frame(width: 16, height: 16)
                            }
                            if topBy == 0 {
                                Text(subscriptionNodeLabel(row.key)).font(DS.small).lineLimit(1).truncationMode(.middle)
                            } else {
                                OutboundTag(name: row.key)
                            }
                            Spacer(minLength: 10)
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("\(row.value)").font(DS.smallStrong.monospacedDigit())
                                Text("· \(Int((Double(row.value) / Double(all) * 100).rounded()))%").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                            }
                        }
                        .padding(.vertical, 7)
                        if index < rows.count - 1 { Divider().opacity(0.45) }
                    }
                }
            }
        }
    }

    private func rankTab(_ title: String, value: Int) -> some View {
        Button { topBy = value } label: {
            Text(title).font((topBy == value ? DS.smallStrong : DS.small))
                .foregroundStyle(topBy == value ? DS.accent : DS.ink3)
                .padding(.horizontal, 8).frame(height: 22)
                .rowHighlight(selected: false, hovering: topBy == value, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(topBy == value ? .isSelected : [])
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
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                CardTitle(text: title, icon: icon, tint: tint)
                Spacer(minLength: 8)
                if !note.isEmpty { Text(note).font(DS.caption).monospacedDigit().foregroundStyle(DS.ink3)
                    .fixedSize(horizontal: false, vertical: true) }
                if let action {
                    Button(L(action.title), systemImage: action.icon, action: action.perform)
                        .buttonStyle(.plain).font(DS.caption).foregroundStyle(DS.ink2)
                        .disabled(!actionEnabled).fixedSize().appHelp(action.title)
                }
            }
            // Content sits in the middle of the space under the title, so a short card has even
            // margins above and below instead of an empty band at the bottom.
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .padding(DS.cardPadding)
        .frame(maxWidth: .infinity)
        .frame(height: DS.dashboardCardHeight, alignment: .topLeading)
        .glass()
    }
}

struct TrafficCard: View {
    let up: DisplayedRate
    let down: DisplayedRate
    let history: [TrafficRatePoint]
    var running = true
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
        DashboardCard(title: "实时流量", icon: "waveform.path", tint: DS.Hue.sapphire.color, note: "峰值 \(peakText)") {
            HStack(alignment: .firstTextBaseline, spacing: 24) {
                rate("下载", value: calmRates.rates.down, color: DS.trafficDown, total: totalDown)
                rate("上传", value: calmRates.rates.up, color: DS.trafficUp, total: totalUp)
                Spacer(minLength: 0)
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
                VStack(spacing: 0) {
                    ForEach(0..<3) { _ in
                        Spacer()
                        Rectangle().fill(DS.hairline).frame(height: 0.5)
                    }
                }
            }
            .overlay {
                if !running || peak == 0 {
                    Text(running ? "等待流量" : "启动后显示实时流量").font(DS.small).foregroundStyle(DS.ink3)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("最近 60 次流量采样")
            .accessibilityValue("下载每秒 \(down.formatted.text)，上传每秒 \(up.formatted.text)")
            .frame(maxHeight: .infinity)
            // Who is moving the data and how it leaves, in one quiet line.
            HStack(spacing: 6) {
                if let topApp {
                    Image(nsImage: AppNames.icon(topApp.name)).resizable().frame(width: 14, height: 14)
                    Text(topApp.name).font(DS.caption).foregroundStyle(DS.ink2).lineLimit(1).truncationMode(.tail)
                    Text("↓ " + formatBytes(Double(topApp.rate)) + "/s").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                } else {
                    Text(running ? "当前没有应用在传输" : "启动后显示").font(DS.caption).foregroundStyle(DS.ink3)
                }
                Spacer(minLength: 8)
                if let proxyShare {
                    Circle().fill(DS.accent).frame(width: 6, height: 6)
                    Text("代理 \(Int((proxyShare * 100).rounded()))%").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink2)
                    Circle().fill(DS.ok).frame(width: 6, height: 6).padding(.leading, 4)
                    Text("直连 \(100 - Int((proxyShare * 100).rounded()))%").font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink2)
                }
            }
        }
        .onChange(of: history.last?.time, initial: true) {
            if let sample = history.last { calmRates.record(up: sample.up, down: sample.down, at: sample.time) }
        }
        .onChange(of: running) { if !running { calmRates = DashboardRateSampler() } }
        .onChange(of: peak, initial: true) { peakText = peakFormatter.format(peak).text }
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
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(number).font(DS.figureMedium).contentTransition(.opacity)
                Text(unit).font(DS.labelStrong).foregroundStyle(DS.ink2)
            }
            .frame(width: 150, alignment: .leading)
            .animation(.easeOut(duration: 0.25), value: number)
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(DS.small).foregroundStyle(DS.ink2)
                if let total {
                    Text("· 本次 " + formatBytes(Double(total))).font(DS.caption.monospacedDigit()).foregroundStyle(DS.ink3)
                }
            }
        }
    }
}

