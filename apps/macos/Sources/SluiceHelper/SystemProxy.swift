import Foundation
import SluiceHelperShared
import SystemConfiguration

/// The privileged endpoint accepts only local listeners and updates proxy preferences
/// in one transaction. Clients cannot provide a service name or preference key.
enum HelperSystemProxy {
    struct Failure: LocalizedError { let errorDescription: String? }
    struct Service {
        let id: String
        let enabled: Bool
        let configuration: [String: Any]
    }
    struct Snapshot {
        let original: [String: Any]
        let applied: [String: Any]
    }
    struct Plan {
        var updates: [String: [String: Any]]
        var snapshots: [String: Snapshot]
    }
    private static let protocolGroups = [
        ["HTTPEnable", "HTTPProxy", "HTTPPort"],
        ["HTTPSEnable", "HTTPSProxy", "HTTPSPort"],
        ["SOCKSEnable", "SOCKSProxy", "SOCKSPort"],
        ["ProxyAutoConfigEnable", "ProxyAutoConfigURLString", "ProxyAutoConfigJavaScript"],
        ["ProxyAutoDiscoveryEnable"],
        ["ExceptionsList", "ExcludeSimpleHostnames"]
    ]
    /// Local and private destinations bypass the proxy while Sluice holds it: LAN devices,
    /// printers and routers stay reachable even when the core is stopped or restarting,
    /// and their traffic never takes a detour through the kernel. The user's own
    /// exceptions are kept in front and restored as they were.
    static let localExceptions = [
        "localhost", "*.local", "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
        "169.254.0.0/16", "100.64.0.0/10", "::1", "fc00::/7", "fe80::/10"
    ]
    private static func fields(_ config: [String: Any], _ keys: [String]) -> [String: Any] {
        config.filter { keys.contains($0.key) }
    }
    private static func managed(_ config: [String: Any]) -> [String: Any] { fields(config, protocolGroups.flatMap { $0 }) }
    private static func same(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        NSDictionary(dictionary: lhs).isEqual(to: rhs)
    }
    private static func replacing(_ config: [String: Any], group: [String], from source: [String: Any]) -> [String: Any] {
        var result = config
        for key in group { result[key] = source[key] }
        return result
    }
    private static func validate(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int) throws {
        func validate(_ host: String, _ port: Int) throws {
            guard (host.isEmpty && port == 0) || (["127.0.0.1", "::1"].contains(host) && (1...65535).contains(port)) else {
                throw Failure(errorDescription: "系统代理只允许本机回环地址和有效端口")
            }
        }
        try validate(httpHost, httpPort); try validate(socksHost, socksPort)
        guard !enabled || httpPort != 0 || socksPort != 0 else { throw Failure(errorDescription: HelperReply.noProxyPort) }
    }

    static func apply(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int) throws {
        try validate(enabled: enabled, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort)
        try applyPreferences(enabled: enabled, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort)
    }

    /// Journal-only recovery: no guessed ports and no changes to unrelated proxies.
    static func restore() throws {
        try apply(enabled: false, httpHost: "", httpPort: 0, socksHost: "", socksPort: 0)
    }

    /// Preserve unrelated proxy settings and commit every enabled service together.
    /// Avoid launching 6 networksetup processes per service on every toggle.
    static func configuration(_ original: [String: Any], enabled: Bool, httpHost: String, httpPort: Int,
                              socksHost: String, socksPort: Int) -> [String: Any] {
        var config = original
        for (flag, hostKey, portKey, host, port) in [
            (kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort, httpHost, httpPort),
            (kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort, httpHost, httpPort),
            (kSCPropNetProxiesSOCKSEnable, kSCPropNetProxiesSOCKSProxy, kSCPropNetProxiesSOCKSPort, socksHost, socksPort)
        ] {
            if enabled {
                config[flag as String] = port != 0 ? 1 : 0
                if port != 0 { config[hostKey as String] = host; config[portKey as String] = port }
            } else if port != 0, !host.isEmpty, original[hostKey as String] as? String == host,
                      (original[portKey as String] as? NSNumber)?.intValue == port,
                      (original[flag as String] as? NSNumber)?.boolValue == true {
                // A pre-journal installation may have left a Sluice endpoint.
                // Without a snapshot, never disable an unrelated proxy or PAC.
                config[flag as String] = 0
            }
        }
        if enabled {
            config["ProxyAutoConfigEnable"] = 0; config["ProxyAutoDiscoveryEnable"] = 0
            let own = original["ExceptionsList"] as? [String] ?? []
            config["ExceptionsList"] = own + localExceptions.filter { !own.contains($0) }
            config["ExcludeSimpleHostnames"] = 1
        }
        return config
    }

