import Foundation

/// What the activity page's exit flow draws: which apps leave through
/// which exit. `ExitFlowTracker` builds it; the view only draws it.
struct ExitFlowModel: Equatable {
    /// A guard as the flow needs it (`GuardStatus.Guard` plus the node its group uses now).
    struct Guard: Equatable {
        struct Block: Equatable {
            var app: String?
            var node: String?
            var time: Date
            var reason: String
        }
        var name: String
        var policy: String
        /// The node the guard's policy group uses now: its exit is drawn even with no traffic.
        var currentNode: String?
        /// Checked exit addresses by node, and each node's check (`GuardStatus.Node.verdict`).
        var exitIPs: [String: [String]] = [:]
        var verdicts: [String: GuardNodeVerdict] = [:]
        /// Nodes whose exit check itself failed (no address read): not the same as a wrong exit.
        var failed: [String: String?] = [:]
        var recent: [Block] = []
        /// Requests refused or held since the core started (`blocked` + `held`): only grows.
        var total: UInt64 = 0
        /// The guard's state as every page says it (`Core.guardState`).
        var state: EgressGuardPresentation.State? = nil

        /// The guard an exit is drawn for: the one whose group uses it now, else one that has
        /// checked it, else one that refused through it or lists it. The core lists every node of
        /// a guard's group (`src/guard.rs` status), so a guard that never checked the node must
        /// not lend it its “检测中” over another guard's verdict.
        static func owner(of exit: String, in guards: [Guard]) -> Guard? {
            guards.first { $0.currentNode == exit }
                ?? guards.first { g in g.verdicts[exit].map { ![.unchecked, .checking].contains($0.kind) } ?? false }
                ?? guards.first { $0.recent.contains { $0.node == exit } || $0.verdicts[exit] != nil }
        }
    }

    enum Mode: String, CaseIterable, Equatable {
        /// Guarded and pinned apps, and a few more.
        case automatic
        /// Guarded and pinned apps only; the rest folds into one row.
        case guardedOnly
        /// Up to `allLimit` apps besides the guarded and pinned.
        case all
    }

    struct App: Equatable, Identifiable {
        var id: String
        var rateDown: UInt64
        var rateUp: UInt64
        /// It went through a guard's group, or a guard refused it.
        var guarded: Bool
        /// No traffic for a few seconds: drawn quietly, still in its place.
        var idle = false
        /// The row that stands for the apps not drawn one by one ("其他 N 个"), and which they are.
        var folded: Int = 0
        var foldedIDs: [String] = []
        var rate: UInt64 { rateDown &+ rateUp }
    }

    enum ExitKind: Equatable {
        /// `verdict`: the node's check as the guard page reads it; nil when the guard has not reported the node.
        case guarded(name: String, verdict: GuardNodeVerdict?)
        case `default`
        case direct
        case policy(String)
        /// Exits that came while every card was taken, folded into one card ("其他出口").
        case folded(Int)
    }

    struct Exit: Equatable, Identifiable {
        var id: String
        /// The core's reference for the node (`@source/name` for a subscription's).
        var node: String
        var group: String?
        var kind: ExitKind
        /// The checked exit address, where one is known (the guard's check, the default exit's).
        var ip: String?
        var rateDown: UInt64 = 0
        var rateUp: UInt64 = 0
        /// Requests the guard refused in the window (the red lines).
        var blocked: Int = 0
        /// The exit the default (FINAL) route takes, whatever else it is (a guarded exit too).
        var isDefault = false
        /// The node's own name, as the policy page writes it (not the core's reference).
        var name = ""
        /// The guard's check of this exit failed: no address was read (not a wrong exit). Read from
        /// the node's verdict, as the tag is, so a check running again is not also “检测失败”.
        var checkFailed: Bool { if case .guarded(_, let verdict?) = kind { verdict.kind == .failed } else { false } }
        var checkError: String?
        /// The guard's own state word (`Core.guardState`), on the exit its group uses now.
        var guardState: EgressGuardPresentation.State?
        /// What the card's tag, its exceptions and help, and the inspector say about the guard's
        /// check of this exit: the guard's state on the exit in use, else this node's verdict.
        var guardWord: EgressGuardPresentation.State? {
            guard case .guarded(_, let verdict) = kind else { return nil }
            return guardState ?? verdict.map { .init(word: $0.short, verdict: $0.verdict, consequence: $0.consequence) }
                ?? .init(word: L("检测中"), verdict: .neutral, consequence: L("出口守护正在检测此出口"))
        }
        /// Why the exit does not forward, when the core's exit layer says so ("连接超时").
        var problem: String?
        /// The node's real connections over five minutes (K1), when the core reports them; never
        /// for DIRECT. The card writes it only as an exception (`ConnectionQualityReading`).
        var quality: ConnectionQualityReading?
        /// The services whose last check through this node failed (K3); empty while the network
        /// is not proven or the exit layer already failed here.
        var services: [ServiceProblem] = []
        /// The guard's refusals since the core started, on the exit its group uses now.
        var blockedTotal: UInt64 = 0
        /// For the folded card: the exits it stands for.
        var foldedIDs: [String] = []
        /// Apps not drawn one by one that leave through this exit (the list's "其他 N 个").
        var foldedApps = 0
        var rate: UInt64 { rateDown &+ rateUp }
    }

