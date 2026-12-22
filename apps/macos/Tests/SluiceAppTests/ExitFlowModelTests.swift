import XCTest
@testable import SluiceApp

/// The activity page's exit flow: the tracker keeps the
/// structure (rows, cards, order) steady and only the readings follow the traffic. Each test
/// drives it second by second, as the page does.
@MainActor final class ExitFlowModelTests: XCTestCase {
    typealias T = ExitFlowTracker
    typealias M = ExitFlowModel
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// A connection by its rates (bytes per second); `run` keeps its byte totals as the core does.
    func c(_ app: String?, _ exit: String, _ down: UInt64, up: UInt64 = 0, policy: String = "Proxy") -> T.Connection {
        T.Connection(id: 0, app: app, policy: policy, chain: [policy], outbound: exit, up: up, down: down)
    }
    var ai: M.Guard {
        M.Guard(name: "chatgpt", policy: "AI", currentNode: "美国 02", exitIPs: ["美国 02": ["198.51.100.24"]],
                verdicts: ["美国 02": GuardStatus.Node(node: "美国 02", state: "verified", allowed: true, ips: ["198.51.100.24"], checkedMs: nil, error: nil).verdict])
    }

    /// Open connections by what they are, with their id and byte totals so far.
    var open: [String: T.Connection] = [:]
    var nextID: UInt64 = 1
    var closedLately: [T.Connection] = []

    /// One look: each connection described by its rates moves a second's bytes; one no longer
    /// described has closed (its totals go to the closed list, as the close event gives them).
    func look(_ tracker: inout T, at second: TimeInterval, _ connections: [T.Connection], guards: [M.Guard] = [],
              defaultNode: String? = "香港 01", mode: M.Mode = .automatic, pinned: Set<String> = [], hidden: Set<String> = [],
              selected: String? = nil, extraClosed: [T.Connection] = []) -> M {
        var now: [String: T.Connection] = [:]
        for spec in connections {
            let key = (spec.app ?? "") + "|" + spec.outbound + "|" + spec.policy
            var live = open[key] ?? { var x = spec; x.id = nextID; nextID += 1; x.up = 0; x.down = 0; return x }()
            live.up += spec.up; live.down += spec.down
            now[key] = live
        }
        for (key, gone) in open where now[key] == nil { closedLately.append(gone) }
        closedLately += extraClosed
        open = now
        return tracker.update(.init(now: t0.addingTimeInterval(second), connections: Array(now.values), closed: closedLately,
                                    guards: guards, defaultNode: defaultNode, mode: mode, pinned: pinned, hidden: hidden, selected: selected))
    }

    /// Runs `seconds` looks of one second from `from`, the same connections each second.
    @discardableResult
    func run(_ tracker: inout T, from: TimeInterval, seconds: Int, _ connections: [T.Connection], guards: [M.Guard] = [],
             defaultNode: String? = "香港 01", mode: M.Mode = .automatic, pinned: Set<String> = [], hidden: Set<String> = [],
             selected: String? = nil) -> M {
        var model = M()
        for i in 0..<seconds {
            model = look(&tracker, at: from + Double(i), connections, guards: guards, defaultNode: defaultNode, mode: mode,
                         pinned: pinned, hidden: hidden, selected: selected)
        }
        return model
    }
    func rows(_ m: M) -> [String] { m.apps.filter { $0.folded == 0 }.map(\.id) }

    // MARK: Entering

    func testABlipDoesNotGetARowButThreeSecondsDo() {
        var t = T()
        run(&t, from: 0, seconds: 1, [])  // the page's first look
        var m = run(&t, from: 1, seconds: 1, [c("Mail", "香港 01", 2_000)])
        m = run(&t, from: 2, seconds: 8, [])
        XCTAssertFalse(rows(m).contains("Mail"), "one second of a little traffic: into 其他, no row")
        m = run(&t, from: 10, seconds: 3, [c("Slack", "香港 01", 2_000)])
        XCTAssertTrue(rows(m).contains("Slack"), "three seconds running: a row")
    }

    func testEnoughBytesGetARowAtOnce() {
        var t = T()
        run(&t, from: 0, seconds: 1, [])  // the page's first look
        let m = run(&t, from: 1, seconds: 1, [c("Backup", "香港 01", 150_000)])
        XCTAssertTrue(rows(m).contains("Backup"), "100 KB within ten seconds: a row without waiting")
    }

    // MARK: Staying

    func testRowsDoNotSwapWhenRatesCross() {
        var t = T()
        run(&t, from: 0, seconds: 4, [c("A", "香港 01", 900_000), c("B", "香港 01", 800_000)])
        let before = run(&t, from: 4, seconds: 1, [c("A", "香港 01", 900_000), c("B", "香港 01", 800_000)])
        let after = run(&t, from: 5, seconds: 5, [c("A", "香港 01", 100_000), c("B", "香港 01", 2_000_000)])
        XCTAssertEqual(rows(before), rows(after), "the order they came in, whatever the rates now")
        XCTAssertEqual(Set(rows(after)), ["A", "B"])
    }

