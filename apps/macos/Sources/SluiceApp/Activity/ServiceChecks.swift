import SluiceMenuKit
import SwiftUI

// K3 on the activity page: which services are checked, when the
// core is asked (`POST /v1/services/check`), and what it answered. The core decides each result
// (`services::Checker`: the route, the request, the region features, the one-a-minute limit);
// the app keeps the list, the triggers and the last answers, and words them in
// `ServiceCheckReading` only.

/// The core's preset ids (`resources/service-checks.json`), with their names: the ones the
/// “添加服务” menu offers and a guard's name can match. `ServiceChecksTests` keeps this list equal
/// to the file, id for id and name for name; the core has no endpoint that lists them.
enum ServiceCheckCatalog {
    struct Preset: Equatable {
        let id: String
        let name: String
    }
    static let presets: [Preset] = [
        .init(id: "chatgpt", name: "ChatGPT"), .init(id: "claude", name: "Claude"), .init(id: "gemini", name: "Gemini"),
        .init(id: "netflix", name: "Netflix"), .init(id: "youtube", name: "YouTube"), .init(id: "disney", name: "Disney+"),
    ]
    static func preset(_ id: String) -> Preset? { presets.first { $0.id == id } }
}

/// One answer of the core's service check, decoded; a status or name a newer core adds reads as
/// not checked, never as unreadable.
struct ServiceCheckResult: Decodable, Equatable {
    struct Route: Decodable, Equatable {
        var rule: String
        var policy: String
        var outbound: String
    }
    struct Evidence: Decodable, Equatable {
        var httpStatus: Int?
        var redirectTarget: String?
        var feature: String?
        var failureCode: String?
        var failureStage: String?
        /// Why the egress guard refused the check (`skipped: guard_refused`), in the guard's words.
        var guardReason: String?
        enum CodingKeys: String, CodingKey {
            case feature
            case httpStatus = "http_status", redirectTarget = "redirect_target", failureCode = "failure_code", failureStage = "failure_stage"
            case guardReason = "guard_reason"
        }
        init(httpStatus: Int? = nil, redirectTarget: String? = nil, feature: String? = nil, failureCode: String? = nil, failureStage: String? = nil,
             guardReason: String? = nil) {
            self.httpStatus = httpStatus; self.redirectTarget = redirectTarget; self.feature = feature
            self.failureCode = failureCode; self.failureStage = failureStage; self.guardReason = guardReason
        }
    }
    enum Status: Equatable {
        case available, regionRestricted, unavailable, timeout, unknown
        init(_ raw: String) {
            switch raw {
            case "available": self = .available
            case "region_restricted": self = .regionRestricted
            case "unavailable": self = .unavailable
            case "timeout": self = .timeout
            default: self = .unknown
            }
        }
    }

    var name: String
    var url: String
    var status: Status
    var route: Route?
    var evidence: Evidence
    /// Unix ms of the attempt; nil when none was made (skipped).
    var checkedAt: Int64?
    var networkGeneration: UInt64
    /// Another request (this app's or another client's) made it within the minute.
    var cached: Bool
    /// Why no attempt was made: `network_not_ready`, `capacity`, `queue_timeout`, `cancelled`;
    /// `guard_refused` (the egress guard refused the route) and `exit_failed` (the decided node is
    /// the failed exit) are answers about now, with the route the core decided.
    var skipped: String?
    /// A skip that says how things stand now (it replaces an older result), not a check that
    /// merely did not run.
    var current: Bool { skipped == "guard_refused" || skipped == "exit_failed" }

