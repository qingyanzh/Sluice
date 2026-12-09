import SluiceMenuKit
import Charts
import SwiftUI

struct TrafficStatsView: View {
    @Environment(Core.self) private var core
    @State private var policy: String?

    private struct TotalRow: Identifiable {
        let name: String?
        let up: UInt64
        let down: UInt64
        var id: String? { name }
    }

    private var policyNames: [String] { core.stats?.policyNames ?? [] }
    private var selectedPolicy: String? {
        policy.flatMap { policyNames.contains($0) ? $0 : nil }
    }
    private var samples: [TrafficRatePoint] {
        core.statsFallback ? core.statsHistory : core.stats?.rates(for: selectedPolicy) ?? []
    }
    private var totals: [TotalRow] {
        if let stats = core.stats {
            return [TotalRow(name: nil, up: stats.up, down: stats.down)]
                + stats.policies.sorted { $0.name < $1.name }.map {
                    TotalRow(name: $0.name, up: $0.up, down: $0.down)
                }
        }
        if core.statsFallback, let traffic = core.traffic {
            return [TotalRow(name: nil, up: traffic.up, down: traffic.down)]
        }
        return []
    }

    var body: some View { LiveScope(core.live) { liveBody } }
    @ViewBuilder private var liveBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("统计").font(DS.heading)
                Spacer()
                Text("最近 10 分钟 · 每秒采样").font(DS.body).foregroundStyle(DS.ink3)
            }
            VStack(alignment: .leading, spacing: DS.gap) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        CardTitle(text: core.statsFallback ? "总体流量" : "策略流量", icon: "chart.xyaxis.line", tint: DS.Hue.sapphire.color)
                        Spacer(minLength: 16)
                        // Right-aligned like every card's action; a fixed-width frame centred it.
                        policyPicker
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        CardTitle(text: core.statsFallback ? "总体流量" : "策略流量", icon: "chart.xyaxis.line", tint: DS.Hue.sapphire.color)
                        policyPicker
                    }
                }
                if core.state != .running {
                    EmptyState(icon: "chart.xyaxis.line", title: core.state == .starting ? "Sluice 正在启动" : "Sluice 未运行",
                               detail: "内核运行后可查看策略速率和累计流量",
                               action: core.isActive ? nil : ("开启系统代理", { core.setSystemProxy(true) }))
                        .frame(height: 180)
                } else {
                    if core.statsFallback {
                        Text("当前内核不支持策略统计，仅显示应用运行期间采集的总体流量，历史只保存在内存中")
                            .font(DS.body).foregroundStyle(DS.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let error = core.statsError {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(NoticeCatalog.explain(error).title).foregroundStyle(Verdict.problem.color).appHelp(error)
                            Text("每 5 秒自动重试，已有数据保留至下次刷新成功")
                                .foregroundStyle(DS.ink2)
                        }.font(DS.body)
                    }
                    // The series is built once per redraw: it was a computed property read inside
                    // the chart's per-point closure, which rebuilt all 600 points for each point.
                    let points = samples
                    rateLegend(points)
                    windowSummary(points)
                    rateChart(points)
                    if !totals.isEmpty {
                        Text("累计流量 · 自内核启动").font(DS.body).foregroundStyle(DS.ink2)
                        totalsTable
                    }
                }
            }.card()
        }
        .onChange(of: policyNames) { _, names in
            if let policy, !names.contains(policy) { self.policy = nil }
        }
    }

    private var policyPicker: some View {
        // A glass menu like the buttons around it, not the accent-filled system pop-up.
        Menu {
            Picker("策略", selection: $policy) {
                Text("全部流量").tag(nil as String?)
                ForEach(policyNames, id: \.self) { name in
                    Text(subscriptionNodeLabel(name)).tag(Optional(name))
                }
            }.pickerStyle(.inline).labelsHidden()
        } label: { Text(policy.map(subscriptionNodeLabel) ?? L("全部流量")) }
        .glassMenu()
        .accessibilityLabel("策略")
        .disabled(core.statsFallback || core.stats == nil)
    }

    private func rateLegend(_ samples: [TrafficRatePoint]) -> some View {
        HStack(spacing: 20) {
            SampleRateLabel(title: "下载", icon: "arrow.down", sample: samples.last, upload: false)
                .foregroundStyle(DS.ink)
            SampleRateLabel(title: "上传", icon: "arrow.up", sample: samples.last, upload: true)
                .foregroundStyle(DS.ink)
        }.font(DS.body.monospacedDigit())
            .id(selectedPolicy)
    }

    /// The last ten minutes in four figures: what moved and how fast it peaked. Each rate counts
    /// for the time since the sample before it (one second from the core's own sampler, longer
    /// when an older core is polled or the window is hidden), capped so a gap is not invented.
    private func windowSummary(_ samples: [TrafficRatePoint]) -> some View {
        var down = 0.0, up = 0.0
        for (index, sample) in samples.enumerated() {
            let seconds = index == 0 ? 1 : min(60, max(0, sample.time.timeIntervalSince(samples[index - 1].time)))
            down += sample.down * seconds; up += sample.up * seconds
        }
        let peakDown = samples.map(\.down).max() ?? 0, peakUp = samples.map(\.up).max() ?? 0
        func item(_ title: String, _ value: String) -> some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(L(title)).font(DS.footnote).foregroundStyle(DS.ink3)
                Text(value).font(DS.bodyStrong.monospacedDigit()).foregroundStyle(DS.ink)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        return HStack(spacing: 12) {
            item("10 分钟下载", DisplayFormat.bytes(approximating: down))
            item("10 分钟上传", DisplayFormat.bytes(approximating: up))
            item("下载峰值", DisplayFormat.rate(peakDown))
            item("上传峰值", DisplayFormat.rate(peakUp))
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .quietPanel(in: RoundedRectangle(cornerRadius: DS.smallRadius, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func rateChart(_ samples: [TrafficRatePoint]) -> some View {
        let end = samples.last?.time ?? Date()
        let peak = samples.map { max($0.up, $0.down) }.max() ?? 0
        let single = samples.count == 1
        return Chart(samples) { sample in
            AreaMark(x: .value("时间", sample.time), y: .value("字节/秒", sample.down),
                     series: .value("方向", "下载"))
                .foregroundStyle(DS.series[0].opacity(0.14)).interpolationMethod(.monotone)
            LineMark(x: .value("时间", sample.time), y: .value("字节/秒", sample.down),
                     series: .value("方向", "下载"))
                .foregroundStyle(DS.series[0]).lineStyle(StrokeStyle(lineWidth: 1.5)).interpolationMethod(.monotone)
            LineMark(x: .value("时间", sample.time), y: .value("字节/秒", sample.up),
                     series: .value("方向", "上传"))
                .foregroundStyle(DS.ink2.opacity(0.8)).lineStyle(StrokeStyle(lineWidth: 1)).interpolationMethod(.monotone)
            if single {
                PointMark(x: .value("时间", sample.time), y: .value("字节/秒", sample.down))
                    .foregroundStyle(DS.series[0])
                PointMark(x: .value("时间", sample.time), y: .value("字节/秒", sample.up))
                    .foregroundStyle(DS.ink2)
            }
        }
        .chartXScale(domain: end.addingTimeInterval(-600)...end)
        .chartYScale(domain: 0...max(1024, peak * 1.1))
        .chartPlotStyle { plot in plot.clipped() }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.hour().minute().second(),
                               collisionResolution: .greedy,
                               horizontalSpacing: 4)
                    .foregroundStyle(DS.ink3)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let bytes = value.as(Double.self) {
                        Text(DisplayFormat.rate(bytes)).font(DS.footnote).monospacedDigit().foregroundStyle(DS.ink)
                    }
                }
            }
        }
        // Leave room for the endpoint timestamp, including locales with AM/PM.
        .padding(.trailing, 32)
        .frame(height: 200)
        .overlay {
            if samples.isEmpty {
                Text(core.statsError == nil ? "等待速率采样…" : "暂时无法读取速率")
                    .font(DS.body).foregroundStyle(DS.ink2)
            }
        }
        .accessibilityLabel("\(selectedPolicy ?? "全部流量")，最近 10 分钟的上传与下载速率")
    }

    private var totalsTable: some View {
        Table(totals) {
            TableColumn("策略") { row in
                Text(row.name.map(subscriptionNodeLabel) ?? "全部流量").font(DS.body).lineLimit(1).appHelp(row.name.map(subscriptionNodeLabel) ?? "全部流量")
            }.width(min: 90, ideal: 170)
            TableColumn("上传") { row in
                Text(DisplayFormat.bytes(unsigned: row.up)).font(DS.body.monospacedDigit())
            }.width(min: 76, ideal: 100)
            TableColumn("下载") { row in
                Text(DisplayFormat.bytes(unsigned: row.down)).font(DS.body.monospacedDigit())
                    .foregroundStyle(DS.ink)
            }.width(min: 76, ideal: 100)
            TableColumn("合计") { row in
                Text(DisplayFormat.bytes(approximating: Double(row.up) + Double(row.down))).font(DS.body.monospacedDigit())
            }.width(min: 76, ideal: 100)
            TableColumn("占比") { row in
                // Each policy's share of everything since the core started.
                let all = max((Double(totals.first?.up ?? 0) + Double(totals.first?.down ?? 0)), 1)
                let share = (Double(row.up) + Double(row.down)) / all
                if row.name != nil { HStack(spacing: 8) {
                    GeometryReader { proxy in
                        Capsule().fill(DS.quotaTrack)
                            .overlay(alignment: .leading) { Capsule().fill(DS.series[0]).frame(width: proxy.size.width * min(1, share)) }
                    }.frame(height: 4)
                    Text(DisplayFormat.percent(share, rounding: .down)).font(DS.footnote.monospacedDigit()).foregroundStyle(DS.ink2)
                        .frame(width: 38, alignment: .trailing)
                } }
            }.width(min: 120, ideal: 140, max: 180)
        }
        .frame(height: CGFloat(min(totals.count, 8)) * 30 + 32)
        .accessibilityLabel("每个策略的累计上传与下载流量")
    }
}

/// Smooth only the numeric legend. The chart consumes the original samples.
private struct SampleRateLabel: View {
    let title: String
    let icon: String
    let sample: TrafficRatePoint?
    let upload: Bool
    @State private var rate = DisplayedRate()

    var body: some View {
        Label {
            HStack(spacing: 4) {
                Text(title)
                Text(rate.formatted.text).monospacedDigit().frame(width: 100, alignment: .trailing)
            }
        } icon: { Image(systemName: icon) }
        .onChange(of: sample?.id, initial: true) {
            if let sample { rate.update(upload ? sample.up : sample.down) }
            else { rate = DisplayedRate() }
        }
    }
}