    func testAllConnectionsEndingAtOnceChangesNothingButTheReadings() {
        var t = T()
        let busy = [c("A", "香港 01", 900_000), c("B", "日本 03", 800_000), c("C", "DIRECT", 500_000)]
        let before = run(&t, from: 0, seconds: 5, busy)
        let gap = run(&t, from: 5, seconds: 3, [])
        XCTAssertEqual(gap.structure, before.structure, "connections rebuilt: the same rows and cards")
        let back = run(&t, from: 8, seconds: 2, busy)
        XCTAssertEqual(back.structure, before.structure)
    }

    func testAnIdleRowStaysAMinuteDrawnQuietly() {
        var t = T()
        run(&t, from: 0, seconds: 4, [c("Telegram", "香港 01", 500_000)])
        var m = run(&t, from: 4, seconds: 10, [])
        let row = m.apps.first { $0.id == "Telegram" }
        XCTAssertEqual(row?.idle, true, "quiet for more than five seconds: drawn quietly")
        XCTAssertTrue(m.flows.contains { $0.app == "Telegram" && $0.exit == "香港 01" }, "its line to where it went stays")
        m = run(&t, from: 14, seconds: 45, [])
        XCTAssertTrue(rows(m).contains("Telegram"), "59 s quiet: still there")
        m = run(&t, from: 59, seconds: 6, [])
        XCTAssertFalse(rows(m).contains("Telegram"), "a minute quiet: gone")
    }

    func testReadingsAreSmoothed() {
        var t = T()
        run(&t, from: 0, seconds: 10, [c("A", "香港 01", 1_000_000)])
        let dip = run(&t, from: 10, seconds: 1, [c("A", "香港 01", 0)])
        let rate = dip.apps.first { $0.id == "A" }?.rateDown ?? 0
        XCTAssertGreaterThan(rate, 600_000, "one quiet second moves the reading part of the way, not to zero")
        XCTAssertLessThan(rate, 1_000_000)
    }

    // MARK: When every place is taken

    func testANewcomerTakesTheIdleLongestPlaceOrWaits() {
        var t = T()
        let three = [c("A", "香港 01", 500_000), c("B", "香港 01", 400_000), c("C", "香港 01", 300_000)]
        run(&t, from: 0, seconds: 4, three, guards: [ai])
        // All three busy: the newcomer waits in 其他.
        var m = run(&t, from: 4, seconds: 4, three + [c("D", "香港 01", 900_000)], guards: [ai])
        XCTAssertEqual(Set(rows(m)), ["A", "B", "C"])
        XCTAssertEqual(m.apps.last?.foldedIDs, ["D"])
        // B goes quiet first, then C: D takes B's place (idle longest), drawn after the others.
        run(&t, from: 8, seconds: 3, [c("A", "香港 01", 500_000), c("C", "香港 01", 300_000), c("D", "香港 01", 900_000)], guards: [ai])
        m = run(&t, from: 11, seconds: 6, [c("A", "香港 01", 500_000), c("D", "香港 01", 900_000)], guards: [ai])
        XCTAssertEqual(Set(rows(m)), ["A", "C", "D"], "B idle longest gave its place")
        XCTAssertEqual(rows(m).last, "D", "the newcomer comes after the rows already there")
    }

    func testGuardedAndPinnedAppsAlwaysHaveARow() {
        var t = T()
        let many = (0..<5).map { c("App\($0)", "香港 01", 500_000) }
        let m = run(&t, from: 0, seconds: 4, many + [c("ChatGPT", "美国 02", 1_000, policy: "AI"), c("Music", "DIRECT", 1_000)],
                    guards: [ai], pinned: ["Music"])
        XCTAssertTrue(rows(m).contains("ChatGPT"))
        XCTAssertTrue(rows(m).contains("Music"))
        XCTAssertEqual(rows(m).filter { $0.hasPrefix("App") }.count, T.automaticRows, "three others besides them")
    }

    func testAHiddenAppFoldsAndModesChangeThePlaces() {
        var t = T()
        let five = (0..<5).map { c("App\($0)", "香港 01", 500_000) }
        var m = run(&t, from: 0, seconds: 4, five, guards: [ai], mode: .all)
        XCTAssertEqual(rows(m).count, 5)
        m = run(&t, from: 4, seconds: 1, five, guards: [ai], mode: .automatic)
        XCTAssertEqual(rows(m).count, T.automaticRows, "fewer places: some fold")
        let hidden = rows(m)[0]
        m = run(&t, from: 5, seconds: 1, five, guards: [ai], mode: .automatic, hidden: [hidden])
        XCTAssertFalse(rows(m).contains(hidden), "a hidden app leaves its row at once")
        XCTAssertEqual(rows(m).count, T.automaticRows, "and a busy app waiting in 其他 takes the free place")
    }

    // MARK: Order and exits

    func testRowsAreGroupedByTheExitTheyTook() {
        var t = T()
        run(&t, from: 0, seconds: 4, [c("Mail", "DIRECT", 200_000)], guards: [ai])
        let m = run(&t, from: 4, seconds: 4, [c("Mail", "DIRECT", 200_000), c("ChatGPT", "美国 02", 200_000, policy: "AI"),
                                             c("YouTube", "香港 01", 200_000)], guards: [ai])
        XCTAssertEqual(m.exits.map(\.id), ["美国 02", "香港 01", "DIRECT"], "guarded, default, direct last")
        XCTAssertEqual(rows(m), ["ChatGPT", "YouTube", "Mail"], "by their exit's place, though Mail came first")
    }