    static func plan(services: [Service], snapshots: [String: Snapshot], enabled: Bool,
                     httpHost: String, httpPort: Int, socksHost: String, socksPort: Int) -> Plan {
        let ids = Set(services.map(\.id))
        var saved = snapshots.filter { ids.contains($0.key) }
        var updates: [String: [String: Any]] = [:]
        for service in services {
            let current = service.configuration
            var next = current
            if enabled, service.enabled {
                next = configuration(current, enabled: true, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort)
                var original: [String: Any]
                if let previous = saved[service.id] {
                    original = previous.original
                    for group in protocolGroups where !same(fields(current, group), fields(previous.applied, group)) {
                        // A deliberate new takeover can capture changes another
                        // app made since our preceding write, without rebasing
                        // unchanged groups onto Sluice's own endpoints.
                        original = replacing(original, group: group, from: current)
                    }
                } else {
                    original = managed(configuration(current, enabled: false, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort))
                }
                saved[service.id] = Snapshot(original: original, applied: managed(next))
            } else if !enabled {
                if let previous = saved.removeValue(forKey: service.id) {
                    for group in protocolGroups where same(fields(current, group), fields(previous.applied, group)) {
                        next = replacing(next, group: group, from: previous.original)
                    }
                } else if service.enabled {
                    next = configuration(current, enabled: false, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort)
                }
            }
            if !same(next, current) { updates[service.id] = next }
        }
        return Plan(updates: updates, snapshots: saved)
    }

    /// Injected boundaries exercise rollback without changing the host's network.
    static func transact(services: [Service], enabled: Bool, httpHost: String, httpPort: Int,
                         socksHost: String, socksPort: Int,
                         load: () throws -> [String: Snapshot], save: ([String: Snapshot]) throws -> Void,
                         set: (String, [String: Any]) throws -> Void, commit: () throws -> Void,
                         apply: () throws -> Void) throws {
        let before = try load()
        let next = plan(services: services, snapshots: before, enabled: enabled,
                        httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort)
        if enabled && !services.contains(where: \.enabled) { throw Failure(errorDescription: "没有可设置系统代理的网络服务") }
        // Persist the recovery journal before the first network write. A daemon
        // crash at any later point still leaves enough information to restore.
        try save(enabled ? next.snapshots : before)
        var touched: [Service] = []
        do {
            for service in services where next.updates[service.id] != nil {
                touched.append(service)
                try set(service.id, next.updates[service.id]!)
            }
            if !touched.isEmpty { try commit(); try apply() }
            if !enabled { try save(next.snapshots) }
        } catch {
            var restored = true
            for service in touched {
                do { try set(service.id, service.configuration) } catch { restored = false }
            }
            if !touched.isEmpty {
                do { try commit(); try apply() } catch { restored = false }
            }
            if restored {
                do { try save(before) } catch { restored = false }
            }
            throw Failure(errorDescription: error.localizedDescription + (restored ? "" : HelperReply.restoreFailed))
        }
    }

    /// Retry only before entering the transaction. Each attempt opens a fresh session
    /// so the successful attempt sees changes committed by the previous lock holder.
    static func lockPreferences<Preferences>(open: () throws -> Preferences, lock: (Preferences) -> Int32?,
                                             wait: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) throws -> Preferences {
        for delay in [0, 0.05, 0.1, 0.2, 0.4, 0.75, 1.0] {
            if delay > 0 { wait(delay) }
            let preferences = try open()
            guard let status = lock(preferences) else { return preferences }
            guard status == kSCStatusPrefsBusy || status == kSCStatusStale else {
                throw failure("无法锁定网络设置", status: status)
            }
        }
        throw SystemProxyPreferencesBusy()
    }

    private static func failure(_ operation: String, status: Int32 = SCError()) -> Failure {
        Failure(errorDescription: operation + ": " + String(cString: SCErrorString(status)))
    }

    private static func applyPreferences(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int) throws {
        let preferences = try lockPreferences(open: {
            guard let session = SCPreferencesCreate(nil, "Sluice" as CFString, nil) else { throw failure("无法读取网络设置") }
            return session
        }, lock: { session in
            SCPreferencesLock(session, false) ? nil : SCError()
        })
        defer { SCPreferencesUnlock(preferences) }
        guard let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] else { throw failure("无法读取网络服务") }
        var protocols: [String: SCNetworkProtocol] = [:]
        let current = services.compactMap { service -> Service? in
            guard let proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { return nil }
            guard let serviceID = SCNetworkServiceGetServiceID(service) else { return nil }
            let id = serviceID as String
            protocols[id] = proxies
            return Service(id: id, enabled: SCNetworkServiceGetEnabled(service),
                           configuration: SCNetworkProtocolGetConfiguration(proxies) as? [String: Any] ?? [:])
        }
        let store = ProxyStateStore.live
        try transact(services: current, enabled: enabled, httpHost: httpHost, httpPort: httpPort,
                     socksHost: socksHost, socksPort: socksPort, load: store.load, save: store.save,
                     set: { id, config in
                         guard let proxies = protocols[id], SCNetworkProtocolSetConfiguration(proxies, config as CFDictionary) else { throw failure("无法设置系统代理") }
                     }, commit: { guard SCPreferencesCommitChanges(preferences) else { throw failure("无法保存系统代理") } },
                     apply: { guard SCPreferencesApplyChanges(preferences) else { throw failure("无法应用系统代理") } })
    }

}
