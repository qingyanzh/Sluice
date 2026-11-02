import Foundation
import SystemConfiguration

/// The privileged endpoint accepts only local listeners and updates proxy preferences
/// in one transaction. Clients cannot provide a service name or preference key.
enum HelperSystemProxy {
    struct Failure: LocalizedError { let errorDescription: String? }
    private static func validate(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int) throws {
        func validate(_ host: String, _ port: Int) throws {
            guard (host.isEmpty && port == 0) || (["127.0.0.1", "::1"].contains(host) && (1...65535).contains(port)) else {
                throw Failure(errorDescription: "系统代理只允许本机回环地址和有效端口。")
            }
        }
        try validate(httpHost, httpPort); try validate(socksHost, socksPort)
        guard !enabled || httpPort != 0 || socksPort != 0 else { throw Failure(errorDescription: "没有可用的代理监听端口。") }
    }

    static func apply(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int) throws {
        try validate(enabled: enabled, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort)
        try applyPreferences(enabled: enabled, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort)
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
            config[flag as String] = enabled && port != 0 ? 1 : 0
            if enabled && port != 0 { config[hostKey as String] = host; config[portKey as String] = port }
        }
        return config
    }

    private static func applyPreferences(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int) throws {
        func failure(_ operation: String) -> Failure {
            Failure(errorDescription: operation + ": " + String(cString: SCErrorString(SCError())))
        }
        guard let preferences = SCPreferencesCreate(nil, "Sluice" as CFString, nil) else { throw failure("无法读取网络设置") }
        guard SCPreferencesLock(preferences, false) else { throw failure("网络设置正在被其他程序修改，请稍后重试") }
        defer { SCPreferencesUnlock(preferences) }
        guard let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] else { throw failure("无法读取网络服务") }
        var originals: [(SCNetworkProtocol, [String: Any])] = []
        do {
            for service in services where SCNetworkServiceGetEnabled(service) {
                guard let proxies = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else { continue }
                let original = SCNetworkProtocolGetConfiguration(proxies) as? [String: Any] ?? [:]
                let next = configuration(original, enabled: enabled, httpHost: httpHost, httpPort: httpPort, socksHost: socksHost, socksPort: socksPort)
                originals.append((proxies, original))
                guard SCNetworkProtocolSetConfiguration(proxies, next as CFDictionary) else { throw failure("无法设置系统代理") }
            }
            guard !originals.isEmpty else { throw Failure(errorDescription: "没有可设置系统代理的网络服务。") }
            guard SCPreferencesCommitChanges(preferences) else { throw failure("无法保存系统代理") }
            guard SCPreferencesApplyChanges(preferences) else { throw failure("无法应用系统代理") }
        } catch {
            var restored = true
            for (proxies, original) in originals {
                if !SCNetworkProtocolSetConfiguration(proxies, original as CFDictionary) { restored = false }
            }
            if !originals.isEmpty {
                if !SCPreferencesCommitChanges(preferences) { restored = false }
                if !SCPreferencesApplyChanges(preferences) { restored = false }
            }
            throw Failure(errorDescription: error.localizedDescription + (restored ? "" : "；恢复原网络设置失败，请检查系统网络设置"))
        }
    }

}
