import AppKit
import SluiceMenuKit
import SwiftUI

struct NodesGauge: View {
    let facts: NodesGaugeFacts
    var active = true
    let selection: Set<String>
    let hover: NodesHover
    /// A dot clicked: its node, or nil for the space between.
    let pick: (String?) -> Void
    static let height: CGFloat = 132

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("可用")).font(DS.footnote).foregroundStyle(DS.ink2)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: DisplayFormat.count(facts.verdicts.available)).font(DS.cardFigure).foregroundStyle(DS.ink)
                    Text(verbatim: "/ " + DisplayFormat.count(facts.total)).font(DS.cardReading.weight(.regular)).foregroundStyle(DS.ink2)
                }
                Spacer(minLength: 0)
                HStack(spacing: 16) {
                    reading(L("中位延迟"), facts.median.map { DisplayFormat.latency(milliseconds: $0) } ?? DisplayFormat.none)
                    reading(L("较慢"), DisplayFormat.count(facts.slow)).appHelp(L("往返延迟 200 ms 及以上"))
                }
            }
            .lineLimit(1).fixedSize(horizontal: true, vertical: false)
            .frame(minWidth: 148, alignment: .leading)
            .accessibilityElement(children: .combine)
            NodesPlot(dots: facts.dots, active: active, selection: selection, hover: hover, pick: pick)
                .overlay { if facts.dots.isEmpty { Text(L("尚未测试延迟")).font(DS.body).foregroundStyle(DS.ink2) } }
        }
        .padding(.horizontal, CardCell.edge).padding(.vertical, 12)
        .frame(height: Self.height)
    }

    private func reading(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title).font(DS.footnote).foregroundStyle(DS.ink2)
            Text(verbatim: value).font(DS.cardReading).foregroundStyle(DS.ink)
        }
    }
}

/// What the gauge shows, from the rows of the table under it.
struct NodesGaugeFacts: Equatable {
    struct Dot: Equatable {
        let id: String, name: String
        /// The round trip; nil for a failed test.
        let milliseconds: Int?
        let current: Bool, testing: Bool
    }
    var total = 0
    var verdicts = NodeVerdicts([])
    var slow = 0
    var median: Int?
    var dots: [Dot] = []

    init(_ rows: [NodeRow]) {
        let nodes = rows.filter { !$0.record.isSubscription && PolicyRows.isMeasurable($0.record.reference) }
        total = nodes.count
        verdicts = NodeVerdicts(nodes.map(\.latency))
        var measured: [Int] = []
        for node in nodes {
            let milliseconds: Int?
            switch LatencyClassification(milliseconds: node.latency) {
            // Nothing to place: no test, or no figure.
            case .untested, .noRoundTrip: continue
            case .timeout: milliseconds = nil
            case .slow: slow += 1; milliseconds = node.latency
            case .good, .ok: milliseconds = node.latency
            }
            if let milliseconds { measured.append(milliseconds) }
            dots.append(Dot(id: node.id, name: NodeRow.parts(of: node.name).name, milliseconds: milliseconds, current: !node.users.isEmpty, testing: node.testing))
        }
        measured.sort()
        median = measured.isEmpty ? nil : measured[measured.count / 2]
    }
}

/// Where each dot goes: a column by its latency, stacked up from the base line; the failed ones apart
/// at the right. Many nodes make smaller dots, and past that a denser stack; none is left out.
struct NodesPlotLayout: Equatable {
    /// The failed ones' room at the right, and how much of it keeps them apart from the scale.
    static let failedWidth: CGFloat = 58, failedGap: CGFloat = 24, axis: CGFloat = 20
    var diameter: CGFloat = 7
    var points: [CGPoint] = []

    static func plotWidth(_ size: CGSize) -> CGFloat { max(1, size.width - failedWidth) }
    static func base(_ size: CGSize) -> CGFloat { max(1, size.height - axis) }

    init(_ dots: [NodesGaugeFacts.Dot], size: CGSize) {
        let width = Self.plotWidth(size), base = Self.base(size) - 2
        // By latency, so a column fills in one order whatever the table's.
        let order = dots.indices.sorted { (dots[$0].milliseconds ?? .max, dots[$0].id) < (dots[$1].milliseconds ?? .max, dots[$1].id) }
        for diameter in [7, 6, 5, 4, 3] as [CGFloat] {
            let step = diameter + 1.5, columns = max(1, Int(width / step)), across = max(1, Int((Self.failedWidth - Self.failedGap - 2) / step))
            var column = [Int](repeating: 0, count: dots.count), row = column, filled: [Int: Int] = [:]
            for index in order {
                // The failed ones fill rows across, the rest a column each.
                guard let milliseconds = dots[index].milliseconds else {
                    let count = filled[-1, default: 0]
                    filled[-1] = count + 1
                    (column[index], row[index]) = (-1 - count % across, count / across)
                    continue
                }
                let place = min(columns - 1, Int(LatencyScale.position(milliseconds) * CGFloat(columns)))
                (column[index], row[index]) = (place, filled[place, default: 0])
                filled[place, default: 0] += 1
            }
            let tallest = CGFloat(row.max() ?? 0), fits = tallest * step + diameter <= base
            guard fits || diameter == 3 else { continue }
            let rise = fits || tallest == 0 ? step : max(0, base - diameter) / tallest
            self.diameter = diameter
            points = dots.indices.map { index in
                let x = column[index] < 0 ? width + Self.failedGap + 2 + (CGFloat(-1 - column[index]) + 0.5) * step : (CGFloat(column[index]) + 0.5) * step
                return CGPoint(x: x, y: base - diameter / 2 - CGFloat(row[index]) * rise)
            }
            return
        }
    }
}

