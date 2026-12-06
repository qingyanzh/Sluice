import AppKit
import Foundation
import SwiftUI

/// The phase the pages read today (stage 2b moves them to `NetworkVerdictPresentation`).
/// While the core runs, the phase is its verdict and nothing else: layers 1–3 failing are the
/// network's problems, a failed exit is not (it is the node's). The app's own HTTP check only
/// speaks while no core runs, until stage 3 removes it.
struct NetworkHealth: Equatable {
    enum Phase { case unknown, checking, available, disconnected, unavailable, recovering }
    /// What decides the phase while the core runs. nil: no core; the app's check decides.
    enum CoreReading: Equatable {
        case path(CoreNetworkPath)
        /// A core older than the path: its `connectivity` states the link only.
        case legacy(CoreConnectivity)
        /// A core that sends no network reading at all: the system's link report.
        case silent
    }
    private(set) var phase: Phase = .unknown
    private(set) var physicalConnected: Bool?
    private(set) var failures = 0
    private(set) var core: CoreReading?

    var needsAttention: Bool { [.disconnected, .unavailable, .recovering].contains(phase) }
    var title: String {
        switch phase {
        case .disconnected: "网络已断开"
        case .unavailable: "已连接网络，但暂时无法联网"
        case .recovering: "网络已连接，正在检查联网状态"
        case .unknown, .checking: "正在检查网络"
        case .available: "网络可用"
        }
    }

    /// The system's link report (NWPath): the whole story only without a core reading.
    mutating func physicalPath(_ connected: Bool) {
        if case .path = core { return }   // the core's link layer speaks for the link
        if case .legacy = core { return }
        let wasDisconnected = physicalConnected == false
        physicalConnected = connected
        switch core {
        case .path, .legacy: return
        case .silent: phase = connected ? .available : .disconnected
        case nil:
            if !connected { phase = .disconnected; failures = 0 }
            else if wasDisconnected { phase = .recovering; failures = 0 }
        }
    }

    /// The running core's reading. The phase follows the core's verdict: the lowest failed
    /// layer; a layer still being proven after an outage keeps “recovering”.
    mutating func receive(core reading: CoreReading) {
        core = reading
        failures = 0
        let confirming: Phase = needsAttention ? .recovering : .checking
        switch reading {
        case .path(let path):
            if let link = path.report(.link), link.state != .unknown { physicalConnected = link.state == .ok }
            switch (path.verdict.state, path.verdict.layer) {
            case (.ok, _), (.failed, .exit?): phase = .available
            case (.failed, .link?): phase = .disconnected
            case (.failed, .captive?), (.failed, .internet?): phase = .unavailable
            case (.failed, nil), (.unknown, _): phase = confirming
            }
        case .legacy(let connectivity):
            switch connectivity.state {
            case "offline": physicalConnected = false; phase = .disconnected
            case "online": physicalConnected = true; phase = .available
            case "connected": physicalConnected = true; phase = confirming
            default: phase = .unknown
            }
        case .silent:
            phase = physicalConnected.map { $0 ? .available : .disconnected } ?? .unknown
        }
    }

    /// The core stopped: the app's own check decides again (until stage 3), from the link.
    mutating func coreStopped() {
        guard core != nil else { return }
        core = nil
        failures = 0
        phase = physicalConnected == false ? .disconnected : .unknown
    }

    mutating func beginCheck() {
        if core == nil, phase == .unknown { phase = .checking }
    }

    mutating func invalidateEvidence() {
        failures = 0
        if core == nil, phase == .checking { phase = .unknown }
    }

    /// The app's own check, only while no core runs. Two failed rounds, each checking
    /// independent endpoints, avoid declaring an outage because one site failed.
    mutating func receive(success: Bool) {
        guard core == nil, physicalConnected != false else { return }
        if success { phase = .available; failures = 0; return }
        failures = min(failures + 1, 2)
        if failures >= 2 { phase = .unavailable }
    }
}

/// Both physical monitors must report before an initial “disconnected”; a path
/// change on the unused interface must not mark a working connection offline.
struct PhysicalNetworkAvailability {
    private var paths: [String: Bool] = [:]
    mutating func update(_ interface: String, connected: Bool) -> Bool? {
        paths[interface] = connected
        if paths.values.contains(true) { return true }
        return paths["wifi"] != nil && paths["ethernet"] != nil ? false : nil
    }
}

