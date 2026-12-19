import SluiceMenuKit
import AppKit
import Foundation
import SwiftUI
import SluiceHelperShared

/// `GET /v1/guard`.
struct GuardStatus: Decodable, Equatable {
    struct Node: Decodable, Equatable, Identifiable {
        let node: String
        let state: String?
        let allowed: Bool
        let ips: [String]
        let checkedMs: Int64?
        let error: String?
        /// The node's server has both an IPv4 and an IPv6 address and left over the one not
        /// allowed (or over both): `exit-family` or allowing the other address settles it.
        var dualStack = false
        var checking = false
        var udpCapability: String? = nil
        var udpExit: GuardUDPExit? = nil
        var id: String { node }
        enum CodingKeys: String, CodingKey { case node, state, allowed, ips, error, checking, checkedMs = "checked_ms", dualStack = "dual_stack", udpCapability = "udp_capability", udpExit = "udp_exit" }
        init(node: String, state: String?, allowed: Bool, ips: [String], checkedMs: Int64?, error: String?, dualStack: Bool = false) {
            self.node = node; self.state = state; self.allowed = allowed; self.ips = ips; self.checkedMs = checkedMs; self.error = error; self.dualStack = dualStack
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            node = try c.decode(String.self, forKey: .node); state = try c.decodeIfPresent(String.self, forKey: .state)
            allowed = try c.decode(Bool.self, forKey: .allowed); ips = try c.decode([String].self, forKey: .ips)
            checkedMs = try c.decodeIfPresent(Int64.self, forKey: .checkedMs); error = try c.decodeIfPresent(String.self, forKey: .error)
            dualStack = try c.decodeIfPresent(Bool.self, forKey: .dualStack) ?? false
            checking = try c.decodeIfPresent(Bool.self, forKey: .checking) ?? false
            udpCapability = try c.decodeIfPresent(String.self, forKey: .udpCapability)
            udpExit = try c.decodeIfPresent(GuardUDPExit.self, forKey: .udpExit)
        }
    }
    /// One refused request (newest first in `Guard.recent`).
    struct Block: Decodable, Equatable, Identifiable {
        let timeMs: Int64
        let target: String
        let node: String?
        let ips: [String]
        let reason: String
        /// The app that made the request (name and executable path), when the core knew it.
        var process: String? = nil
        var processPath: String? = nil
        var pid: Int? = nil
        var network: String? = nil
        /// Refused only because the node's exit had not been checked yet (`Router::guard_reason`).
        var waitedForCheck: Bool { reason.hasSuffix("is not checked yet") }
        /// Connectivity failures can be folded while offline; IP/policy refusals
        /// must stay visible even during an outage. This never changes enforcement.
        var heldForConnectivity: Bool {
            waitedForCheck || reason.hasPrefix("could not check the exit of ")
                || (reason.hasPrefix("the check of ") && reason.hasSuffix(" expired"))
        }
        /// The refused request's id in the recent requests, once the core logged it.
        var requestID: Int? = nil
        var id: String { "\(timeMs)|\(target)|\(node ?? "")|\(process ?? "")" }
        enum CodingKeys: String, CodingKey {
            case target, node, ips, reason, process, pid, network, timeMs = "time_ms", processPath = "process_path", requestID = "request_id"
        }
        var date: Date { Date(timeIntervalSince1970: Double(timeMs) / 1000) }