    var checkedDate: Date? { checkedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    var failure: ConnectionFailure? { ConnectionFailure(code: evidence.failureCode, stage: evidence.failureStage) }
    /// A real answer about the service, not a check that did not run.
    var attempted: Bool { skipped == nil && checkedAt != nil }

    enum CodingKeys: String, CodingKey {
        case name, url, status, route, evidence, cached, skipped
        case checkedAt = "checked_at", networkGeneration = "network_generation"
    }

    init(name: String, url: String, status: Status, route: Route? = nil, evidence: Evidence = .init(), checkedAt: Int64? = nil,
         networkGeneration: UInt64 = 0, cached: Bool = false, skipped: String? = nil) {
        self.name = name; self.url = url; self.status = status; self.route = route; self.evidence = evidence
        self.checkedAt = checkedAt; self.networkGeneration = networkGeneration; self.cached = cached; self.skipped = skipped
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        url = try c.decode(String.self, forKey: .url)
        status = Status(try c.decode(String.self, forKey: .status))
        route = try? c.decodeIfPresent(Route.self, forKey: .route)
        evidence = (try? c.decodeIfPresent(Evidence.self, forKey: .evidence)) ?? .init()
        checkedAt = try c.decodeIfPresent(Int64.self, forKey: .checkedAt)
        networkGeneration = (try c.decodeIfPresent(UInt64.self, forKey: .networkGeneration)) ?? 0
        cached = (try c.decodeIfPresent(Bool.self, forKey: .cached)) ?? false
        skipped = try c.decodeIfPresent(String.self, forKey: .skipped)
    }
}

/// What the app asks the core: a preset by its id, or an HTTPS address by itself.
struct ServiceCheckRequest: Encodable, Equatable {
    var name: String?
    var target: String
}

/// A service the page lists: a preset (by id) or an HTTPS address the person added.
struct CheckedService: Equatable, Identifiable {
    let id: String
    var name: String
    /// A guarded service's: listed by default (the guard's name is the preset's id).
    var guarded = false
    /// A preset by its id; an address by itself, without a name: the core names it by its host,
    /// and a name of ours could break its limits (128 bytes) and with them the whole batch.
    var request: ServiceCheckRequest { .init(name: nil, target: id) }
}

/// A service's problem as the exit card counts it (7.4 ③).
struct ServiceProblem: Equatable {
    var name: String
    var restricted: Bool
}

@MainActor @Observable final class ServiceChecks {
    /// The person's list in the app's preferences (a choice of what to show, not a judgement):
    /// services added beyond the guarded ones, and guarded ones no longer checked.
    static let addedKey = "activity.services"
    static let stoppedKey = "activity.services.stopped"
    /// A result older than this is checked again when the page appears.
    static let staleAfter: TimeInterval = 600
    /// The core answers one target once a minute: “重新检测服务” waits for it after the newest
    /// result, and an automatic trigger waits as long after the service was last sent.
    static let spacing: TimeInterval = 60
    /// The core's limits on one request (`services::parse_request`); `ServiceChecksTests` checks
    /// them and `validURL` against the core's own test of the same contract file.
    static let maxBatch = 32
    nonisolated static let maxTarget = 2048

    @ObservationIgnored let defaults: UserDefaults
    private(set) var added: [String]
    private(set) var stopped: Set<String>
    /// The last answer for each service id; kept across a stop of the core (shown faded).
    private(set) var results: [String: ServiceCheckResult] = [:]
    /// Services the core refused as a request (400), with its words: not sent again until the
    /// list changes. One bad entry never stops the others (they are asked one by one then).
    private(set) var rejected: [String: String] = [:]
    /// Services in the batch that is out now.
    private(set) var checking: Set<String> = []
    /// The core (`Core.controlGeneration`) that answered 404: no group, no request, until another runs.
    private(set) var unsupported: UUID?
    /// Preset ids the running core does not know (an older catalog took the id for a host name).
    private(set) var unknownPresets: Set<String> = []
    @ObservationIgnored private var unknownFor: UUID?
    /// Services due while a batch was out: the next batch, if still listed and the gates pass.
    @ObservationIgnored private var pending: Set<String> = []
    /// When each service was last sent: an automatic trigger waits the core's minute after it (a
    /// cached answer keeps its old route, and would otherwise be asked for again every second).
    @ObservationIgnored private(set) var lastAsked: [String: Date] = [:]
    /// The `Look.exitState` each skip about now was answered under.
    @ObservationIgnored private var answeredUnder: [String: String] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        added = defaults.stringArray(forKey: Self.addedKey) ?? []
        stopped = Set(defaults.stringArray(forKey: Self.stoppedKey) ?? [])
    }

    // MARK: The list

    /// Guarded services with check data first (in the guard's order), then the ones added;
    /// without those stopped, and without presets the running core does not know.
    func services(guards: [String]) -> [CheckedService] {
        var out: [CheckedService] = []
        for name in guards {
            guard let preset = ServiceCheckCatalog.preset(name), !stopped.contains(name), !out.contains(where: { $0.id == name }) else { continue }
            out.append(.init(id: preset.id, name: preset.name, guarded: true))
        }
        for id in added where !stopped.contains(id) && !out.contains(where: { $0.id == id }) {
            out.append(.init(id: id, name: ServiceCheckCatalog.preset(id)?.name ?? Self.host(of: id) ?? id))
        }
        return out.filter { !unknownPresets.contains($0.id) }
    }

