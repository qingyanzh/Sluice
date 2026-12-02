import AppKit
import Foundation
import SwiftUI

/// A connected Wi-Fi path does not prove that the internet (or the chosen proxy)
/// works. Keep link availability and bounded, routed HTTP checks separate.
struct NetworkHealth: Equatable {
    enum Phase { case unknown, checking, available, disconnected, unavailable, recovering }
    private(set) var phase: Phase = .unknown
    private(set) var physicalConnected: Bool?
    private(set) var failures = 0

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

    mutating func physicalPath(_ connected: Bool) {
        let wasDisconnected = physicalConnected == false
        physicalConnected = connected
        if !connected { phase = .disconnected; failures = 0 }
        else if wasDisconnected { phase = .recovering; failures = 0 }
    }

    mutating func beginCheck() {
        if phase == .unknown { phase = .checking }
    }

    mutating func invalidateEvidence() {
        failures = 0
        if phase == .checking { phase = .unknown }
    }

    /// Two failed rounds, each checking independent endpoints, avoid declaring an
    /// outage because one site failed. One successful check establishes recovery.
    @discardableResult mutating func receive(success: Bool) -> Bool {
        guard physicalConnected != false else { return false }
        let recovering = needsAttention
        if success { phase = .available; failures = 0; return recovering }
        failures = min(failures + 1, 2)
        if failures >= 2 { phase = .unavailable }
        return false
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
    func startNetworkHealthMonitoring() {
        guard networkHealthEligible, networkHealthTask == nil else { return }
        networkHealthTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if !networkHealthSleeping { await checkNetworkHealth() }
                do { try await Task.sleep(for: .seconds(networkHealth.needsAttention || networkHealth.failures > 0 ? 5 : 15)) }
                catch { return }
            }
        }
    }

    func stopNetworkHealthMonitoring() {
        networkHealthTask?.cancel(); networkHealthTask = nil
        networkHealthRevision = UUID()
    }

    func invalidateNetworkHealth() {
        networkHealthRevision = UUID()
        networkHealth.invalidateEvidence()
    }

    /// The running core is authoritative. A failed request keeps the last reading;
    /// the epoch includes the control generation so replacement cores cannot look stale.
    func refreshCoreNetwork(_ api: APIClient) async {
        let control = controlGeneration, path = configPath
        guard let status = try? await api.status(), !Task.isCancelled,
              controlGeneration == control, configPath == path, state == .running else { return }
        if status.connectivity == nil { coreConnectivity = nil; coreNetworkEpoch = nil }
        else { receiveCoreConnectivity(status.connectivity) }
    }

    func receiveCoreConnectivity(_ reading: CoreConnectivity?) {
        guard let reading else { return }
        let next = CoreNetworkEpoch(control: controlGeneration, generation: reading.generation)
        guard next.accepts(after: coreNetworkEpoch) else { return }
        let changed = next.changed(from: coreNetworkEpoch)
        coreNetworkEpoch = next
        coreConnectivity = reading
        if reading.state != "unknown" { physicalNetworkAvailabilityChanged(reading.state != "offline") }
        if changed {
            networkEnvironmentChanged()
            networkChangedForGuard()
        }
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

    func checkNetworkHealth(probe: (String?) async -> Bool = { await NetworkHealthProbe.check(proxy: $0) }) async {
        guard !Task.isCancelled, !networkHealthSleeping, networkHealth.physicalConnected != false, !networkHealthChecking else { return }
        let context = connectivityContext, revision = networkHealthRevision
        networkHealthChecking = true
        defer { networkHealthChecking = false }
        // While the core says the network has not settled (just woke, interface coming up),
        // a failed probe says nothing: wait for it instead of counting failures.
        if state == .running, let api {
            await refreshCoreNetwork(api)
            guard !Task.isCancelled, revision == networkHealthRevision, !networkHealthSleeping else { return }
            if let connectivity = coreConnectivity, !connectivity.settled { return }
        } else {
            coreConnectivity = nil
        }
        networkHealth.beginCheck()
        let success = await probe(context.proxy)
        guard !Task.isCancelled, revision == networkHealthRevision, context == connectivityContext, !networkHealthSleeping else { return }
        let before = networkHealth
        let recovered = networkHealth.receive(success: success)
        publishNetworkHealthChange(from: before)
        if recovered, state == .running {
            // Recheck the actual exits before their traffic can resume. This
            // never lifts the kill switch or changes a routing rule.
            networkEnvironmentChanged()
            networkChangedForGuard(announce: !networkHealthAnnounced)
        }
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
            coreConnectivity = connectivity
            return connectivity.settled && connectivity.darkWake != true
        }
        return NetworkNoticeGrace.backgroundMayRun(sinceWake: lastWakeAt.map { Date().timeIntervalSince($0) },
                                                   physicalConnected: networkHealth.physicalConnected)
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

struct NetworkHealthNotice: View {
    @Environment(Core.self) private var core
    var body: some View {
        if core.networkHealth.needsAttention {
            Notice(tone: DS.warn, icon: "wifi.exclamationmark", title: L(core.networkHealth.title),
                   detail: L("网络、认证或代理出口可能不可用，正在自动重试。守护不会因此放行直连")) {
                Button {
                    Task { await core.checkNetworkHealth() }
                } label: {
                    HStack(spacing: 6) {
                        if core.networkHealthChecking { ProgressView().controlSize(.mini) }
                        Text("重新检测")
                    }
                }.glassButton().disabled(core.networkHealthChecking || core.networkHealth.physicalConnected == false)
            }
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