        var time: String { DisplayFormat.timestamp(date) }
        var host: String { RequestFacts.split(target).host }
        /// The app bundle around the process, for its name and icon.
        var appURL: URL? {
            guard let path = processPath, let end = path.range(of: ".app/") else { return nil }
            return URL(fileURLWithPath: String(path[..<end.lowerBound]) + ".app")
        }
        var appName: String? {
            if let url = appURL { return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "") }
            return process
        }
        /// Same request, same node, same reason, same app: shown once with a count.
        var groupKey: String { [target, node ?? "", reason, process ?? ""].joined(separator: "|") }
        /// A few words for a refusal with no exit to show.
        var short: String {
            if reason.hasPrefix("guarded UDP") { return "UDP 已拦截" }
            if reason.hasPrefix("guarded ICMP") { return "ICMP 已拦截" }
            if reason.hasPrefix("guarded IPv6") { return "IPv6 已拦截" }
            if reason.contains("sends it directly") { return "规则直连" }
            if reason.contains("not checked yet") { return "未检测" }
            if reason.hasPrefix("could not check") { return "检测失败" }
            return "已拦截"
        }
    }
    struct Guard: Decodable, Equatable, Identifiable {
        let name: String
        let policy: String
        let expect: [String]
        /// Refusals of an exit that was checked and wrong (or a blocked protocol).
        let blocked: UInt64
        /// Requests held back only because the exit could not be verified (`held`, newer cores).
        var held: UInt64 = 0
        let nodes: [Node]
        var recent: [Block] = []
        /// `exit-family`: "ipv4", "ipv6" or "any".
        var exitFamily = "any"
        var id: String { name }
        /// Every request the guard refused since the core started: exits checked and wrong
        /// (`blocked`) and requests held back because the exit could not be verified (`held`).
        /// To the user both were refused; every page counts this one figure (6.9 同源).
        var refusals: UInt64 { ByteCount.adding(blocked, held) }
        enum CodingKeys: String, CodingKey { case name, policy, expect, blocked, held, nodes, recent, exitFamily = "exit_family" }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name); policy = try c.decode(String.self, forKey: .policy)
            expect = try c.decode([String].self, forKey: .expect); blocked = try c.decode(UInt64.self, forKey: .blocked)
            held = try c.decodeIfPresent(UInt64.self, forKey: .held) ?? 0
            nodes = try c.decode([Node].self, forKey: .nodes); recent = try c.decodeIfPresent([Block].self, forKey: .recent) ?? []
            exitFamily = try c.decodeIfPresent(String.self, forKey: .exitFamily) ?? "any"
        }
    }
    let strict: Bool
    let recheck: Int
    let real: [String]
    let guards: [Guard]
    /// Programs that reached a guard's domains without being one of its apps (`suspects`).
    var suspects: [Suspect]? = nil
    var privacy: GuardPrivacyStatus? = nil
    /// The sweep of every socket on this Mac (`monitor`).
    var monitor: Monitor? = nil

    struct Monitor: Decodable, Equatable {
        /// A socket that reached the internet without Sluice.
        struct Bypass: Decodable, Equatable, Identifiable {
            /// The guard it leaks for; nil for a program no guard is about.
            let `guard`: String?
            let process: String
            let path: String?
            let pid: Int
            let remote: String
            let network: String
            let firstMs: UInt64
            let lastMs: UInt64
            let count: UInt64
            var id: String { "\(`guard` ?? "")|\(path ?? process)|\(remote)" }
            /// The app's own name where there is one.
            @MainActor var displayName: String {
                if let path, let bundle = GuardableApp.bundleID(forExecutable: path), let url = AppLookup.url(for: bundle) { return AppNames.appName(at: url) }
                return process
            }
            enum CodingKeys: String, CodingKey {
                case `guard`, process, path, pid, remote, network, count, firstMs = "first_ms", lastMs = "last_ms"
            }
        }
        /// A connection Sluice carried that the audit found not following the guard, and closed.
        struct Violation: Decodable, Equatable, Identifiable {
            let `guard`: String
            /// `unguarded`, `direct` or `exit`.
            let kind: String
            /// `domain`, `address`, `app`, `suspect`, `companion` or `guard`.
            let why: String
            let target: String
            let process: String?
            let path: String?
            let outbound: String
            let timeMs: UInt64
            var id: String { "\(`guard`)|\(target)|\(timeMs)|\(kind)" }
            var kindText: String {
                switch kind {
                case "unguarded": L("应受守护的连接未经守护")
                case "direct": L("受守护连接直连")
                default: L("受守护连接经过出口不匹配的节点")
                }
            }
            enum CodingKeys: String, CodingKey { case `guard`, kind, why, target, process, path, outbound, timeMs = "time_ms" }
        }
        let sweeps: UInt64
        let seesAll: Bool
        let leaks: [Bypass]
        let others: [Bypass]
        /// Carried connections checked by the audit, in all and at the last check.
        var audited: UInt64? = nil
        var carried: Int? = nil
        var violationTotal: UInt64? = nil
        var violations: [Violation]? = nil
        /// Programs with sockets the last sweep saw; 1 or less means it sees none but its own.
        var processes: Int? = nil
        /// The core's last view came from the app (`GuardFlowFeed`).
        var fed: Bool? = nil
        /// Programs the core's own sweep saw (not the app's list): 1 or less means it is blind.
        var ownProcesses: Int? = nil
        /// The sweep could see other programs at all (not in a sandbox that hides them).
        var seesOthers: Bool { (processes ?? 2) > 1 }

        /// The whole-Mac monitor in one reading (word, verdict, detail): one sentence that never
        /// contradicts the word. Blind to other programs, it is not in effect and claims no
        /// absence (VM round 14: “无程序绕过 Sluice（无法查看其他程序…）” beside a green 未发现泄漏).
        func reading(leaks: Int, recentViolations: Int) -> (word: String, verdict: Verdict, detail: String) {
            let checked = L("每 4 秒复核 \(carried ?? 0) 条连接，断开 \(violationTotal ?? 0) 条")
            if leaks > 0 {
                return (L("\(leaks) 处泄漏"), .problem, checked)
            }
            guard seesOthers else {
                return (L("监测未生效"), .attention, checked + L("，") + L("无法查看其他程序"))
            }
            let bypass = others.isEmpty ? L("无程序绕过 Sluice") : L("\(others.count) 个无关程序未经 Sluice")
            let detail = checked + L("，") + bypass + (seesAll ? "" : L("（仅当前用户的程序）"))
            if recentViolations > 0 { return (L("已断开 \(recentViolations) 条"), .attention, detail) }
            return (L("未发现泄漏"), .ok, detail)
        }
        enum CodingKeys: String, CodingKey {
            case sweeps, leaks, others, audited, carried, violations, processes, fed, seesAll = "sees_all", violationTotal = "violation_total", ownProcesses = "own_processes"
        }
    }

    /// A program caught using a guarded service; guarded as the service's until confirmed or dismissed.
    struct Suspect: Decodable, Equatable, Identifiable {
        let key: String
        /// The guard whose domains it reached.
        let `guard`: String
        /// How `apps=` names it: a bundle, `npm:`/`script:`, or `exe:<name>`.
        let app: String
        let process: String
        let path: String
        let bundle: String?
        let team: String?
        let script: String?
        var id: String { key }
        /// The app's own name where there is one.
        @MainActor var displayName: String {
            if let bundle, let url = AppLookup.url(for: bundle) { return AppNames.appName(at: url) }
            if let script { return script.replacingOccurrences(of: "npm:", with: "").replacingOccurrences(of: "script:", with: "") }
            return process
        }
    }

    /// All guards' refusals (`Guard.refusals`) and, of them, the ones held for an unverified exit.
    var totalRefusals: UInt64 { guards.reduce(0) { ByteCount.adding($0, $1.refusals) } }
    var totalHeld: UInt64 { guards.reduce(0) { ByteCount.adding($0, $1.held) } }

    /// Where the detail is shown, the part of the refusals held for an unverified exit
    /// (“其中 3 次因出口未验证而暂停”); nil when none was.
    /// `total`: the refusals the line sits under. All of them held, the number is already said
    /// beside it (“共 191 次 · 其中 191 次…” said it twice, user 12-17).
    static func heldDetail(_ held: UInt64, total: UInt64? = nil) -> String? {
        guard held > 0 else { return nil }
        if let total, held >= total { return L("均因出口未验证而暂停") }
        return String(format: L("其中 %@ 次因出口未验证而暂停"), DisplayFormat.count(Int(clamping: held)))
    }

    func status(of name: String) -> Guard? { guards.first { $0.name == name } }
}