    func testAtMostFiveCardsAndALaterExitDoesNotPushOneOut() {
        var t = T()
        var conns = [c("A", "日本 03", 200_000)]
        run(&t, from: 0, seconds: 2, conns, guards: [ai])
        conns += [c("B", "新加坡 01", 200_000), c("C", "台湾 02", 200_000)]
        var m = run(&t, from: 2, seconds: 2, conns, guards: [ai])
        XCTAssertEqual(m.exits.count, 5, "guarded, default and three more")
        conns.append(c("D", "韩国 04", 200_000))
        m = run(&t, from: 4, seconds: 4, conns, guards: [ai])
        XCTAssertEqual(m.exits.count, 5, "still five, 其他出口 counted")
        XCTAssertTrue(m.exits.contains { $0.id == M.foldedExitsID })
        XCTAssertTrue(m.exits.contains { $0.id == "日本 03" }, "the first to come keeps its card")
        XCTAssertFalse(m.exits.contains { $0.id == "韩国 04" }, "the last to come is folded")
        let again = run(&t, from: 8, seconds: 5, conns, guards: [ai])
        XCTAssertEqual(again.structure, m.structure, "and it stays so")
    }

    /// 3.0.5 crashed here: an app on two folded exits was listed twice under "其他出口", and the
    /// inspector's ordering built a dictionary that traps on a repeated key.
    func testAnAppOnTwoFoldedExitsIsListedOnceUnderOtherExits() {
        var t = T()
        var conns = [c("A", "日本 03", 200_000), c("B", "新加坡 01", 200_000), c("C", "台湾 02", 200_000)]
        run(&t, from: 0, seconds: 3, conns, guards: [ai])
        conns += [c("E", "韩国 04", 300_000), c("E", "泰国 05", 100_000)]
        let m = run(&t, from: 3, seconds: 6, conns, guards: [ai])
        XCTAssertTrue(m.exits.contains { $0.id == M.foldedExitsID })
        let folded = m.uses[M.foldedExitsID] ?? []
        XCTAssertEqual(folded.filter { $0.app == "E" }.count, 1, "one line for E")
        XCTAssertEqual(Set(folded.map(\.app)).count, folded.count, "no app twice")
        for (exit, list) in m.uses { XCTAssertEqual(Set(list.map(\.app)).count, list.count, "no app twice under \(exit)") }
        XCTAssertGreaterThan(folded.first { $0.app == "E" }?.rate ?? 0, 300_000, "both exits' rates together")
    }

    func testMergedUsesAddRepeatsInFirstOrder() {
        let merged = M.Use.merged([.init(app: "E", rateDown: 10, rateUp: 1, idle: true), .init(app: "A", rateDown: 5, rateUp: 0, idle: false),
                                   .init(app: "E", rateDown: 20, rateUp: 2, idle: false)])
        XCTAssertEqual(merged, [.init(app: "E", rateDown: 30, rateUp: 3, idle: false), .init(app: "A", rateDown: 5, rateUp: 0, idle: false)])
    }

    func testTheDefaultAndGuardedExitsShowWithoutTraffic() {
        var t = T()
        let m = run(&t, from: 0, seconds: 1, [], guards: [ai])
        XCTAssertEqual(m.exits.map(\.id), ["美国 02", "香港 01"])
        XCTAssertTrue(m.apps.isEmpty)
    }

    // MARK: The core's counters

    func testAConnectionTooShortToBeSeenOpenIsCounted() {
        var t = T()
        var m = M()
        // A request a second that opens and closes between two looks: only its close event says it.
        for i in 0..<12 {
            let short = T.Connection(id: 10_000 + UInt64(i), app: "Fetcher", policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: 50_000)
            m = look(&t, at: Double(i), [], extraClosed: [short])
        }
        let row = m.apps.first { $0.id == "Fetcher" }
        XCTAssertNotNil(row, "it moved 100 KB within ten seconds: a row")
        XCTAssertEqual(Double(row?.rateDown ?? 0), 50_000, accuracy: 1, "its rate is what it moved")
        XCTAssertEqual(row?.idle, false)
    }

    // MARK: Guards, names, problems

    func testARefusedAppIsDrawnWithItsRefusal() {
        var t = T()
        var g = ai
        g.recent = [M.Guard.Block(app: "Gemini", node: "美国 02", time: t0.addingTimeInterval(-60), reason: "exit not checked")]
        g.total = 128
        let m = run(&t, from: 0, seconds: 1, [], guards: [g])
        XCTAssertTrue(rows(m).contains("Gemini"))
        XCTAssertTrue(m.flows.contains { $0.app == "Gemini" && $0.blocked })
        XCTAssertEqual(m.exits.first { $0.id == "美国 02" }?.blockedTotal, 128)
    }

    func testAFailedCheckIsNotAWrongExit() {
        var t = T()
        var g = ai
        let failed = GuardStatus.Node(node: "美国 02", state: "failed", allowed: false, ips: [], checkedMs: nil, error: "probe HTTPS handshake: received corrupt message")
        g.verdicts = ["美国 02": failed.verdict]
        g.failed = ["美国 02": failed.error]
        let us = run(&t, from: 0, seconds: 1, [], guards: [g]).exits.first { $0.id == "美国 02" }
        XCTAssertEqual(us?.checkFailed, true)
        XCTAssertEqual(us?.kind, .guarded(name: "chatgpt", verdict: failed.verdict))
        XCTAssertEqual(us.map { ExitReading.exceptions($0) }?.map(\.0), [L("检测失败")])
    }

