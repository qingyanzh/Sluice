import Darwin
import Foundation

/// Connected sockets of the programs this user runs, read with libproc. The core's
/// whole-Mac sweep (`Guard::sweep`) reads them itself, except inside the system extension's
/// sandbox, where it sees only its own; then the app sends this list to `/v1/guard/flows`.
enum SocketFlows {
    struct Flow: Encodable, Equatable {
        let udp: Bool
        let local: String
        let remote: String
        let pid: Int32
        let path: String?
    }

    nonisolated static func collect() -> [Flow] {
        var flows: [Flow] = []
        for pid in pids() {
            var path: String?
            var pathRead = false
            for fd in socketDescriptors(pid) {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { continue }
                guard let flow = flow(info.psi, pid: pid) else { continue }
                if !pathRead { path = executable(pid); pathRead = true }
                flows.append(Flow(udp: flow.udp, local: flow.local, remote: flow.remote, pid: pid, path: path))
            }
        }
        return flows
    }

    /// One socket's ends, when it is TCP or UDP connected to a peer.
    nonisolated static func flow(_ s: socket_info, pid: Int32) -> (udp: Bool, local: String, remote: String)? {
        guard s.soi_family == AF_INET || s.soi_family == AF_INET6 else { return nil }
        let udp: Bool
        let ini: in_sockinfo
        switch (s.soi_kind, s.soi_protocol) {
        case (Int32(SOCKINFO_TCP), IPPROTO_TCP):
            // Connecting or connected only (SYN_SENT, SYN_RECEIVED, ESTABLISHED), as in the core's
            // `process::tcp_carries_traffic`: a closing socket still names its peer, and would
            // count as a leak once Sluice has ended that connection.
            guard (2...4).contains(s.soi_proto.pri_tcp.tcpsi_state) else { return nil }
            udp = false; ini = s.soi_proto.pri_tcp.tcpsi_ini
        case (Int32(SOCKINFO_IN), IPPROTO_UDP): udp = true; ini = s.soi_proto.pri_in
        default: return nil
        }
        // Ports are ints holding a network-order u16.
        let rport = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
        let lport = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
        guard rport != 0 else { return nil }
        let v4 = ini.insi_vflag & UInt8(INI_IPV4) != 0
        guard let remote = address(ini.insi_faddr, v4: v4), let local = address(ini.insi_laddr, v4: v4) else { return nil }
        guard remote != "0.0.0.0", remote != "::" else { return nil }
        let join = { (ip: String, port: UInt16) in ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)" }
        return (udp, join(local, lport), join(remote, rport))
    }

    /// An `in4in6_addr` (twelve padding bytes, then IPv4) or `in6_addr`, as text.
    private nonisolated static func address<T>(_ value: T, v4: Bool) -> String? {
        withUnsafeBytes(of: value) { raw -> String? in
            guard raw.count >= 16, let base = raw.baseAddress else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            // Ninety-six zero bits before an address other than `::` and `::1`: IPv4 held in the
            // old IPv4-compatible form (WPS's sockets, half-open ones).
            let bytes = Array(raw.prefix(16))
            let compatible = bytes.prefix(12).allSatisfy { $0 == 0 } && bytes.suffix(4).contains { $0 != 0 } && bytes.suffix(4) != [0, 0, 0, 1]
            let done = v4 || compatible ? inet_ntop(AF_INET, base + 12, &buffer, socklen_t(buffer.count))
                                        : inet_ntop(AF_INET6, base, &buffer, socklen_t(buffer.count))
            return done == nil ? nil : String(cString: buffer)
        }
    }

    private nonisolated static func pids() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return Array(pids.prefix(Int(max(0, got)))).filter { $0 > 0 }
    }

    private nonisolated static func socketDescriptors(_ pid: Int32) -> [Int32] {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return [] }
        return fds.prefix(Int(got) / stride).filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }.map(\.proc_fd)
    }

    private nonisolated static func executable(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}

/// Sends `SocketFlows` to the core every few seconds while it cannot see them itself (it runs
/// inside the system extension, or its last sweep saw no program but its own).
@MainActor final class GuardFlowFeed {
    static let shared = GuardFlowFeed()
    static let interval: Duration = .seconds(4)
    private var task: Task<Void, Never>?
    private weak var core: Core?

    func start(core: Core) {
        self.core = core
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.interval)
                await self?.feed()
            }
        }
    }

    /// Whether the core needs the app's view: it says it sees no other program, or it runs in
    /// the system extension (whose sandbox hides them) and has not said otherwise yet.
    nonisolated static func needed(networkExtension: Bool, monitor: GuardStatus.Monitor?) -> Bool {
        // The core's own look decides (`own_processes`): while it sees other programs it needs
        // nothing from here, however the last sweep was fed.
        if let own = monitor?.ownProcesses { return own <= 1 }
        // A core that does not say: as before.
        if monitor?.fed == true { return networkExtension }
        if let monitor, monitor.processes != nil { return !monitor.seesOthers }
        return networkExtension
    }

    private func feed() async {
        guard let core, core.state == .running, !core.guardSettings.entries.isEmpty, let api = core.api,
              Self.needed(networkExtension: core.networkExtensionUsed, monitor: EgressGuardState.shared.status?.monitor) else { return }
        let path = core.configPath, generation = core.controlGeneration
        let flows = await Task.detached(priority: .utility) { SocketFlows.collect() }.value
        guard core.acceptsControlReply(path: path, generation: generation) else { return }
        guard let body = try? JSONEncoder().encode(["flows": flows]) else { return }
        _ = try? await api.requestData("POST", "/v1/guard/flows", body: body)
    }
}
