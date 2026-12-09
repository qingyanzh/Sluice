import Foundation

/// What the activity page's exit flow draws (docs/design-system.md 7.4, 2026-12-09): which apps
/// leave through which exit, as a pure function of the live connections, the egress guard's
/// state and the person's choices. The view only draws the result; nothing here reads `Core`.
struct ExitFlowModel: Equatable {
    /// One connection, reduced to what the flow needs (`ActiveConnection` in the app).
    struct Connection: Equatable {
        /// The app's key, as every request list keys it (`AppNames.client`); nil when unknown.
        var app: String?
        var policy: String
        var chain: [String]
        /// The node it leaves through, or `DIRECT` / `REJECT`.
        var outbound: String
        var rateDown: UInt64
        var rateUp: UInt64
    }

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
        /// Checked exit addresses by node, and whether each node's exit passed the check.
        var exitIPs: [String: [String]] = [:]
        var verified: [String: Bool] = [:]
        var recent: [Block] = []
    }

    enum Mode: String, CaseIterable, Equatable {
        /// Guarded apps and the busiest few others.
        case automatic
        /// Guarded apps only; the rest folds into one row.
        case guardedOnly
        /// Every app, up to `allLimit`.
        case all
    }

    struct App: Equatable, Identifiable {
        var id: String
        var rateDown: UInt64
        var rateUp: UInt64
        /// It reached a guarded exit, or a guard refused it.
        var guarded: Bool
        /// The row that stands for the apps not drawn one by one ("其他 N 个"), and which they are.
        var folded: Int = 0
        var foldedIDs: [String] = []
        var rate: UInt64 { rateDown &+ rateUp }
    }

    enum ExitKind: Equatable {
        case guarded(name: String, verified: Bool?)
        case `default`
        case direct
        case policy(String)
        /// Smaller exits folded into one card ("其他出口").
        case folded(Int)
    }

    struct Exit: Equatable, Identifiable {
        var id: String
        var node: String
        var group: String?
        var kind: ExitKind
        /// The checked exit address, where one is known (the guard's check, the default exit's).
        var ip: String?
        var rateDown: UInt64 = 0
        var rateUp: UInt64 = 0
        /// Requests the guard refused in the window.
        var blocked: Int = 0
        /// The exit the default (FINAL) route takes, whatever else it is (a guarded exit too).
        var isDefault = false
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

    var apps: [App] = []
    var exits: [Exit] = []
    var flows: [Flow] = []
    /// Apps drawn on their own merit (guarded, pinned, among the busiest), not only kept: the
    /// view keeps each for a few seconds after it falls out (`keep`), so rows do not jump.
    var ranked: Set<String> = []

    static let directID = "DIRECT"
    static let foldedAppsID = "\u{1}other-apps"
    static let foldedExitsID = "\u{1}other-exits"
    static let unknownApp = "\u{1}unknown"
    /// The busiest apps drawn besides the guarded ones, by mode; without any guard, a few more.
    static let automaticOthers = 3
    static let unguardedOthers = 5
    static let allLimit = 12
    static let maxExits = 5
    /// How long a guard's refusal stays drawn.
    static let blockWindow: TimeInterval = 600

    /// - Parameters:
    ///   - defaultNode: the node the default (FINAL) route leaves through now, `DIRECT` for direct.
    ///   - defaultIP: the default exit's checked address.
    ///   - pinned / hidden: apps the person always shows or never shows (a guarded app always shows).
    ///   - keep: apps drawn a moment ago, kept while they still have traffic so the rows do not jump.
    static func make(connections: [Connection], guards: [Guard], defaultNode: String?, defaultIP: String? = nil,
                     mode: Mode = .automatic, pinned: Set<String> = [], hidden: Set<String> = [], keep: Set<String> = [],
                     now: Date) -> ExitFlowModel {
        // Which guard, if any, a connection went through.
        func guardFor(_ c: Connection) -> Guard? {
            guards.first { g in c.policy == g.policy || c.chain.contains(g.policy) }
        }
        // Flows by app and exit, before any folding.
        var raw: [String: Flow] = [:]
        var exitGroup: [String: String] = [:]
        var exitGuard: [String: Guard] = [:]
        for c in connections where c.outbound != "REJECT" {
            let app = c.app.flatMap { $0.isEmpty ? nil : $0 } ?? unknownApp
            let exit = c.outbound
            let key = app + "\u{0}" + exit
            let guarded = guardFor(c)
            // A guarded and an unguarded connection to one node are two lines: only the first is the guard's.
            let gkey = key + (guarded != nil ? "\u{0}g" : "")
            raw[gkey, default: Flow(app: app, exit: exit, rateDown: 0, rateUp: 0, guarded: guarded != nil)].rateDown &+= c.rateDown
            raw[gkey]!.rateUp &+= c.rateUp
            if exitGroup[exit] == nil, exit != directID, guarded == nil { exitGroup[exit] = c.chain.first ?? c.policy }
            if let g = guarded { exitGuard[exit] = g }
        }
        // Refusals in the window, as broken lines to the node they were refused on.
        var blocks: [String: Int] = [:]
        var blockedFlows: [String: Flow] = [:]
        for g in guards {
            for b in g.recent where now.timeIntervalSince(b.time) <= blockWindow {
                guard let node = b.node ?? g.currentNode else { continue }
                let app = b.app.flatMap { $0.isEmpty ? nil : $0 } ?? unknownApp
                blocks[node, default: 0] += 1
                exitGuard[node] = exitGuard[node] ?? g
                blockedFlows[app + "\u{0}" + node] = Flow(app: app, exit: node, rateDown: 0, rateUp: 0, blocked: true, guarded: true)
            }
            if let node = g.currentNode, exitGuard[node] == nil { exitGuard[node] = g }
        }

        // Apps: totals, guarded or not.
        var totals: [String: App] = [:]
        for f in raw.values {
            totals[f.app, default: App(id: f.app, rateDown: 0, rateUp: 0, guarded: false)].rateDown &+= f.rateDown
            totals[f.app]!.rateUp &+= f.rateUp
            if f.guarded { totals[f.app]!.guarded = true }
        }
        for f in blockedFlows.values {
            totals[f.app, default: App(id: f.app, rateDown: 0, rateUp: 0, guarded: true)].guarded = true
        }
        let byRate: (App, App) -> Bool = { $0.rate != $1.rate ? $0.rate > $1.rate : $0.id < $1.id }
        let guarded = totals.values.filter(\.guarded).sorted(by: byRate)
        let others = totals.values.filter { !$0.guarded && !hidden.contains($0.id) }.sorted(by: byRate)
        let limit = switch mode { case .automatic: guards.isEmpty ? unguardedOthers : automaticOthers; case .guardedOnly: 0; case .all: allLimit }
        var shown = Set(guarded.map(\.id))
        for app in others where pinned.contains(app.id) { shown.insert(app.id) }
        // The busiest few on merit; an app kept from a moment ago takes one of those places, so a
        // busier newcomer waits until the kept one's hold ends (7.4: rows do not jump).
        let merit = others.filter { !shown.contains($0.id) && $0.id != unknownApp && $0.rate > 0 }.prefix(limit).map(\.id)
        var ranked = shown.union(merit)
        let kept = others.filter { !shown.contains($0.id) && keep.contains($0.id) && $0.rate > 0 }.map(\.id)
        var extra = 0
        for id in kept where extra < limit { shown.insert(id); extra += 1 }
        for id in merit where extra < limit && !shown.contains(id) { shown.insert(id); extra += 1 }
        ranked.formIntersection(shown)
        // One app is not folded into "其他 1 个": it is drawn as itself.
        // A hidden app always folds, whatever is left beside it.
        let left = totals.values.filter { !shown.contains($0.id) }
        if left.count == 1, let only = left.first, !hidden.contains(only.id) { shown.insert(only.id) }
        let foldedApps = totals.values.filter { !shown.contains($0.id) }

        // Flows with the apps not drawn folded into one row.
        var flows: [String: Flow] = [:]
        for f in raw.values {
            let app = shown.contains(f.app) ? f.app : foldedAppsID
            let key = app + "\u{0}" + f.exit + (f.guarded ? "\u{0}g" : "")
            flows[key, default: Flow(app: app, exit: f.exit, rateDown: 0, rateUp: 0, guarded: f.guarded)].rateDown &+= f.rateDown
            flows[key]!.rateUp &+= f.rateUp
        }
        // A refused app is guarded, so it is drawn; its refusal is a line of its own beside any traffic.
        for (key, f) in blockedFlows where shown.contains(f.app) { flows[key + "\u{0}✕"] = f }

        // Exits: every exit a flow reaches, the guards' and the default one even without traffic.
        var exits: [String: Exit] = [:]
        func exit(_ id: String) -> Exit {
            if let g = exitGuard[id] {
                return Exit(id: id, node: id, group: g.policy, kind: .guarded(name: g.name, verified: g.verified[id]),
                            ip: g.exitIPs[id]?.first ?? (id == defaultNode ? defaultIP : nil), isDefault: id == defaultNode)
            }
            if id == directID { return Exit(id: id, node: id, group: nil, kind: .direct, ip: defaultNode == directID ? defaultIP : nil, isDefault: defaultNode == directID) }
            if id == defaultNode { return Exit(id: id, node: id, group: exitGroup[id], kind: .default, ip: defaultIP, isDefault: true) }
            return Exit(id: id, node: id, group: exitGroup[id], kind: .policy(exitGroup[id] ?? ""))
        }
        for f in flows.values {
            if exits[f.exit] == nil { exits[f.exit] = exit(f.exit) }
            if !f.blocked { exits[f.exit]!.rateDown &+= f.rateDown; exits[f.exit]!.rateUp &+= f.rateUp }
        }
        for g in guards { if let node = g.currentNode, exits[node] == nil { exits[node] = exit(node) } }
        if let node = defaultNode, exits[node] == nil { exits[node] = exit(node) }
        for (node, count) in blocks { exits[node, default: exit(node)].blocked = count }

        // Order: guarded, default, the rest by traffic, direct last; at most `maxExits` cards.
        func rank(_ e: Exit) -> Int {
            switch e.kind { case .guarded: 0; case .default: 1; case .policy, .folded: 2; case .direct: 3 }
        }
        // Within a rank by name, not by traffic: a rate that wobbles must not reorder the cards.
        var ordered = exits.values.sorted { rank($0) != rank($1) ? rank($0) < rank($1) : $0.id < $1.id }
        let fixed = ordered.filter { if case .policy = $0.kind { false } else { true } }
        // Always room for one card of the rest, so every line has somewhere to end.
        let room = max(1, maxExits - fixed.count)
        // The smallest by traffic fold first.
        let spare = ordered.filter { if case .policy = $0.kind { true } else { false } }.sorted { $0.rate != $1.rate ? $0.rate > $1.rate : $0.id < $1.id }
        if spare.count > room {
            let keepPolicy = room > 0 ? Array(spare.prefix(room - 1)) : []
            let fold = spare.filter { e in !keepPolicy.contains(where: { $0.id == e.id }) }
            var merged = Exit(id: foldedExitsID, node: "", group: nil, kind: .folded(fold.count))
            for e in fold { merged.rateDown &+= e.rateDown; merged.rateUp &+= e.rateUp; merged.blocked += e.blocked }
            let folded = Set(fold.map(\.id))
            var refolded: [String: Flow] = [:]
            for f in flows.values {
                let target = folded.contains(f.exit) ? foldedExitsID : f.exit
                let key = f.app + "\u{0}" + target + (f.blocked ? "\u{0}✕" : "") + (f.guarded ? "\u{0}g" : "")
                refolded[key, default: Flow(app: f.app, exit: target, rateDown: 0, rateUp: 0, blocked: f.blocked, guarded: f.guarded)].rateDown &+= f.rateDown
                refolded[key]!.rateUp &+= f.rateUp
            }
            flows = refolded
            ordered = ordered.filter { !folded.contains($0.id) }.sorted { rank($0) != rank($1) ? rank($0) < rank($1) : $0.id < $1.id }
            let at = ordered.firstIndex { if case .direct = $0.kind { true } else { false } } ?? ordered.count
            ordered.insert(merged, at: at)
        }
        let exitIndex = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1.id, $0) })

        // Apps in the order of the exit most of their traffic takes, so the lines run mostly flat.
        var drawn = totals.values.filter { shown.contains($0.id) }
        if !foldedApps.isEmpty {
            var row = App(id: foldedAppsID, rateDown: 0, rateUp: 0, guarded: false, folded: foldedApps.count,
                          foldedIDs: foldedApps.sorted(by: byRate).map(\.id))
            for a in foldedApps { row.rateDown &+= a.rateDown; row.rateUp &+= a.rateUp }
            drawn.append(row)
        }
        let appFlows = Dictionary(grouping: flows.values, by: \.app)
        func primary(_ app: App) -> Int {
            let mine = appFlows[app.id] ?? []
            let best = mine.max { $0.rate != $1.rate ? $0.rate < $1.rate : !$0.blocked && $1.blocked }
            return best.flatMap { exitIndex[$0.exit] } ?? ordered.count
        }
        drawn.sort { a, b in
            if (a.id == foldedAppsID) != (b.id == foldedAppsID) { return b.id == foldedAppsID }
            // Within one exit by name: a wobbling rate must not reorder the rows.
            let pa = primary(a), pb = primary(b)
            return pa != pb ? pa < pb : a.id < b.id
        }
        let flowList = flows.values.sorted { (exitIndex[$0.exit] ?? 0, $0.app, $0.blocked ? 1 : 0) < (exitIndex[$1.exit] ?? 0, $1.app, $1.blocked ? 1 : 0) }
        return ExitFlowModel(apps: drawn, exits: ordered, flows: flowList, ranked: ranked)
    }
}
