import Foundation

/// Builds the exit flow from what comes in each second.
///
/// The structure (which apps have a row, which exits a card, in what order) changes slowly and
/// only for a reason; the readings (rates, line widths, dots) follow the traffic. Ranked by each
/// second's rate instead, a closing connection would make its app vanish and two apps of near
/// rates would swap rows. So:
///
/// - the bytes are counted exactly, from one source: how much each open connection's own byte
///   totals grew since the last look, and the final totals of each connection that closed (its
///   close event), so a connection too short to be seen open is counted too. (The core's per-app
///   counters are not added: they are read on another clock, and two measures of the same traffic
///   never line up.)
/// - an app is *active* at a moment when it moves bytes then;
/// - it gets a row once it is active for `enterRun` seconds running or moves `enterBytes` within
///   `enterWindow`; a row is never given back for a slower rate, only after `leaveAfter` seconds
///   with no traffic (`idleAfter` seconds in, it is drawn quietly);
/// - rows are grouped by the exit they first took and kept in the order they came; when every
///   place is taken a newcomer takes the place of the row idle longest, or waits in "其他 N 个";
/// - exits follow the same rule: a card stays while anything used it within `leaveAfter`; one
///   that comes while all five places are taken joins "其他出口" without pushing another out.
struct ExitFlowTracker {
    /// One connection, reduced to what the flow needs (`ActiveConnection` in the app).
    struct Connection: Equatable {
        var id: UInt64
        /// The app's key, as every request list keys it (`AppNames.client`); nil when unknown.
        var app: String?
        var policy: String
        var chain: [String]
        /// The node it leaves through, or `DIRECT` / `REJECT`.
        var outbound: String
        /// Its byte totals since it opened (final ones for a closed connection).
        var up: UInt64
        var down: UInt64
        /// When it opened: a connection seen for the first time that opened before the last read
        /// was there already, unseen (the list was briefly incomplete); its bytes so far are not
        /// this second's.
        var opened: Date?
    }

    struct Input {
        var now: Date
        /// When the open connections' byte totals were read (`Core.activeConnectionsAt`). Bytes
        /// and windows are timed by it, not by when the page looked: the page looks every second
        /// on its own clock, and a look between two reads sees nothing new while the next one sees
        /// two reads' bytes (readings a third too high for a few seconds now and then).
        var measuredAt: Date?
        /// The connections open now.
        var connections: [Connection]
        /// Connections closed lately, with their final totals (`Core.closedConnections`); each is
        /// counted once, whatever list it is passed in again.
        var closed: [Connection] = []
        var guards: [ExitFlowModel.Guard] = []
        /// The node the default (FINAL) route leaves through now, `DIRECT` for direct.
        var defaultNode: String?
        var defaultIP: String?
        /// The default route's policy group, the default exit's group before any traffic.
        var defaultGroup: String?
        /// Node references to the node's own name (`@机场%20A/香港%2001` → `香港 01`).
        var names: [String: String] = [:]
        /// The node the core's exit layer failed on (nil: the default exit's), and why.
        var exitProblem: (node: String?, reason: String)?
        /// Each outbound's real connections (K1, `TrafficStats.quality`), by the core's name.
        var quality: [String: ConnectionQuality] = [:]
        /// Whether the network below the exits is proven (`networkWorks`): until then K1 is
        /// evidence only, and no card writes it.
        var networkJudged = true
        /// The services whose last check failed, by the node it went through (`ServiceChecks.problems`).
        var services: [String: [ServiceProblem]] = [:]
        /// When each node last had a connection attempt, failed ones included (the core's recent
        /// connections): a node that refuses every connection carries no traffic, yet it is the
        /// one K1 flags, so an attempt gives it a card (at 0 B/s) for the same time traffic would.
        var attempts: [String: Date] = [:]
        var mode: ExitFlowModel.Mode = .automatic
        var pinned: Set<String> = []
        var hidden: Set<String> = []
        /// The app the person has selected: its row is not given to a newcomer while selected.
        var selected: String?

        /// Rows besides the guarded and pinned.
        var rowLimit: Int {
            switch mode {
            case .automatic: guards.isEmpty ? unguardedRows : automaticRows
            case .guardedOnly: 0
            case .all: allRows
            }
        }
    }

