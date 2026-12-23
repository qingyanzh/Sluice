import Foundation
import Darwin
import SluiceHelperShared

/// The egress guard's kill switch: a pf anchor under `com.apple/`, which the stock
/// `/etc/pf.conf` evaluates. While it is on, TCP and UDP of every process, root and the
/// system's own accounts included, may only leave through the utun of the core this helper
/// launched, or go to local networks; anything else is refused at once. The core's own
/// connections pass by their group: the core runs as the profile's owner (`run --as-owner`)
/// with the effective group `SluiceHelperInfo.coreGroup`, which only root can give, and netops
/// creates the core's egress sockets under that group too (`privileged::serve_sockets`); the
/// group passes while the helper has confirmed it on the core netops started. It stays on
/// when the core exits or crashes and across reboots (the helper loads it again at launch)
/// until it is turned off explicitly.
///
/// The tunnel is named by interface, never by address: another app's tunnel may use the same
/// fake-IP range (198.18.0.0/15 is common), and an address rule would let it through. Which
/// utun is Sluice's comes from the core processes' own control sockets (`TunnelOwner`), is
/// kept only in memory, and is dropped the moment that core exits, so a reboot or another app
/// taking the same utun number later never inherits the exemption.
enum KillSwitch {
    static let anchor = "com.apple/250.SluiceGuard"
    static var directory: String { coreStageDirectory }
    static var stateFile: String { directory + "/kill-switch" }
    /// The running helper core as the kill switch sees it; nil while none runs (then
    /// nothing leaves). Touched only on the helper's kill-switch queue.
    nonisolated(unsafe) static var core: TunnelOwner.Core?
    static var tokenFile: String { directory + "/kill-switch.token" }
    /// The sub-anchor the core fills while the network wants a web login (`privileged::
    /// CAPTIVE_ANCHOR`): the login page's addresses and the network's DNS for mDNSResponder,
    /// written by netops from the core's verdict (the system's check passes in `rules` itself).
    /// The helper only mounts it and empties it whenever no core runs.
    static var captiveAnchor: String { anchor + "/captive" }

    /// Never blocked: loopback, private and link-local ranges, multicast and broadcast.
    static let localNetworks = [
        "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "100.64.0.0/10",
        "224.0.0.0/4", "255.255.255.255/32", "::1/128", "fe80::/10", "fc00::/7", "ff00::/8",
    ]

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// A utun interface name, as pf takes it after `on`.
    static func valid(interface name: String) -> Bool {
        guard name.hasPrefix("utun") else { return false }
        let unit = name.dropFirst(4)
        return (1...5).contains(unit.count) && unit.allSatisfy(\.isASCII) && unit.allSatisfy(\.isNumber) && (unit == "0" || !unit.hasPrefix("0"))
    }

    /// The core's group, as pf takes it after `group`: only the one no account has.
    static func valid(group: gid_t) -> Bool {
        group == SluiceHelperInfo.coreGroup && getgrgid(group) == nil
    }

    /// The system's own web-login check account (`_captiveagent`), if this Mac has it.
    static var captiveAgentID: uid_t? { getpwnam("_captiveagent").map { $0.pointee.pw_uid } }

    /// `captiveAgent`: the system's web-login check passes on 80 and 443 at all times. Passed
    /// only while the core's verdict said "web login", it was refused at the moment
    /// macOS checks, as a Wi-Fi network is joined, before the core had looked, and again right
    /// after the login: the login window never came, and macOS, never seeing the login
    /// succeed, asked for it on every join. The account sends only that check.
    static func rules(tunnel: String?, group: gid_t? = nil, captiveAgent: uid_t? = captiveAgentID) -> String {
        var pass = tunnel.flatMap { valid(interface: $0) ? "pass out quick on \($0) proto { tcp, udp } all flags any no state\n" : nil }
            ?? "# No Sluice core runs: nothing leaves through any tunnel.\n"
        if let group, valid(group: group) {
            pass += "pass out quick proto { tcp, udp } all group \(group) flags any no state\n"
        }
        if let captiveAgent, captiveAgent > 0 {
            pass += "pass out quick proto tcp to any port { 80, 443 } user \(captiveAgent) flags any no state\n"
        }
        return """
        # Sluice egress guard kill switch: every process sends TCP and UDP only through
        # Sluice's own utun, as Sluice's core, or to local networks.
        table <sluice_local> const { \(localNetworks.joined(separator: ", ")) }
        # Loopback traverses pf in both directions. Stateful SYN-only passes can
        # miss the listener's SYN-ACK and let the rule below block it.
        pass out quick on lo0 proto { tcp, udp } all flags any no state
        \(pass)pass out quick proto { tcp, udp } to <sluice_local>
        # The line above takes only a connection's first packet from here. A listener's answer to
        # one opened from the network (SSH, file sharing, this Mac's own proxy) is no such packet.
        pass out quick proto tcp to <sluice_local> flags any no state
        # A web login while it lasts (empty otherwise; see `captiveAnchor`).
        anchor "captive" all
        block return out quick proto { tcp, udp } all

        """
    }