    struct Flow: Equatable, Identifiable {
        var app: String
        var exit: String
        var rateDown: UInt64
        var rateUp: UInt64
        /// A refusal by the egress guard, drawn as a broken red line.
        var blocked = false
        /// It went through a guard's policy group (not only to a node a guard also uses).
        var guarded = false
        var id: String { "\(app)→\(exit)\(blocked ? "✕" : "")\(guarded ? "·g" : "")" }
        var rate: UInt64 { rateDown &+ rateUp }
    }

    /// One app's use of one exit, for the exit's inspector: every app, folded ones by name too.
    struct Use: Equatable {
        var app: String
        var rateDown: UInt64
        var rateUp: UInt64
        var idle: Bool
        var rate: UInt64 { rateDown &+ rateUp }

        /// One entry per app, in the order each first came: a repeated app's rates are added,
        /// and it reads idle only if every entry did.
        static func merged(_ uses: [Use]) -> [Use] {
            var order: [String] = []
            var byApp: [String: Use] = [:]
            for use in uses {
                if var seen = byApp[use.app] {
                    seen.rateDown &+= use.rateDown
                    seen.rateUp &+= use.rateUp
                    seen.idle = seen.idle && use.idle
                    byApp[use.app] = seen
                } else {
                    order.append(use.app)
                    byApp[use.app] = use
                }
            }
            return order.compactMap { byApp[$0] }
        }
    }

    var apps: [App] = []
    var exits: [Exit] = []
    var flows: [Flow] = []
    /// Every app known now (drawn or folded), its smoothed rates: the inspector's header reads
    /// these, so it says what the diagram says.
    var rates: [String: Use] = [:]
    /// Per exit (by id, folded exits under their own id too), the apps that used it lately.
    var uses: [String: [Use]] = [:]

    /// The structure only: what is drawn where. A change here is the one thing animated.
    var structure: [String] { apps.map(\.id) + ["|"] + exits.map(\.id) }

    static let directID = "DIRECT"
    static let foldedAppsID = "\u{1}other-apps"
    static let foldedExitsID = "\u{1}other-exits"
    static let unknownApp = "\u{1}unknown"
    static let maxExits = 5
    /// How long a guard's refusal stays drawn.
    static let blockWindow: TimeInterval = 600

    /// The same picture with nothing moving: every rate zero (the lines stay, still).
    var idle: ExitFlowModel {
        var copy = self
        for i in copy.apps.indices { copy.apps[i].rateDown = 0; copy.apps[i].rateUp = 0; copy.apps[i].idle = true }
        for i in copy.exits.indices { copy.exits[i].rateDown = 0; copy.exits[i].rateUp = 0 }
        for i in copy.flows.indices { copy.flows[i].rateDown = 0; copy.flows[i].rateUp = 0 }
        return copy
    }
}

