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

    /// The apps the rows show leaving, folded ones counted: a refused one leaves nowhere.
    var leavingApps: Int {
        let leaving = Set(flows.filter { !$0.blocked }.map(\.app))
        return apps.filter { leaving.contains($0.id) }.reduce(0) { $0 + max(1, $1.folded) }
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
}
