import Darwin
import Foundation
import NetworkExtension
import SluiceHelperShared

@_silgen_name("sluice_tunnel_start") private func coreStart(_ fd: Int32, _ path: UnsafePointer<CChar>, _ dns: UnsafePointer<CChar>) -> Int32
@_silgen_name("sluice_tunnel_stop") private func coreStop()
@_silgen_name("sluice_tunnel_error") private func coreError(_ buffer: UnsafeMutablePointer<CChar>, _ capacity: Int) -> Int
@_silgen_name("sluice_ipv6_reach") private func coreIPv6Reach() -> Int32

@_silgen_name("sluice_physical_dns") private func corePhysicalDNS(_ buffer: UnsafeMutablePointer<CChar>, _ capacity: Int) -> Int
@_silgen_name("sluice_network_changed") private func coreNetworkChanged() -> Int32
@_silgen_name("sluice_network_reset") private func coreNetworkReset()

/// `@unchecked Sendable` by queue confinement: the tunnel's state is touched only on `lifecycle`;
/// `descriptor` and `generation`, which the packet queues also read, are behind `lock`.
@objc(PacketTunnelProvider)
final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let lifecycle = DispatchQueue(label: "sluice.tunnel.lifecycle")
    private let input = DispatchQueue(label: "sluice.tunnel.input")
    private let output = DispatchQueue(label: "sluice.tunnel.output")
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var generation = UUID()
    private var lifecycleToken = UUID()
    private var path: String?
    private var upstream = ""
    private var sleeping = false
    private var recovery: DispatchWorkItem?
    private struct SettingsSnapshot: Equatable, Sendable { let text: String; let ipv6: Bool }
    private var settingsUpdate = NetworkSettingsUpdate<SettingsSnapshot>()
    private var maintenance: DispatchSourceTimer?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping @Sendable (Error?) -> Void) {
        lifecycle.async {
            do {
                guard let configuration = (self.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
                      let path = configuration["configPath"] as? String else { throw self.failure("Missing profile path") }
                self.path = path
                coreNetworkReset()
                _ = coreNetworkChanged()
                let token = UUID(); self.lifecycleToken = token
                let text = try String(contentsOfFile: path, encoding: .utf8)
                let settings = try TunnelSettings(text: text)
                // Save the physical DNS before installing the tunnel's fake DNS.
                self.upstream = settings.dnsServers.isEmpty ? self.systemDNS() : settings.dnsServers.joined(separator: ",")
                guard !self.upstream.isEmpty else { throw self.failure("No upstream DNS is available") }
                self.settingsUpdate.reset()
                let snapshot = SettingsSnapshot(text: text, ipv6: settings.allowsIPv6 && coreIPv6Reach() != 0)
                guard let request = self.settingsUpdate.begin(snapshot) else { throw self.failure("Tunnel settings already pending") }
                self.setTunnelNetworkSettings(settings.networkSettings(ipv6: snapshot.ipv6)) { error in
                    self.lifecycle.async {
                        do {
                            guard self.lifecycleToken == token else { completionHandler(self.failure("Tunnel startup cancelled")); return }
                            guard self.settingsUpdate.complete(request, succeeded: error == nil) else { throw self.failure("Tunnel settings superseded") }
                            if let error { throw error }
                            try self.startCore(path: path)
                            self.startMaintenance()
                            completionHandler(nil)
                        } catch { self.closeCore(); completionHandler(error) }
                    }
                }
            } catch { completionHandler(error) }
        }
    }

    private func startCore(path: String) throws {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw failure("Cannot create packet bridge") }
        var noSignal: Int32 = 1
        for socket in sockets {
            guard setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                sockets.forEach { Darwin.close($0) }
                throw failure("Cannot configure packet bridge")
            }
        }
        let result = path.withCString { path in upstream.withCString { coreStart(sockets[1], path, $0) } }
        guard result == 0 else {
            Darwin.close(sockets[0])
            var message = [CChar](repeating: 0, count: 4096)
            _ = coreError(&message, message.count)
            throw failure(Self.text(message))
        }
        lock.lock(); descriptor = sockets[0]; generation = UUID(); let token = generation; lock.unlock()
        readPackets(token)
        let bridge = sockets[0]
        output.async { self.readCore(bridge, token: token) }
    }

    private func current(_ token: UUID) -> Int32? {
        lock.lock(); defer { lock.unlock() }
        return generation == token && descriptor >= 0 ? descriptor : nil
    }

    private func readPackets(_ token: UUID) {
        guard current(token) != nil else { return }
        packetFlow.readPackets { packets, _ in
            self.input.async {
                guard let descriptor = self.current(token) else { return }
                for packet in packets {
                    var count = UInt32(packet.count).bigEndian
                    let frame = withUnsafeBytes(of: &count) { Data($0) } + packet
                    let ok = frame.withUnsafeBytes { bytes -> Bool in
                        var offset = 0
                        while offset < bytes.count {
                            let count = Darwin.send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                            if count < 0 && errno == EINTR { continue }
                            guard count > 0 else { return false }; offset += count
                        }
                        return true
                    }
                    if !ok { self.cancelTunnelWithError(self.failure("Packet bridge write failed")); return }
                }
                self.readPackets(token)
            }
        }
    }

    private func readCore(_ descriptor: Int32, token: UUID) {
        func exact(_ count: Int) -> Data? {
            var data = Data(count: count)
            let ok = data.withUnsafeMutableBytes { bytes -> Bool in
                var offset = 0
                while offset < count {
                    let size = Darwin.recv(descriptor, bytes.baseAddress!.advanced(by: offset), count - offset, 0)
                    if size < 0 && errno == EINTR { continue }
                    guard size > 0 else { return false }; offset += size
                }
                return true
            }
            return ok ? data : nil
        }
        while current(token) != nil {
            guard let head = exact(4) else { break }
            let count = head.reduce(0) { ($0 << 8) | Int($1) }
            guard (20...65535).contains(count), let packet = exact(count), let first = packet.first else { break }
            let family = first >> 4 == 6 ? AF_INET6 : AF_INET
            guard packetFlow.writePackets([packet], withProtocols: [NSNumber(value: family)]) else { break }
        }
        if current(token) != nil { cancelTunnelWithError(failure("Packet bridge closed")) }
    }

    private func closeCore() {
        lock.lock(); let old = descriptor; descriptor = -1; generation = UUID(); lock.unlock()
        if old >= 0 { Darwin.shutdown(old, SHUT_RDWR) }
        coreStop()
        // Synchronize readers/writers before allowing the descriptor number to be reused.
        input.sync {}; output.sync {}
        if old >= 0 { Darwin.close(old) }
    }

    private func scheduleRecovery() {
        lifecycle.async { [self] in
            self.recovery?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.sleeping, let path = self.path else { return }
                self.reasserting = true
                self.closeCore()
                do {
                    let settings = try TunnelSettings(text: String(contentsOfFile: path, encoding: .utf8))
                    let dns = settings.dnsServers.isEmpty ? self.systemDNS() : settings.dnsServers.joined(separator: ",")
                    if !dns.isEmpty { self.upstream = dns }
                    try self.startCore(path: path); self.reasserting = false
                    self.followIPv6()
                }
                catch { self.cancelTunnelWithError(error) }
            }
            self.recovery = item
            self.lifecycle.asyncAfter(deadline: .now() + 3, execute: item)
        }
    }

    /// The app's hot profile switch: the core already runs the new profile, and recovery
    /// (wake, network change) must start it from that one, not the path the tunnel began with.
    override func handleAppMessage(_ messageData: Data, completionHandler: (@Sendable (Data?) -> Void)?) {
        guard let message = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any],
              let path = message["configPath"] as? String, path.hasPrefix("/") else { completionHandler?(nil); return }
        lifecycle.async {
            guard self.path != nil else { completionHandler?(nil); return }
            self.path = path
            self.followIPv6()
            completionHandler?(Data("ok".utf8))
        }
    }

    override func sleep(completionHandler: @escaping @Sendable () -> Void) {
        lifecycle.async { self.sleeping = true; self.recovery?.cancel(); self.closeCore(); completionHandler() }
    }
    override func wake() { lifecycle.async { self.sleeping = false; self.scheduleRecovery() } }
    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void) {
        lifecycle.async { self.lifecycleToken = UUID(); self.maintenance?.cancel(); self.maintenance = nil; self.settingsUpdate.reset(); coreNetworkReset(); self.recovery?.cancel(); self.path = nil; self.closeCore(); completionHandler() }
    }
    private func failure(_ message: String) -> NSError { NSError(domain: "dev.sluice.tunnel", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    private func startMaintenance() {
        maintenance?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: lifecycle)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in
            guard let self, !self.sleeping else { return }
            self.followIPv6()
            if coreNetworkChanged() != 0 { self.scheduleRecovery() }
        }
        maintenance = timer
        timer.resume()
    }

    /// Apply serially and acknowledge only success. A failed update keeps the prior applied
    /// value, so the periodic maintenance retries even without another path notification.
    private func followIPv6() {
        guard !sleeping, let path, let text = try? String(contentsOfFile: path, encoding: .utf8),
              let settings = try? TunnelSettings(text: text) else { return }
        let snapshot = SettingsSnapshot(text: text, ipv6: settings.allowsIPv6 && coreIPv6Reach() != 0)
        guard let request = settingsUpdate.begin(snapshot) else { return }
        let token = lifecycleToken
        setTunnelNetworkSettings(settings.networkSettings(ipv6: snapshot.ipv6)) { error in
            self.lifecycle.async {
                guard self.lifecycleToken == token,
                      self.settingsUpdate.complete(request, succeeded: error == nil) else { return }
                if let error { NSLog("Sluice tunnel: IPv6 settings failed; retaining protection and retrying: %@", error.localizedDescription) }
                else { self.followIPv6() } // A profile or path may have changed while applying.
            }
        }
    }
    /// The text of a NUL-terminated C buffer.
    private static func text(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    private func systemDNS() -> String {
        // Bounded complete list; Rust owns physical service and tunnel identification.
        var buffer = [CChar](repeating: 0, count: 8192)
        let size = corePhysicalDNS(&buffer, buffer.count)
        guard size < buffer.count else { return "" }
        return Self.text(buffer)
    }
}