    // A row after 3 s running or 100 KB in 10 s; gone after 60 s
    // without traffic; readings smoothed over 3 s.
    static let enterRun: TimeInterval = 3
    static let enterBytes: Double = 100_000
    static let enterWindow: TimeInterval = 10
    /// A few quiet seconds between two requests are not idleness: an app that fetches every few
    /// seconds must not flicker between busy and idle.
    static let idleAfter: TimeInterval = 8
    static let leaveAfter: TimeInterval = 60
    static let smoothing: TimeInterval = 3
    /// A second counts toward a run with at least this much (bytes per second).
    static let runBytes: Double = 1_000
    /// Rows besides the guarded and pinned, by mode; without a guard, automatic has a few more.
    static let automaticRows = 3
    static let unguardedRows = 5
    static let allRows = 12
    /// How long a waiting app must be more than twice as busy as the least busy row to take it.
    static let outpaceFor: TimeInterval = 30
    /// A gap between two looks longer than this (the page was hidden): the bytes moved meanwhile
    /// are not read as this second's (that would draw a spike); counting starts again from there.
    static let longestTick: TimeInterval = 3
    /// A read of the connections older than this is no longer "now" (reads come every second).
    static let staleRead: TimeInterval = 2.5

    static let direct = ExitFlowModel.directID
    static let unknown = ExitFlowModel.unknownApp
    static func key(_ app: String?) -> String { app.flatMap { $0.isEmpty ? nil : $0 } ?? unknown }

    /// What one look goes by.
    struct Look {
        /// A read of the connections not counted before.
        struct Read {
            /// The first read, or the first after a long gap: what was moved before it is not this
            /// second's.
            var isBaseline: Bool
            /// The time it stands for, at most a second.
            var seconds: TimeInterval
            var previous: Date?
        }
        let input: Input
        let now: Date
        /// Nil for a look between two reads, or at a stale list after the page was hidden: it counts
        /// nothing and records nothing. (A stale list taken as the starting point would make the
        /// next read's half a minute of bytes one second's.)
        let read: Read?
        /// The guards' refusals still drawn, by app and node.
        let refusals: [String: [String: Refusal]]
    }
    struct Refusal {
        var count = 0
        var last = Date.distantPast
    }
    /// The bytes an app moved through one exit since the last look.
    struct Moved {
        var down = 0.0, up = 0.0
        var guarded = false
    }

    /// What is known of one app's use of one exit. The reading is the bytes of the last
    /// `smoothing` seconds over that time, not a decaying average: an app that stops reads zero
    /// three seconds later (a decaying average shows traffic for half a minute after it stopped).
    struct Use {
        var samples: [(Date, Double, Double)] = []
        var lastActive: Date
        var guarded = false
        var down = 0.0, up = 0.0
        mutating func settle(now: Date, since start: Date) {
            samples.removeAll { $0.0 <= start }
            let span = max(1, now.timeIntervalSince(start))
            down = samples.reduce(0) { $0 + $1.1 } / span
            up = samples.reduce(0) { $0 + $1.2 } / span
        }
    }
    struct AppState {
        var exits: [String: Use] = [:]
        var lastActive: Date
        /// When the current run of activity began (nil: not active now), and its last second.
        var runStart: Date?
        var lastRun: Date?
        /// Bytes moved, by look.
        var seen: [(Date, Double)] = []
        var guarded = false
        func bytes(since: Date) -> Double { seen.filter { $0.0 >= since }.reduce(0) { $0 + $1.1 } }
        var down: Double { exits.values.reduce(0) { $0 + $1.down } }
        var up: Double { exits.values.reduce(0) { $0 + $1.up } }

        /// One look's bytes and refusals, by exit.
        mutating func record(_ moved: [String: Moved], refused: [String: Refusal], look: Look, since windowStart: Date) {
            for exit in Set(exits.keys).union(moved.keys).union(refused.keys) {
                var use = exits[exit] ?? Use(lastActive: .distantPast)
                if let bytes = moved[exit] {
                    if bytes.down + bytes.up > 0 { use.samples.append((look.now, bytes.down, bytes.up)); use.lastActive = look.now }
                    if bytes.guarded { use.guarded = true }
                }
                // A refusal is a use of the guarded exit too (the core reports the refused
                // connection as REJECT, which carries no exit): the app belongs with that exit.
                if let refusal = refused[exit] { use.guarded = true; use.lastActive = max(use.lastActive, refusal.last) }
                use.settle(now: look.now, since: windowStart)
                exits[exit] = use
            }
            recordRun(moved.values.reduce(0) { $0 + $1.down + $1.up }, look: look)
            guarded = guarded || !refused.isEmpty || exits.values.contains(where: \.guarded)
        }