enum NetworkHealthProbe {
    struct Endpoint: Sendable {
        let url: URL
        let expectsSuccessPage: Bool
    }
    static let endpoints = [
        Endpoint(url: URL(string: "https://www.gstatic.com/generate_204")!, expectsSuccessPage: false),
        Endpoint(url: URL(string: "https://cp.cloudflare.com/generate_204")!, expectsSuccessPage: false),
        Endpoint(url: URL(string: "https://www.apple.com/library/test/success.html")!, expectsSuccessPage: true),
    ]

    static func accepts(_ endpoint: Endpoint, status: Int, body: Data) -> Bool {
        if !endpoint.expectsSuccessPage { return status == 204 }
        guard status == 200, body.count <= 4096, let text = String(data: body, encoding: .utf8)?.lowercased() else { return false }
        return text.contains("<title>success</title>") && text.contains(">success<")
    }

    static func configuration(proxy: String?) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false; configuration.urlCredentialStorage = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 5
        // Explicitly use Sluice when running: another app's PAC must not divert
        // this measurement. Otherwise retain the system route (including TUN).
        if let proxy, let (host, port) = SystemProxy.split(proxy) {
            let host = ["0.0.0.0", "::", "*"].contains(host) ? "127.0.0.1" : host
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port,
                "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port,
                "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
            ]
        }
        return configuration
    }

    static func check(proxy: String?) async -> Bool {
        let session = URLSession(configuration: configuration(proxy: proxy), delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return await withTaskGroup(of: Bool.self) { group in
            for endpoint in endpoints {
                group.addTask {
                    do {
                        var request = URLRequest(url: endpoint.url)
                        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
                        let (bytes, response) = try await session.bytes(for: request)
                        guard let response = response as? HTTPURLResponse else { return false }
                        if !endpoint.expectsSuccessPage { return accepts(endpoint, status: response.statusCode, body: Data()) }
                        guard response.statusCode == 200 else { return false }
                        var body = Data()
                        for try await byte in bytes {
                            guard body.count < 4096 else { return false }
                            body.append(byte)
                        }
                        return accepts(endpoint, status: response.statusCode, body: body)
                    } catch { return false }
                }
            }
            while let success = await group.next() {
                if success { group.cancelAll(); return true }
            }
            return false
        }
    }

    /// A captive portal's redirect (and its HTML login page) is not connectivity.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
}

extension Core {
    private struct ConnectivityContext: Equatable {
        let path: String
        let generation: UUID
        let running: Bool
        let proxy: String?
        let mode: String
        let outbound: String
    }
    private var connectivityContext: ConnectivityContext {
        ConnectivityContext(path: configPath, generation: controlGeneration, running: state == .running,
                            proxy: networkHealthProxy,
                            mode: mode, outbound: currentOutboundReference)
    }

