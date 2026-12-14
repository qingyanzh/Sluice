import SluiceMenuKit
import SwiftUI

// K3 on the activity page (design-notes “活动页接入 K1–K4”): which services are checked, when the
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
        enum CodingKeys: String, CodingKey {
            case feature
            case httpStatus = "http_status", redirectTarget = "redirect_target", failureCode = "failure_code", failureStage = "failure_stage"
        }
        init(httpStatus: Int? = nil, redirectTarget: String? = nil, feature: String? = nil, failureCode: String? = nil, failureStage: String? = nil) {
            self.httpStatus = httpStatus; self.redirectTarget = redirectTarget; self.feature = feature
            self.failureCode = failureCode; self.failureStage = failureStage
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
    /// Why no attempt was made: `network_not_ready`, `capacity`, `queue_timeout`, `cancelled`.
    var skipped: String?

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
    var request: ServiceCheckRequest { ServiceCheckCatalog.preset(id) != nil ? .init(name: nil, target: id) : .init(name: name, target: id) }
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
    /// The core answers one target once a minute: “重新检测服务” waits for it after the newest result.
    static let spacing: TimeInterval = 60

    @ObservationIgnored let defaults: UserDefaults
    private(set) var added: [String]
    private(set) var stopped: Set<String>
    /// The last answer for each service id; kept across a stop of the core (shown faded).
    private(set) var results: [String: ServiceCheckResult] = [:]
    /// Services in the batch that is out now.
    private(set) var checking: Set<String> = []
    /// The core (`Core.controlGeneration`) that answered 404: no group, no request, until another runs.
    private(set) var unsupported: UUID?
    /// Preset ids the running core does not know (an older catalog took the id for a host name).
    private(set) var unknownPresets: Set<String> = []
    @ObservationIgnored private var unknownFor: UUID?
    @ObservationIgnored private var pending: [CheckedService] = []
    /// The services listed at the last look, to tell a new one.
    @ObservationIgnored private var lastListed: Set<String>?
    /// When each service was last sent: an automatic trigger waits the core's minute after it (a
    /// cached answer keeps its old route, and would otherwise be asked for again every second).
    @ObservationIgnored private var lastAsked: [String: Date] = [:]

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
        save()
    }

    func stop(_ id: String) {
        added.removeAll { $0 == id }
        if ServiceCheckCatalog.preset(id) != nil { stopped.insert(id) } else { stopped.remove(id) }
        results[id] = nil
        save()
    }

    private func save() {
        defaults.set(added, forKey: Self.addedKey)
        defaults.set(stopped.sorted(), forKey: Self.stoppedKey)
    }

    /// The address as typed, when it is one the core accepts: HTTPS with a host and no credentials.
    static func validURL(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty,
              url.user == nil, url.password == nil, trimmed.count <= 2048 else { return nil }
        return trimmed
    }
    static func host(of address: String) -> String? { URL(string: address)?.host() }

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
        /// The node a policy leads to now (`PolicyLatencyLookup.leaf`).
        var leaf: (String) -> String?
        /// The node the exit layer failed on: its services are not checked (“节点不可达，未检测”).
        var failedExit: String?
    }

    enum Trigger { case appeared, look, manual }

    /// The services to check now (design-notes K3 triggers). Never while the page is hidden, the
    /// core stopped, the network not working, or for a core without the endpoint. On appearing:
    /// no result, older than ten minutes, or of another network generation. At any look: a
    /// service just added, or one whose result went through a node its policy no longer leads to.
    /// Manual: all of them.
    func due(_ services: [CheckedService], look: Look, trigger: Trigger) -> [CheckedService] {
        guard look.running, look.networkWorks, look.visible, unsupported != look.control else { return [] }
        let new = lastListed.map { Set(services.map(\.id)).subtracting($0) } ?? []
        return services.filter { service in
            guard !checking.contains(service.id) else { return false }
            let result = results[service.id]
            if let failed = look.failedExit, result?.route?.outbound == failed { return false }
            if trigger == .manual || new.contains(service.id) { return true }
            if let asked = lastAsked[service.id], look.now.timeIntervalSince(asked) < Self.spacing, look.now >= asked { return false }
            if let result, let route = result.route, let leaf = look.leaf(route.policy), leaf != route.outbound { return true }
            guard trigger == .appeared else { return false }
            guard let result, let at = result.checkedDate, result.attempted else { return true }
            if look.now.timeIntervalSince(at) >= Self.staleAfter { return true }
            if let generation = look.generation, result.networkGeneration != generation { return true }
            return false
        }
    }

    /// When “重新检测服务” can be used again: a minute after the newest result (the core's limit;
    /// its `retry_after_ms` is not used, since a shared check in flight reports it in full).
    func nextCheck(after now: Date) -> Date? {
        guard let newest = results.values.compactMap(\.checkedDate).max() else { return nil }
        let next = newest.addingTimeInterval(Self.spacing)
        return next > now ? next : nil
    }

    // MARK: Asking

    /// Checks `services` in one batch; while one is out, they join the next.
    func check(_ services: [CheckedService], control: UUID, now: Date = Date(),
               ask: ([ServiceCheckRequest]) async throws -> [ServiceCheckResult]?) async {
        guard !services.isEmpty, unsupported != control else { return }
        for service in services { lastAsked[service.id] = now }
        if unknownFor != control { unknownFor = control; unknownPresets = [] }
        guard checking.isEmpty else {
            pending += services.filter { s in !pending.contains { $0.id == s.id } }
            return
        }
        var batch = Array(services.prefix(32))
        while !batch.isEmpty {
            checking = Set(batch.map(\.id))
            // nil: the request failed (results stay); .some(nil): the core has no such endpoint.
            var answer: [ServiceCheckResult]?? = .none
            do { answer = .some(try await ask(batch.map(\.request))) } catch { answer = .none }
            checking = []
            switch answer {
            case .some(nil):
                unsupported = control
                pending = []
                return
            case .some(let results?):
                for (service, result) in zip(batch, results) { merge(result, for: service) }
            case .none:
                break
            }
            let next = pending.filter { s in !batch.contains { $0.id == s.id } }
            pending = []
            batch = Array(next.prefix(32))
        }
    }

    /// Remembers which services were listed, so the next look tells a new one.
    func noteListed(_ services: [CheckedService]) {
        lastListed = (lastListed ?? []).union(services.map(\.id))
    }

    /// One answer. A check that did not run keeps the last real answer (the two sides judged the
    /// network at different moments); with none, it is shown as not checked with its reason. A
    /// preset the core took for a host name is not supported by this core.
    func merge(_ result: ServiceCheckResult, for service: CheckedService) {
        if ServiceCheckCatalog.preset(service.id) != nil, Self.host(of: result.url)?.lowercased() == service.id {
            unknownPresets.insert(service.id)
            results[service.id] = nil
            return
        }
        if !result.attempted, let old = results[service.id], old.attempted { return }
        results[service.id] = result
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
                     generation: coreNetworkEpoch?.generation, leaf: { lookup.leaf($0) },
                     failedExit: verdict.conclusion == .exitFailed ? verdict.exitNode : nil)
    }

    /// The services this page checks: guarded ones with check data, then the person's.
    var checkedServices: [CheckedService] { serviceChecks.services(guards: guardSettings.entries.map(\.name)) }

    /// Asks the core for the services due now (`ServiceChecks.due`).
    func checkServices(_ trigger: ServiceChecks.Trigger, visible: Bool) async {
        let services = checkedServices
        let due = serviceChecks.due(services, look: serviceLook(visible: visible), trigger: trigger)
        serviceChecks.noteListed(services)
        guard !due.isEmpty else { return }
        let ask = serviceCheckOverride ?? { [weak self] requests in try await self?.api?.checkServices(requests) }
        await serviceChecks.check(due, control: controlGeneration, now: Date(), ask: ask)
    }
}