        private mutating func recordRun(_ bytes: Double, look: Look) {
            let now = look.now, seconds = look.read?.seconds ?? 0
            if bytes > 0 { lastActive = now }
            // A run counts seconds of real traffic, not a keep-alive's few bytes (those would
            // qualify background apps for a row). A look stands for the second before it; one between
            // two reads stands for no time and has no bytes.
            if bytes > 0, bytes >= runBytes * seconds {
                if runStart == nil { runStart = now - seconds }
                lastRun = now
            } else if now.timeIntervalSince(lastRun ?? .distantPast) > 2 {
                runStart = nil
            }
            if bytes > 0 { seen.append((now, bytes)) }
            seen.removeAll { now.timeIntervalSince($0.0) > leaveAfter }
        }

        /// The exit the app's row is grouped under: a guarded exit first (the guard is why the app
        /// is on the page), else the one it uses most now, then the one it used last.
        var primaryExit: String? {
            exits.max { a, b in
                (a.value.guarded ? 1 : 0, a.value.down + a.value.up, a.value.lastActive) < (b.value.guarded ? 1 : 0, b.value.down + b.value.up, b.value.lastActive)
            }?.key
        }
    }
    struct Row {
        var app: String
        /// The exit it is grouped under: the one it first took; another only once that one is unused.
        var exit: String
        var slot: Int
    }

    private(set) var appStates: [String: AppState] = [:]
    private(set) var rows: [Row] = []
    /// Exits with a card, in the order they came; exits that came while the cards were taken.
    private(set) var cards: [(id: String, slot: Int)] = []
    private(set) var foldedExits: [String: Int] = [:]
    /// The policy group that first took each exit.
    private(set) var exitGroup: [String: String] = [:]
    private var exitLastUsed: [String: Date] = [:]
    private var slots = 0
    private var lastTick: Date?
    /// Each open connection's byte totals when last looked at, and the closed ones counted.
    private var lastBytes: [UInt64: (bytes: (up: UInt64, down: UInt64), at: Date)] = [:]
    private var counted: Set<UInt64> = []
    private var looks: [Date] = []
    /// The time of the last read of the connections counted.
    private var lastRead: Date?
    /// Whether the readings come from real reads: false from a starting point (the first read,
    /// or the first after the page was hidden) until the next read.
    private(set) var hasReadings = false
    /// Since when each app waiting in "其他" has been much busier than the least busy row.
    private var outpacing: [String: Date] = [:]
    /// Each exit's apps in the order the inspector last listed them.
    private var useOrder: [String: [String]] = [:]
    private var paused = false
    private var lastModel: ExitFlowModel?

    // MARK: Update

    mutating func update(_ input: Input) -> ExitFlowModel {
        let read = Self.readTime(of: input)
        if paused { return resume(input, read: read) }
        let look = startLook(input, read: read)
        let moved = countBytes(look)
        recordApps(look, moved: moved, since: windowStart(look))
        placeRows(look)
        placeExits(look)
        var model = model(look)
        keepUseOrder(&model)
        lastModel = model
        return model
    }

    /// The time of the last read of the connections; nil once reads stop coming (no traffic
    /// events), when the page's own time counts, so idle rows still age. With no read time given,
    /// each look is its own read.
    private static func readTime(of input: Input) -> Date? {
        guard let at = input.measuredAt else { return input.now }
        return input.now.timeIntervalSince(at) < staleRead ? at : nil
    }

    private mutating func startLook(_ input: Input, read: Date?) -> Look {
        let now = max(read ?? input.now, lastTick ?? .distantPast)
        lastTick = now
        var newRead: Look.Read?
        if let read, read != lastRead {
            let gap = lastRead.map { read.timeIntervalSince($0) }
            let isBaseline = gap.map { $0 > Self.longestTick } ?? true
            newRead = .init(isBaseline: isBaseline, seconds: min(1, max(0, gap ?? 1)), previous: lastRead)
            hasReadings = !isBaseline
            lastRead = read
        }
        return Look(input: input, now: now, read: newRead, refusals: Self.refusals(input.guards, now: now))
    }

