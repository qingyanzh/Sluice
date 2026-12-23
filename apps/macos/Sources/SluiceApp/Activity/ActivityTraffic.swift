import Foundation

/// The span the activity page's chart shows.
enum TrafficSpan: String, CaseIterable {
    case minute, tenMinutes, run
}

/// The activity page's download chart: at most `slots` bars, the last one now. Pure: built from
/// the core's per-second samples, or from the spans it keeps of the whole run.
struct TrafficChartModel: Equatable {
    struct Bar: Equatable, Identifiable {
        /// Its place from the left, `0..<slots`; a second without a sample leaves its place empty.
        var slot: Int
        var start: Date
        /// Bytes a second over the bar.
        var down: Double
        /// The chosen exit's part of it; nil with none chosen (or a core that does not say).
        var chosen: Double?
        var id: Int { slot }
    }
    var bars: [Bar] = []
    var slots = Self.maxBars
    var hasChosen: Bool { bars.contains { $0.chosen != nil } }
    var peak: Double { bars.map(\.down).max() ?? 0 }
    var average: Double { bars.isEmpty ? 0 : bars.reduce(0) { $0 + $1.down } / Double(bars.count) }

    static let maxBars = 60
    /// Fewer spans than this still get this many places, so a run of a minute is not a few slabs.
    static let minRunSlots = 24
    /// Seconds a one-minute bar averages: the readings above it are smoothed over the same time
    /// (`ExitFlowTracker.smoothing`), so the last bar and the figure agree.
    static let smoothing = 3

    /// `chosen`: the exits (the core's node names) picked out of the total; nil for none.
    static func make(_ span: TrafficSpan, history: [TrafficStatsSample], run: [TrafficRunSpan], chosen: Set<String>? = nil) -> TrafficChartModel {
        switch span {
        case .minute: seconds(history, perBar: 1, chosen: chosen)
        case .tenMinutes: seconds(history, perBar: 10, chosen: chosen)
        case .run: whole(run, chosen: chosen)
        }
    }

    private static func part(_ nodes: [NodeRate]?, _ chosen: Set<String>?) -> Double? {
        guard let chosen, let nodes else { return nil }
        return Double(nodes.reduce(UInt64(0)) { chosen.contains($1.node) ? $0 &+ $1.down : $0 })
    }

    private static func seconds(_ history: [TrafficStatsSample], perBar: Int, chosen: Set<String>?) -> TrafficChartModel {
        // Each sample's age in ticks, counted back sample by sample: a tick comes a little more
        // than a second after the last, and ages measured from the newest one drifted by a whole
        // place now and then (a hole that walked through the chart). A real gap stays a gap.
        var ages: [(age: Int, sample: TrafficStatsSample)] = []
        var age = 0, next: UInt64?
        for sample in history.reversed() {
            if let next { age += max(1, Int((Double(next &- min(next, sample.timeMs)) / 1000).rounded())) }
            guard age < maxBars * perBar + smoothing else { break }
            ages.append((age, sample))
            next = sample.timeMs
        }
        var bars: [Bar] = []
        for place in 0..<maxBars {
            let from = place * perBar
            guard let first = ages.last(where: { $0.age >= from && $0.age < from + perBar })?.sample else { continue }
            let mine = ages.filter { $0.age >= from && $0.age < from + max(perBar, smoothing) }.map(\.sample)
            let count = Double(mine.count)
            let parts = mine.compactMap { part($0.nodes, chosen) }
            bars.append(Bar(slot: maxBars - 1 - place, start: Date(timeIntervalSince1970: Double(first.timeMs) / 1000),
                            down: mine.reduce(0) { $0 + Double($1.down) } / count,
                            chosen: parts.isEmpty ? nil : parts.reduce(0, +) / count))
        }
        return TrafficChartModel(bars: bars.reversed(), slots: maxBars)
    }

    private static func whole(_ run: [TrafficRunSpan], chosen: Set<String>?) -> TrafficChartModel {
        guard !run.isEmpty else { return TrafficChartModel(bars: [], slots: minRunSlots) }
        // Neighbours share a bar past the limit, grouped from the start so a bar keeps its spans.
        let group = (run.count + maxBars - 1) / maxBars
        let groups = stride(from: 0, to: run.count, by: group).map { Array(run[$0..<min(run.count, $0 + group)]) }
        let slots = max(minRunSlots, groups.count)
        let bars = groups.enumerated().map { index, spans in
            let secs = max(1, spans.reduce(0) { $0 + $1.secs })
            let parts = spans.compactMap { part($0.nodes, chosen) }
            return Bar(slot: slots - groups.count + index, start: Date(timeIntervalSince1970: Double(spans[0].timeMs) / 1000),
                       down: spans.reduce(0) { $0 + Double($1.down) } / secs, chosen: parts.isEmpty ? nil : parts.reduce(0, +) / secs)
        }
        return TrafficChartModel(bars: bars, slots: slots)
    }

    /// The chart's top and its grid lines, both round figures in the rate's own units (1024 to
    /// the unit). The top goes up by 1, 2 and 5 from 2 KB/s, so it holds still while the rate moves
    /// under it and a near idle Mac's trickle still draws; two or three lines, none above the top.
    static func scale(peak: Double) -> (top: Double, lines: [Double]) {
        let least = 2 * 1024.0
        let rounds: [Double] = [1, 2, 5, 10, 20, 50, 100, 200, 500]
        var unit = 1024.0
        while peak > rounds[rounds.count - 1] * unit { unit *= 1024 }
        let top = max(least, rounds.first { $0 * unit >= peak }.map { $0 * unit } ?? peak)
        let step = ([0.5] + rounds).last { top / ($0 * unit) >= 2 }.map { $0 * unit } ?? top
        return (top, stride(from: step, through: top, by: step).map { $0 })
    }
}

/// What this run moved through each exit and by each app, from one read of the core's counters.
enum RunTraffic {
    struct App: Equatable, Identifiable {
        /// The client's key (`AppNames`); nil for traffic the core never identified.
        var process: String?
        var bytes: UInt64
        /// The exit that carried most of it.
        var exit: String
        var id: String { process ?? "" }
    }

    /// Both ways through these exits (one node, or those a folded row stands for).
    static func bytes(_ exits: some Sequence<String>, in stats: TrafficStats?) -> UInt64 {
        let names = Set(exits)
        return (stats?.nodes ?? []).reduce(0) { names.contains($1.name) ? ByteCount.adding($0, ByteCount.adding($1.up, $1.down)) : $0 }
    }

    /// The apps by what they moved, most first; refused requests moved nothing.
    static func apps(_ totals: [AppTrafficTotal]) -> [App] {
        var sums: [String?: [String: UInt64]] = [:]
        for total in totals where Outbound.leaves(total.outbound) {
            let bytes = ByteCount.adding(total.up, total.down)
            guard bytes > 0 else { continue }
            let key = total.process.flatMap { $0.isEmpty ? nil : $0 }
            sums[key, default: [:]][total.outbound] = ByteCount.adding(sums[key]?[total.outbound] ?? 0, bytes)
        }
        return sums.map { process, exits in
            App(process: process, bytes: exits.values.reduce(0, ByteCount.adding),
                exit: exits.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? ExitFlowModel.directID)
        }
        .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.id < $1.id }
    }
}