    func testNamesAndTheExitLayersProblem() {
        var t = T()
        let ref = "@机场%20Alpha/🇭🇰%20香港%2001"
        let m = t.update(.init(now: t0, connections: [], defaultNode: ref, defaultGroup: "Proxy",
                               names: [ref: "🇭🇰 香港 01"], exitProblem: (node: nil, reason: "连接超时")))
        let e = m.exits.first
        XCTAssertEqual(e?.name, "🇭🇰 香港 01")
        XCTAssertEqual(e?.group, "Proxy", "the default exit's group before any traffic")
        XCTAssertEqual(e?.problem, "连接超时")
    }

    func testTheInspectorListsEveryAppOfAnExitByName() {
        var t = T()
        let many = (0..<6).map { c("App\($0)", "香港 01", 200_000 + UInt64($0)) }
        let m = run(&t, from: 0, seconds: 4, many, guards: [ai])
        XCTAssertEqual(m.uses["香港 01"]?.count, 6, "folded ones by name too")
        XCTAssertEqual(m.exits.first { $0.id == "香港 01" }?.foldedApps, 3)
    }

    func testConnectionsRebuiltEveryThirtySecondsKeepOneStructure() {
        var t = T()
        let busy = [c("Telegram", "香港 01", 1_100_000), c("Helper", "香港 01", 950_000), c("Spotify", "日本 03", 300_000),
                    c("Update", "DIRECT", 200_000), c("Dropbox", "香港 01", 0, up: 400_000)]
        let first = run(&t, from: 0, seconds: 5, busy)
        // Two minutes: every 30 s all connections close for two seconds, and rates wobble.
        var second: TimeInterval = 5
        for round in 0..<4 {
            let wobble = busy.map { var x = $0; x.down = round % 2 == 0 ? x.down : x.down / 3; return x }
            XCTAssertEqual(run(&t, from: second, seconds: 28, wobble).structure, first.structure, "round \(round)")
            XCTAssertEqual(run(&t, from: second + 28, seconds: 2, []).structure, first.structure, "rebuild \(round)")
            second += 30
        }
    }

    func testAnAppThatGaveItsPlaceDoesNotComeBackUntilItMoves() {
        var t = T()
        let three = [c("A", "香港 01", 500_000), c("B", "香港 01", 400_000), c("C", "香港 01", 300_000)]
        run(&t, from: 0, seconds: 4, three, guards: [ai])
        run(&t, from: 4, seconds: 10, [c("A", "香港 01", 500_000), c("C", "香港 01", 300_000), c("D", "香港 01", 900_000)], guards: [ai])
        let m = run(&t, from: 14, seconds: 20, [c("A", "香港 01", 500_000), c("D", "香港 01", 900_000)], guards: [ai])
        XCTAssertFalse(rows(m).contains("B"), "B is quiet: its old bytes do not bring it back")
        XCTAssertTrue(rows(m).contains("C"), "so C, quiet too, keeps its place")
    }

    func testAStoppedAppReadsZeroWithinTheWindowNotHalfAMinuteLater() {
        var t = T()
        run(&t, from: 0, seconds: 5, [c("Telegram", "香港 01", 54_000)])
        let m = run(&t, from: 5, seconds: 3, [])
        XCTAssertEqual(m.apps.first { $0.id == "Telegram" }?.rate, 0, "three quiet seconds: no traffic shown")
        XCTAssertFalse(m.flows.contains { $0.app == "Telegram" && $0.rate > 0 }, "no dots on its line")
    }

    func testARefusedAppIsGroupedWithItsGuardedExit() {
        var t = T()
        var g = ai
        g.recent = [M.Guard.Block(app: "Codex", node: "美国 02", time: t0, reason: "exit mismatch")]
        // Its only traffic that passes goes direct (another rule); its refusals are the guard's.
        let m = run(&t, from: 0, seconds: 4, [c("Codex", "DIRECT", 50_000), c("Mail", "香港 01", 200_000)], guards: [g])
        XCTAssertEqual(rows(m).first, "Codex", "with the guarded exit, at the top, not with direct")
    }

    func testTheSelectedRowIsNotGivenToANewcomer() {
        var t = T()
        let three = [c("A", "香港 01", 500_000), c("B", "香港 01", 400_000), c("C", "香港 01", 300_000)]
        run(&t, from: 0, seconds: 4, three, guards: [ai])
        let m = run(&t, from: 4, seconds: 15, [c("A", "香港 01", 500_000), c("C", "香港 01", 300_000), c("D", "香港 01", 900_000)],
                    guards: [ai], selected: "B")
        XCTAssertTrue(rows(m).contains("B"), "B is idle but selected: it keeps its row")
    }