    private static func refusals(_ guards: [ExitFlowModel.Guard], now: Date) -> [String: [String: Refusal]] {
        var refusals: [String: [String: Refusal]] = [:]
        for g in guards {
            for block in g.recent where now.timeIntervalSince(block.time) <= ExitFlowModel.blockWindow {
                guard let node = block.node ?? g.currentNode else { continue }
                var refusal = refusals[key(block.app)]?[node] ?? Refusal()
                refusal.count += 1
                refusal.last = max(refusal.last, block.time)
                refusals[key(block.app), default: [:]][node] = refusal
            }
        }
        return refusals
    }

    // MARK: Out of sight

    /// The page went out of sight: nobody looks and the list is not read until it is back.
    mutating func pause() { paused = true }

    /// Back after the page was hidden: the time away is not the apps' idleness. Nothing changes
    /// until a new read comes; then every remembered time moves forward by the time away, as if the
    /// page had never been hidden, and counting starts again from that read. (Aged by the time away,
    /// every app would read idle: zeros, rows gone, the diagram shrunk.)
    private mutating func resume(_ input: Input, read: Date?) -> ExitFlowModel {
        guard let read, read != lastRead, let lastModel else { return lastModel ?? ExitFlowModel() }
        if let lastTick { shift(by: read.timeIntervalSince(lastTick)) }
        // This read is the new starting point: its totals are what the next read is counted
        // from, its closed connections are not this second's. The picture stays as it left.
        lastBytes = Dictionary(input.connections.map { ($0.id, (bytes: (up: $0.up, down: $0.down), at: read)) }, uniquingKeysWith: { a, _ in a })
        counted.formUnion(input.closed.map(\.id))
        lastRead = read
        lastTick = read
        paused = false
        return lastModel
    }

    /// Moves every remembered time forward by `delta` (the time the page was away).
    private mutating func shift(by delta: TimeInterval) {
        guard delta > 0 else { return }
        func later(_ d: Date) -> Date { d.addingTimeInterval(delta) }
        for (app, var state) in appStates {
            state.lastActive = later(state.lastActive)
            state.runStart = state.runStart.map(later)
            state.lastRun = state.lastRun.map(later)
            state.seen = state.seen.map { (later($0.0), $0.1) }
            for (exit, var use) in state.exits {
                use.lastActive = later(use.lastActive)
                use.samples = use.samples.map { (later($0.0), $0.1, $0.2) }
                state.exits[exit] = use
            }
            appStates[app] = state
        }
        exitLastUsed = exitLastUsed.mapValues(later)
        outpacing = outpacing.mapValues(later)
        lastBytes = lastBytes.mapValues { ($0.bytes, later($0.at)) }
        looks = looks.map(later)
        lastTick = lastTick.map(later)
        lastRead = lastRead.map(later)
    }

    // MARK: Bytes

    /// The bytes each app moved through each exit since the last read: what each open connection's
    /// totals grew by, and each closed one's last bytes (once).
    private mutating func countBytes(_ look: Look) -> [String: [String: Moved]] {
        var moved: [String: [String: Moved]] = [:]
        if let read = look.read {
            countClosed(look, read, into: &moved)
            countOpen(look, read, into: &moved)
            counted.formIntersection(Set(look.input.closed.map(\.id)))
        }
        lastBytes = lastBytes.filter { look.now.timeIntervalSince($0.value.at) < Self.leaveAfter }
        return moved
    }

    /// Closes come before the open list: each one's final totals once, less what was already counted
    /// of it. What was last seen of a connection is kept until its close is counted: the open list
    /// and the close events arrive apart, so a connection can leave the list before its close comes
    /// (its whole total would be counted again) or stay in it after (counted both ways).
    private mutating func countClosed(_ look: Look, _ read: Look.Read, into moved: inout [String: [String: Moved]]) {
        for c in look.input.closed where !counted.contains(c.id) {
            counted.insert(c.id)
            let unseen = wasOpenUnseen(c, read)
            let before: (up: UInt64, down: UInt64) = lastBytes.removeValue(forKey: c.id)?.bytes ?? (0, 0)
            guard !read.isBaseline, !unseen else { continue }
            add(c, beyond: before, look, to: &moved)
        }
    }