    func add(_ id: String) {
        stopped.remove(id)
        if !added.contains(id) { added.append(id) }
        forget(id)
        save()
    }

    func stop(_ id: String) {
        added.removeAll { $0 == id }
        if ServiceCheckCatalog.preset(id) != nil { stopped.insert(id) } else { stopped.remove(id) }
        forget(id)
        save()
    }

    /// A service leaves or comes back: nothing of its earlier run stands (a re-added one is due
    /// at the next look).
    private func forget(_ id: String) {
        results[id] = nil; rejected[id] = nil; lastAsked[id] = nil; answeredUnder[id] = nil; pending.remove(id)
    }

    /// Keeps only what belongs to the services listed now.
    func prune(to services: [CheckedService]) {
        let ids = Set(services.map(\.id))
        if results.keys.contains(where: { !ids.contains($0) }) { results = results.filter { ids.contains($0.key) } }
        if rejected.keys.contains(where: { !ids.contains($0) }) { rejected = rejected.filter { ids.contains($0.key) } }
        lastAsked = lastAsked.filter { ids.contains($0.key) }
        answeredUnder = answeredUnder.filter { ids.contains($0.key) }
        pending.formIntersection(ids)
    }

    private func save() {
        defaults.set(added, forKey: Self.addedKey)
        defaults.set(stopped.sorted(), forKey: Self.stoppedKey)
    }

    /// Why the core would refuse an address (`services::parse_request`), in words for the sheet.
    enum URLProblem: Error, Equatable, CaseIterable {
        case tooLong, spaces, notHTTPS, noHost, credentials, portZero
        var text: String {
            switch self {
            case .tooLong: String(format: L("网址过长，最多 %lld 字节"), ServiceChecks.maxTarget)
            case .spaces: L("网址不能包含空格或控制字符")
            case .notHTTPS: L("网址须为 HTTPS")
            case .noHost: L("网址缺少主机名")
            case .credentials: L("网址不能包含用户名或密码")
            case .portZero: L("端口不能为 0")
            }
        }
    }

