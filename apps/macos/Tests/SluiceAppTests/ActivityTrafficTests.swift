import SluiceMenuKit
import XCTest
import SwiftUI
@testable import SluiceApp

/// The activity page's chart and totals: built from fixed samples, and the page drawn from the
/// approved design's own figures (docs/design/activity).
@MainActor final class ActivityTrafficTests: XCTestCase {
    private func sample(_ ms: UInt64, _ down: UInt64, nodes: [(String, UInt64)] = []) -> TrafficStatsSample {
        TrafficStatsSample(timeMs: ms, up: 0, down: down, policies: [], nodes: nodes.map { NodeRate(node: $0.0, up: 0, down: $0.1) })
    }

    // MARK: the chart

    /// Ticks come a little more than a second apart: every place still has its bar, the newest at
    /// the right, and a real pause is a gap.
    func testAMinuteHasABarASecondWhateverTheTicksDrift() {
        let steady = (0..<200).map { sample(1_000_000 + UInt64($0) * 1012, 100) }
        let chart = TrafficChartModel.make(.minute, history: steady, run: [])
        XCTAssertEqual(chart.bars.map(\.slot), Array(0..<60))
        XCTAssertEqual(chart.average, 100, accuracy: 0.001)
        let paused = steady.prefix(100) + steady.suffix(20)
        XCTAssertEqual(TrafficChartModel.make(.minute, history: Array(paused), run: []).bars.map(\.slot), Array(40..<60), "80 s without a sample: nothing drawn there")
        XCTAssertTrue(TrafficChartModel.make(.minute, history: [], run: []).bars.isEmpty)
    }

    /// The last bar reads as the figure above it does: over three seconds.
    func testTheLastBarIsSmoothedAsTheFigure() {
        let chart = TrafficChartModel.make(.minute, history: [sample(1000, 0), sample(2000, 300), sample(3000, 600), sample(4000, 900)], run: [])
        XCTAssertEqual(chart.bars.last?.down, 600)
        XCTAssertEqual(chart.bars.last?.slot, 59)
        XCTAssertEqual(chart.peak, 600)
    }

    func testTheChosenExitsPartIsInsideTheTotal() {
        let history = (0..<30).map { sample(UInt64($0) * 1000, 100, nodes: [("A", 30), ("B", 50), ("DIRECT", 20)]) }
        let one = TrafficChartModel.make(.minute, history: history, run: [], chosen: ["A"])
        XCTAssertEqual(one.bars.last?.chosen, 30)
        XCTAssertTrue(one.hasChosen)
        XCTAssertEqual(TrafficChartModel.make(.minute, history: history, run: [], chosen: ["A", "B"]).bars.last?.chosen, 80, "a folded row stands for several")
        XCTAssertEqual(TrafficChartModel.make(.minute, history: history, run: [], chosen: ["C"]).bars.last?.chosen, 0, "chosen and quiet is zero, not unknown")
        XCTAssertNil(TrafficChartModel.make(.minute, history: history, run: []).bars.last?.chosen)
        let old = [TrafficStatsSample(timeMs: 0, up: 0, down: 5, policies: [])]
        XCTAssertFalse(TrafficChartModel.make(.minute, history: old, run: [], chosen: ["A"]).hasChosen, "a core that does not say")
    }

    func testTenMinutesAreSixtyBarsOfTenSeconds() {
        let history = (0..<600).map { sample(UInt64($0) * 1000, $0 < 590 ? 10 : 70) }
        let chart = TrafficChartModel.make(.tenMinutes, history: history, run: [])
        XCTAssertEqual(chart.bars.count, 60)
        XCTAssertEqual(chart.bars.last?.down, 70)
        XCTAssertEqual(chart.bars[58].down, 10)
    }