    private mutating func countOpen(_ look: Look, _ read: Look.Read, into moved: inout [String: [String: Moved]]) {
        for c in look.input.connections where !counted.contains(c.id) {
            let before: (up: UInt64, down: UInt64) = read.isBaseline || wasOpenUnseen(c, read) ? (c.up, c.down) : lastBytes[c.id]?.bytes ?? (0, 0)
            add(c, beyond: before, look, to: &moved)
            lastBytes[c.id] = ((c.up, c.down), look.now)
        }
    }

    /// Seen for the first time but open since before the last read: its past is not this second's.
    private func wasOpenUnseen(_ c: Connection, _ read: Look.Read) -> Bool {
        guard lastBytes[c.id] == nil, let opened = c.opened, let previous = read.previous else { return false }
        return opened < previous.addingTimeInterval(-1)
    }

    /// Adds what a connection moved beyond the totals already counted of it.
    private mutating func add(_ c: Connection, beyond before: (up: UInt64, down: UInt64), _ look: Look,
                              to moved: inout [String: [String: Moved]]) {
        guard !Outbound.isReject(c.outbound) else { return }
        let guarded = look.input.guards.contains { c.policy == $0.policy || c.chain.contains($0.policy) }
        var entry = moved[Self.key(c.app)]?[c.outbound] ?? Moved()
        entry.down += Double(c.down >= before.down ? c.down - before.down : 0)
        entry.up += Double(c.up >= before.up ? c.up - before.up : 0)
        entry.guarded = entry.guarded || guarded
        moved[Self.key(c.app), default: [:]][c.outbound] = entry
        if c.outbound != Self.direct, !guarded, exitGroup[c.outbound] == nil { exitGroup[c.outbound] = c.chain.first ?? c.policy }
    }

    /// Where the readings' window starts: the last look at or before `smoothing` seconds ago. Its
    /// real length divides the bytes in it (a fixed 3 s over three or four jittering looks reads a
    /// third too high or low now and then).
    private mutating func windowStart(_ look: Look) -> Date {
        let now = look.now
        if look.read != nil, looks.last != now { looks.append(now) }
        looks.removeAll { now.timeIntervalSince($0) > Self.smoothing * 3 }
        return looks.last { now.timeIntervalSince($0) >= Self.smoothing - 0.01 } ?? looks.first ?? now
    }

    // MARK: Apps

    /// Each app's state: its readings, when it was last active, its run, its bytes.
    private mutating func recordApps(_ look: Look, moved: [String: [String: Moved]], since windowStart: Date) {
        for app in Set(appStates.keys).union(moved.keys).union(look.refusals.keys) {
            var state = appStates[app] ?? AppState(lastActive: .distantPast)
            state.record(moved[app] ?? [:], refused: look.refusals[app] ?? [:], look: look, since: windowStart)
            // Forget what has been quiet a while and has no row and no refusal to show.
            let forgotten = look.now.timeIntervalSince(state.lastActive) > Self.leaveAfter && look.refusals[app] == nil
                && !rows.contains { $0.app == app }
            appStates[app] = forgotten ? nil : state
        }
    }

    /// Guarded and pinned apps have a row whatever the limit.
    private func isFixed(_ app: String, _ look: Look) -> Bool { appStates[app]?.guarded == true || look.input.pinned.contains(app) }
    private func idleTime(_ app: String, _ look: Look) -> TimeInterval { look.now.timeIntervalSince(appStates[app]?.lastActive ?? .distantPast) }
    private func bytes(_ app: String, last seconds: TimeInterval, _ look: Look) -> Double { appStates[app]?.bytes(since: look.now - seconds) ?? 0 }

    // MARK: Rows

    private mutating func placeRows(_ look: Look) {
        dropRows(look)
        foldRows(look)
        seatNewcomers(look)
        moveRows(look)
    }

    /// The long-idle rows and the hidden go.
    private mutating func dropRows(_ look: Look) {
        rows = rows.filter { row in
            if look.input.hidden.contains(row.app), appStates[row.app]?.guarded != true { return false }
            return look.input.pinned.contains(row.app) || look.refusals[row.app] != nil || idleTime(row.app, look) < Self.leaveAfter
        }
    }