/// Builds the exit flow from what comes in each second.
///
/// The structure (which apps have a row, which exits a card, in what order) changes slowly and
/// only for a reason; the readings (rates, line widths, dots) follow the traffic. The earlier
/// design drew each second's connection snapshot ranked by that second's rate: a connection
/// closing made its app vanish, two apps of near rates swapped rows, and every rebuild of
/// connections redrew the whole diagram. Here:
///
/// - the bytes are counted exactly, from one source: how much each open connection's own byte
///   totals grew since the last look, and the final totals of each connection that closed (its
///   close event), so a connection too short to be seen open is counted too. (An earlier version
///   added the core's per-app counters, read every 5 s on another clock: the two measures of the
///   same traffic never lined up, and the readings were a fifth too high after every rebuild.)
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
        /// on its own clock, and a look between two reads saw nothing new while the next one saw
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
    }

    // Settled 2026-12-10 (user): a row after 3 s running or 100 KB in 10 s; gone after 60 s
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
    /// are not read as this second's (that drew a spike); counting starts again from there.
    static let longestTick: TimeInterval = 3
    /// A read of the connections older than this is no longer "now" (reads come every second).
    static let staleRead: TimeInterval = 2.5

    /// What is known of one app's use of one exit. The reading is the bytes of the last
    /// `smoothing` seconds over that time, not a decaying average: an app that stops reads zero
    /// three seconds later (a decaying average showed traffic for half a minute after it stopped).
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
    private var exitLastUsed: [String: Date] = [:]
    private var exitGroup: [String: String] = [:]
    private var slots = 0
    private var lastTick: Date?
    /// Each open connection's byte totals when last looked at, and the closed ones counted.
    private var lastBytes: [UInt64: (bytes: (up: UInt64, down: UInt64), at: Date)] = [:]
    private var looks: [Date] = []
    /// The time of the last read of the connections counted.
    private var lastRead: Date?
    /// Whether the readings come from real reads: false from a starting point (the first read,
    /// or the first after the page was hidden) until the next read.
    private(set) var hasReadings = false
    private var counted: Set<UInt64> = []
    /// Since when each app waiting in "其他" has been much busier than the least busy row.
    private var outpacing: [String: Date] = [:]
    /// Each exit's apps in the order the inspector last listed them.
    private var useOrder: [String: [String]] = [:]

    // MARK: Update

    /// The page went out of sight: nobody looks and the list is not read until it is back.
    mutating func pause() { paused = true }

    mutating func update(_ input: Input) -> ExitFlowModel {
        // The time of the last read of the connections; the page's own time once reads stop
        // coming (no traffic events), so idle rows still age.
        // With no read time given, each look is its own read.
        let read: Date? = if let at = input.measuredAt { input.now.timeIntervalSince(at) < Self.staleRead ? at : nil } else { input.now }
        // Back after the page was hidden: the time away is not the apps' idleness. Nothing
        // changes until a new read comes; then every remembered time moves forward by the time
        // away, as if the page had never been hidden, and counting starts again from that read.
        // (Aged by the time away, every app read idle: zeros, rows gone, the diagram shrunk.)
        if paused {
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
        let now = max(read ?? input.now, lastTick ?? .distantPast)
        // Bytes are counted only from a new read of the connections, against the last read: a
        // look without one (between reads, or a stale list after the page was hidden) counts
        // nothing and records nothing. (A stale list taken as the starting point after the page
        // came back made the next read's half a minute of bytes one second's: 16 times the rate.)
        let fresh = read != nil && read != lastRead
        let readGap: TimeInterval? = fresh ? lastRead.map { read!.timeIntervalSince($0) } : nil
        let dt = fresh ? min(1, max(0, readGap ?? 1)) : 0
        // The first read, or the first after a long gap: what was moved before is not this second's.
        let baseline = fresh && (readGap.map { $0 > Self.longestTick } ?? true)
        if fresh { hasReadings = !baseline }
        let previousRead = lastRead
        if fresh { lastRead = read }
        // Seen for the first time but open since before the last read: its past is not this second's.
        func oldUnseen(_ c: Connection) -> Bool {
            guard lastBytes[c.id] == nil, let opened = c.opened, let previousRead else { return false }
            return opened < previousRead.addingTimeInterval(-1)
        }
        lastTick = now
        func guardFor(policy: String, chain: [String]) -> ExitFlowModel.Guard? {
            input.guards.first { policy == $0.policy || chain.contains($0.policy) }
        }

        // 1. The bytes each app moved through each exit since the last look: what each open
        //    connection's totals grew by, and each closed one's last bytes (once).
        var moved: [String: [String: (down: Double, up: Double, guarded: Bool)]] = [:]
        func add(_ c: Connection, down: UInt64, up: UInt64) {
            guard !Outbound.isReject(c.outbound) else { return }
            let app = Self.key(c.app)
            let guarded = guardFor(policy: c.policy, chain: c.chain) != nil
            var entry = moved[app, default: [:]][c.outbound] ?? (0, 0, false)
            entry.down += Double(down); entry.up += Double(up); entry.guarded = entry.guarded || guarded
            moved[app, default: [:]][c.outbound] = entry
            if c.outbound != Self.direct, !guarded, exitGroup[c.outbound] == nil { exitGroup[c.outbound] = c.chain.first ?? c.policy }
        }
        // Closes first: each one's final totals once, less what was already counted of it. What
        // was last seen of a connection is kept until its close is counted: the open list and the
        // close events arrive apart, and a connection could leave the list before its close came
        // (its whole total was then counted again) or stay in it after (counted both ways).
        for c in input.closed where fresh && !counted.contains(c.id) {
            counted.insert(c.id)
            let old = oldUnseen(c)
            let before: (up: UInt64, down: UInt64) = lastBytes[c.id]?.bytes ?? (0, 0)
            lastBytes[c.id] = nil
            guard !baseline, !old else { continue }
            add(c, down: c.down >= before.down ? c.down - before.down : 0, up: c.up >= before.up ? c.up - before.up : 0)
        }
        for c in input.connections where fresh && !counted.contains(c.id) {
            let before: (up: UInt64, down: UInt64) = baseline || oldUnseen(c) ? (c.up, c.down) : lastBytes[c.id]?.bytes ?? (0, 0)
            add(c, down: c.down >= before.down ? c.down - before.down : 0, up: c.up >= before.up ? c.up - before.up : 0)
            lastBytes[c.id] = ((c.up, c.down), now)
        }
        lastBytes = lastBytes.filter { now.timeIntervalSince($0.value.at) < Self.leaveAfter }
        if fresh { counted.formIntersection(Set(input.closed.map(\.id))) }
        if fresh, looks.last != now { looks.append(now) }
        looks.removeAll { now.timeIntervalSince($0) > Self.smoothing * 3 }
        // The window: from the last look at or before `smoothing` seconds ago up to now. Its real
        // length divides the bytes in it (a fixed 3 s over three or four jittering looks read a
        // third too high or low now and then).
        let windowStart = looks.last { now.timeIntervalSince($0) >= Self.smoothing - 0.01 } ?? looks.first ?? now

        // 3. Refusals in the window: the refused app is guarded and active when refused.
        var refusals: [String: [String: Int]] = [:]
        var refusalTime: [String: [String: Date]] = [:]
        for g in input.guards {
            for b in g.recent where now.timeIntervalSince(b.time) <= ExitFlowModel.blockWindow {
                guard let node = b.node ?? g.currentNode else { continue }
                refusals[Self.key(b.app), default: [:]][node, default: 0] += 1
                refusalTime[Self.key(b.app), default: [:]][node] = max(refusalTime[Self.key(b.app)]?[node] ?? .distantPast, b.time)
            }
        }

        // 4. Each app's state: its readings, when it was last active, its run, its bytes.
        let apps = Set(appStates.keys).union(moved.keys).union(refusals.keys)
        for app in apps {
            var state = appStates[app] ?? AppState(lastActive: .distantPast)
            let mine = moved[app] ?? [:]
            let refusedAt = refusals[app] ?? [:]
            for exit in Set(state.exits.keys).union(mine.keys).union(refusedAt.keys) {
                var use = state.exits[exit] ?? Use(lastActive: .distantPast)
                if let bytes = mine[exit] {
                    if bytes.down + bytes.up > 0 { use.samples.append((now, bytes.down, bytes.up)); use.lastActive = now }
                    if bytes.guarded { use.guarded = true }
                }
                // A refusal is a use of the guarded exit too (the core reports the refused
                // connection as REJECT, which carries no exit): the app belongs with that exit.
                if refusedAt[exit] != nil { use.guarded = true; use.lastActive = max(use.lastActive, refusalTime[app]?[exit] ?? use.lastActive) }
                use.settle(now: now, since: windowStart)
                state.exits[exit] = use
            }
            let bytes = mine.values.reduce(0) { $0 + $1.down + $1.up }
            let refused = refusals[app] != nil
            if bytes > 0 { state.lastActive = now }
            // A run counts seconds of real traffic, not a keep-alive's few bytes (those kept
            // background apps qualifying for a row). A look stands for the second before it.
            if bytes >= Self.runBytes * dt {
                if state.runStart == nil { state.runStart = now - dt }
                state.lastRun = now
            } else if now.timeIntervalSince(state.lastRun ?? .distantPast) > 2 {
                state.runStart = nil
            }
            if bytes > 0 { state.seen.append((now, bytes)) }
            state.seen.removeAll { now.timeIntervalSince($0.0) > Self.leaveAfter }
            state.guarded = state.guarded || refused || state.exits.values.contains(where: \.guarded)
            // Forget what has been quiet a while and has no row and no refusal to show.
            if now.timeIntervalSince(state.lastActive) > Self.leaveAfter, !refused, !rows.contains(where: { $0.app == app }) {
                appStates[app] = nil
                continue
            }
            appStates[app] = state
        }

        // 5. Rows: drop the long-idle and the hidden, then place the newcomers.
        let limit = switch input.mode {
        case .automatic: input.guards.isEmpty ? Self.unguardedRows : Self.automaticRows
        case .guardedOnly: 0
        case .all: Self.allRows
        }
        func fixed(_ app: String) -> Bool { appStates[app]?.guarded == true || input.pinned.contains(app) }
        func idleFor(_ app: String) -> TimeInterval { now.timeIntervalSince(appStates[app]?.lastActive ?? .distantPast) }
        func refused(_ app: String) -> Bool { refusals[app] != nil }
        rows.removeAll { row in
            input.hidden.contains(row.app) && !(appStates[row.app]?.guarded ?? false)
                || (!input.pinned.contains(row.app) && !refused(row.app) && idleFor(row.app) >= Self.leaveAfter)
        }
        // A mode with fewer places: the idle longest go first, then the least busy.
        var others = rows.filter { !fixed($0.app) }
        if others.count > limit {
            let drop = others.sorted { (idleFor($0.app), -(appStates[$0.app]?.bytes(since: now - Self.leaveAfter) ?? 0)) > (idleFor($1.app), -(appStates[$1.app]?.bytes(since: now - Self.leaveAfter) ?? 0)) }
                .prefix(others.count - limit).map(\.app)
            rows.removeAll { drop.contains($0.app) }
            others = rows.filter { !fixed($0.app) }
        }
        func qualifies(_ app: String) -> Bool {
            guard let state = appStates[app], app != Self.unknown || input.mode == .all else { return false }
            if refused(app) { return true }
            // Only an app moving bytes now: its bytes of a while ago must not bring back an app
            // that just gave its place for being idle (it would push out another idle row).
            guard now.timeIntervalSince(state.lastActive) < 0.5 else { return false }
            if let start = state.runStart, now.timeIntervalSince(start) >= Self.enterRun - 0.01 { return true }
            return state.bytes(since: now - Self.enterWindow) >= Self.enterBytes
        }
        let drawn = Set(rows.map(\.app))
        let newcomers = appStates.keys.filter { !drawn.contains($0) && qualifies($0) && (!input.hidden.contains($0) || fixed($0)) }
            .sorted { (appStates[$0]?.bytes(since: now - Self.enterWindow) ?? 0, $1) > (appStates[$1]?.bytes(since: now - Self.enterWindow) ?? 0, $0) }
        var outpaceChecked: [String: Bool] = [:]
        for app in newcomers {
            if !fixed(app) {
                if rows.filter({ !fixed($0.app) }).count >= limit {
                    let open = rows.filter { !fixed($0.app) && $0.app != input.selected }
                    // Full: a row idle a while gives way, the one idle longest.
                    if let out = open.filter({ idleFor($0.app) >= Self.idleAfter }).max(by: { idleFor($0.app) < idleFor($1.app) }) {
                        rows.removeAll { $0.app == out.app }
                    } else {
                        // Every row busy: a newcomer takes the least busy one's place only after
                        // moving more than twice its bytes for `outpaceFor` seconds running, so
                        // an app much busier than a row does not wait in 其他 forever, and two of
                        // near rates never take turns.
                        // Compared over the last 10 s (a 30 s sum took a further 15 s to notice a
                        // speed-up, so the wait was nearly a minute), held for 30 s running.
                        func recent(_ a: String) -> Double { appStates[a]?.bytes(since: now - Self.enterWindow) ?? 0 }
                        guard let least = open.min(by: { recent($0.app) < recent($1.app) }),
                              recent(app) > 2 * recent(least.app) else { outpaceChecked[app] = false; continue }
                        outpaceChecked[app] = true
                        let since = outpacing[app] ?? now
                        outpacing[app] = since
                        guard now.timeIntervalSince(since) >= Self.outpaceFor else { continue }
                        rows.removeAll { $0.app == least.app }
                    }
                }
            }
            slots += 1
            rows.append(Row(app: app, exit: primaryExit(app, now: now) ?? Self.direct, slot: slots))
        }
        // Held while it holds: dropped when checked and no longer true, or when the app has left.
        let rowApps = Set(rows.map(\.app))
        outpacing = outpacing.filter { entry in outpaceChecked[entry.key] != false && appStates[entry.key] != nil && !rowApps.contains(entry.key) }
        // A row follows its app to another exit only once the first one is unused a while.
        for i in rows.indices {
            guard let state = appStates[rows[i].app] else { continue }
            let mine = state.exits[rows[i].exit]
            if mine == nil || now.timeIntervalSince(mine!.lastActive) >= Self.leaveAfter, let other = primaryExit(rows[i].app, now: now) {
                rows[i].exit = other
            }
        }

        // 6. Exits: the guards' and the default one always; others while anything used them.
        let fixedExits = input.guards.compactMap(\.currentNode) + (input.defaultNode.map { [$0] } ?? [])
        for (app, state) in appStates {
            for (exit, use) in state.exits where now.timeIntervalSince(use.lastActive) < Self.leaveAfter { exitLastUsed[exit] = max(exitLastUsed[exit] ?? .distantPast, use.lastActive) }
            if let row = rows.first(where: { $0.app == app }) { exitLastUsed[row.exit] = max(exitLastUsed[row.exit] ?? .distantPast, now) }
        }
        for (_, byNode) in refusals { for node in byNode.keys { exitLastUsed[node] = now } }
        for (node, at) in input.attempts where node != Self.direct && at <= now && now.timeIntervalSince(at) < Self.leaveAfter {
            exitLastUsed[node] = max(exitLastUsed[node] ?? .distantPast, at)
        }
        exitLastUsed = exitLastUsed.filter { now.timeIntervalSince($0.value) < Self.leaveAfter * 2 }
        placeExits(fixed: fixedExits, now: now)

        var model = model(input, now: now, limit: limit, refusals: refusals)
        // The inspector's lists in a steady order: the last order, an app moving up past the one
        // before it only when clearly faster (a third more, and at least 1 KB/s more). Sorted by
        // the exact rate, close or tiny rates reordered the list every second.
        for (exit, listed) in model.uses {
            // One entry per app: the model gives one already; merged again here so a repeat can
            // never trap (`uniqueKeysWithValues` on a repeated app crashed the app, 3.0.5).
            let uses = ExitFlowModel.Use.merged(listed)
            let byApp = Dictionary(uses.map { ($0.app, $0) }, uniquingKeysWith: { first, _ in first })
            var order = (useOrder[exit] ?? []).filter { byApp[$0] != nil }
            order += uses.map(\.app).filter { !order.contains($0) }.sorted { (byApp[$0]!.rate, $1) > (byApp[$1]!.rate, $0) }
            var moved = true
            while moved {
                moved = false
                for i in order.indices.dropFirst() {
                    let upper = Double(byApp[order[i - 1]]!.rate), lower = Double(byApp[order[i]]!.rate)
                    if lower > upper * 1.3 + 1_000 { order.swapAt(i - 1, i); moved = true }
                }
            }
            useOrder[exit] = order
            model.uses[exit] = order.map { byApp[$0]! }
        }
        useOrder = useOrder.filter { model.uses[$0.key] != nil }
        lastModel = model
        return model
    }

    private var paused = false
    private var lastModel: ExitFlowModel?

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

    // MARK: The model

    private func model(_ input: Input, now: Date, limit: Int, refusals: [String: [String: Int]]) -> ExitFlowModel {
        func guardOf(_ exit: String) -> ExitFlowModel.Guard? { ExitFlowModel.Guard.owner(of: exit, in: input.guards) }
        let guardedExits = Set(appStates.values.flatMap { $0.exits.filter { $0.value.guarded }.map(\.key) } + refusals.values.flatMap(\.keys))
            .union(input.guards.compactMap(\.currentNode))
        func exit(_ id: String) -> ExitFlowModel.Exit {
            var e: ExitFlowModel.Exit
            if guardedExits.contains(id), let g = guardOf(id) {
                e = .init(id: id, node: id, group: g.policy, kind: .guarded(name: g.name, verdict: g.verdicts[id]),
                          ip: g.exitIPs[id]?.first ?? (id == input.defaultNode ? input.defaultIP : nil), isDefault: id == input.defaultNode)
                e.checkError = g.failed[id] ?? nil
                if id == g.currentNode || g.currentNode == nil { e.blockedTotal = g.total; e.guardState = g.state }
            } else if id == Self.direct {
                e = .init(id: id, node: id, group: nil, kind: .direct, ip: input.defaultNode == Self.direct ? input.defaultIP : nil,
                          isDefault: input.defaultNode == Self.direct)
            } else if id == input.defaultNode {
                e = .init(id: id, node: id, group: exitGroup[id] ?? input.defaultGroup, kind: .default, ip: input.defaultIP, isDefault: true)
            } else {
                e = .init(id: id, node: id, group: exitGroup[id], kind: .policy(exitGroup[id] ?? ""))
            }
            e.name = id == Self.direct ? id : input.names[id] ?? subscriptionShortLabel(id)
            if let problem = input.exitProblem, problem.node.map({ $0 == id }) ?? (id == input.defaultNode && id != Self.direct) {
                e.problem = problem.reason
            }
            if id != Self.direct, let quality = input.quality[id] {
                e.quality = ConnectionQualityReading(quality: quality, judged: input.networkJudged)
            }
            if input.networkJudged, e.problem == nil { e.services = input.services[id] ?? [] }
            return e
        }

        // Card order: guarded, default, the rest as they came; "其他出口", direct last.
        func rank(_ id: String) -> Int {
            if id == Self.direct { return 4 }
            if input.guards.contains(where: { $0.currentNode == id }) || guardedExits.contains(id) { return 0 }
            return id == input.defaultNode ? 1 : 2
        }
        var exits = cards.sorted { (rank($0.id), $0.slot) < (rank($1.id), $1.slot) }.map { exit($0.id) }
        let foldedIDs = foldedExits.sorted { $0.value < $1.value }.map(\.key)
        if !foldedIDs.isEmpty {
            var card = ExitFlowModel.Exit(id: ExitFlowModel.foldedExitsID, node: "", group: nil, kind: .folded(foldedIDs.count))
            card.foldedIDs = foldedIDs
            let at = exits.firstIndex { $0.id == Self.direct } ?? exits.count
            exits.insert(card, at: at)
        }
        let target: (String) -> String = { foldedExits[$0] != nil ? ExitFlowModel.foldedExitsID : $0 }
        let exitIndex = Dictionary(exits.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })

        // Flows: each drawn app to each exit it used lately (idle: to the exit of its row);
        // every other app's into "其他 N 个".
        let drawn = Set(rows.map(\.app))
        var flows: [String: ExitFlowModel.Flow] = [:]
        var folded: [String] = []
        var foldedPerExit: [String: Set<String>] = [:]
        for (app, state) in appStates {
            let row = rows.first { $0.app == app }
            let recent = state.exits.filter { now.timeIntervalSince($0.value.lastActive) < Self.leaveAfter || $0.value.down + $0.value.up > 0 }
            if row == nil {
                guard !recent.isEmpty else { continue }
                folded.append(app)
            }
            let owner = row == nil ? ExitFlowModel.foldedAppsID : app
            var used = recent
            if let row, used.isEmpty { used[row.exit] = state.exits[row.exit] ?? Use(lastActive: state.lastActive) }
            for (exitID, use) in used {
                let to = target(exitID)
                if row == nil { foldedPerExit[to, default: []].insert(app) }
                let key = owner + "\u{0}" + to + (use.guarded ? "\u{0}g" : "")
                var flow = flows[key] ?? .init(app: owner, exit: to, rateDown: 0, rateUp: 0, guarded: use.guarded)
                flow.rateDown &+= UInt64(use.down); flow.rateUp &+= UInt64(use.up)
                flows[key] = flow
            }
        }
        for (app, byNode) in refusals where drawn.contains(app) {
            for node in byNode.keys {
                let to = target(node)
                flows[app + "\u{0}" + to + "\u{0}✕"] = .init(app: app, exit: to, rateDown: 0, rateUp: 0, blocked: true, guarded: true)
            }
        }
        for (node, count) in refusals.values.flatMap({ $0 }).reduce(into: [String: Int](), { $0[$1.key, default: 0] += $1.value }) {
            if let i = exits.firstIndex(where: { $0.id == target(node) }) { exits[i].blocked += count }
        }
        for i in exits.indices {
            let mine = flows.values.filter { $0.exit == exits[i].id && !$0.blocked }
            exits[i].rateDown = mine.reduce(0) { $0 &+ $1.rateDown }
            exits[i].rateUp = mine.reduce(0) { $0 &+ $1.rateUp }
            exits[i].foldedApps = foldedPerExit[exits[i].id]?.count ?? 0
        }

        // Rows: by the exit they are grouped under, then in the order they came.
        let order = rows.sorted { (exitIndex[target($0.exit)] ?? exits.count, $0.slot) < (exitIndex[target($1.exit)] ?? exits.count, $1.slot) }
        var apps: [ExitFlowModel.App] = order.compactMap { row in
            guard let state = appStates[row.app] else { return nil }
            return .init(id: row.app, rateDown: UInt64(state.down), rateUp: UInt64(state.up), guarded: state.guarded,
                         idle: now.timeIntervalSince(state.lastActive) >= Self.idleAfter && !refusals.keys.contains(row.app))
        }
        if !folded.isEmpty {
            let states = folded.compactMap { appStates[$0] }
            apps.append(.init(id: ExitFlowModel.foldedAppsID, rateDown: UInt64(states.reduce(0) { $0 + $1.down }),
                              rateUp: UInt64(states.reduce(0) { $0 + $1.up }), guarded: false,
                              idle: states.allSatisfy { now.timeIntervalSince($0.lastActive) >= Self.idleAfter },
                              folded: folded.count, foldedIDs: folded.sorted { (appStates[$0]?.down ?? 0) > (appStates[$1]?.down ?? 0) }))
        }
        // Only flows whose both ends are drawn.
        let appIDs = Set(apps.map(\.id)), exitIDs = Set(exits.map(\.id))
        let flowList = flows.values.filter { appIDs.contains($0.app) && exitIDs.contains($0.exit) }
            .sorted { (exitIndex[$0.exit] ?? 0, $0.app, $0.blocked ? 1 : 0) < (exitIndex[$1.exit] ?? 0, $1.app, $1.blocked ? 1 : 0) }

        // For the inspectors: every known app's rates, and each exit's apps by name.
        var rates: [String: ExitFlowModel.Use] = [:]
        var uses: [String: [ExitFlowModel.Use]] = [:]
        // "其他出口" lists each app once: an app on two folded exits has one line, their sum.
        // (It was listed once per folded exit, and the inspector's ordering trapped on the repeat.)
        var foldedUses: [ExitFlowModel.Use] = []
        for (app, state) in appStates {
            let idle = now.timeIntervalSince(state.lastActive) >= Self.idleAfter
            rates[app] = .init(app: app, rateDown: UInt64(state.down), rateUp: UInt64(state.up), idle: idle)
            for (exitID, use) in state.exits where now.timeIntervalSince(use.lastActive) < Self.leaveAfter || use.down + use.up > 0 {
                let u = ExitFlowModel.Use(app: app, rateDown: UInt64(use.down), rateUp: UInt64(use.up),
                                          idle: now.timeIntervalSince(use.lastActive) >= Self.idleAfter)
                uses[exitID, default: []].append(u)
                if foldedExits[exitID] != nil { foldedUses.append(u) }
            }
        }
        if !foldedUses.isEmpty { uses[ExitFlowModel.foldedExitsID] = ExitFlowModel.Use.merged(foldedUses) }
        return ExitFlowModel(apps: apps, exits: exits, flows: flowList, rates: rates, uses: uses)
    }

    // MARK: Helpers

    /// Exit cards: at most `maxExits`, counting "其他出口". The guards' exits, the default one and
    /// direct always have a card; the rest keep theirs in the order they came. An exit that comes
    /// while every card is taken joins "其他出口" (pushing out none); when "其他出口" first appears
    /// it takes the place of the card that came last. A folded exit moves up when a card frees.
    private mutating func placeExits(fixed: [String], now: Date) {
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

    static let direct = ExitFlowModel.directID
    static let unknown = ExitFlowModel.unknownApp
    static func key(_ app: String?) -> String { app.flatMap { $0.isEmpty ? nil : $0 } ?? unknown }

    /// The exit an app's row is grouped under: a guarded exit first (the guard is why the app is
    /// on the page), else the one it uses most now, then the one it used last.
    private func primaryExit(_ app: String, now: Date) -> String? {
        guard let state = appStates[app] else { return nil }
        return state.exits.max { a, b in
            (a.value.guarded ? 1 : 0, a.value.down + a.value.up, a.value.lastActive) < (b.value.guarded ? 1 : 0, b.value.down + b.value.up, b.value.lastActive)
        }?.key
    }
}