/// A service's result in words and a colour (7.4): the only place they are written (6.9 “同源”).
/// The status is the core's; a failure's reason is K4's words (`NetworkVerdictPresentation`).
struct ServiceCheckReading: Equatable {
    let result: ServiceCheckResult?
    var checking = false
    /// The node the result went through is the failed exit: not checked.
    var exitUnreachable = false

    /// “可访问”, “地区受限”, “无法访问”, “未检测”, “正在检测…”.
    var word: String {
        if checking { return L("正在检测…") }
        if exitUnreachable { return L("节点不可达，未检测") }
        guard let result, result.attempted else { return L("未检测") }
        switch result.status {
        case .available: return L("可访问")
        case .regionRestricted: return L("地区受限")
        case .unavailable, .timeout: return L("无法访问")
        case .unknown: return L("未检测")
        }
    }

    /// Red for the three failures; nothing for accessible (no verdict colour on a fine result).
    var verdict: Verdict? {
        guard !checking, !exitUnreachable, let result, result.attempted else { return nil }
        switch result.status {
        case .regionRestricted, .unavailable, .timeout: return .problem
        case .available, .unknown: return nil
        }
    }

    /// Why: a failure's code and stage, the HTTP status, or why the check did not run.
    var reason: String? {
        guard !checking, !exitUnreachable, let result else { return nil }
        if let skipped = result.skipped {
            switch skipped {
            case "capacity": return L("检测目标过多，稍后重试")
            case "queue_timeout": return L("检测排队超时")
            case "cancelled": return L("检测已取消")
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
        guard !checking, !exitUnreachable, let result, result.attempted else { return "" }
        var lines: [String] = []
        switch result.status {
        case .available: lines.append(L("该网址有响应，不代表可以登录或播放"))
        case .regionRestricted: if let feature = result.evidence.feature { lines.append(feature) }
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
