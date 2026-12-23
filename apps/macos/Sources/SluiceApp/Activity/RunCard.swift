import SluiceMenuKit
import SwiftUI

/// The activity page's last card: which apps moved the most since the core started, and how its
/// connections went in the last five minutes. What the exits already say is not repeated here.
struct RunCard: View {
    @Environment(Core.self) private var core
    let stats: TrafficStats?
    var filter = ""
    @Environment(\.activityCardWidth) private var width
    private var wide: Bool { width >= ExitColumns.fullWidth }

    static let rows = 3
    static let narrowQuality: CGFloat = 200

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            apps.frame(maxWidth: .infinity, alignment: .leading)
            Rectangle().fill(DS.hairline).frame(width: 1)
            quality.frame(width: wide ? 330 : Self.narrowQuality)
        }
        .fixedSize(horizontal: false, vertical: true)
        .activityCard()
    }

    // MARK: apps

    private var apps: some View {
        let all = RunTraffic.apps(stats?.apps ?? [])
        let found = filter.isEmpty ? all : all.filter { ExitReading.found(filter, in: [name($0)]) }
        let rest = found.dropFirst(Self.rows)
        let names = Dictionary(core.catalogNodes.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return VStack(alignment: .leading, spacing: 0) {
            ActivityCardHead(title: Localization.isEnglish ? "Apps" : "应用", note: note, link: (L("面板"), { core.showPanel(.traffic) }))
            if found.isEmpty {
                // Sluice's own requests (exit lookups, downloads) are in the run's total and are no app's.
                Text(all.isEmpty ? "暂无应用流量" : "没有匹配的应用").font(DS.body).foregroundStyle(DS.ink2).modifier(RunRow())
            }
            ForEach(found.prefix(Self.rows)) { app in
                HStack(spacing: 8) {
                    ActivityAppIcon(app: app.process)
                    let title = Text(verbatim: name(app)).font(DS.body).foregroundStyle(DS.ink).lineLimit(1)
                    // The app whole before its exit.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            title.fixedSize()
                            Text(verbatim: ExitReading.place(node: app.exit, name: names[app.exit])).font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1).fixedSize()
                        }
                        title.truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    if wide {
                        ThemeBar(fraction: Double(app.bytes) / Double(max(1, found[0].bytes)), fill: AccentRole.progress.color, height: DS.meterHeight).frame(width: 96)
                    }
                    figure(app.bytes)
                }
                .modifier(RunRow())
            }
            if !rest.isEmpty {
                HStack {
                    Text(verbatim: Localization.count("其他 %lld 个应用", rest.count)).font(DS.footnote).foregroundStyle(DS.ink2)
                    Spacer(minLength: 8)
                    figure(rest.reduce(0) { ByteCount.adding($0, $1.bytes) }).foregroundStyle(DS.ink2)
                }
                .modifier(RunRow())
            }
        }
        .padding(.bottom, 8)
    }

    private var note: String {
        guard wide, let start = stats?.run.first?.timeMs else { return L("本次流量") }
        let running = Date().timeIntervalSince(Date(timeIntervalSince1970: Double(start) / 1000))
        return String(format: L("本次流量最多，已运行%@"), DisplayFormat.remaining(max(0, running)))
    }

    private func name(_ app: RunTraffic.App) -> String { app.process.map { AppNames.display($0) } ?? L("未知应用") }

    private func figure(_ bytes: UInt64) -> some View {
        Text(verbatim: DisplayFormat.bytes(unsigned: bytes, precision: .detail)).font(DS.body).monospacedDigit().lineLimit(1).fixedSize()
            .frame(minWidth: 56, alignment: .trailing)
    }

    // MARK: quality

    /// Every outbound's connections together, as the core counts them; the figures are readings,
    /// the dot is the core's judgement.
    private var quality: some View {
        let total = stats?.qualityTotal.flatMap { $0.total > 0 ? $0 : nil }
        let verdict = total.map { ConnectionQualityReading(quality: $0, judged: core.networkVerdict.networkWorks).verdict }
        return VStack(alignment: .leading, spacing: 0) {
            ActivityCardHead(title: L("连接质量"), note: wide ? L("最近 5 分钟") : L("5 分钟内"), link: (L("面板"), {
                core.requestFocus = RequestFocus(requestID: nil, host: "", failedOnly: true)
                core.showPanel(.recent)
            }))
            line(L("成功率"), DisplayFormat.percent(total?.successRate, rounding: .down), verdict: verdict)
                .appHelp(L("不计目标自身的失败"))
            line(L("失败"), total.map { Localization.count("%lld 个请求", $0.total - $0.success) } ?? DisplayFormat.none)
            line(L("建立耗时"), DisplayFormat.latency(milliseconds: total?.connectMs.map { Int($0.rounded()) }))
                .appHelp(L("成功连接的中位数"))
        }
        .padding(.bottom, 8)
    }

    private func line(_ title: String, _ value: String, verdict: Verdict? = nil) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: title).foregroundStyle(DS.ink).lineLimit(1)
            Spacer(minLength: 8)
            if verdict == .attention || verdict == .problem, let verdict { Circle().fill(verdict.fill).frame(width: 7, height: 7) }
            Text(verbatim: value).foregroundStyle(DS.ink).monospacedDigit().lineLimit(1).fixedSize()
        }
        .font(DS.body)
        .modifier(RunRow())
        .accessibilityElement(children: .combine)
    }
}

private struct RunRow: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, DS.cardPadding).frame(height: 28)
    }
}