    func testEveryByteIsCountedOnceAcrossARebuild() {
        var t = T()
        var readings: [UInt64] = []
        for i in 0..<70 {
            // Every 30 s the connection closes and a new one opens; a steady 1 MB/s throughout.
            let second = Double(i)
            if i % 30 == 29 {
                let m = look(&t, at: second, [])
                readings.append(m.apps.first { $0.id == "Telegram" }?.rateDown ?? 0)
            } else {
                let m = look(&t, at: second, [c("Telegram", "香港 01", 1_000_000)])
                if i >= 5 { readings.append(m.apps.first { $0.id == "Telegram" }?.rateDown ?? 0) }
            }
        }
        XCTAssertLessThanOrEqual(readings.max() ?? 0, 1_000_000, "never more than the traffic: \(readings)")
        XCTAssertGreaterThanOrEqual(readings.min() ?? 0, 600_000, "a rebuild dips the reading a little, not to zero")
    }

    func testTheFirstLookAndALongGapDoNotReadAsOneSecond() {
        var t = T()
        let busy = T.Connection(id: 1, app: "Backup", policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: 900_000_000)
        var m = t.update(.init(now: t0, connections: [busy], defaultNode: "香港 01"))
        XCTAssertEqual(m.apps.first { $0.id == "Backup" }?.rateDown ?? 0, 0, "what it moved before the page looked is not this second's")
        var later = busy; later.down += 3_000_000
        m = t.update(.init(now: t0.addingTimeInterval(60), connections: [later], defaultNode: "香港 01"))
        XCTAssertEqual(m.apps.first { $0.id == "Backup" }?.rateDown ?? 0, 0, "nor what it moved while the page was hidden")
    }

    func testAKeepAliveDoesNotGetARow() {
        var t = T()
        let m = run(&t, from: 0, seconds: 20, [c("Steam", "香港 01", 300)])
        XCTAssertFalse(rows(m).contains("Steam"), "a few hundred bytes a second for twenty seconds: no row")
    }

    /// The page looks on its own clock, so some reads are looked at twice; the second look has no
    /// bytes and is no second of traffic.
    func testALookWithoutANewReadCountsTowardNoRun() {
        for (rate, expected) in [(UInt64(300), nil), (5_000, 3)] as [(UInt64, Int?)] {
            var t = T()
            var first: Int?
            for second in 0..<20 {
                let moved = T.Connection(id: 1, app: "Steam", policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: rate * UInt64(second))
                for half in [0, 0.5] {
                    let m = t.update(.init(now: t0.addingTimeInterval(Double(second) + half), measuredAt: t0.addingTimeInterval(Double(second)),
                                           connections: [moved], defaultNode: "香港 01"))
                    if first == nil, rows(m).contains("Steam") { first = second }
                }
            }
            XCTAssertEqual(first, expected, "\(rate) B/s")
        }
    }

    func testAPausedAppReadsZeroWithinThreeSeconds() {
        var t = T()
        run(&t, from: 0, seconds: 10, [c("Telegram", "香港 01", 1_000_000)])
        var readings: [UInt64] = []
        for i in 0..<10 {
            // Paused: the connection stays open and moves nothing.
            let m = look(&t, at: 10 + Double(i), [c("Telegram", "香港 01", 0)])
            readings.append(m.apps.first { $0.id == "Telegram" }?.rateDown ?? 0)
        }
        XCTAssertEqual(readings.dropFirst(2).max(), 0, "zero from the third second and after: \(readings)")
    }

    func testAMuchBusierAppTakesTheLeastBusyRowOnlyAfterHalfAMinute() {
        var t = T()
        let three = [c("A", "香港 01", 500_000), c("B", "香港 01", 400_000), c("C", "香港 01", 50_000)]
        run(&t, from: 0, seconds: 4, three, guards: [ai])
        var m = run(&t, from: 4, seconds: 20, three + [c("Telegram", "香港 01", 1_200_000)], guards: [ai])
        XCTAssertFalse(rows(m).contains("Telegram"), "twenty seconds busier: still waiting")
        m = run(&t, from: 24, seconds: 15, three + [c("Telegram", "香港 01", 1_200_000)], guards: [ai])
        XCTAssertTrue(rows(m).contains("Telegram"), "more than twice the least busy row for half a minute: it takes that row")
        XCTAssertFalse(rows(m).contains("C"))
        // Near rates never take turns.
        var u = T()
        run(&u, from: 0, seconds: 4, [c("A", "香港 01", 500_000), c("B", "香港 01", 600_000), c("C", "香港 01", 1_000_000)], guards: [ai])
        let near = run(&u, from: 4, seconds: 60, [c("A", "香港 01", 500_000), c("B", "香港 01", 600_000), c("C", "香港 01", 1_000_000),
                                                 c("Helper", "香港 01", 950_000)], guards: [ai])
        XCTAssertFalse(rows(near).contains("Helper"), "not twice as busy as any row: it waits")
    }

    func testTheInspectorsListKeepsItsOrderUnlessClearlyFaster() {
        var t = T()
        run(&t, from: 0, seconds: 4, [c("A", "香港 01", 500_000), c("B", "香港 01", 450_000)])
        var m = run(&t, from: 4, seconds: 4, [c("A", "香港 01", 450_000), c("B", "香港 01", 520_000)])
        XCTAssertEqual(m.uses["香港 01"]?.map(\.app), ["A", "B"], "B a little faster: no swap")
        m = run(&t, from: 8, seconds: 4, [c("A", "香港 01", 300_000), c("B", "香港 01", 900_000)])
        XCTAssertEqual(m.uses["香港 01"]?.map(\.app), ["B", "A"], "B clearly faster: it moves up")
    }