    static var engaged: Bool { FileManager.default.fileExists(atPath: stateFile) }

    enum Verification: String { case passed, unknown, degraded, notApplicable }
    nonisolated(unsafe) private static var expectedRules: String?
    nonisolated(unsafe) private static var lastVerification: Verification?
    nonisolated(unsafe) private static var lastRepairError: String?

    static func normalized(_ text: String) -> String {
        text.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }.joined(separator: "\n")
    }

    static func normalizedTable(_ text: String) -> Set<String> {
        Set(text.split(separator: "\n").map { $0.trimmingCharacters(in:.whitespaces).lowercased() }
            .filter { !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isHexDigit || ":./".contains($0)) } }
            .map { value in
                if value.hasSuffix("/32") || value.hasSuffix("/128") { return String(value[..<value.lastIndex(of:"/")!]) }
                return value
            })
    }

    /// Only a first filter anchor with an unconditional stock wildcard/direct call
    /// proves the parent mount. Earlier filter policies cannot be guessed safe.
    static func parentMount(_ text: String) -> Bool? {
        let lines=normalized(text).split(separator:"\n").map(String.init).filter {
            $0.hasPrefix("anchor ") || $0.hasPrefix("pass ") || $0.hasPrefix("block ") || $0.hasPrefix("match ")
        }
        let mounts=[#"anchor "com.apple/*" all"#, #"anchor "\#(anchor)" all"#]
        guard let index=lines.firstIndex(where: { mounts.contains($0) }) else { return false }
        return index == 0 ? true : nil
    }

    /// `pfctl -v -s Interfaces` lists every interface and appends `(skip)` to
    /// interfaces excluded from filtering. Rule/anchor queries cannot prove this.
    /// Refuse unfamiliar or incomplete output rather than reporting enforcement.
    static func interfaceFiltering(_ text: String) -> Bool? {
        var names = Set<String>(), skipped = false
        for line in text.split(separator: "\n") {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value == "No ALTQ support in kernel" || value == "ALTQ related functions disabled" { continue }
            let parts = value.split(whereSeparator: \.isWhitespace)
            guard let first = parts.first, parts.count == 1 || (parts.count == 2 && parts[1] == "(skip)"),
                  first.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_.:-".contains($0)) }),
                  names.insert(String(first)).inserted else { return nil }
            if parts.count == 2 && first != "lo0" { skipped = true }
        }
        guard names.contains("ALL"), names.contains("lo0") else { return nil }
        return !skipped
    }

    static func verification(wanted: Bool, expected: String?, info: (Int32,String), rules: (Int32,String),
                             table: (Int32,String), root: (Int32,String), interfaces: (Int32,String)) -> Verification {
        guard wanted else { return .notApplicable }
        guard info.0 == 0, rules.0 == 0, table.0 == 0, root.0 == 0, interfaces.0 == 0 else { return .unknown }
        guard info.1.contains("Status: Enabled") else { return .degraded }
        guard let expected, !expected.isEmpty else { return .unknown }
        guard let parent=parentMount(root.1) else { return .unknown }
        guard let filtering=interfaceFiltering(interfaces.1) else { return .unknown }
        guard parent, filtering, normalized(rules.1) == expected,
              normalizedTable(table.1) == normalizedTable(localNetworks.joined(separator:"\n")) else { return .degraded }
        return .passed
    }

    static func verification() -> Verification {
        guard engaged else { expectedRules = nil; return .notApplicable }
        let info=pfctl(["-s","info"],input:nil)
        guard info.0 == 0 else { return .unknown }
        guard info.1.contains("Status: Enabled") else { return .degraded }
        let rules=pfctl(["-a",anchor,"-sr"],input:nil)
        guard rules.0 == 0 else { return .unknown }
        let table=pfctl(["-a",anchor,"-t","sluice_local","-T","show"],input:nil)
        guard table.0 == 0 else { return .unknown }
        let root=pfctl(["-sr"],input:nil)
        let interfaces=pfctl(["-v","-s","Interfaces"],input:nil)
        return verification(wanted:true,expected:expectedRules,info:info,rules:rules,table:table,root:root,interfaces:interfaces)
    }

    /// The persisted intent survives failures. Only explicit release removes it.
    /// All callers, including the timer, run on the helper's kill-switch queue.
    static func reconcile() {
        var state = verification()
        if state == .unknown || state == .degraded {
            do { try engage(); state = verification(); lastRepairError = nil }
            catch {
                if lastRepairError != error.localizedDescription {
                    lastRepairError = error.localizedDescription
                    log("kill switch self-check repair failed: \(error.localizedDescription)")
                }
            }
        }
        if lastVerification != state {
            lastVerification = state
            log("kill switch self-check: \(state.rawValue)")
        }
    }

    static func engage() throws {
        try engage(tunnel: core?.tunnel, group: core?.group, directory: directory, boot: bootIdentifier, run: pfctl)
        let actual = pfctl(["-a",anchor,"-sr"],input:nil)
        guard actual.0 == 0, !normalized(actual.1).isEmpty else {
            expectedRules = nil
            throw Failure(message: "pf rules could not be confirmed; intent retained for retry")
        }
        expectedRules = normalized(actual.1)
        guard verification() == .passed else {
            throw Failure(message: "pf enforcement could not be confirmed; protection intent retained")
        }
    }

    /// The helper core's utun or group appeared or went away: reload the rules if the switch
    /// is on.
    static func adopt(core found: TunnelOwner.Core?) {
        guard core != found else { return }
        core = found
        // A core that is gone no longer vouches for a web login in progress.
        if found == nil { clearCaptive() }
        log(found.map { "kill switch lets through tunnel \($0.tunnel ?? "none")\($0.group.map { ", group \($0)" } ?? "")" }
            ?? "kill switch core gone; nothing leaves through a tunnel")
        guard engaged else { return }
        do { try engage() } catch { log("kill switch reload failed: \(error.localizedDescription)") }
    }

    static func engage(tunnel: String?, group: gid_t? = nil, directory: String, boot: String,
                       run: ([String], String?) -> (Int32, String)) throws {
        let stateFile = directory + "/kill-switch", tokenFile = directory + "/kill-switch.token"
        try discardStaleToken(tokenFile, boot: boot)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let (loaded, loadOutput) = run(["-a", anchor, "-f", "-"],  rules(tunnel: tunnel, group: group))
        guard loaded == 0 else { throw Failure(message: "pfctl refused the kill switch rules: \(loadOutput)") }
        // `-E` counts a reference so other pf users keep pf enabled when we release ours. The
        // stored token is trusted only while pf is actually on: after a reboot, or when another
        // tool ran `pfctl -d`, the anchor would otherwise load into a pf that enforces nothing.
        let pfOn = run(["-s", "info"], nil).1.contains("Status: Enabled")
        if !pfOn { try? FileManager.default.removeItem(atPath: tokenFile) }
        if (try? String(contentsOfFile: tokenFile, encoding: .utf8)) == nil {
            let (enabled, output) = run(["-E"], nil)
            guard enabled == 0 else {
                _ = run(["-a", anchor, "-F", "rules"], nil)
                throw Failure(message: "pfctl could not enable pf: \(output)")
            }
            if let token = output.components(separatedBy: .newlines).first(where: { $0.contains("Token") })?
                .split(separator: ":").last?.trimmingCharacters(in: .whitespaces) {
                let reference = Reference(boot: boot, token: token)
                do { try JSONEncoder().encode(reference).write(to: URL(fileURLWithPath: tokenFile), options: .atomic) }
                catch { _ = run(["-X", token], nil); throw error }
            } else { throw Failure(message: "pfctl did not return a reference token") }
        }
        // Only that it is on survives: the tunnel belongs to one core run.
        try "on".write(toFile: stateFile, atomically: true, encoding: .utf8)
        log("kill switch on (tunnel \(tunnel ?? "none"))")
    }

    static func release() throws {
        clearCaptive()
        try discardStaleToken(tokenFile, boot: bootIdentifier)
        try release(stateFile: stateFile, tokenFile: tokenFile, run: { pfctl($0) })
        log("kill switch off")
    }

    /// Keep each durable record until its corresponding pf operation succeeds.
    /// Once the anchor is empty, `engaged` is false even if returning our pf
    /// reference fails; its token remains available for a later retry.
    static func release(stateFile: String, tokenFile: String,
                        run: ([String]) -> (Int32, String)) throws {
        let (flushed, output) = run(["-a", anchor, "-F", "all"])
        guard flushed == 0 else { throw Failure(message: "pfctl could not remove the kill switch: \(output)") }
        let fm = FileManager.default
        if fm.fileExists(atPath: stateFile) { try fm.removeItem(atPath: stateFile) }
        if fm.fileExists(atPath: tokenFile) {
            let raw = try Data(contentsOf: URL(fileURLWithPath: tokenFile))
            let token = (try? JSONDecoder().decode(Reference.self, from: raw))?.token
                ?? String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                let (released, output) = run(["-X", token])
                guard released == 0 else { throw Failure(message: "pfctl could not release its reference: \(output)") }
            }
            try fm.removeItem(atPath: tokenFile)
        }
    }

    /// pf forgets anchors at reboot; the helper starts at boot and loads it again.
    /// No core runs when the helper starts, so no tunnel is let through. Older helpers wrote
    /// the fake-IP range here; any content means on.
    static func restoreAtLaunch() {
        clearCaptive()
        guard engaged else { return }
        core = nil
        do { try engage() } catch { log("kill switch restore failed: \(error.localizedDescription)") }
    }

    /// Empties the web-login sub-anchor; an anchor that was never loaded is already empty.
    static func clearCaptive() {
        let (status, output) = pfctl(["-a", captiveAnchor, "-F", "rules"], input: nil)
        if status != 0, !output.contains("does not exist") { log("could not clear the web-login pass: \(output)") }
    }

    struct Reference: Codable { let boot: String; let token: String }

    static var bootIdentifier: String {
        var value = timeval(), size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0 else { return "unknown" }
        return "\(value.tv_sec):\(value.tv_usec)"
    }

    /// Drops a token from an earlier boot. A plain-text token from a helper before the boot was
    /// recorded cannot be placed in time, so it is dropped too: kept across a reboot it would
    /// make `engage` skip enabling pf, and `release` fail on a reference pf no longer knows.
    static func discardStaleToken(_ file: String, boot: String) throws {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else { return }
        if let reference = try? JSONDecoder().decode(Reference.self, from: data) {
            guard reference.boot != boot, reference.boot != "unknown", boot != "unknown" else { return }
        }
        try FileManager.default.removeItem(atPath: file)
    }

    private static func pfctl(_ arguments: [String], input: String? = nil) -> (Int32, String) {
        BoundedTool.run(executable: URL(fileURLWithPath:"/sbin/pfctl"), arguments:arguments, input:input, timeout:2)
    }
}