    /// The text as the core would take it (`services::parse_request`), or why not: a preset's id
    /// or name; otherwise an address (`https://` added when it has no scheme) of at most 2048
    /// bytes with no space or control character, HTTPS, a host that is not empty once its
    /// trailing dots go, no user or password, and no port 0. Returns the preset's id or the
    /// address to store. `ServiceChecksTests` runs it over the same table the core's test does.
    static func checkURL(_ text: String) -> Result<String, URLProblem> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.noHost) }
        guard trimmed.utf8.count <= maxTarget else { return .failure(.tooLong) }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0) })
        else { return .failure(.spaces) }
        if let preset = ServiceCheckCatalog.presets.first(where: {
            $0.id.caseInsensitiveCompare(trimmed) == .orderedSame || $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) { return .success(preset.id) }
        let address = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URLComponents(string: address) else { return .failure(.noHost) }
        guard url.scheme?.lowercased() == "https" else { return .failure(.notHTTPS) }
        guard let host = url.host, !host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).isEmpty else { return .failure(.noHost) }
        guard url.user == nil, url.password == nil else { return .failure(.credentials) }
        guard url.port != 0 else { return .failure(.portZero) }
        return .success(address)
    }
    static func validURL(_ text: String) -> String? { try? checkURL(text).get() }
    static func host(of address: String) -> String? { URL(string: address)?.host() }

    /// The node a policy leads to now, when it is one node: nil for a load-balance group (“*”),
    /// a relay or a group that chose nothing (its own name or “”), or a policy the lookup does
    /// not know yet. Only then can a result's route be compared with it.
    static func currentNode(of policy: String, in lookup: PolicyLatencyLookup) -> String? {
        guard lookup.groups[policy] != nil, let leaf = lookup.leaf(policy), !leaf.isEmpty, leaf != "*", lookup.groups[leaf] == nil else { return nil }
        return leaf
    }

    // MARK: When to ask

    /// What the page knows at one look; pure inputs, for tests too.
    struct Look {
        var control: UUID
        var running: Bool
        /// `NetworkVerdictPresentation.networkWorks`: layers 1–3 fine.
        var networkWorks: Bool
        var visible: Bool
        var now: Date
        /// The core's network generation (`Core.coreNetworkEpoch`).
        var generation: UInt64?
        /// The node a policy leads to now, only when it is one node (`currentNode`).
        var leaf: (String) -> String?
        /// The node the exit layer failed on: its services are not checked (“节点不可达，未检测”).
        var failedExit: String?
        /// The network verdict, the exit layer and the guard's node states in one key: a skip the
        /// core answered (a guard's refusal, the failed exit) is asked again when it changes.
        var exitState = ""
    }

    enum Trigger { case appeared, look, manual }

    /// The services to check now. Never while the page is hidden, the
    /// core stopped, the network not working, for a core without the endpoint, for an entry the
    /// core refused, or through the failed exit. Manual: all the rest. Otherwise not within the
    /// core's minute after it was last sent, and then: no answer yet (a service just added,
    /// re-added, from an earlier session, or added while the network was down, at the next look);
    /// a result whose route
    /// went through a node its group no longer leads to; and on appearing a result older than ten
    /// minutes or of another network generation.
    func due(_ services: [CheckedService], look: Look, trigger: Trigger) -> [CheckedService] {
        guard look.running, look.networkWorks, look.visible, unsupported != look.control else { return [] }
        return services.filter { service in
            guard !checking.contains(service.id), rejected[service.id] == nil else { return false }
            let result = results[service.id]
            if let failed = look.failedExit, result?.route?.outbound == failed { return false }
            if trigger == .manual { return true }
            if let asked = lastAsked[service.id], look.now.timeIntervalSince(asked) < Self.spacing, look.now >= asked { return false }
            // A skip about now (the guard refused it, the exit failed) is an answer too: asked again
            // when the route moves or the page appears, not at every look.
            guard let result, result.attempted || result.current else { return true }
            // The verdict, the exit or the guard changed since the core skipped it: its reason is old.
            if result.current, answeredUnder[service.id] != look.exitState { return true }
            // REJECT (a guard's refusal) went through no node to compare.
            if let route = result.route, !Outbound.isReject(route.outbound), let leaf = look.leaf(route.policy), leaf != route.outbound { return true }
            guard trigger == .appeared else { return false }
            guard let at = result.checkedDate else { return true }
            if look.now.timeIntervalSince(at) >= Self.staleAfter { return true }
            if let generation = look.generation, result.networkGeneration != generation { return true }
            return false
        }
    }

    /// Results read faded while nothing new can be asked: the core stopped, or the network
    /// confirming or down (offline, a login page, no internet). A failed exit is no reason.
    static func faded(running: Bool, verdict: NetworkVerdictPresentation) -> Bool { !running || !verdict.networkWorks }

    /// When “重新检测服务” can be used again: a minute after the newest result (the core's limit;
    /// its `retry_after_ms` is not used, since a shared check in flight reports it in full).
    func nextCheck(after now: Date) -> Date? {
        guard let newest = results.values.compactMap(\.checkedDate).max() else { return nil }
        let next = newest.addingTimeInterval(Self.spacing)
        return next > now ? next : nil
    }

    // MARK: Asking

    /// What one look sees: the services listed now and the page's state, read again before every
    /// batch (the page may hide, the core stop, the network fail while one is out).
    typealias Context = () -> (services: [CheckedService], look: Look)
    /// One request to the core. Returns nil only for a core without the endpoint (404); throws
    /// for anything else, a missing API included (that is no answer about the core).
    typealias Ask = ([ServiceCheckRequest]) async throws -> [ServiceCheckResult]?

    /// Checks what is due. While a batch is out, what comes due joins the next one; before each
    /// batch the list and the gates are read again.
    func run(_ trigger: Trigger, context: Context, ask: Ask) async {
        var (services, look) = context()
        prune(to: services)
        if unknownFor != look.control { unknownFor = look.control; unknownPresets = [] }
        var batch = due(services, look: look, trigger: trigger)
        guard !batch.isEmpty else { return }
        guard checking.isEmpty else { pending.formUnion(batch.map(\.id)); return }
        while !batch.isEmpty {
            batch = Array(batch.prefix(Self.maxBatch))
            for service in batch { lastAsked[service.id] = look.now }
            checking = Set(batch.map(\.id))
            let supported = await send(batch, look: look, ask: ask)
            checking = []
            guard supported else { pending = []; return }
            (services, look) = context()
            prune(to: services)
            let waiting = pending
            pending = []
            // The follow-ups pass the same gates as a manual check, read now.
            batch = due(services.filter { waiting.contains($0.id) }, look: look, trigger: .manual)
        }
    }

    /// Sends one batch and keeps its answers; false when the core has no such endpoint. A batch
    /// the core refused as a whole (400: one entry broke its rules) is asked again one by one,
    /// and the entries it refuses are marked with its words.
    private func send(_ batch: [CheckedService], look: Look, ask: Ask) async -> Bool {
        do {
            guard let answers = try await ask(batch.map(\.request)) else { unsupported = look.control; return false }
            for (service, result) in zip(batch, answers) { merge(result, for: service, under: look.exitState) }
        } catch let error as APIError where error.status == 400 {
            guard batch.count > 1 else { rejected[batch[0].id] = error.message; return true }
            for service in batch {
                guard await send([service], look: look, ask: ask) else { return false }
            }
        } catch {
            // No answer (the core stopped, a timeout): the last results stand.
        }
        return true
    }

    /// One answer. A check that did not run keeps the last real answer (the two sides judged the
    /// network at different moments); with none, it is shown as not checked with its reason. A
    /// preset the core took for a host name is not supported by this core.
    func merge(_ result: ServiceCheckResult, for service: CheckedService, under exitState: String = "") {
        if ServiceCheckCatalog.preset(service.id) != nil, Self.host(of: result.url)?.lowercased() == service.id {
            unknownPresets.insert(service.id)
            results[service.id] = nil
            return
        }
        if !result.attempted, !result.current, let old = results[service.id], old.attempted { return }
        results[service.id] = result
        answeredUnder[service.id] = result.current ? exitState : nil
    }

    /// The core changed (stopped, restarted, another one): what it did not support may be new.
    func coreChanged(control: UUID) {
        if unsupported != nil && unsupported != control { unsupported = nil }
        if unknownFor != control { unknownPresets = [] }
    }

    /// The problems the exit cards show, by the node each result went through.
    func problems(_ services: [CheckedService]) -> [String: [ServiceProblem]] {
        var out: [String: [ServiceProblem]] = [:]
        for service in services {
            guard let result = results[service.id], result.attempted, let node = result.route?.outbound else { continue }
            switch result.status {
            case .regionRestricted: out[node, default: []].append(.init(name: service.name, restricted: true))
            case .unavailable, .timeout: out[node, default: []].append(.init(name: service.name, restricted: false))
            case .available, .unknown: break
            }
        }
        return out
    }
}