    func testJitteredLooksReadTheTrueRate() {
        var t = T()
        var time = 0.0, total: UInt64 = 0
        var readings: [Double] = []
        // 1 MB/s exactly; the looks come 0.8–1.2 s apart.
        for i in 0..<60 {
            let step = [1.0, 0.8, 1.2, 0.9, 1.1][i % 5]
            time += step
            total += UInt64(1_000_000 * step)
            let conn = T.Connection(id: 1, app: "A", policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: total)
            let m = t.update(.init(now: t0.addingTimeInterval(time), connections: [conn], defaultNode: "香港 01"))
            if i > 5 { readings.append(Double(m.apps.first { $0.id == "A" }?.rateDown ?? 0)) }
        }
        XCTAssertLessThanOrEqual(readings.max() ?? 0, 1_100_000, "\(readings)")
        XCTAssertGreaterThanOrEqual(readings.min() ?? 0, 900_000, "\(readings)")
    }

    func testACloseIsCountedOnceWhicheverComesFirst() {
        for closeFirst in [true, false] {
            var t = T()
            func conn(_ down: UInt64) -> T.Connection { .init(id: 7, app: "A", policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: down) }
            _ = t.update(.init(now: t0, connections: [], defaultNode: "香港 01"))
            for i in 1...3 { _ = t.update(.init(now: t0.addingTimeInterval(Double(i)), connections: [conn(UInt64(i) * 1_000_000)], defaultNode: "香港 01")) }
            if closeFirst {
                // The close event came while the open list still had it.
                _ = t.update(.init(now: t0.addingTimeInterval(4), connections: [conn(3_500_000)], closed: [conn(4_000_000)], defaultNode: "香港 01"))
            } else {
                // It left the open list a second before its close event came.
                _ = t.update(.init(now: t0.addingTimeInterval(4), connections: [], defaultNode: "香港 01"))
                _ = t.update(.init(now: t0.addingTimeInterval(5), connections: [], closed: [conn(4_000_000)], defaultNode: "香港 01"))
            }
            for i in 6...9 { _ = t.update(.init(now: t0.addingTimeInterval(Double(i)), connections: [], closed: [conn(4_000_000)], defaultNode: "香港 01")) }
            XCTAssertEqual(t.appStates["A"]?.bytes(since: .distantPast), 4_000_000, "4 MB counted once (\(closeFirst ? "close first" : "close later"))")
        }
    }


    func testLooksBetweenReadsDoNotSkewTheReading() {
        var t = T()
        var readings: [Double] = []
        // The core's list is read every second (1 MB/s); the page looks on its own clock, so
        // some looks see the same read twice and some skip one.
        let looksAt: [Double] = (0..<80).map { Double($0) * 0.93 + [0.1, 0.45, 0.05, 0.6, 0.3][$0 % 5] }
        for (i, look) in looksAt.enumerated() {
            let read = floor(look)
            let conn = T.Connection(id: 1, app: "A", policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: UInt64(read) * 1_000_000)
            let m = t.update(.init(now: t0.addingTimeInterval(look), measuredAt: t0.addingTimeInterval(read), connections: [conn], defaultNode: "香港 01"))
            if i > 8 { readings.append(Double(m.apps.first { $0.id == "A" }?.rateDown ?? 0)) }
        }
        XCTAssertLessThanOrEqual(readings.max() ?? 0, 1_050_000, "\(readings)")
        XCTAssertGreaterThanOrEqual(readings.min() ?? 0, 950_000, "\(readings)")
    }

    func testComingBackToThePageDoesNotReadTheAbsenceAsOneSecond() {
        var t = T()
        func conn(_ second: Double) -> T.Connection {
            .init(id: 1, app: "A", policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: UInt64(second * 1_000_000))
        }
        func look(_ at: Double, readAt: Double) -> M {
            t.update(.init(now: t0.addingTimeInterval(at), measuredAt: t0.addingTimeInterval(readAt), connections: [conn(readAt)], defaultNode: "香港 01"))
        }
        for i in 0..<10 { _ = look(Double(i), readAt: Double(i)) }
        // Hidden for 30 s: no looks, and the list is not read either. Back: the first look sees the
        // old list (read at 9 s), then the reads resume.
        var readings: [UInt64] = []
        readings.append(look(40, readAt: 9).apps.first { $0.id == "A" }?.rateDown ?? 0)
        for i in 41..<50 { readings.append(look(Double(i), readAt: Double(i)).apps.first { $0.id == "A" }?.rateDown ?? 0) }
        XCTAssertLessThanOrEqual(readings.max() ?? 0, 1_050_000, "never the absence's bytes as one second: \(readings)")
        XCTAssertGreaterThanOrEqual(readings.last ?? 0, 950_000)
    }

    func testALongOpenConnectionSeenLateIsNotCountedWhole() {
        var t = T()
        func conn(_ id: UInt64, _ down: UInt64, opened: Double) -> T.Connection {
            .init(id: id, app: "A", policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: down, opened: t0.addingTimeInterval(opened))
        }
        var readings: [UInt64] = []
        for i in 0..<12 {
            let second = Double(100 + i)
            var list = [conn(1, UInt64(second) * 1_000_000, opened: 0)]
            // For one read the list also holds a connection open for 100 s that was never seen.
            if i == 6 { list.append(conn(2, 90_000_000, opened: 5)) }
            let m = t.update(.init(now: t0.addingTimeInterval(second), connections: list, defaultNode: "香港 01"))
            if i > 1 { readings.append(m.apps.first { $0.id == "A" }?.rateDown ?? 0) }
        }
        XCTAssertLessThanOrEqual(readings.max() ?? 0, 1_100_000, "its 90 MB so far are not this second's: \(readings)")
    }

