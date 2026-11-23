import Foundation
import Darwin

/// The egress guard's kill switch: a pf anchor under `com.apple/`, which the stock
/// `/etc/pf.conf` evaluates. While it is on, TCP and UDP of user processes (uid >= 501) may
/// only leave from Sluice's tunnel address or go to local networks; anything else is refused
/// at once. The core runs as root and system daemons are below 501, so Sluice's own
/// connections and the system keep working. It stays on when the core exits or crashes and
/// across reboots (the helper loads it again at launch) until it is turned off explicitly.
enum KillSwitch {
    static let anchor = "com.apple/250.SluiceGuard"
    static var directory: String { coreStageDirectory }
    static var stateFile: String { directory + "/kill-switch" }
    static var tokenFile: String { directory + "/kill-switch.token" }

    /// Never blocked: loopback, private and link-local ranges, multicast and broadcast.
    static let localNetworks = [
        "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "100.64.0.0/10",
        "224.0.0.0/4", "255.255.255.255/32", "::1/128", "fe80::/10", "fc00::/7", "ff00::/8",
    ]

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The tunnel's source: an IPv4 CIDR with a prefix of at least /8 (the fake-IP range).
    static func valid(_ source: String) -> Bool {
        let parts = source.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]), (8...32).contains(prefix) else { return false }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { UInt8($0) != nil && !$0.isEmpty && ($0 == "0" || !$0.hasPrefix("0")) }
    }

    static func rules(tunnelSource source: String) -> String {
        """
        # Sluice egress guard kill switch: user processes send TCP and UDP only through
        # Sluice's tunnel (source \(source)) or to local networks.
        table <sluice_local> const { \(localNetworks.joined(separator: ", ")) }
        # Loopback traverses pf in both directions. Stateful SYN-only passes can
        # miss the listener's SYN-ACK and let the user rule below block it.
        pass out quick on lo0 proto { tcp, udp } all flags any no state
        pass out quick proto { tcp, udp } from \(source) to any
        pass out quick proto { tcp, udp } to <sluice_local>
        block return out quick proto { tcp, udp } user >= 501

        """
    }

    static var engaged: Bool { FileManager.default.fileExists(atPath: stateFile) }

    static func engage(tunnelSource source: String) throws {
        try engage(tunnelSource: source, directory: directory, boot: bootIdentifier, run: pfctl)
    }

    static func engage(tunnelSource source: String, directory: String, boot: String,
                       run: ([String], String?) -> (Int32, String)) throws {
        let stateFile = directory + "/kill-switch", tokenFile = directory + "/kill-switch.token"
        try discardStaleToken(tokenFile, boot: boot)
        guard valid(source) else { throw Failure(message: "invalid tunnel source \(source)") }
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let (loaded, loadOutput) = run(["-a", anchor, "-f", "-"],  rules(tunnelSource: source))
        guard loaded == 0 else { throw Failure(message: "pfctl refused the kill switch rules: \(loadOutput)") }
        // `-E` counts a reference so other pf users keep pf enabled when we release ours.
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
        try source.write(toFile: stateFile, atomically: true, encoding: .utf8)
        log("kill switch on (tunnel \(source))")
    }

    static func release() throws {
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
    static func restoreAtLaunch() {
        guard let source = try? String(contentsOfFile: stateFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        do { try engage(tunnelSource: source) } catch { log("kill switch restore failed: \(error.localizedDescription)") }
    }

    struct Reference: Codable { let boot: String; let token: String }

    static var bootIdentifier: String {
        var value = timeval(), size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &value, &size, nil, 0) == 0 else { return "unknown" }
        return "\(value.tv_sec):\(value.tv_usec)"
    }

    static func discardStaleToken(_ file: String, boot: String) throws {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)),
              let reference = try? JSONDecoder().decode(Reference.self, from: data),
              reference.boot != boot, reference.boot != "unknown", boot != "unknown" else { return }
        try FileManager.default.removeItem(atPath: file)
    }

    private static func pfctl(_ arguments: [String], input: String? = nil) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
        p.arguments = arguments
        let output = Pipe(), stdin = Pipe()
        p.standardOutput = output
        p.standardError = output
        if input != nil { p.standardInput = stdin }
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        if let input {
            stdin.fileHandleForWriting.write(Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
