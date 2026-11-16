import Charts
import SwiftUI

/// The dashboard uses one column grid and one card shell for all four metrics.
struct ActivityView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        TrafficCard(up: core.displayedRates.up, down: core.displayedRates.down, history: core.rateHistory, running: core.state == .running)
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
                    Text(subline).font(DS.small).foregroundStyle(core.state.isFailed ? DS.fail : DS.ink2)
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
            if !core.summary.hasNodes {
                Notice(tone: DS.info, icon: "globe.asia.australia", title: "尚未添加代理节点",
                       detail: "当前所有流量都会直连，添加订阅可以批量导入，也可以粘贴单个节点链接") {
                    Button("添加节点") { nodesIntent = .node; pane = .nodes }.glassButton()
                    Button("添加订阅") { nodesIntent = .subscription; pane = .nodes }.glassButton(prominent: true)
                }
            }
        }
        .card()
    }

    /// Tier 2: how traffic leaves — mode, node, system proxy. Each fact opens the pane that changes it.
    private var routeCard: some View {
        DashboardRouteLayout {
            fact("出站模式", OutboundMode(rawValue: core.mode)?.title ?? core.mode,
                 note: nil,
                 icon: OutboundMode(rawValue: core.mode)?.icon ?? "arrow.triangle.branch",
                 tone: nil) { pane = .policy }
            Divider().frame(height: 32)
            fact("当前节点", currentNode, icon: "globe.asia.australia",
                 tone: nil) { pane = core.summary.hasNodes ? .policy : .nodes }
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
        if !core.summary.hasNodes { return "无 · 直连" }
        guard core.state == .running else { return "启动后显示" }
        let selected = core.currentOutboundReference
        return selected == "DIRECT" ? "直连" : subscriptionNodeLabel(selected)
    }

    /// One fact: its tile is coloured by the state grammar (nil = grey, off or no data).
    private func fact(_ label: String, _ value: String, note: String? = nil, icon: String, tone: Color? = nil,
                      hue: DS.Hue? = nil, open: @escaping () -> Void) -> some View {
        // A state colour (tone) wins; otherwise the fact's category hue; grey when it has neither.
        let tint = tone ?? hue?.color
        return Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(tint ?? DS.ink3)
                    .frame(width: 32, height: 32)
                    .background((tint ?? DS.ink3).opacity(tint == nil ? 0.10 : 0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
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

    private var connectionsCard: some View {
        DashboardCard(title: "活动连接", icon: "point.3.connected.trianglepath.dotted", tint: DS.Hue.teal.color, note: "实时") {
            BigNumber(value: "\(core.traffic?.active ?? 0)", unit: "个连接")
            Spacer(minLength: 12)
            Divider().opacity(0.6)
            HStack(spacing: 12) {
                statistic("\(core.connections.count)", label: "已记录请求")
                statistic("\(core.connections.filter { $0.outbound == "REJECT" }.count)", label: "已拒绝")
                statistic("\(core.strategyGroups.count)", label: "策略组")
            }
        }
    }

    private func statistic(_ value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            AnimatedMetricNumber(value: Double(value) ?? 0).font(DS.figureSmall)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.5), value: value)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(label).font(DS.small).foregroundStyle(DS.ink2).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var topCard: some View {
        // One pass over up to 2000 requests on every redraw: count directly, and take the host as
        // what precedes the last colon instead of splitting each target into an array.
        var counts: [String: Int] = [:]
        for connection in core.connections {
            let name: String
            if topBy == 0 {
                let target = connection.target
                name = target.lastIndex(of: ":").map { String(target[..<$0]) }.flatMap { $0.isEmpty ? nil : $0 } ?? target
            } else {
                name = connection.policy
            }
            counts[name, default: 0] += 1
        }
        let rows = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.prefix(3)
        let highest = rows.first?.value ?? 1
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
                }.buttonStyle(.plain).font(DS.small).foregroundStyle(DS.ink2).help("查看全部请求")
            }
            if rows.isEmpty {
                VStack(spacing: 6) {
                    Text("暂无请求").font(DS.label).foregroundStyle(DS.ink2)
                    Text("经过 Sluice 的连接会出现在这里").font(DS.small).foregroundStyle(DS.ink3)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 12) {
                    ForEach(Array(rows), id: \.key) { name, count in
                        VStack(spacing: 5) {
                            HStack {
                                Text(subscriptionNodeLabel(name)).font(DS.small).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 12)
                                Text("\(count)").font(DS.small.monospacedDigit()).foregroundStyle(DS.ink2)
                                    .frame(width: 56, alignment: .trailing)
                            }
                            GeometryReader { geometry in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(DS.well)
                                    Capsule().fill(DS.accent.opacity(0.55))
                                        .frame(width: max(3, geometry.size.width * CGFloat(count) / CGFloat(highest)))
                                }
                            }.frame(height: 3)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func rankTab(_ title: String, value: Int) -> some View {
        Button { topBy = value } label: {
            Text(title).font((topBy == value ? DS.smallStrong : DS.small))
                .foregroundStyle(topBy == value ? DS.accent : DS.ink3)
                .padding(.horizontal, 8).frame(height: 22)
                .background(topBy == value ? DS.accentFill : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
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
                        .disabled(!actionEnabled).fixedSize().help(action.title)
                }
            }
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
    @State private var calmRates = DashboardRateSampler()
    @State private var peakFormatter = RateUnitFormatter()
    @State private var peakText = "0 B/s"

    var body: some View {
        let peak = history.map { max($0.up, $0.down) }.max() ?? 0
        DashboardCard(title: "实时流量", icon: "waveform.path", tint: DS.Hue.sapphire.color, note: "峰值 \(peakText)") {
            HStack(alignment: .firstTextBaseline, spacing: 24) {
                rate("下载", value: calmRates.rates.down, color: DS.trafficDown)
                rate("上传", value: calmRates.rates.up, color: DS.trafficUp)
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
                        Rectangle().fill(DS.well).frame(height: 0.5)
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

    private func rate(_ title: String, value: DisplayedRate, color: Color) -> some View {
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
            }
        }
    }
}