extension GuardStatus.Node {
    /// What the state means, for people.
    var stateText: String {
        if checking { return L("检测中") }   // the guard state's word for a running check
        if let dual = dualStackExit { return dual.state }
        return switch state {
        // The guard state's words (`GuardNodeVerdict.short`): one word per state on every page;
        // unstable and leak keep their own, more exact, words in the node rows.
        case "verified": allowed ? L("已核实") : L("待重新验证")
        case "mismatch": L("出口不符")
        case "unstable": L("出口不固定")
        case "leak": L("出口为本机公网 IP")
        case "failed": L("检测失败")
        default: L("检测中")
        }
    }
    var isProblem: Bool { EgressGuardState.problemStates.contains(state ?? "") }

    /// The node's verdict, for every page that shows a guarded exit (`GuardNodeVerdict`).
    var verdict: GuardNodeVerdict {
        let kind: GuardNodeVerdict.Kind = checking ? .checking
            : isProblem ? .mismatch
            : state == "verified" ? (allowed ? .passed : .recheck)
            : state == "failed" ? .failed
            : .unchecked
        return GuardNodeVerdict(kind: kind, word: stateText)
    }

    /// A node whose server has both an IPv4 and an IPv6 address and left over the one not
    /// allowed: what to say, and the two ways out (`DualStackExit`). Nil for any other state.
    var dualStackExit: DualStackExit? { dualStack ? DualStackExit(ips: ips) : nil }
}