    /// However many spans the core keeps, at most sixty bars, and each is its bytes over its time.
    func testTheWholeRunFitsTheChart() {
        let run = (0..<118).map { TrafficRunSpan(timeMs: UInt64($0) * 10_000, secs: 10, up: 0, down: 1000, nodes: [NodeRate(node: "A", up: 0, down: 400)]) }
        let chart = TrafficChartModel.make(.run, history: [], run: run, chosen: ["A"])
        XCTAssertEqual(chart.bars.count, 59)
        XCTAssertEqual(chart.slots, 59)
        XCTAssertEqual(chart.bars.first?.down, 100)
        XCTAssertEqual(chart.bars.last?.chosen, 40)
        XCTAssertEqual(chart.bars.first?.start, Date(timeIntervalSince1970: 0))
        let young = TrafficChartModel.make(.run, history: [], run: Array(run.prefix(3)))
        XCTAssertEqual(young.slots, TrafficChartModel.minRunSlots)
        XCTAssertEqual(young.bars.map(\.slot), [21, 22, 23], "the newest at the right")
    }

    func testTheGridIsRoundAndInsideTheChart() {
        for peak in [0, 300, 9_000, 220_000, 1_048_000, 5_900_000, 73_000_000, 2_000_000_000] as [Double] {
            let scale = TrafficChartModel.scale(peak: peak)
            XCTAssertGreaterThanOrEqual(scale.top, peak)
            XCTAssertTrue((2...5).contains(scale.lines.count), "\(peak): \(scale.lines)")
            XCTAssertLessThanOrEqual(scale.lines.last ?? 0, scale.top)
        }
        XCTAssertEqual(TrafficChartModel.scale(peak: 5.7 * 1_048_576).lines.map { $0 / 1_048_576 }, [5, 10])
    }

    /// The top is 2 KB/s at the least and goes up by 1, 2 and 5: a trickle is drawn, and a rate
    /// that moves a little does not move the scale.
    func testTheTopGoesUpInRoundSteps() {
        let kilo = 1024.0, mega = 1024 * 1024.0
        func top(_ peak: Double) -> Double { TrafficChartModel.scale(peak: peak).top }
        XCTAssertEqual([0, 300, 2 * kilo].map(top), [2 * kilo, 2 * kilo, 2 * kilo])
        XCTAssertEqual([2.1, 5, 5.1, 11, 21, 499].map { top($0 * kilo) / kilo }, [5, 5, 10, 20, 50, 500])
        XCTAssertEqual([501 * kilo, 1.1 * mega, 700 * mega].map { top($0) / mega }, [1, 2, 1024])
        XCTAssertEqual(TrafficChartModel.scale(peak: 0).lines, [kilo, 2 * kilo])
    }

    /// An exit known only by its node's name says it once; one with a region keeps its route.
    func testAnExitIsNotNamedTwice() throws {
        var exit = ExitFlowModel.Exit(id: "R", node: "R", kind: .policy(""), name: "拒绝 01")
        XCTAssertEqual(ExitReading.title(exit), "拒绝 01")
        XCTAssertNil(ExitReading.subtitle(exit))
        exit.group = "广告"
        XCTAssertNotNil(ExitReading.subtitle(exit))
        let known = ExitFlowModel.Exit(id: "H", node: "H", kind: .policy(""), name: "香港 01")
        XCTAssertEqual(ExitReading.subtitle(known), unbroken("香港 01"))
        try EnglishFixture.run {
            XCTAssertNil(ExitReading.subtitle(.init(id: "U", node: "U", kind: .policy(""), name: "United States")))
        }
    }

    /// The narrow quality card's head keeps its period whole, in both languages.
    func testTheNarrowQualityHeadFits() throws {
        func width() -> CGFloat {
            NSHostingView(rootView: ActivityCardHead(title: L("连接质量"), note: L("5 分钟内"), link: (L("面板"), {}))).fittingSize.width
        }
        XCTAssertLessThanOrEqual(width(), RunCard.narrowQuality)
        try EnglishFixture.run { XCTAssertLessThanOrEqual(width(), RunCard.narrowQuality) }
    }

    func testEnglishCountsOfOne() throws {
        try EnglishFixture.run {
            XCTAssertEqual(Localization.count("近 1 分钟 %lld 个应用联网", 1), "1 app in the last minute")
            XCTAssertEqual(Localization.count("%lld 个应用", 1), "1 app")
            XCTAssertEqual(Localization.count("%lld 个请求", 1), "1 request")
        }
    }