    func testAPausedPageComesBackAsItLeft() {
        var t = T()
        func conn(_ id: UInt64, _ app: String, _ down: UInt64) -> T.Connection {
            .init(id: id, app: app, policy: "Proxy", chain: ["Proxy"], outbound: "香港 01", up: 0, down: down, opened: t0)
        }
        func look(_ at: Double, readAt: Double) -> M {
            t.update(.init(now: t0.addingTimeInterval(at), measuredAt: t0.addingTimeInterval(readAt),
                           connections: [conn(1, "A", UInt64(readAt) * 1_000_000), conn(2, "B", UInt64(readAt) * 500_000)], defaultNode: "香港 01"))
        }
        var before = M()
        for i in 0..<10 { before = look(Double(i), readAt: Double(i)) }
        t.pause()
        // Back after 60 s: stale looks first, then reads again.
        var after: [M] = [look(70, readAt: 9), look(70.5, readAt: 9)]
        for i in 71..<76 { after.append(look(Double(i), readAt: Double(i))) }
        for m in after {
            XCTAssertEqual(m.structure, before.structure, "the same rows and cards, nothing aged by the time away")
            XCTAssertGreaterThan(m.apps.first { $0.id == "A" }?.rateDown ?? 0, 900_000, "no zeros")
            XCTAssertLessThan(m.apps.first { $0.id == "A" }?.rateDown ?? 0, 1_100_000, "no spike")
        }
    }

    // MARK: Which apps have a row

    func testGuardedOnlyFoldsEveryOtherApp() {
        var t = T()
        let m = run(&t, from: 0, seconds: 5, [c("ChatGPT", "美国 02", 20_000, policy: "AI"), c("A", "香港 01", 500_000), c("B", "日本 03", 300_000)],
                    guards: [ai], mode: .guardedOnly)
        XCTAssertEqual(rows(m), ["ChatGPT"])
        let others = m.apps.last
        XCTAssertEqual(others?.folded, 2)
        XCTAssertEqual(others?.foldedIDs, ["A", "B"], "the busiest first")
        XCTAssertEqual(others?.rateDown, 800_000, "their traffic together")
    }

    func testUnknownTrafficHasARowOnlyAmongAllApps() {
        var t = T()
        var m = run(&t, from: 0, seconds: 5, [c(nil, "香港 01", 500_000)])
        XCTAssertEqual(rows(m), [])
        XCTAssertEqual(m.apps.map(\.foldedIDs), [[M.unknownApp]])
        m = run(&t, from: 5, seconds: 1, [c(nil, "香港 01", 500_000)], mode: .all)
        XCTAssertEqual(rows(m), [M.unknownApp])
    }

    func testAHiddenAppTheGuardCoversKeepsItsRow() {
        var t = T()
        var m = run(&t, from: 0, seconds: 5, [c("ChatGPT", "美国 02", 20_000, policy: "AI"), c("A", "香港 01", 500_000)], guards: [ai], hidden: ["ChatGPT", "A"])
        XCTAssertEqual(rows(m), ["ChatGPT"])
        m = run(&t, from: 5, seconds: 5, [], guards: [ai], hidden: ["ChatGPT", "A"])
        XCTAssertEqual(rows(m), ["ChatGPT"], "quiet too: it is not dropped and seated again each second")
    }

    func testTheBusiestTakeTheFreePlacesAndTheLeastBusyFoldFirst() {
        let five = (1...5).map { c("App\($0)", "香港 01", UInt64($0) * 150_000) }
        var t = T()
        run(&t, from: 0, seconds: 1, [], guards: [ai])
        var m = run(&t, from: 1, seconds: 1, five, guards: [ai])
        XCTAssertEqual(rows(m), ["App5", "App4", "App3"], "all five earn a row at once: the busiest get the three places")
        open = [:]
        var u = T()
        run(&u, from: 10, seconds: 5, five, guards: [ai], mode: .all)
        m = run(&u, from: 15, seconds: 1, five, guards: [ai])
        XCTAssertEqual(Set(rows(m)), ["App5", "App4", "App3"], "three places instead of twelve: the least busy give theirs up")
    }

    func testTheSelectedRowIsNotOutpacedAndTheHalfMinuteMustBeUnbroken() {
        let three = [c("A", "香港 01", 500_000), c("B", "香港 01", 400_000), c("C", "香港 01", 50_000)]
        var t = T()
        run(&t, from: 0, seconds: 4, three, guards: [ai])
        var m = run(&t, from: 4, seconds: 40, three + [c("D", "香港 01", 1_200_000)], guards: [ai], selected: "C")
        XCTAssertEqual(Set(rows(m)), ["A", "C", "D"], "C is the least busy but selected: B gives way")
        open = [:]; closedLately = []
        var u = T()
        run(&u, from: 100, seconds: 4, three, guards: [ai])
        run(&u, from: 104, seconds: 20, three + [c("D", "香港 01", 1_200_000)], guards: [ai])
        run(&u, from: 124, seconds: 12, three + [c("D", "香港 01", 60_000)], guards: [ai])
        m = run(&u, from: 136, seconds: 25, three + [c("D", "香港 01", 1_200_000)], guards: [ai])
        XCTAssertFalse(rows(m).contains("D"), "slow in between: the half minute starts again")
    }

