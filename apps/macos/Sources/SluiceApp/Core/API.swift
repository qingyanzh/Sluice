import Foundation
import SluiceMenuKit
import SluiceHelperShared

struct GroupOption: Decodable, Hashable {
    let name: String
    /// The latency the app shows, the round trip (`LatencyValue`): nil not tested yet, -1 the last
    /// test failed, -2 passed without a round trip.
    let latencyMs: Int?
    var error: String? = nil
    /// The test's other readings and why it has no round trip.
    var connectMs: Int? = nil
    var firstResponseMs: Int? = nil
    var rttUnavailable: String? = nil

    init(name: String, latencyMs: Int?, error: String? = nil, connectMs: Int? = nil, firstResponseMs: Int? = nil, rttUnavailable: String? = nil) {
        self.name = name; self.latencyMs = latencyMs; self.error = error
        self.connectMs = connectMs; self.firstResponseMs = firstResponseMs; self.rttUnavailable = rttUnavailable
    }

    enum CodingKeys: String, CodingKey {
        case name, error, ok
        case latencyMs = "latency_ms", connectMs = "connect_ms", firstResponseMs = "first_response_ms"
        case rttMs = "rtt_ms", rttUnavailable = "rtt_unavailable"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        connectMs = try c.decodeIfPresent(Int.self, forKey: .connectMs)
        firstResponseMs = try c.decodeIfPresent(Int.self, forKey: .firstResponseMs)
        rttUnavailable = try c.decodeIfPresent(String.self, forKey: .rttUnavailable)
        let legacy = try c.decodeIfPresent(Int.self, forKey: .latencyMs)
        if c.contains(.rttMs) {
            // `ok`: null never tested, false failed, true passed (with or without a round trip).
            latencyMs = NodeTestResult.shown(ok: try c.decodeIfPresent(Bool.self, forKey: .ok) ?? (legacy.map { $0 >= 0 }),
                                             rtt: try c.decodeIfPresent(Int.self, forKey: .rttMs))
        } else {
            // A core from before the three readings: its one figure was the first response.
            latencyMs = legacy
        }
    }
}

struct PolicyGroup: Decodable, Identifiable, Hashable {
    let group: String
    let type: String
    var selected: String
    var options: [GroupOption]
    var url: String? = nil
    var interval: UInt64? = nil
    var tolerance: UInt64? = nil
    /// The reading a url-test group compares, `rtt` or `first-response`, as the core applies it
    /// (defaults included); nil for other types and older cores.
    var latencyMetric: String? = nil
    /// Ordered strategy-specific parameters; optional for older cores.
    var parameters: [String]? = nil
    /// Why the core changed the group while loading (`regions-unavailable`); newer cores only.
    var note: String? = nil

    enum CodingKeys: String, CodingKey {
        case group, type, selected, options, url, interval, tolerance, parameters, note
        case latencyMetric = "latency_metric"
    }

    var id: String { group }

    /// The note in words, for the policy page.
    var noteText: String? {
        switch note {
        case "regions-unavailable"?:
            let names = options.map { subscriptionShortLabel($0.name) }.joined(separator: L("、"))
            return String(format: L("订阅中无本组可用地区的节点，当前仅能经由 %@。AI 服务通常不向中国大陆和香港提供，可能无法使用。添加含其他地区节点的订阅，或在“节点”页确认出口地区"), names)
        default: return nil
        }
    }
    var isSelectable: Bool { type == "select" }
    func updated(selected: String? = nil, options: [GroupOption]? = nil) -> Self {
        var copy = self
        if let selected { copy.selected = selected }
        if let options { copy.options = options }
        return copy
    }
}

struct RouteResult: Decodable {
    let target: String
    let rule: String
    let policy: String
    let outbound: String
}

struct Traffic: Decodable {
    let up: UInt64
    let down: UInt64
    let active: Int
}

struct DNSCache: Decodable {
    let entries: [DNSCacheEntry]
}

struct DNSCacheEntry: Decodable, Identifiable, Equatable {
    let name: String
    let type: String
    let ttl: Int
    let answers: [String]

    var id: String { "\(type):\(name)" }