extension Core {
    /// What the page knows now, for `ServiceChecks.due`.
    func serviceLook(visible: Bool, now: Date = Date()) -> ServiceChecks.Look {
        let verdict = networkVerdict
        let lookup = latencyLookup
        return .init(control: controlGeneration, running: state == .running, networkWorks: verdict.networkWorks, visible: visible, now: now,
                     generation: coreNetworkEpoch?.generation, leaf: { ServiceChecks.currentNode(of: $0, in: lookup) },
                     failedExit: verdict.conclusion == .exitFailed ? verdict.exitNode : nil,
                     exitState: Self.exitState(verdict, guards: EgressGuardState.shared.status))
    }

    /// The network's verdict, the exit layer's state and node, and each guard's node states: what a
    /// skip the core answered depends on.
    static func exitState(_ verdict: NetworkVerdictPresentation, guards: GuardStatus?) -> String {
        let exit = verdict.evidence.first { $0.layer == .exit }
        let guarded = (guards?.guards ?? []).flatMap { g in g.nodes.map { "\(g.name)/\($0.node)=\(String(describing: $0.state))" } }.sorted()
        return ([String(describing: verdict.conclusion), exit.map { "\(String(describing: $0.state))/\($0.node ?? "")" } ?? ""] + guarded).joined(separator: "|")
    }

    /// The services this page checks: guarded ones with check data, then the person's.
    var checkedServices: [CheckedService] { serviceChecks.services(guards: guardSettings.entries.map(\.name)) }