    /// A mode with fewer places: the idle longest go first, then the least busy.
    private mutating func foldRows(_ look: Look) {
        let others = rows.filter { !isFixed($0.app, look) }
        guard others.count > look.input.rowLimit else { return }
        func rank(_ row: Row) -> (TimeInterval, Double) { (idleTime(row.app, look), -bytes(row.app, last: Self.leaveAfter, look)) }
        let out = others.sorted { rank($0) > rank($1) }.prefix(others.count - look.input.rowLimit).map(\.app)
        rows.removeAll { out.contains($0.app) }
    }

    /// The apps that earned a row take the free places, the busiest first, or a row that gives way.
    private mutating func seatNewcomers(_ look: Look) {
        let limit = look.input.rowLimit
        for app in newcomers(look) {
            if !isFixed(app, look), rows.filter({ !isFixed($0.app, look) }).count >= limit {
                guard let out = rowGivingWay(to: app, look) else { continue }
                rows.removeAll { $0.app == out }
            }
            slots += 1
            rows.append(Row(app: app, exit: appStates[app]?.primaryExit ?? Self.direct, slot: slots))
        }
        let seated = Set(rows.map(\.app))
        outpacing = outpacing.filter { appStates[$0.key] != nil && !seated.contains($0.key) }
    }

    private func newcomers(_ look: Look) -> [String] {
        let drawn = Set(rows.map(\.app))
        func recent(_ app: String) -> Double { bytes(app, last: Self.enterWindow, look) }
        return appStates.keys.filter { !drawn.contains($0) && qualifies($0, look) && (!look.input.hidden.contains($0) || isFixed($0, look)) }
            .sorted { (recent($0), $1) > (recent($1), $0) }
    }

    private func qualifies(_ app: String, _ look: Look) -> Bool {
        guard let state = appStates[app], app != Self.unknown || look.input.mode == .all else { return false }
        if look.refusals[app] != nil { return true }
        // Only an app moving bytes now: its bytes of a while ago must not bring back an app
        // that just gave its place for being idle (it would push out another idle row).
        guard look.now.timeIntervalSince(state.lastActive) < 0.5 else { return false }
        if let start = state.runStart, look.now.timeIntervalSince(start) >= Self.enterRun - 0.01 { return true }
        return state.bytes(since: look.now - Self.enterWindow) >= Self.enterBytes
    }

    /// With every place taken, the row whose place a newcomer takes, if any does: one idle a while,
    /// the idle longest first. With every row busy, the least busy one, once the newcomer has moved
    /// more than twice its bytes for `outpaceFor` seconds running: an app much busier than a row
    /// does not wait in 其他 forever, and two of near rates never take turns. The bytes compared are
    /// the last 10 s' (a 30 s sum takes a further 15 s to notice a speed-up).
    private mutating func rowGivingWay(to app: String, _ look: Look) -> String? {
        let open = rows.filter { !isFixed($0.app, look) && $0.app != look.input.selected }
        if let idle = open.filter({ idleTime($0.app, look) >= Self.idleAfter }).max(by: { idleTime($0.app, look) < idleTime($1.app, look) }) {
            return idle.app
        }
        func recent(_ app: String) -> Double { bytes(app, last: Self.enterWindow, look) }
        guard let least = open.min(by: { recent($0.app) < recent($1.app) }), recent(app) > 2 * recent(least.app) else {
            outpacing[app] = nil
            return nil
        }
        let since = outpacing[app] ?? look.now
        outpacing[app] = since
        return look.now.timeIntervalSince(since) >= Self.outpaceFor ? least.app : nil
    }

    /// A row follows its app to another exit only once the first one is unused a while.
    private mutating func moveRows(_ look: Look) {
        for i in rows.indices {
            guard let state = appStates[rows[i].app] else { continue }
            let unused = state.exits[rows[i].exit].map { look.now.timeIntervalSince($0.lastActive) >= Self.leaveAfter } ?? true
            if unused, let other = state.primaryExit { rows[i].exit = other }
        }
    }

    // MARK: Exits

    /// The guards' exits and the default one always have a card; others while anything used them.
    private mutating func placeExits(_ look: Look) {
        noteExitUse(look)
        placeCards(fixed: look.input.guards.compactMap(\.currentNode) + (look.input.defaultNode.map { [$0] } ?? []), now: look.now)
    }