    func matches(_ query: String) -> Bool {
        query.isEmpty || ([name, type] + answers).contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

struct DNSFlushResult: Decodable {
    let flushed: Int
}

extension APIError {
    /// A helper's failure reply; one that leaves the network changed carries that problem.
    init(helperReply reply: String) {
        self.init(message: reply, problem: HelperReply.leavesNetworkChanged(reply)
                  ? CoreProblem(code: NoticeCode.networkRestoreFailed.rawValue, raw: reply) : nil)
    }
}

struct APIError: LocalizedError {
    let message: String
    var status: Int? = nil
    /// The core's classification of the failure, when it sent one (`problem` beside `error`).
    var problem: CoreProblem? = nil
    var errorDescription: String? { message }
}

struct GlobalRoute: Codable, Equatable {
    let selected: String
    let options: [String]
}

/// Client for the core's control API (see src/api.rs).
struct APIClient {
    let port: Int
    let host: String
    let session: URLSession
    private let tokenDirectory: URL?

    /// Control traffic must never traverse the very proxy it is switching.
    static let controlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        configuration.timeoutIntervalForRequest = 5
        return URLSession(configuration: configuration)
    }()

    // URLSession defaults to six HTTP/1 connections per host. Keep measurements
    // in a separate pool so sixteen probes neither queue behind that default nor
    // occupy the control channel used for mode/configuration changes.
    static let measurementSession: URLSession = {
        let configuration = controlSession.configuration
        configuration.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: configuration)
    }()
    private var probeSession: URLSession { session === Self.controlSession ? Self.measurementSession : session }

    init(port: Int, session: URLSession = APIClient.controlSession, host: String = "127.0.0.1", tokenDirectory: URL? = nil) {
        self.port = port
        self.host = host
        self.session = session
        self.tokenDirectory = tokenDirectory
    }

    private func url(_ path: String) -> URL {
        URL(string: "http://\(host):\(port)\(path)")!
    }

