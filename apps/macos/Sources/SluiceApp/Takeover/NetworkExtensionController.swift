import Foundation
import NetworkExtension
import SystemExtensions

@MainActor
final class NetworkExtensionController: NSObject, OSSystemExtensionRequestDelegate {
    static let shared = NetworkExtensionController()
    static let identifier = "dev.sluice.Sluice.Tunnel"
    private var manager: NETunnelProviderManager?
    private var activation: CheckedContinuation<Void, Error>?
    private var generation = UUID()
    private var statusObserver: NSObjectProtocol?
    /// `includeAllNetworks` the running tunnel was started with: macOS reads it only when the
    /// tunnel connects, so a change of strict mode or the kill switch needs a restart.
    private(set) var startedIncludeAllNetworks: Bool?
    /// Told when the tunnel's status changes outside Sluice (System Settings, another VPN,
    /// the extension ending). Called on the main actor.
    var onStatusChange: ((NEVPNStatus) -> Void)?
    var status: NEVPNStatus { manager?.connection.status ?? .invalid }
    var isConnected: Bool { manager?.connection.status == .connected || manager?.connection.status == .reasserting }

    func prepare() async throws {
        guard Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions/\(Self.identifier).systemextension").isFileURL,
              FileManager.default.fileExists(atPath: Bundle.main.bundlePath + "/Contents/Library/SystemExtensions/\(Self.identifier).systemextension") else {
            throw APIError(message: "应用内缺少 Network Extension，改用包含系统扩展的构建")
        }
        try await withCheckedThrowingContinuation { continuation in
            activation = continuation
            let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.identifier, queue: .main)
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    func adoptConnected() async throws -> Bool {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        manager = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.identifier }
        startedIncludeAllNetworks = manager?.protocolConfiguration?.includeAllNetworks
        observe(manager)
        return isConnected
    }

    private func observe(_ manager: NETunnelProviderManager?) {
        if let statusObserver { NotificationCenter.default.removeObserver(statusObserver) }
        statusObserver = nil
        guard let connection = manager?.connection else { return }
        statusObserver = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: connection, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // Only the manager in use: a stale observer's connection is not it.
                guard let self, let current = self.manager?.connection else { return }
                self.onStatusChange?(current.status)
            }
        }
    }

    /// A hot profile switch: the running extension recovers (wake, network change) from this
    /// path from now on. The next start writes the path into the tunnel's preferences again.
    func updateProfilePath(_ path: String) async throws {
        guard let manager, let session = manager.connection as? NETunnelProviderSession else { return }
        let message = try JSONSerialization.data(withJSONObject: ["configPath": path])
        let reply: Data? = try await withCheckedThrowingContinuation { continuation in
            // The reply's queue is not documented: `@Sendable`, never a main-actor closure.
            do { try session.sendProviderMessage(message) { @Sendable in continuation.resume(returning: $0) } }
            catch { continuation.resume(throwing: error) }
        }
        guard reply.map({ String(decoding: $0, as: UTF8.self) }) == "ok" else {
            throw APIError(message: "Network Extension 未确认新的配置路径")
        }
    }

    /// `includeAllNetworks` is macOS's own kill switch: while the tunnel is configured, no
    /// traffic leaves outside it, even when the extension stops or crashes (strict egress guard).
    func start(path: String, includeAllNetworks: Bool = false) async throws {
        let token = UUID(); generation = token
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        guard generation == token else { throw CancellationError() }
        let manager = managers.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.identifier } ?? NETunnelProviderManager()
        let config = NETunnelProviderProtocol()
        config.providerBundleIdentifier = Self.identifier
        config.serverAddress = "Sluice"
        config.providerConfiguration = ["configPath": path]
        config.includeAllNetworks = includeAllNetworks
        config.excludeLocalNetworks = true
        config.enforceRoutes = false
        manager.protocolConfiguration = config
        manager.localizedDescription = "Sluice Enhanced Mode"
        manager.isEnabled = true
        try await manager.saveToPreferences()
        try await manager.loadFromPreferences()
        guard generation == token else { throw CancellationError() }
        self.manager = manager
        startedIncludeAllNetworks = includeAllNetworks
        observe(manager)
        guard let session = manager.connection as? NETunnelProviderSession else { throw APIError(message: "Network Extension 会话不可用") }
        try session.startTunnel()
        let deadline = ContinuousClock.now + .seconds(50)
        while ContinuousClock.now < deadline {
            guard generation == token else { manager.connection.stopVPNTunnel(); throw CancellationError() }
            switch manager.connection.status {
            case .connected, .reasserting: return
            case .invalid: throw APIError(message: "Network Extension 配置无效")
            case .disconnected:
                try await manager.connection.fetchLastDisconnectError()
            default: break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        manager.connection.stopVPNTunnel()
        throw APIError(message: "Network Extension 启动超时")
    }

    func stop() { generation = UUID(); manager?.connection.stopVPNTunnel() }
    func waitUntilStopped() async throws {
        stop()
        let deadline = ContinuousClock.now + .seconds(15)
        while let status = manager?.connection.status, status != .disconnected && status != .invalid {
            guard ContinuousClock.now < deadline else { throw APIError(message: "Network Extension 停止超时") }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in
            let continuation = activation; activation = nil
            if result == .completed { continuation?.resume() }
            else { continuation?.resume(throwing: APIError(message: "系统扩展将在重启 macOS 后生效")) }
        }
    }
    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Task { @MainActor in let continuation = activation; activation = nil; continuation?.resume(throwing: error) }
    }
    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {}
    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }
}