/// One guarded node's check, read once: the guard page's node
/// rows, the activity page's exit card, its help and the exit inspector all read it, so a node
/// whose check expired (“待重新验证”) is never “出口不符” on one page and neutral on another.
struct GuardNodeVerdict: Equatable {
    enum Kind: Equatable {
        case unchecked, checking
        /// Checked and allowed: guarded requests go out.
        case passed
        /// Checked once but due again (`verified` and not allowed): not a wrong exit.
        case recheck
        /// Checked and wrong (`mismatch`, `unstable`, `leak`): guarded requests are refused.
        case mismatch
        /// The check itself failed: no address was read, so nothing says the exit is wrong.
        case failed
    }
    let kind: Kind
    /// The guard page's words for the state (`GuardStatus.Node.stateText`).
    let word: String

    /// The judgement and so the colour (6.4): a wrong exit is a problem, a check that could not
    /// run needs attention, the rest are not exceptions.
    var verdict: Verdict {
        switch kind {
        case .mismatch: .problem
        case .failed: .attention
        case .passed: .ok
        case .unchecked, .checking, .recheck: .neutral
        }
    }
    var isMismatch: Bool { kind == .mismatch }
    /// The word's colour where it is written out: only an exception is coloured (6.4).
    var ink: Color { verdict == .problem || verdict == .attention ? verdict.color : DS.ink2 }

    /// The activity page's short tag words (7.4: 守护 · 已核实 / 出口不符 / 检测失败 / 检测中).
    var short: String {
        switch kind {
        case .passed: L("已核实")
        case .mismatch: L("出口不符")
        case .failed: L("检测失败")
        case .recheck: L("待重新验证")
        case .unchecked, .checking: L("检测中")
        }
    }

    /// What it means for the guarded requests, for help text and the inspector.
    var consequence: String {
        switch kind {
        case .passed: L("出口已通过出口守护核实")
        case .mismatch: L("出口不在允许范围内：经此出口的守护请求将被拦截")
        case .failed: L("出口守护未能检测此出口，守护的请求暂不放行")
        case .recheck: L("出口检测已过期，待重新验证")
        case .unchecked, .checking: L("出口守护正在检测此出口")
        }
    }
}

/// The words and fixes for a dual-stack node (`GuardStatus.Node.dualStackExit`).
struct DualStackExit: Equatable {
    let ips: [String]
    var v4: [String] { ips.filter { !$0.contains(":") } }
    var v6: [String] { ips.filter { $0.contains(":") } }
    /// The family it left over, when it kept to one.
    var seen: String? { v4.isEmpty ? "IPv6" : v6.isEmpty ? "IPv4" : nil }
    /// The family the guard should keep to: the other one, or IPv4 when it switched.
    var wanted: String { seen == "IPv4" ? "ipv6" : "ipv4" }
    var state: String { seen.map { L("以 \($0) 出站") } ?? L("出站 IP 版本不固定") }
    func title(_ node: String) -> String {
        seen.map { L("\(subscriptionNodeLabel(node)) 以 \($0) 出站") } ?? L("\(subscriptionNodeLabel(node)) 出站 IP 版本不固定")
    }
    /// The addresses masked while 出口 IP is hidden (`PrivacyDisplay`).
    func detail(_ privacy: PrivacyDisplay) -> String {
        let exits = ips.map(privacy.exitIP).joined(separator: "、")
        return L("该节点为双栈（同时具备 IPv4 与 IPv6 出口），连接目标服务时使用 \(exits)，不在允许的出口内，请求已拦截。本机地址未暴露")
    }
    /// The address to allow instead, as a range: the exit it used in the other family.
    var other: String? { (seen == "IPv6" ? v6.first.map { "\($0)/128" } : seen == "IPv4" ? v4.first.map { "\($0)/32" } : nil) }
    var forceLabel: String { wanted == "ipv6" ? L("改为仅 IPv6") : L("改为仅 IPv4") }
    var allowLabel: String? { seen.map { _ in L("加入允许的出口") } }
}