    private func authorize(_ request: inout URLRequest) {
        let directory = tokenDirectory ?? ProcessInfo.processInfo.environment["SLUICE_API_TOKEN_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Sluice", isDirectory: true)
        let file = directory.appendingPathComponent("api-token-\(port)")
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        if let token = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    // A restart can rotate the token after a request was constructed. A 401
    // guarantees the mutation was rejected, so retry once only with a new token.
    private func refreshAuthorization(_ request: inout URLRequest) -> Bool {
        let previous = request.value(forHTTPHeaderField: "Authorization")
        authorize(&request)
        let current = request.value(forHTTPHeaderField: "Authorization")
        return current != nil && current != previous
    }

    private var authorizationError: APIError {
        APIError(message: "无法验证内核控制凭据，关闭并重新开启代理后重试", status: 401)
    }

    /// An authorized request for extensions of the client in other files.
    func requestData(_ method: String, _ path: String, timeout: TimeInterval = 15) async throws -> Data { try await request(method, path, timeout: timeout) }

    /// A request with a JSON body.
    func requestData(_ method: String, _ path: String, body: Data, timeout: TimeInterval = 15) async throws -> Data {
        try await request(method, path, timeout: timeout, body: body)
    }

    private func request(_ method: String, _ path: String, timeout: TimeInterval = 15, using requestSession: URLSession? = nil, body: Data? = nil) async throws -> Data {
        var req = URLRequest(url: url(path), timeoutInterval: timeout)
        req.httpMethod = method
        if let body { req.httpBody = body; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        authorize(&req)
        var (data, response) = try await (requestSession ?? session).data(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 401, refreshAuthorization(&req) {
            (data, response) = try await (requestSession ?? session).data(for: req)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw authorizationError }
        guard (200..<300).contains(status) else {
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            struct Body: Decodable { let problem: CoreProblem? }
            let problem = (try? JSONDecoder().decode(Body.self, from: data))?.problem
            throw APIError(message: body?["error"] as? String ?? "HTTP \(status)", status: status, problem: problem)
        }
        return data
    }

    private static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+/?#%"))) ?? s
    }

    /// The core's current problems (`GET /v1/problems`).
    func problems() async throws -> [CoreProblem] {
        try JSONDecoder().decode([CoreProblem].self, from: await request("GET", "/v1/problems", timeout: 5))
    }

    func status() async throws -> CoreStatus {
        try JSONDecoder().decode(CoreStatus.self, from: await request("GET", "/v1/status", timeout: 2))
    }

    func shutdown() async throws { _ = try await request("POST", "/v1/shutdown", timeout: 10) }

    /// Asks the core to check the network path again (`POST /v1/network/check`). The answer is
    /// the path as it stands; the new results follow as `connectivity` events.
    func checkNetwork() async throws -> CoreNetworkPath {
        try JSONDecoder().decode(CoreNetworkPath.self, from: await request("POST", "/v1/network/check", timeout: 5))
    }

    /// The activity page is open: the exit check alone (`POST /v1/network/exit-check`), never the
    /// web login or internet probes. Nil from a core without it (404): nothing else is asked then.
    func checkExit() async throws -> CoreNetworkPath? {
        do {
            return try JSONDecoder().decode(CoreNetworkPath.self, from: await request("POST", "/v1/network/exit-check", timeout: 5))
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    /// The current resolver's DNS account (K2, `GET /v1/dns/privacy`); nil from a core without it.
    func dnsPrivacy() async throws -> DNSPrivacy? {
        do {
            return try JSONDecoder().decode(DNSPrivacy.self, from: await request("GET", "/v1/dns/privacy", timeout: 5))
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    /// The core's service checks (K3, `POST /v1/services/check`), one answer per request in order;
    /// nil from a core without them (404). At most 32 a batch, four at a time, eight seconds each.
    func checkServices(_ requests: [ServiceCheckRequest]) async throws -> [ServiceCheckResult]? {
        struct Body: Encodable { let services: [ServiceCheckRequest] }
        struct Answer: Decodable { let results: [ServiceCheckResult] }
        do {
            let data = try await request("POST", "/v1/services/check", timeout: 90, body: try JSONEncoder().encode(Body(services: requests)))
            return try JSONDecoder().decode(Answer.self, from: data).results
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    func policies() async throws -> [PolicyGroup] {
        try JSONDecoder().decode([PolicyGroup].self, from: await request("GET", "/v1/policies"))
    }

    func select(group: String, option: String) async throws {
        _ = try await request("POST", "/v1/policies/\(Self.escape(group))?select=\(Self.escape(option))")
    }

    static func groupTestTimeout(optionCount: Int) -> TimeInterval {
        // The core probes four options concurrently, each with a 10-second limit.
        max(15, ceil(Double(max(1, optionCount)) / 4) * 10 + 5)
    }

    func test(group: String, optionCount: Int = 1) async throws -> GroupTestResult {
        try JSONDecoder().decode(GroupTestResult.self, from: await request("POST", "/v1/policies/\(Self.escape(group))/test?source=manual",
                                                                         timeout: Self.groupTestTimeout(optionCount: optionCount)))
    }

    func testGroupStream(_ group: String, optionCount: Int,
                         receive: @escaping @Sendable (GroupTestEvent) async throws -> Void) async throws -> GroupTestResult {
        var req = URLRequest(url: url("/v1/policies/\(Self.escape(group))/test?stream=1&source=manual"),
                             // A pre-streaming core can still be running after an
                             // app update; allow its four-worker JSON response too.
                             timeoutInterval: Self.groupTestTimeout(optionCount: optionCount))
        req.httpMethod = "POST"
        authorize(&req)
        req.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        var (bytes, response) = try await probeSession.bytes(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 401, refreshAuthorization(&req) {
            (bytes, response) = try await probeSession.bytes(for: req)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw authorizationError }
        guard status == 200 else { throw APIError(message: "延迟测试请求失败 (HTTP \(status))", status: status) }
        let streaming = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("application/x-ndjson") == true
        if !streaming {
            // Older running cores ignore stream=1 and return the full JSON result.
            var data = Data()
            for try await byte in bytes {
                guard data.count < 4_194_304 else { throw APIError(message: "延迟测试结果过大") }
                data.append(byte)
            }
            let result = try JSONDecoder().decode(GroupTestResult.self, from: data)
            try await receive(.complete(result))
            return result
        }
        var parser = GroupTestStreamParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            if let event = try parser.append(byte) {
                try await receive(event)
                if case .complete(let result) = event { return result }
            }
        }
        if let event = try parser.finish() {
            try await receive(event)
            if case .complete(let result) = event { return result }
        }
        throw APIError(message: "延迟测试未完成，可重试")
    }

    /// Who asked for a test, for the core's record of it (`/v1/nodes/history`): a person, or the
    /// app's own periodic test.
    enum TestSource: String, Sendable { case manual, background }

    func test(node: String, url: String? = nil, source: TestSource = .manual) async throws -> NodeTestResult {
        let query = "?source=\(source.rawValue)" + (url.map { "&url=" + Self.escape($0) } ?? "")
        return try JSONDecoder().decode(NodeTestResult.self, from: await request("POST", "/v1/nodes/\(Self.escape(node))/test" + query, using: probeSession))
    }

    /// The core's record of `node`'s tests since `sinceMs` (Unix ms): the last day test by test,
    /// before that by the hour.
    struct NodeHistorySpan: Decodable {
        let records: [NodeTestRecord]
        var hours: [NodeTestHour] = []
        enum CodingKeys: String, CodingKey { case records, hours }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            records = try c.decode([NodeTestRecord].self, forKey: .records)
            hours = try c.decodeIfPresent([NodeTestHour].self, forKey: .hours) ?? []
        }
    }

    /// Every node's last 24 hours, counted by the core (`by=hour`): the nodes table's availability.
    func nodeDays(now: Date) async throws -> [String: NodeDay] {
        let first = (Int(now.timeIntervalSince1970 / 3600) - NodeDay.hours + 1) * 3_600_000
        let span = try JSONDecoder().decode(NodeHistorySpan.self, from: await request("GET", "/v1/nodes/history?by=hour&since=\(max(0, first))"))
        return NodeDay.fold(hours: span.hours, records: span.records, now: now)
    }

    func nodeHistory(node: String, sinceMs: UInt64) async throws -> NodeHistorySpan {
        try JSONDecoder().decode(NodeHistorySpan.self, from: await request("GET", "/v1/nodes/history?node=\(Self.escape(node))&since=\(sinceMs)"))
    }

    func activeConnections() async throws -> [ActiveConnection] {
        try JSONDecoder().decode([ActiveConnection].self, from: await request("GET", "/v1/connections/active"))
    }

    func closeConnection(_ id: UInt64) async throws {
        _ = try await request("DELETE", "/v1/connections/\(id)")
    }

    func closeAllConnections() async throws {
        _ = try await request("DELETE", "/v1/connections")
    }

    func switchProfile(path: String) async throws {
        // Switching expands subscriptions and rule sets before committing. A short
        // control-request deadline can abandon a still-running switch in the core.
        _ = try await request("POST", "/v1/profile?path=\(Self.escape(path))", timeout: 120)
    }

    /// Cancellation closes URLSession's byte stream. A quiet stream times out so the
    /// caller can reconnect; the core normally sends a heartbeat every 15 seconds.
    func events(opened: @MainActor () async throws -> Void,
                receive: @MainActor (SSEFrame) async throws -> Void) async throws {
        var req = URLRequest(url: url("/v1/events"), timeoutInterval: 45)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        // The event stream carries every request and log line: the core gives it only to the
        // holder of the API token, like every other endpoint.
        authorize(&req)
        var (bytes, response) = try await session.bytes(for: req)
        if (response as? HTTPURLResponse)?.statusCode == 401, refreshAuthorization(&req) {
            (bytes, response) = try await session.bytes(for: req)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw authorizationError }
        guard status == 200,
              (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?
                .lowercased().hasPrefix("text/event-stream") == true else {
            throw APIError(message: "事件流不可用 (HTTP \(status))", status: status)
        }
        try Task.checkCancellation()
        try await opened()
        var parser = SSEParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            if let frame = try parser.append(byte) { try await receive(frame) }
        }
        throw APIError(message: "事件流已结束")
    }

    func ipInfo(policy: String, family: IPFamily, language: String) async throws -> PublicIPInfo {
        let path = "/v1/ip-info?policy=" + Self.escape(policy) + "&family=\(family.rawValue)&lang=" + Self.escape(language)
        return try JSONDecoder().decode(PublicIPInfo.self, from: await request("GET", path))
    }

    func mode() async throws -> String {
        let body = try JSONSerialization.jsonObject(with: await request("GET", "/v1/mode")) as? [String: Any]
        return body?["mode"] as? String ?? "rule"
    }

    func setMode(_ mode: String) async throws {
        _ = try await request("POST", "/v1/mode?set=\(Self.escape(mode))")
    }

    func globalRoute() async throws -> GlobalRoute {
        try JSONDecoder().decode(GlobalRoute.self, from: await request("GET", "/v1/global"))
    }

    func selectGlobal(_ name: String) async throws {
        _ = try await request("POST", "/v1/global?select=\(Self.escape(name))")
    }

    func traffic() async throws -> Traffic {
        try JSONDecoder().decode(Traffic.self, from: await request("GET", "/v1/traffic"))
    }

    /// Only a missing endpoint enables the overall-only compatibility history.
    func stats() async throws -> TrafficStats? {
        do {
            return try JSONDecoder().decode(TrafficStats.self, from: await request("GET", "/v1/stats"))
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    /// Older cores only report connection events in their logs.
    func connections() async throws -> [Connection]? {
        do {
            return try JSONDecoder().decode([Connection].self, from: await request("GET", "/v1/connections"))
        } catch let error as APIError where error.status == 404 {
            return nil
        }
    }

    func dns() async throws -> DNSCache {
        try JSONDecoder().decode(DNSCache.self, from: await request("GET", "/v1/dns"))
    }

    func flushDNS() async throws -> DNSFlushResult {
        try JSONDecoder().decode(DNSFlushResult.self, from: await request("POST", "/v1/dns/flush"))
    }

    func reload() async throws {
        _ = try await request("POST", "/v1/reload", timeout: 120)
    }

    /// Every rule the running core uses, in order, with the connections it decided (`GET /v1/rules`).
    func ruleHits() async throws -> [RuleHits] {
        try JSONDecoder().decode([RuleHits].self, from: await request("GET", "/v1/rules"))
    }

    func ruleSets() async throws -> [RuleSetStatus] {
        try JSONDecoder().decode([RuleSetStatus].self, from: await request("GET", "/v1/rulesets"))
    }

    struct RuleSetUpdate: Decodable { let updated: Int; let failed: [String] }
    /// Every remote rule set, or only the one with `source`.
    func updateRuleSets(source: String? = nil) async throws -> RuleSetUpdate {
        let path = source.map { "/v1/rulesets/update?source=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0) } ?? "/v1/rulesets/update"
        return try JSONDecoder().decode(RuleSetUpdate.self, from: await request("POST", path, timeout: 180))
    }

    /// One remote module downloaded now, then the profile reloaded (`POST /v1/modules/update`).
    func updateModule(name: String) async throws {
        _ = try await request("POST", "/v1/modules/update?name=" + (name.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? name), timeout: 180)
    }

    func modules() async throws -> [ModuleStatus] {
        try JSONDecoder().decode([ModuleStatus].self, from: await request("GET", "/v1/modules"))
    }

    func subscriptions() async throws -> [SubscriptionStatus] {
        try JSONDecoder().decode([SubscriptionStatus].self, from: await request("GET", "/v1/subscriptions"))
    }

    /// `name`: only that subscription is downloaded now; nil, every one.
    func updateSubscriptions(name: String? = nil) async throws {
        var path = "/v1/subscriptions/update"
        if let name, let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))) {
            path += "?name=" + encoded
        }
        _ = try await request("POST", path, timeout: 120)
    }

    /// Asks the running core for a diagnostics bundle. The core chooses the path itself
    /// (it may run as root, so a request must not decide where it writes) and returns it.
    func exportDiagnostics() async throws -> URL {
        struct BundlePath: Decodable { let path: String }
        let data = try await request("POST", "/v1/diag", timeout: 180)
        let result = try JSONDecoder().decode(BundlePath.self, from: data)
        guard result.path.hasPrefix("/") else { throw APIError(message: "诊断导出返回了无效的文件路径") }
        return URL(fileURLWithPath: result.path)
    }

    func route(_ target: String) async throws -> RouteResult {
        try JSONDecoder().decode(RouteResult.self, from: await request("GET", "/v1/route?target=\(Self.escape(target))"))
    }
}

extension URLSession {
    /// Requests to Sluice's own servers (account, reports, the shared guard list). No disk
    /// cache: `URLSession.shared` keeps one in ~/Library/Caches, and cleaners that delete that
    /// folder while the app runs corrupt it (SQLite "vnode unlinked while in use"). The guard
    /// list sends its own ETag, so nothing relies on the cache. Their replies also announce
    /// new releases (`ReleaseHint`).
    static let sluiceServers = URLSession(configuration: .ephemeral, delegate: ReleaseHintObserver(), delegateQueue: nil)
}

/// One rule as the running core counts it: its place (0-based), its text and policy, and how many
/// connections it decided since the core started (carried across reloads; previews not counted).
struct RuleHits: Decodable, Equatable {
    let index: Int
    let rule: String
    let policy: String
    let hits: UInt64

    /// Each row's count, by the row's id (its 1-based place), for the rows the running core has at
    /// that place: the profile on disk may differ from the one the core loaded.
    static func byRow(_ hits: [RuleHits], rows: [RuleRow]) -> [Int: UInt64] {
        let at = Dictionary(hits.map { ($0.index + 1, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [Int: UInt64] = [:]
        for row in rows {
            guard let hit = at[row.id], RuleView.decided(reported: hit.rule, key: row.matchKey) else { continue }
            out[row.id] = hit.hits
        }
        return out
    }
}