    /// The activity page shows (it observes the open connections while it does) in a visible window.
    var activityPageVisible: Bool { windowVisible && activeConnectionObservers.contains("activity") }

    /// Asks the core for the services due now (`ServiceChecks.run`); whether the page shows is
    /// read again before every batch with the rest of the page's state.
    func checkServices(_ trigger: ServiceChecks.Trigger) async {
        let ask: ServiceChecks.Ask = serviceCheckOverride ?? { [weak self] requests in
            guard let api = self?.api else { throw CancellationError() }
            return try await api.checkServices(requests)
        }
        await serviceChecks.run(trigger, context: { [unowned self] in
            (self.checkedServices, self.serviceLook(visible: self.activityPageVisible))
        }, ask: ask)
    }
}

/// A service's result in words and a colour (7.4): the only place they are written (6.9 “同源”).
/// The status is the core's; a failure's reason is K4's words (`NetworkVerdictPresentation`).
struct ServiceCheckReading: Equatable {
    let result: ServiceCheckResult?
    var checking = false
    /// The node the result went through is the failed exit: not checked.
    var exitUnreachable = false
    /// The core refused this entry as a request (`ServiceChecks.rejected`), in its words.
    var rejected: String? = nil

    /// “可访问”, “地区受限”, “无法访问”, “未检测”, “正在检测…”.
    var word: String {
        if checking { return L("正在检测…") }
        if exitUnreachable || result?.skipped == "exit_failed" { return L("节点不可达，未检测") }
        guard rejected == nil, let result, result.attempted else { return L("未检测") }
        switch result.status {
        case .available: return L("可访问")
        case .regionRestricted: return L("地区受限")
        case .unavailable, .timeout: return L("无法访问")
        case .unknown: return L("未检测")
        }
    }

    /// Red for the three failures; nothing for accessible (no verdict colour on a fine result).
    var verdict: Verdict? {
        guard !checking, !exitUnreachable, rejected == nil, let result, result.attempted else { return nil }
        switch result.status {
        case .regionRestricted, .unavailable, .timeout: return .problem
        case .available, .unknown: return nil
        }
    }

    /// Why: a failure's code and stage, the HTTP status, or why the check did not run.
    var reason: String? {
        guard !checking, !exitUnreachable else { return nil }
        if rejected != nil { return L("网址无效") }
        guard let result else { return nil }
        if let skipped = result.skipped {
            switch skipped {
            case "capacity": return L("检测目标过多，稍后重试")
            case "queue_timeout": return L("检测排队超时")
            case "cancelled": return L("检测已取消")
            // The guard's own words for its refusal (`ConnectionNote.guardText`, as the request inspector).
            case "guard_refused": return result.evidence.guardReason.map(ConnectionNote.guardText) ?? L("出口守护已拦截")
            default: return nil
            }
        }
        switch result.status {
        case .timeout: return NetworkVerdictPresentation.reasonText(.timeout)
        case .unavailable:
            if let failure = result.failure {
                return NetworkVerdictPresentation.connectionFailureText(failure, viaNode: !(result.route.map { Outbound.isDirect($0.outbound) } ?? true))
            }
            return result.evidence.httpStatus.map { String(format: L("HTTP %lld"), $0) }
        default: return nil
        }
    }

    /// The hover: what “可访问” does not say, or the region feature that matched; the redirect
    /// target only here (`PrivacyDisplay.redact`).
    func help(redact: (String) -> String) -> String {
        if let rejected, !checking { return redact(rejected) }
        guard !checking, !exitUnreachable, let result, result.attempted else { return "" }
        var lines: [String] = []
        switch result.status {
        case .available: lines.append(L("该网址有响应，不代表可以登录或播放"))
        default: break
        }
        if let target = result.evidence.redirectTarget { lines.append("→ " + redact(target)) }
        return lines.joined(separator: "\n")
    }

    /// The exit card's exception (7.4 ③): one service by name, two or more counted (the names on hover).
    static func exception(_ problems: [ServiceProblem]) -> (text: String, help: String)? {
        guard let first = problems.first else { return nil }
        let line = { (p: ServiceProblem) in String(format: L(p.restricted ? "%@ 地区受限" : "%@ 无法访问"), p.name) }
        if problems.count == 1 { return (line(first), line(first)) }
        return (String(format: L("%lld 个服务异常"), problems.count), problems.map(line).joined(separator: "\n"))
    }
}