/// Which utun a process holds, read from its own file descriptors: a utun is a kernel-control
/// socket on `com.apple.net.utun_control`, and its unit is the interface number plus one.
/// Proves ownership instead of trusting a name the core or the app reports.
enum TunnelOwner {
    static let control = "com.apple.net.utun_control"

    /// What the kill switch lets through for the core the helper launched.
    struct Core: Equatable {
        var tunnel: String?
        /// The group of a core that runs as a user; nil for a core that runs as root.
        var group: gid_t?
    }

    /// The core behind `pid`, the process the helper started. A split core is netops (root)
    /// with one child that runs as a user in `SluiceHelperInfo.coreGroup`: its utun counts
    /// only when netops, which created it, holds the same one. Otherwise `pid` is the whole
    /// core, running as root (a root-owned profile), also in that group.
    static func core(launched pid: pid_t) -> Core {
        let own = utun(of: pid)
        guard let child = children(of: pid).first(where: { identity(of: $0)?.group == SluiceHelperInfo.coreGroup }) else {
            return Core(tunnel: own, group: identity(of: pid)?.group == SluiceHelperInfo.coreGroup ? SluiceHelperInfo.coreGroup : nil)
        }
        let held = utun(of: child)
        return Core(tunnel: held != nil && held == own ? held : nil, group: SluiceHelperInfo.coreGroup)
    }

    static func children(of pid: pid_t) -> [pid_t] {
        let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), nil, 0)
        guard bytes > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(bytes) / MemoryLayout<pid_t>.stride + 8)
        let got = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard got > 0 else { return [] }
        return pids.prefix(Int(got) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    /// The effective user and group of `pid`, as the kernel keeps them.
    static func identity(of pid: pid_t) -> (user: uid_t, group: gid_t)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (info.pbi_uid, info.pbi_gid)
    }

    static func utun(of pid: pid_t) -> String? {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return nil }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride + 8)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return nil }
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_KERN_CTL) else { continue }
            var ctl = info.psi.soi_proto.pri_kern_ctl
            let name = withUnsafeBytes(of: &ctl.kcsi_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if let interface = interface(control: name, unit: ctl.kcsi_unit) { return interface }
        }
        return nil
    }

    static func interface(control: String, unit: UInt32) -> String? {
        control == Self.control && unit >= 1 ? "utun\(unit - 1)" : nil
    }
}