    func testAnAppQuietForAMinuteIsForgottenNotBefore() {
        var t = T()
        run(&t, from: 0, seconds: 1, [])
        run(&t, from: 1, seconds: 1, [c("Blip", "香港 01", 2_000)])
        XCTAssertNotNil(run(&t, from: 2, seconds: 59, []).rates["Blip"], "its inspector stays for the minute")
        XCTAssertNil(run(&t, from: 61, seconds: 2, []).rates["Blip"])
    }

    // MARK: Moving between exits

    func testARowFollowsItsAppOnceItsFirstExitIsUnusedAMinute() {
        var t = T()
        run(&t, from: 0, seconds: 5, [c("A", "香港 01", 200_000)])
        run(&t, from: 5, seconds: 55, [c("A", "日本 03", 200_000)])
        XCTAssertEqual(t.rows.map(\.exit), ["香港 01"], "used within the minute: still grouped there")
        run(&t, from: 60, seconds: 10, [c("A", "日本 03", 200_000)])
        XCTAssertEqual(t.rows.map(\.exit), ["日本 03"])
    }

    func testFoldedExitsMoveUpWhenACardFrees() {
        var t = T()
        let early = [c("A", "日本 03", 200_000)], later = [c("B", "新加坡 01", 200_000), c("C", "台湾 02", 200_000), c("D", "韩国 04", 200_000)]
        run(&t, from: 0, seconds: 2, early, guards: [ai])
        for i in 0..<3 { run(&t, from: 2 + Double(i), seconds: 1, early + later.prefix(i + 1), guards: [ai]) }
        let full = run(&t, from: 5, seconds: 2, early + later, guards: [ai])
        XCTAssertEqual(full.exits.map(\.id), ["美国 02", "香港 01", "日本 03", "新加坡 01", M.foldedExitsID])
        XCTAssertEqual(full.exits.last?.foldedIDs, ["台湾 02", "韩国 04"])
        let freed = run(&t, from: 7, seconds: 130, later, guards: [ai])
        XCTAssertEqual(freed.exits.map(\.id), ["美国 02", "香港 01", "新加坡 01", "台湾 02", "韩国 04"], "in the order they came")
    }

    // MARK: What a card says

    func testARefusalIsDrawnForTenMinutesAndCountedOnItsCard() {
        var g = ai
        g.recent = [M.Guard.Block(app: "Gemini", node: "美国 02", time: t0, reason: "exit not checked"),
                    M.Guard.Block(app: "Gemini", node: nil, time: t0, reason: "exit not checked")]
        var t = T()
        var m = t.update(.init(now: t0.addingTimeInterval(M.blockWindow), connections: [], guards: [g]))
        XCTAssertEqual(m.exits.first { $0.id == "美国 02" }?.blocked, 2, "one without a node counts on the node the group uses")
        XCTAssertTrue(m.flows.contains(where: \.blocked))
        m = t.update(.init(now: t0.addingTimeInterval(M.blockWindow + 1), connections: [], guards: [g]))
        XCTAssertEqual(m.exits.first { $0.id == "美国 02" }?.blocked, 0)
        XCTAssertFalse(m.flows.contains(where: \.blocked))
    }

    func testAGuardWithNoNodeInUseStillSaysItsRefusals() {
        var g = ai
        g.currentNode = nil
        g.total = 7
        g.recent = [M.Guard.Block(app: "Gemini", node: "美国 02", time: t0, reason: "exit not checked")]
        var t = T()
        let m = t.update(.init(now: t0, connections: [], guards: [g]))
        XCTAssertEqual(m.exits.map(\.blockedTotal), [7])
    }

    func testTheExitLayersProblemIsNotDirectsAndHidesTheServices() {
        let failing = ["香港 01": [ServiceProblem(name: "ChatGPT", restricted: false)]]
        func exits(defaultNode: String, problem: String?, judged: Bool = true) -> [M.Exit] {
            var t = T()
            return t.update(.init(now: t0, connections: [], defaultNode: defaultNode, exitProblem: problem.map { (node: nil, reason: $0) },
                                  networkJudged: judged, services: failing)).exits
        }
        XCTAssertEqual(exits(defaultNode: "DIRECT", problem: "连接超时").map(\.problem), [nil], "direct is no node of the exit layer")
        XCTAssertEqual(exits(defaultNode: "香港 01", problem: nil).map(\.services.count), [1])
        XCTAssertEqual(exits(defaultNode: "香港 01", problem: "连接超时").map(\.services.count), [0], "the exit itself failed")
        XCTAssertEqual(exits(defaultNode: "香港 01", problem: nil, judged: false).map(\.services.count), [0], "the network is not proven")
    }

    func testAnAttemptOnDirectGivesItNoCard() {
        var t = T()
        let m = t.update(.init(now: t0, connections: [], defaultNode: "香港 01", attempts: ["DIRECT": t0, "日本 03": t0]))
        XCTAssertEqual(m.exits.map(\.id), ["香港 01", "日本 03"])
    }
}