    /// When each exit was last used: by an app's traffic, a row, a refusal or an attempt.
    private mutating func noteExitUse(_ look: Look) {
        let now = look.now
        func note(_ exit: String, _ at: Date) { exitLastUsed[exit] = max(exitLastUsed[exit] ?? .distantPast, at) }
        for state in appStates.values {
            for (exit, use) in state.exits where now.timeIntervalSince(use.lastActive) < Self.leaveAfter { note(exit, use.lastActive) }
        }
        for row in rows { note(row.exit, now) }
        for node in look.refusals.values.flatMap(\.keys) { exitLastUsed[node] = now }
        for (node, at) in look.input.attempts where node != Self.direct && at <= now && now.timeIntervalSince(at) < Self.leaveAfter { note(node, at) }
        exitLastUsed = exitLastUsed.filter { now.timeIntervalSince($0.value) < Self.leaveAfter * 2 }
    }

    /// Exit cards: at most `maxExits`, counting "其他出口". The guards' exits, the default one and
    /// direct always have a card; the rest keep theirs in the order they came. An exit that comes
    /// while every card is taken joins "其他出口" (pushing out none); when "其他出口" first appears
    /// it takes the place of the card that came last. A folded exit moves up when a card frees.
    private mutating func placeCards(fixed: [String], now: Date) {
        func inUse(_ exit: String) -> Bool { fixed.contains(exit) || now.timeIntervalSince(exitLastUsed[exit] ?? .distantPast) < Self.leaveAfter }
        cards.removeAll { !inUse($0.id) }
        foldedExits = foldedExits.filter { inUse($0.key) }
        var pinned = Set(fixed)
        if inUse(Self.direct) { pinned.insert(Self.direct) }
        for exit in pinned.sorted() where !cards.contains(where: { $0.id == exit }) {
            foldedExits[exit] = nil
            slots += 1; cards.append((exit, slots))
        }
        let arrivals = exitLastUsed.keys.filter { exit in inUse(exit) && !cards.contains { $0.id == exit } && foldedExits[exit] == nil }
            .sorted { (exitLastUsed[$0]!, $0) < (exitLastUsed[$1]!, $1) }
        for exit in arrivals { slots += 1; foldedExits[exit] = slots }
        let room = max(1, ExitFlowModel.maxExits - pinned.count)
        func plain() -> [(id: String, slot: Int)] { cards.filter { !pinned.contains($0.id) } }
        // Up from "其他出口", the first come first, while there is room (all of it when the last one fits).
        while let next = foldedExits.min(by: { $0.value < $1.value }) {
            let capacity = foldedExits.count == 1 ? room : room - 1
            guard plain().count < capacity else { break }
            foldedExits[next.key] = nil
            cards.append((next.key, next.value))
        }
        // "其他出口" takes a place: the card that came last joins it.
        while !foldedExits.isEmpty, plain().count > room - 1, let last = plain().max(by: { $0.slot < $1.slot }) {
            cards.removeAll { $0.id == last.id }
            foldedExits[last.id] = last.slot
        }
    }

    // MARK: The inspector's lists

    private mutating func keepUseOrder(_ model: inout ExitFlowModel) {
        for (exit, listed) in model.uses {
            let uses = Self.steady(listed, after: useOrder[exit] ?? [])
            useOrder[exit] = uses.map(\.app)
            model.uses[exit] = uses
        }
        useOrder = useOrder.filter { model.uses[$0.key] != nil }
    }

    /// An exit's apps in a steady order: the last order, an app moving up past the one before it
    /// only when clearly faster (a third more, and at least 1 KB/s more). Sorted by the exact rate,
    /// close or tiny rates would reorder the list every second.
    private static func steady(_ listed: [ExitFlowModel.Use], after last: [String]) -> [ExitFlowModel.Use] {
        // The model gives one entry per app already; merged again so that a repeat can never list
        // an app twice.
        let uses = ExitFlowModel.Use.merged(listed)
        let byApp = Dictionary(uses.map { ($0.app, $0) }, uniquingKeysWith: { first, _ in first })
        var order = last.filter { byApp[$0] != nil }
        order += uses.map(\.app).filter { !order.contains($0) }.sorted { (byApp[$0]!.rate, $1) > (byApp[$1]!.rate, $0) }
        var moved = true
        while moved {
            moved = false
            for i in order.indices.dropFirst() {
                let upper = Double(byApp[order[i - 1]]!.rate), lower = Double(byApp[order[i]]!.rate)
                if lower > upper * 1.3 + 1_000 { order.swapAt(i - 1, i); moved = true }
            }
        }
        return order.map { byApp[$0]! }
    }
}