    /// Only the real app opts in. Tests and screenshot cores never start probes.
    /// While the core runs this only reads its verdict again (in case the event stream is
    /// down); the core decides when to probe. The app's own check runs only without a core.
    func startNetworkHealthMonitoring() {
        guard networkHealthEligible, networkHealthTask == nil else { return }
        networkHealthTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !networkHealthSleeping { await pollNetworkHealth() }
                do { try await Task.sleep(for: .seconds(networkHealth.needsAttention || networkHealth.failures > 0 ? 5 : 15)) }
                catch { return }
            }
        }
    }

    func pollNetworkHealth(probe: (String?) async -> Bool = { await NetworkHealthProbe.check(proxy: $0) }) async {
        if state == .running, let api { await refreshCoreNetwork(api) }
        else { await checkNetworkHealth(probe: probe) }
    }

    func stopNetworkHealthMonitoring() {
        networkHealthTask?.cancel(); networkHealthTask = nil
        networkHealthRevision = UUID()
    }

    func invalidateNetworkHealth() {
        networkHealthRevision = UUID()
        networkHealth.invalidateEvidence()
    }

    /// The network's conclusion in words, with its evidence and source: the one model every
    /// page reads (stage 2b). The core's verdict while it runs; otherwise only the link.
    var networkVerdict: NetworkVerdictPresentation {
        NetworkVerdictPresentation.make(running: state == .running, path: corePath, connectivity: coreConnectivity,
                                        link: networkHealth.physicalConnected)
    }

    /// The running core is authoritative. A failed request keeps the last reading;
    /// the epoch includes the control generation so replacement cores cannot look stale.
    func refreshCoreNetwork(_ api: APIClient) async {
        let control = controlGeneration, path = configPath
        guard let status = try? await api.status(), !Task.isCancelled,
              controlGeneration == control, configPath == path, state == .running else { return }
        receiveCoreNetwork(connectivity: status.connectivity, path: status.path)
    }

    /// A `connectivity` event: its path is applied at once; the gate fields come with the
    /// next status reading.
    func receiveCoreNetworkEvent(_ event: CoreConnectivityEvent) {
        guard let path = event.path else { return }
        receiveCoreNetwork(connectivity: coreConnectivity, path: path)
    }

    /// The core's reading. Takeover recovery and the guard's recheck follow a change of the
    /// network's generation only (design rule 6), never a layer's result: a check that starts
    /// to succeed again is not a new network.
    func receiveCoreNetwork(connectivity: CoreConnectivity?, path: CoreNetworkPath?) {
        var changed = false
        if let generation = path?.generation ?? connectivity?.generation {
            let next = CoreNetworkEpoch(control: controlGeneration, generation: generation)
            guard next.accepts(after: coreNetworkEpoch) else { return }
            changed = next.changed(from: coreNetworkEpoch)
            coreNetworkEpoch = next
        } else {
            coreNetworkEpoch = nil
        }
        coreConnectivity = connectivity
        let exitBefore = corePath?.verdict
        corePath = path
        if !networkHealthSleeping {
            let before = networkHealth, announced = networkHealthAnnounced
            networkHealth.receive(core: path.map { .path($0) } ?? connectivity.map { .legacy($0) } ?? .silent)
            publishNetworkHealthChange(from: before)
            // The network or the exit came back on the same network: the guard's exits are
            // checked again (“网络已恢复，正在重新验证守护出口” when that notice went out).
            // Never takeover recovery: that follows a new generation only.
            let networkBack = before.needsAttention && networkHealth.phase == .available
            let exitBack = exitBefore == .init(layer: .exit, state: .failed) && path?.verdict.state == .ok
            if !changed, networkBack || exitBack { networkRecovered(announce: !announced) }
        }
        if changed { networkGenerationChanged() }
    }

    /// A new network under this Mac (the core's generation): takeover recovery and the guard.
    func networkGenerationChanged() {
        if let override = networkReactionOverride { override(.newGeneration); return }
        networkEnvironmentChanged()
        networkChangedForGuard()
    }

    /// The network or the exit works again on the same network: only the guard rechecks.
    func networkRecovered(announce: Bool) {
        if let override = networkReactionOverride { override(.recovered); return }
        networkChangedForGuard(announce: announce)
    }

    func hasPrimaryNetworkService() async -> Bool {
        if state == .running, let api, let status = try? await api.status(), let primary = status.primaryService { return primary }
        return await SystemProxy.hasPrimaryService()
    }

    func physicalNetworkAvailabilityChanged(_ connected: Bool) {
        guard !networkHealthSleeping, networkHealth.physicalConnected != connected else { return }
        invalidateNetworkHealth()
        let before = networkHealth
        networkHealth.physicalPath(connected)
        publishNetworkHealthChange(from: before)
    }

    /// “重新检测”. While the core runs it asks the core to check the path again
    /// (`POST /v1/network/check`); the results come back as `connectivity` events. Without a
    /// core, the app's own check (until stage 3). Neither ever starts takeover recovery.
    func checkNetworkHealth(probe: (String?) async -> Bool = { await NetworkHealthProbe.check(proxy: $0) }) async {
        if state == .running {
            guard let api else { return }
            await requestNetworkCheck { try await api.checkNetwork() }
            return
        }
        if networkHealth.core != nil {
            let before = networkHealth
            corePath = nil; coreConnectivity = nil; coreNetworkEpoch = nil
            networkHealth.coreStopped()
            publishNetworkHealthChange(from: before)
        }
        guard !Task.isCancelled, !networkHealthSleeping, networkHealth.physicalConnected != false, !networkHealthChecking else { return }
        let context = connectivityContext, revision = networkHealthRevision
        networkHealthChecking = true
        defer { networkHealthChecking = false }
        networkHealth.beginCheck()
        let success = await probe(context.proxy)
        guard !Task.isCancelled, revision == networkHealthRevision, context == connectivityContext, !networkHealthSleeping else { return }
        let before = networkHealth
        networkHealth.receive(success: success)
        publishNetworkHealthChange(from: before)
    }

    /// Asks the core for a new check and applies the path it answers with.
    func requestNetworkCheck(_ check: () async throws -> CoreNetworkPath) async {
        guard !networkHealthChecking, !networkHealthSleeping else { return }
        let control = controlGeneration
        networkHealthChecking = true
        defer { networkHealthChecking = false }
        guard let path = try? await check(), !Task.isCancelled, controlGeneration == control else { return }
        receiveCoreNetwork(connectivity: coreConnectivity, path: path)
    }

    /// One notice per outage, and none for a network that comes back within its grace
    /// period (`NetworkNoticeGrace`): waking up, the interface takes a few seconds.
    private func publishNetworkHealthChange(from before: NetworkHealth) {
        if networkHealth.needsAttention, !before.needsAttention {
            let grace = networkNoticeGraceOverride ?? NetworkNoticeGrace.seconds(sinceWake: lastWakeAt.map { Date().timeIntervalSince($0) })
            networkNoticeTask?.cancel()
            networkNoticeTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(grace)) } catch { return }
                guard let self, self.networkHealth.needsAttention, !self.networkHealthSleeping, !self.networkHealthAnnounced else { return }
                self.networkHealthAnnounced = true
                self.events.remove([.networkOffline, .networkRestored])
                self.events.post(NoticeCatalog.networkOffline(L(self.networkHealth.title)))
            }
        } else if !networkHealth.needsAttention, before.needsAttention, networkHealth.phase == .available {
            networkNoticeTask?.cancel(); networkNoticeTask = nil
            guard networkHealthAnnounced else { return }
            networkHealthAnnounced = false
            events.remove([.networkOffline, .networkRestored])
            events.post(NoticeCatalog.networkRestored(rechecking: state == .running))
        }
    }

    /// Whether background network work (account sync, shared lists, update checks) may run
    /// now: what the core says while it runs; otherwise the physical link, and not in the
    /// first seconds after a wake.
    func networkReadyForBackground() async -> Bool {
        guard !networkHealthSleeping else { return false }
        if state == .running, let api, let connectivity = (try? await api.status())?.connectivity {
            return Self.coreAllowsBackground(connectivity)
        }
        return NetworkNoticeGrace.backgroundMayRun(sinceWake: lastWakeAt.map { Date().timeIntervalSince($0) },
                                                   physicalConnected: networkHealth.physicalConnected)
    }
}

