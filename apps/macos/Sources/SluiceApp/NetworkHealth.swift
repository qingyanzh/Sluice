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
            networkChangedForGuard()
        }
    }

    private func publishNetworkHealthChange(from before: NetworkHealth) {
        if networkHealth.needsAttention, !before.needsAttention {
            events.remove(keysWithPrefix: "network.connectivity")
            events.post(.warning, title: L(networkHealth.title), hint: L("正在自动重新检测，未验证的守护连接继续暂停"), key: "network.connectivity")
        } else if !networkHealth.needsAttention, before.needsAttention, networkHealth.phase == .available {
            events.remove(keysWithPrefix: "network.connectivity")
            events.post(.info, title: L("网络已恢复"), hint: state == .running ? L("正在重新验证守护出口") : nil, key: "network.connectivity")
        }
    }
}

struct NetworkHealthNotice: View {
    @EnvironmentObject private var core: Core
    var body: some View {
        if core.networkHealth.needsAttention {
            Notice(tone: DS.warn, icon: "wifi.exclamationmark", title: L(core.networkHealth.title),
                   detail: L("网络、认证或代理出口可能不可用，正在自动重试；守护不会因此放行直连")) {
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