    /// The core keeps sampling while no window shows: its samples fill what the live ticks lack,
    /// and a tick already here is not replaced.
    func testTheCoresOwnSamplesFillAGap() {
        let live = [sample(5000, 5), sample(6000, 6)]
        let filled = Core.filled(live, from: [sample(3000, 3), sample(4000, 4), sample(5000, 99)])
        XCTAssertEqual(filled.map(\.timeMs), [3000, 4000, 5000, 6000])
        XCTAssertEqual(filled.map(\.down), [3, 4, 5, 6])
    }

    // MARK: this run

    func testAppsAddUpAndNameTheirMainExit() {
        let apps = RunTraffic.apps([
            .init(process: "Chrome", outbound: "HK", policy: "Proxy", up: 10, down: 500), .init(process: "Chrome", outbound: "HK", policy: "AI", up: 0, down: 100),
            .init(process: "Chrome", outbound: "US", policy: "AI", up: 0, down: 550), .init(process: "Mail", outbound: "DIRECT", policy: "DIRECT", up: 5, down: 0),
            .init(process: nil, outbound: "HK", policy: "Proxy", up: 0, down: 7), .init(process: "Gemini", outbound: "REJECT", policy: "AI", up: 9, down: 0),
        ])
        XCTAssertEqual(apps.map(\.process), ["Chrome", nil, "Mail"])
        XCTAssertEqual(apps.map(\.bytes), [1160, 7, 5])
        XCTAssertEqual(apps.first?.exit, "HK", "610 through HK against 550")
    }

