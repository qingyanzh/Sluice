import SluiceMenuKit
import SwiftUI

/// The activity page's lead figure: what the Mac downloads now, large, over the chart it belongs
/// to; what goes up, the connections and this run's total beside it as lesser readings.
struct TrafficHero: View {
    let readings: ActivityReadings
    let chart: TrafficChartModel
    /// The chosen exit's name and its share of the download; nil with none chosen.
    var chosen: (name: String, share: Double)?
    @Binding var span: TrafficSpan

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("下载").font(DS.body).foregroundStyle(DS.ink)
                note.font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit().lineLimit(1)
                Spacer(minLength: 8)
                GlassSegmented(options: TrafficSpan.allCases.map { ($0, $0.title, nil) }, selection: $span)
                    .frame(width: 190)
                    .accessibilityLabel(Text("时间范围"))
            }
            HStack(alignment: .lastTextBaseline, spacing: 16) {
                FigureWithUnit(value: DisplayFormat.rate(readings.down), size: .lead)
                    .accessibilityLabel(Text(verbatim: L("下载") + " " + DisplayFormat.rate(readings.down)))
                Spacer(minLength: 0)
                HStack(spacing: 16) {
                    StatFigure(label: L("上传"), value: DisplayFormat.rate(readings.up), size: .reading)
                    Rectangle().fill(DS.hairline).frame(width: 1, height: 40)
                    StatFigure(label: L("当前连接"), value: DisplayFormat.count(readings.connections), size: .reading)
                        .appHelp(L("此刻打开的连接。速度按最近 3 秒计算，包含刚关闭的连接"))
                    Rectangle().fill(DS.hairline).frame(width: 1, height: 40)
                    StatFigure(label: L("本次流量"), value: DisplayFormat.bytes(unsigned: readings.total, precision: .detail), size: .reading)
                        .appHelp(L("内核启动以来的全部流量，包括查询出口、下载规则集等 Sluice 自身的请求"))
                }
                .fixedSize()
            }
            .padding(.top, 8).padding(.bottom, 12)
            TrafficChart(model: chart, span: span, chosen: chosen?.name)
        }
        .padding(.horizontal, DS.cardPadding).padding(.vertical, 12)
        .activityCard()
    }

    @ViewBuilder private var note: some View {
        if let chosen {
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2, style: .continuous).fill(AccentRole.data.color).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(verbatim: String(format: L("%@占 %@"), chosen.name, DisplayFormat.percent(chosen.share, rounding: .down)))
            }
        } else if !chart.bars.isEmpty {
            Text(verbatim: String(format: L("峰值 %@，平均 %@"), DisplayFormat.rate(chart.peak), DisplayFormat.rate(chart.average)))
        }
    }
}

extension TrafficSpan {
    var title: String {
        switch self {
        case .minute: L("1 分钟")
        case .tenMinutes: L("10 分钟")
        case .run: L("本次")
        }
    }
}

/// Bars of the download rate, the last one now. One colour means one thing: what is being looked
/// at, the chosen exit's part of every bar, or with none chosen the bar of this moment (the figure
/// above it). The rest is the neutral chart grey. The rate under the pointer is written over its bar.
struct TrafficChart: View {
    let model: TrafficChartModel
    let span: TrafficSpan
    var chosen: String?
    @State private var pointer: CGFloat?

    static let height: CGFloat = 104
    private static let axisWidth: CGFloat = 64
    private static func plot(_ width: CGFloat) -> CGFloat { max(1, width - axisWidth) }
    /// The bar at `x` of a plot so wide; nil over the axis.
    private func slot(at x: CGFloat?, plot: CGFloat) -> Int? {
        x.flatMap { $0 >= 0 && $0 < plot ? min(model.slots - 1, Int($0 / plot * CGFloat(model.slots))) : nil }
    }