private struct NodesPlot: NSViewRepresentable {
    let dots: [NodesGaugeFacts.Dot]
    let active: Bool
    let selection: Set<String>
    let hover: NodesHover
    let pick: (String?) -> Void
    func makeNSView(context: Context) -> NodesPlotView { NodesPlotView() }
    func updateNSView(_ view: NodesPlotView, context: Context) {
        view.hover = hover; view.pick = pick
        // As the table's (`NodesTable.Coordinator.update`): shown at once, hidden after the update.
        view.wanted = active
        if active { view.isHidden = false } else if !view.isHidden { DispatchQueue.main.async { [weak view] in if view?.wanted == false { view?.isHidden = true } } }
        view.show(dots, selection: selection, hovered: hover.id)
    }
}

/// The dots: a layer each, so one that is measured again slides to its new place and hundreds of
/// them cost nothing while the page redraws around them.
final class NodesPlotView: NSView {
    var hover: NodesHover?
    var pick: ((String?) -> Void)?
    var wanted = true
    private var dots: [NodesGaugeFacts.Dot] = [], selection: Set<String> = [], hovered: String?
    private var marks: [String: CALayer] = [:]
    private var placed = NodesPlotLayout([], size: .zero), placedSize = CGSize.zero
    private let label = PlotLabel()
    private var area: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.isHidden = true
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(L("各节点的延迟分布"))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ dots: [NodesGaugeFacts.Dot], selection: Set<String>, hovered: String?) {
        let moved = dots != self.dots
        guard moved || selection != self.selection || hovered != self.hovered else { return }
        self.dots = dots; self.selection = selection; self.hovered = hovered
        if moved { place(animated: !marks.isEmpty) }
        paint()
    }

    override func layout() {
        super.layout()
        if placedSize != bounds.size { place(animated: false); paint(); needsDisplay = true }
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true; paint() }

    private func place(animated: Bool) {
        guard bounds.width > NodesPlotLayout.failedWidth, let layer else { return }
        placedSize = bounds.size
        placed = NodesPlotLayout(dots, size: bounds.size)
        CATransaction.begin()
        CATransaction.setDisableActions(!animated || RowInk.fade == 0)
        CATransaction.setAnimationDuration(0.32)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1))
        var live = Set<String>()
        for (index, dot) in dots.enumerated() where live.insert(dot.id).inserted {
            let known = marks[dot.id], mark = known ?? CALayer()
            let size = CGSize(width: placed.diameter, height: placed.diameter)
            if known == nil {
                // A new dot appears where it belongs.
                CATransaction.begin(); CATransaction.setDisableActions(true)
                mark.position = placed.points[index]
                layer.addSublayer(mark); marks[dot.id] = mark
                CATransaction.commit()
            }
            mark.bounds = CGRect(origin: .zero, size: size); mark.cornerRadius = placed.diameter / 2
            mark.position = placed.points[index]
        }
        for (id, mark) in marks where !live.contains(id) { mark.removeFromSuperlayer(); marks[id] = nil }
        CATransaction.commit()
    }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setAnimationDuration(RowInk.fade)
            for dot in dots {
                guard let mark = marks[dot.id] else { continue }
                let chosen = selection.contains(dot.id), pointed = dot.id == hovered
                // The row chosen is the ring's to say: the dot keeps the colour the legend gives it.
                let color = dot.current ? RowInk.current : dot.milliseconds == nil ? RowInk.failed : RowInk.mark
                mark.backgroundColor = color.cgColor
                mark.opacity = dot.testing ? 0.35 : 1
                // A ring apart from the dot, for the row chosen or pointed at.
                let ring = chosen || pointed
                mark.sublayers?.forEach { $0.removeFromSuperlayer() }
                if ring {
                    let halo = CALayer()
                    halo.frame = mark.bounds.insetBy(dx: -3.5, dy: -3.5)
                    halo.cornerRadius = halo.bounds.width / 2
                    halo.borderWidth = 1.5; halo.borderColor = RowInk.current.cgColor
                    mark.addSublayer(halo)
                }
                mark.zPosition = ring ? 2 : dot.current ? 1 : 0
            }
            CATransaction.commit()
        }
        let index = hovered.flatMap { id in dots.firstIndex { $0.id == id } }
        label.isHidden = index == nil
        guard let index, placed.points.indices.contains(index) else { return }
        label.set(dots[index].name, dots[index].milliseconds.map { DisplayFormat.latency(milliseconds: $0) } ?? L("失败"))
        let size = label.fit, point = placed.points[index]
        // Over the dot when there is room, else beside its column, never over it.
        let above = point.y - 10 - size.height
        let x = min(max(0, point.x - size.width / 2), max(0, bounds.width - size.width))
        label.frame = above >= -6 ? NSRect(x: x, y: above, width: size.width, height: size.height)
            : NSRect(x: point.x + 10 + size.width <= bounds.width ? point.x + 10 : max(0, point.x - 10 - size.width), y: max(-6, point.y - size.height / 2), width: size.width, height: size.height)
    }

    struct Tick { let line: CGFloat, label: CGFloat, text: NSAttributedString }
    private static var tickStyle: [NSAttributedString.Key: Any] { [.font: DS.appKitFont(.subheadline, monospacedDigits: true), .foregroundColor: RowInk.quiet] }
    /// The scale's values: each label starts at its line, moved left where a narrow chart would bring
    /// it close to 失败.
    static func ticks(width: CGFloat) -> [Tick] {
        [20, 50, 100, 200, 500].map { value in
            let line = (LatencyScale.position(value) * width).rounded(.down)
            // Everything faster is drawn at the scale's low end too.
            let text = NSAttributedString(string: Double(value) == LatencyScale.low ? "≤ " + DisplayFormat.latency(milliseconds: value) : DisplayFormat.count(value), attributes: tickStyle)
            return Tick(line: line, label: min(line, (width + NodesPlotLayout.failedGap - 24 - text.size().width).rounded(.down)), text: text)
        }
    }

    /// The scale: its lines and their values, the base line, the failed ones' own.
    override func draw(_ dirtyRect: NSRect) {
        let width = NodesPlotLayout.plotWidth(bounds.size), base = NodesPlotLayout.base(bounds.size)
        for tick in Self.ticks(width: width) {
            // Set again for each: drawing the text changes it.
            RowInk.line.setFill()
            NSRect(x: tick.line, y: 0, width: 1, height: base).fill(using: .sourceOver)
            tick.text.draw(at: NSPoint(x: tick.label, y: base + 4))
        }
        RowInk.line.setFill()
        NSRect(x: 0, y: base, width: width, height: 1).fill(using: .sourceOver)
        let failed = width + NodesPlotLayout.failedGap
        NSRect(x: failed, y: base, width: bounds.width - failed, height: 1).fill(using: .sourceOver)
        NSAttributedString(string: L("失败"), attributes: Self.tickStyle).draw(at: NSPoint(x: failed, y: base + 4))
    }

    // MARK: the pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let next = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(next)
        area = next
    }
    /// The dot nearest a point, within reach of it.
    func dot(at point: NSPoint) -> String? {
        let near = placed.points.indices.min { distance(placed.points[$0], point) < distance(placed.points[$1], point) }
        return near.flatMap { distance(placed.points[$0], point) < 12 ? dots[$0].id : nil }
    }
    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
    override func mouseMoved(with event: NSEvent) { point(dot(at: convert(event.locationInWindow, from: nil))) }
    override func mouseEntered(with event: NSEvent) { point(dot(at: convert(event.locationInWindow, from: nil))) }
    override func mouseExited(with event: NSEvent) { point(nil) }
    private func point(_ id: String?) { if hover?.id != id { hover?.id = id } }
    override func mouseDown(with event: NSEvent) { pick?(dot(at: convert(event.locationInWindow, from: nil))) }
}

/// The reading under the pointer, as the activity page's chart writes its own: on ink.
private final class PlotLabel: NSView {
    private let back = RowFill(), name = RowText(RowInk.note, NSColor(DS.onInk)), value = RowText(RowInk.note, NSColor(DS.onInk))
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.zPosition = 10
        back.color = RowInk.ink; back.radius = DS.tagRadius
        [back, name, value].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func set(_ title: String, _ reading: String) { name.set(title); value.set(reading); needsLayout = true }
    var fit: NSSize { NSSize(width: min(name.fit, 260) + value.fit + 24, height: 24) }
    override func layout() {
        super.layout()
        back.frame = bounds
        let height = ceil(name.fittingSize.height), y = ((bounds.height - height) / 2).rounded(), wide = min(name.fit, 260)
        name.frame = NSRect(x: 8, y: y, width: wide, height: height)
        value.frame = NSRect(x: 8 + wide + 8, y: y, width: value.fit, height: height)
    }
}