    func testStatsReadTheRunAndTheOverallQuality() throws {
        let stats = try JSONDecoder().decode(TrafficStats.self, from: Data(#"""
        {"up":1,"down":2,"active":0,"policies":[],"nodes":[{"name":"A","up":3,"down":4},{"name":"B","up":1,"down":1}],"history":[{"time_ms":1,"up":0,"down":9,"policies":[],"nodes":[{"node":"A","up":0,"down":9}]}],
         "quality_total":{"total":12,"success":10,"node_failures":1,"success_rate":0.9090909,"connect_ms":82.5,"verdict":"attention"},
         "run":[{"time_ms":0,"secs":5.0,"up":1,"down":2,"nodes":[]}]}
        """#.utf8))
        XCTAssertEqual(stats.qualityTotal?.success, 10)
        XCTAssertEqual(stats.qualityTotal?.outbound, "")
        XCTAssertEqual(stats.run.first?.secs, 5)
        XCTAssertEqual(stats.history.first?.nodes, [NodeRate(node: "A", up: 0, down: 9)])
        XCTAssertEqual(RunTraffic.bytes(["A", "B"], in: stats), 9)
        // A core before them: the page draws what it has.
        let old = try JSONDecoder().decode(TrafficStats.self, from: Data(#"{"up":1,"down":2,"active":0,"policies":[],"nodes":[],"history":[]}"#.utf8))
        XCTAssertNil(old.qualityTotal)
        XCTAssertEqual(old.run, [])
    }

    // MARK: the exits' columns

    /// The columns of a row never add up to more than the card holds, at any width of the page,
    /// and leave its numbers against the same edge.
    func testColumnsFillTheCardAtEveryWidth() {
        for width in stride(from: DS.pageMinWidth - 32, through: 1272, by: 1) {
            let columns = ExitColumns(card: width)
            XCTAssertEqual(columns.width, width - DS.cardPadding * 2, accuracy: 0.5, "\(width)")
            XCTAssertGreaterThanOrEqual(columns.line, 100, "\(width): room for a region and a short word")
        }
        XCTAssertFalse(ExitColumns(card: 528).full, "beside the inspector at the default width")
        XCTAssertTrue(ExitColumns(card: 772).full)
        XCTAssertFalse(ExitColumns(card: 772).named)
        XCTAssertTrue(ExitColumns(card: 860).named)
    }

    /// Nothing on the page asks for more than the narrowest page gives it (`pageMinWidth`, beside
    /// the inspector), in either language: a card that does pushes every card past the window's edge.
    func testThePageFitsItsNarrowestWidth() throws {
        for problem in [false, true] {
            let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
            defer { cleanup() }
            try ActivityFixture.fill(core, problem: problem)
            core.systemProxyOn = true
            func check(_ language: String) {
                let inspection = ActivityFixture.design(problem: problem)
                let page = ActivityColumns(events: BusyPagesTests.problems(2), pane: .constant(.activity), nodesIntent: .constant(nil), connections: core.activeConnections,
                                           stats: core.stats, selection: .constant(.exit("🇺🇸 美国 02")), inspection: inspection, live: false)
                    .environment(\.pageWidth, DS.pageMinWidth).environment(core).defaultAppStorage(defaults)
                var widest: CGFloat = 0
                let host = NSHostingView(rootView: page.fixedSize(horizontal: false, vertical: true).frame(minWidth: 0, maxWidth: .infinity)
                    .onPreferenceChange(ActivityCardWidth.self) { value in MainActor.assumeIsolated { widest = max(0, value) } })
                let window = SnapshotBaseline.window(width: DS.pageMinWidth, height: 900)
                window.contentView = host
                for _ in 0..<12 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
                XCTAssertGreaterThan(widest, 0, "no card was measured")
                XCTAssertLessThanOrEqual(widest, DS.pageMinWidth - 32, "\(language), problems \(problem): the widest card")
                window.contentView = nil
            }
            check("zh")
            try EnglishFixture.run { check("en") }
        }
    }

    /// The window takes the page's own minimum for the page column: more than `pageMinWidth` and the
    /// split view has no room for the inspector, and closes it. Measured after the page
    /// was laid out wide, as it is when the inspector opens.
    func testThePageAsksForNoMoreThanItsMinimum() throws {
        for problem in [false, true] {
            let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
            defer { cleanup() }
            try ActivityFixture.fill(core, problem: problem)
            core.systemProxyOn = !problem
            let parts: [(String, AnyView)] = [
                ("page", AnyView(ActivityView(pane: .constant(.activity), nodesIntent: .constant(nil), inspection: ActivityFixture.design(problem: problem), live: false, events: BusyPagesTests.problems(2)))),
            ]
            for (name, view) in parts {
                let controller = NSHostingController(rootView: view.environment(core).defaultAppStorage(defaults))
                let window = SnapshotBaseline.window(width: 1068, height: 860)
                window.contentViewController = controller
                window.setContentSize(NSSize(width: 1068, height: 860))
                for _ in 0..<12 { controller.view.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
                let least = controller.sizeThatFits(in: CGSize(width: 1, height: 860)).width
                XCTAssertLessThanOrEqual(least, DS.pageMinWidth, "\(name), problems \(problem)")
                window.contentViewController = nil
            }
        }
    }

    /// The page's search finds an exit by its place, node, group or an app leaving through it.
    func testTheSearchFindsExitsAndTheirApps() {
        let model = ActivityFixture.design().model
        func found(_ text: String) -> [String] {
            model.exits.filter { exit in
                let apps = model.apps.filter { app in model.flows.contains { $0.exit == exit.id && $0.app == app.id } }
                return ExitReading.matches(exit, apps: apps, filter: text)
            }.map(ExitReading.title)
        }
        XCTAssertEqual(found("").count, 4)
        XCTAssertEqual(found("香港"), ["香港"])
        XCTAssertEqual(found("媒体"), ["日本"], "its group")
        XCTAssertEqual(found("youtube"), ["日本"])
        XCTAssertEqual(found("nothing here"), [])
    }

    /// The fixture is the design's picture: its rates and shares are the design's own.
    func testTheFixtureReadsAsTheDesign() throws {
        let model = ActivityFixture.design().model, stats = try ActivityFixture.designStats()
        XCTAssertEqual(model.exits.map(ExitReading.title), ["美国", "香港", "日本", "直连"])
        XCTAssertEqual(model.exits.reduce(0) { $0 + $1.rateDown }, 5370 * 1024)
        XCTAssertEqual(RunTraffic.apps(try XCTUnwrap(stats.apps)).prefix(3).map(\.process), ["Google Chrome", "YouTube", "ChatGPT"])
        XCTAssertEqual(ExitReading.flags(ActivityFixture.design(problem: true).model.exits[0]).count, 1)
    }

    // MARK: pictures

    /// `SLUICE_ACTIVITY_SHOTS=<folder>`: the page with the design's figures at the widths the window
    /// gives it (1120, its least, to 1700, with and without the inspector), light and dark, both languages.
    func testThePageAsDesigned() throws {
        guard let folder = ProcessInfo.processInfo.environment["SLUICE_ACTIVITY_SHOTS"].map({ URL(fileURLWithPath: $0) }) else { return }
        if try SnapshotBaseline.runIsolated("ActivityTrafficTests/testThePageAsDesigned", in: Self.self) { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let restore = SnapshotBaseline.prepare(), appearance = NSApplication.shared.appearance
        defer { restore(); NSApplication.shared.appearance = appearance; ActivityView.startingSelection = nil }
        let us = ActivitySelection.exit("🇺🇸 美国 02")
        let shots: [(name: String, width: CGFloat, problem: Bool, pick: ActivitySelection?, dark: Bool, english: Bool, taken: Bool)] = [
            ("1120", 908, false, nil, false, false, true), ("1120-dark", 908, false, nil, true, false, true), ("1120-en", 908, false, nil, false, true, true),
            ("1280-dark", 1068, false, nil, true, false, true), ("1700", 1488, false, nil, false, false, true),
            ("1120-inspector", 568, false, us, false, false, true), ("1120-inspector-en", 568, false, us, false, true, true),
            ("1120-problem", 568, true, us, false, false, true), ("1120-problem-dark", 908, true, nil, true, false, true), ("1120-problem-en", 568, true, us, false, true, true),
            ("1120-idle", 908, false, nil, false, false, false), ("1120-idle-dark", 908, false, nil, true, false, false),
            ("1120-idle-inspector", 568, false, us, false, false, false), ("1120-idle-inspector-en", 568, false, us, false, true, false),
        ]
        for shot in shots {
            let (core, defaults, cleanup) = try RichPageSnapshotTests.fixture()
            defer { cleanup() }
            try ActivityFixture.fill(core, problem: shot.problem)
            func draw() throws {
                NSApplication.shared.appearance = NSAppearance(named: shot.dark ? .darkAqua : .aqua)
                ActivityView.startingSelection = shot.pick
                let inspection = ActivityFixture.design(problem: shot.problem)
                let inspector = ActivityInspectorContent(selection: shot.pick, model: inspection.model, connections: core.activeConnections, stats: core.stats, pane: .constant(.activity))
                let page = HStack(spacing: 0) {
                    ActivityView(pane: .constant(.activity), nodesIntent: .constant(nil), inspection: inspection, live: false, events: AppEvents(journal: nil))
                        .environment(\.pageWidth, shot.width).frame(width: shot.width)
                    if shot.pick != nil { inspector.frame(width: DS.inspectorWidth).background(DS.formPage) }
                }
                let host = NSHostingView(rootView: page.environment(core).defaultAppStorage(defaults)
                    .environment(\.locale, Locale(identifier: shot.english ? "en_US" : "zh_Hans_CN")).environment(\.colorScheme, shot.dark ? .dark : .light)
                    .tint(DS.accent).background(DS.page).transaction(SnapshotBaseline.still))
                let window = SnapshotBaseline.window(width: shot.width + (shot.pick == nil ? 0 : DS.inspectorWidth), height: 808)
                window.appearance = NSAppearance(named: shot.dark ? .darkAqua : .aqua)
                window.contentView = host
                // The proxy is read again as the page appears; the fixture's Mac has it on.
                SnapshotBaseline.settle(host, fixture: shot.name, until: { core.systemProxyOn = shot.taken; return !core.loadingIPInfo })
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(shot.name).png"))
                window.contentView = nil
                window.toolbar = nil
            }
            if shot.english {
                let locale = DisplayFormat.locale
                defer { DisplayFormat.locale = locale }
                DisplayFormat.locale = Locale(identifier: "en_US")
                try EnglishFixture.run { try draw() }
            } else { try draw() }
        }
    }
}