    var body: some View {
        let scale = TrafficChartModel.scale(peak: model.peak)
        VStack(alignment: .leading, spacing: 4) {
            // The canvas and the reading work from the size they are given. Measuring the width into a
            // state made the split view lay the page out again and again as the sidebar came back
            // (six seconds, with a toolbar that shows the page's ground).
            Canvas { context, size in draw(in: &context, size: size, scale: scale) }
                .overlay {
                    if let pointer { GeometryReader { reading(at: pointer, plot: Self.plot($0.size.width)) } }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase { pointer = point.x } else { pointer = nil }
                }
            .frame(height: Self.height)
            HStack {
                Text(verbatim: from)
                Spacer(minLength: 8)
                Text("现在")
            }
            .font(DS.footnote).foregroundStyle(DS.ink2).lineLimit(1)
            .padding(.trailing, Self.axisWidth)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: L("下载速度") + "，" + span.title))
        .accessibilityValue(Text(verbatim: String(format: L("峰值 %@，平均 %@"), DisplayFormat.rate(model.peak), DisplayFormat.rate(model.average))))
    }

    /// Where the chart begins.
    private var from: String {
        switch span {
        case .minute: L("60 秒前")
        case .tenMinutes: L("10 分钟前")
        case .run: model.bars.first.map { DisplayFormat.moment($0.start) } ?? ""
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, scale: (top: Double, lines: [Double])) {
        let plot = Self.plot(size.width), hovered = slot(at: pointer, plot: plot)
        let height = size.height
        // Half a line kept above the top line, whose own words are centred on it as the others' are.
        func y(_ value: Double) -> CGFloat { height - (height - 8) * value / scale.top }
        for line in scale.lines {
            context.fill(Path(CGRect(x: 0, y: y(line), width: plot, height: 1)), with: .color(DS.hairline))
            context.draw(Text(verbatim: DisplayFormat.rate(line)).font(DS.footnote).foregroundStyle(DS.ink2).monospacedDigit(),
                         at: CGPoint(x: size.width, y: y(line)), anchor: .trailing)
        }
        let place = plot / CGFloat(model.slots)
        let width = min(12, max(1, place - 2))
        func bar(_ slot: Int, _ value: Double) -> Path {
            let tall = max(1, height - y(value)), radius = min(2, width / 2, tall)
            return Path(roundedRect: CGRect(x: CGFloat(slot) * place + (place - width) / 2, y: height - tall, width: width, height: tall),
                        cornerRadii: .init(topLeading: radius, topTrailing: radius))
        }
        let picked = model.hasChosen
        for item in model.bars {
            let now = item.slot == model.slots - 1
            let whole = !picked && chosen == nil && now
            context.fill(bar(item.slot, item.down), with: .color(whole ? AccentRole.data.color : hovered == item.slot ? DS.ink2 : DS.chartRest))
            if let part = item.chosen, part > 0 { context.fill(bar(item.slot, part), with: .color(AccentRole.data.color)) }
        }
        context.fill(Path(CGRect(x: 0, y: height - 1, width: plot, height: 1)), with: .color(DS.hairline))
    }

    /// The bar under the pointer: when, the rate, the chosen exit's part.
    @ViewBuilder private func reading(at x: CGFloat, plot: CGFloat) -> some View {
        if let hovered = slot(at: x, plot: plot), let bar = model.bars.first(where: { $0.slot == hovered }) {
            let middle = (CGFloat(hovered) + 0.5) * plot / CGFloat(model.slots)
            Text(verbatim: words(bar)).font(DS.footnote).monospacedDigit().foregroundStyle(DS.onInk)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(DS.ink, in: RoundedRectangle(cornerRadius: DS.tagRadius, style: .continuous))
                .fixedSize()
                .alignmentGuide(.leading) { size in
                    // Over its bar, kept whole inside the chart at either end.
                    -min(max(0, middle - size.width / 2), max(0, plot - size.width))
                }
                .allowsHitTesting(false)
        }
    }

    private func words(_ bar: TrafficChartModel.Bar) -> String {
        let back = model.slots - 1 - bar.slot
        let when = switch span {
        case _ where back == 0: L("现在")
        case .minute: Localization.count("%lld 秒前", back)
        case .tenMinutes: Localization.count("%lld 秒前", back * 10)
        case .run: DisplayFormat.moment(bar.start)
        }
        let part = bar.chosen.flatMap { value in chosen.map { $0 + " " + DisplayFormat.rate(value) } }
        return ([when, DisplayFormat.rate(bar.down)] + [part].compactMap { $0 }).joined(separator: " · ")
    }
}
