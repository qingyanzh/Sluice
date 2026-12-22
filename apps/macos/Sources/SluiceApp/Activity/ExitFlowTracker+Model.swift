import Foundation

/// What the page draws of the tracker's state at one look. Nothing here changes the state.
extension ExitFlowTracker {
    func model(_ look: Look) -> ExitFlowModel {
        let lines = lines(look)
        var exits = exitCards(look)
        fill(&exits, from: lines, look)
        let places = Dictionary(exits.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let apps = drawnApps(look, folded: lines.foldedApps, places: places)
        let (rates, uses) = inspected(look.now)
        return ExitFlowModel(apps: apps, exits: exits, flows: ordered(lines.flows, apps: apps, places: places), rates: rates, uses: uses)
    }

    /// The card an exit is drawn as: its own, or "其他出口".
    private func card(of exit: String) -> String { foldedExits[exit] != nil ? ExitFlowModel.foldedExitsID : exit }

    // MARK: Exits

    /// Card order: guarded, default, the rest as they came; "其他出口", direct last.
    private func exitCards(_ look: Look) -> [ExitFlowModel.Exit] {
        let input = look.input
        let guarded = Set(appStates.values.flatMap { $0.exits.filter { $0.value.guarded }.map(\.key) } + look.refusals.values.flatMap(\.keys))
            .union(input.guards.compactMap(\.currentNode))
        func rank(_ id: String) -> Int {
            if id == Self.direct { return 4 }
            if guarded.contains(id) { return 0 }
            return id == input.defaultNode ? 1 : 2
        }
        var exits = cards.sorted { (rank($0.id), $0.slot) < (rank($1.id), $1.slot) }.map { exit($0.id, guarded: guarded.contains($0.id), input) }
        let foldedIDs = foldedExits.sorted { $0.value < $1.value }.map(\.key)
        if !foldedIDs.isEmpty {
            var folded = ExitFlowModel.Exit(id: ExitFlowModel.foldedExitsID, node: "", group: nil, kind: .folded(foldedIDs.count))
            folded.foldedIDs = foldedIDs
            exits.insert(folded, at: exits.firstIndex { $0.id == Self.direct } ?? exits.count)
        }
        return exits
    }

    /// What is known of one exit, before its traffic.
    private func exit(_ id: String, guarded: Bool, _ input: Input) -> ExitFlowModel.Exit {
        var e: ExitFlowModel.Exit
        if guarded, let g = ExitFlowModel.Guard.owner(of: id, in: input.guards) {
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

    /// Each card's traffic, refusals and folded apps.
    private func fill(_ exits: inout [ExitFlowModel.Exit], from lines: Lines, _ look: Look) {
        for (node, refusal) in look.refusals.values.flatMap({ $0 }) {
            if let i = exits.firstIndex(where: { $0.id == card(of: node) }) { exits[i].blocked += refusal.count }
        }
        for i in exits.indices {
            let mine = lines.flows.values.filter { $0.exit == exits[i].id && !$0.blocked }
            exits[i].rateDown = mine.reduce(0) { $0 &+ $1.rateDown }
            exits[i].rateUp = mine.reduce(0) { $0 &+ $1.rateUp }
            exits[i].foldedApps = lines.foldedPerExit[exits[i].id]?.count ?? 0
        }
    }

    // MARK: Flows

    private struct Lines {
        /// By app, exit and kind (guarded, refused).
        var flows: [String: ExitFlowModel.Flow] = [:]
        /// The apps without a row, and which of them leave through each card.
        var foldedApps: [String] = []
        var foldedPerExit: [String: Set<String>] = [:]
    }

    /// Each drawn app to each exit it used lately (idle: to the exit of its row); every other
    /// app's into "其他 N 个".
    private func lines(_ look: Look) -> Lines {
        var lines = Lines()
        for (app, state) in appStates {
            let row = rows.first { $0.app == app }
            var used = state.exits.filter { isRecent($0.value, look.now) }
            if let row {
                if used.isEmpty { used[row.exit] = state.exits[row.exit] ?? Use(lastActive: state.lastActive) }
            } else {
                guard !used.isEmpty else { continue }
                lines.foldedApps.append(app)
            }
            let owner = row == nil ? ExitFlowModel.foldedAppsID : app
            for (exit, use) in used {
                let to = card(of: exit)
                if row == nil { lines.foldedPerExit[to, default: []].insert(app) }
                let key = owner + "\u{0}" + to + (use.guarded ? "\u{0}g" : "")
                var flow = lines.flows[key] ?? .init(app: owner, exit: to, rateDown: 0, rateUp: 0, guarded: use.guarded)
                flow.rateDown &+= UInt64(use.down); flow.rateUp &+= UInt64(use.up)
                lines.flows[key] = flow
            }
        }
        let drawn = Set(rows.map(\.app))
        for (app, byNode) in look.refusals where drawn.contains(app) {
            for node in byNode.keys {
                let to = card(of: node)
                lines.flows[app + "\u{0}" + to + "\u{0}✕"] = .init(app: app, exit: to, rateDown: 0, rateUp: 0, blocked: true, guarded: true)
            }
        }
        return lines
    }

    /// Only flows whose both ends are drawn, by their exit's place, then by app.
    private func ordered(_ flows: [String: ExitFlowModel.Flow], apps: [ExitFlowModel.App], places: [String: Int]) -> [ExitFlowModel.Flow] {
        let drawn = Set(apps.map(\.id))
        return flows.values.filter { drawn.contains($0.app) && places[$0.exit] != nil }
            .sorted { (places[$0.exit] ?? 0, $0.app, $0.blocked ? 1 : 0) < (places[$1.exit] ?? 0, $1.app, $1.blocked ? 1 : 0) }
    }

    // MARK: Apps

    /// Rows by the place of the exit they are grouped under, then in the order they came; "其他 N 个" last.
    private func drawnApps(_ look: Look, folded: [String], places: [String: Int]) -> [ExitFlowModel.App] {
        func place(_ row: Row) -> (Int, Int) { (places[card(of: row.exit)] ?? places.count, row.slot) }
        var apps: [ExitFlowModel.App] = rows.sorted { place($0) < place($1) }.compactMap { row in
            guard let state = appStates[row.app] else { return nil }
            return .init(id: row.app, rateDown: UInt64(state.down), rateUp: UInt64(state.up), guarded: state.guarded,
                         idle: isIdle(state.lastActive, look.now) && look.refusals[row.app] == nil)
        }
        if !folded.isEmpty {
            let states = folded.compactMap { appStates[$0] }
            apps.append(.init(id: ExitFlowModel.foldedAppsID, rateDown: UInt64(states.reduce(0) { $0 + $1.down }),
                              rateUp: UInt64(states.reduce(0) { $0 + $1.up }), guarded: false,
                              idle: states.allSatisfy { isIdle($0.lastActive, look.now) },
                              folded: folded.count, foldedIDs: folded.sorted { (appStates[$0]?.down ?? 0) > (appStates[$1]?.down ?? 0) }))
        }
        return apps
    }

    private func isIdle(_ lastActive: Date, _ now: Date) -> Bool { now.timeIntervalSince(lastActive) >= Self.idleAfter }
    private func isRecent(_ use: Use, _ now: Date) -> Bool { now.timeIntervalSince(use.lastActive) < Self.leaveAfter || use.down + use.up > 0 }

    // MARK: The inspectors

    /// Every known app's rates, and each exit's apps by name.
    private func inspected(_ now: Date) -> (rates: [String: ExitFlowModel.Use], uses: [String: [ExitFlowModel.Use]]) {
        var rates: [String: ExitFlowModel.Use] = [:]
        var uses: [String: [ExitFlowModel.Use]] = [:]
        var foldedUses: [ExitFlowModel.Use] = []
        for (app, state) in appStates {
            rates[app] = .init(app: app, rateDown: UInt64(state.down), rateUp: UInt64(state.up), idle: isIdle(state.lastActive, now))
            for (exit, use) in state.exits where isRecent(use, now) {
                let listed = ExitFlowModel.Use(app: app, rateDown: UInt64(use.down), rateUp: UInt64(use.up), idle: isIdle(use.lastActive, now))
                uses[exit, default: []].append(listed)
                if foldedExits[exit] != nil { foldedUses.append(listed) }
            }
        }
        // "其他出口" lists each app once: an app on two folded exits has one line, their sum.
        if !foldedUses.isEmpty { uses[ExitFlowModel.foldedExitsID] = ExitFlowModel.Use.merged(foldedUses) }
        return (rates, uses)
    }
}