extension Core {
    /// The core's background gate: `ready` (closed by a login page or an outage too), or
    /// `settled` from a core older than the path; never in a dark wake.
    nonisolated static func coreAllowsBackground(_ connectivity: CoreConnectivity) -> Bool {
        (connectivity.ready ?? connectivity.settled) && connectivity.darkWake != true
    }
}

/// How long a network problem lasts before it is announced, and when background work may run
/// without the core's word. Pure, for tests.
enum NetworkNoticeGrace {
    /// After a wake the interface, DHCP and the proxy sessions take seconds to come back.
    static func seconds(sinceWake: TimeInterval?) -> Double {
        if let sinceWake, sinceWake < 60 { return max(10, 30 - sinceWake) }
        return 10
    }

    static func backgroundMayRun(sinceWake: TimeInterval?, physicalConnected: Bool?) -> Bool {
        if let sinceWake, sinceWake < 10 { return false }
        return physicalConnected != false
    }
}

/// The one place background network work waits for a network that works
/// (`Core.networkReadyForBackground`). Without a core (tests, previews) it never waits.
@MainActor final class NetworkGate {
    static let shared = NetworkGate()
    weak var core: Core?

    func isReady() async -> Bool { await core?.networkReadyForBackground() ?? true }

    /// Returns once background work may run, checking every few seconds.
    func wait() async {
        while !Task.isCancelled, !(await isReady()) {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }
}

/// First reading (including a replacement core) establishes a baseline. Only the
/// same core's generation change denotes a network transition.
struct CoreNetworkEpoch: Equatable {
    let control: UUID
    let generation: UInt64
    func accepts(after previous: Self?) -> Bool {
        previous.map { $0.control != control || generation >= $0.generation } ?? true
    }
    func changed(from previous: Self?) -> Bool {
        previous.map { $0.control == control && $0.generation < generation } ?? false
    }
}
