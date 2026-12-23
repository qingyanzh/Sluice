import Foundation
import SystemConfiguration

/// Quotes `s` for a POSIX shell.
func shellQuote(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Runs a command and returns (status, combined output). `input` is given on its standard input:
/// what must not be read in the process list or left in a file.
func runTool(_ path: String, _ args: [String], environment: [String: String] = [:], timeout: TimeInterval? = nil, input: Data? = nil) async -> (Int32, String) {
    let cancellation = ToolCancellation()
    // The wait blocks a thread for the child's whole run, so it runs on a dispatch queue, not in
    // a task: Swift's cooperative pool is one pool about as wide as the core count, shared by
    // every priority, and tools holding its threads (a slow download, a check near its timeout)
    // stalled other tasks, a catalog refresh included (`SubscriptionRenameTests`
    // waited past its deadline).
    @Sendable func work() -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let feed = input.map { _ in Pipe() }
        if let feed { p.standardInput = feed }
        do {
            try cancellation.launch(p)
            if let feed, let input {
                // Beside the read below: a tool may answer before it has read everything. One that
                // ends early must fail the write, not end this app with SIGPIPE.
                _ = fcntl(feed.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                DispatchQueue.global(qos: .utility).async {
                    try? feed.fileHandleForWriting.write(contentsOf: input)
                    try? feed.fileHandleForWriting.close()
                }
            }
            let expiry = ToolExpiry()
            let watchdog = DispatchWorkItem {
                guard p.isRunning else { return }
                expiry.mark()
                p.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                }
            }
            if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + max(0.1, timeout), execute: watchdog) }
            defer { watchdog.cancel() }
            // Drain while the child is running; waiting for termination first can
            // deadlock once check/diagnostics output fills the pipe buffer.
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if cancellation.cancelled { return (130, "操作已取消") }
            if expiry.expired { return (124, "配置检查超时，已停止，确认订阅和规则集可访问后重试") }
            return (p.terminationStatus, String(decoding: data, as: UTF8.self))
        } catch {
            if cancellation.cancelled { return (130, "操作已取消") }
            return (Int32(-1), error.localizedDescription)
        }
    }
    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    } onCancel: {
        cancellation.cancel()
    }
}

private final class ToolCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var process: Process?
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func launch(_ process: Process) throws {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { throw CancellationError() }
        self.process = process
        try process.run()
    }
    func cancel() {
        lock.lock(); stopped = true
        let child = process
        lock.unlock()
        guard let child, child.isRunning else { return }
        child.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
        }
    }
}

private final class ToolExpiry: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func mark() { lock.lock(); value = true; lock.unlock() }
    var expired: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

enum ConfigValidation {
    static func check(binary: URL?, path: String) async -> String? {
        guard let binary else { return "找不到 Sluice 内核，重新安装应用" }
        let (status, output) = await runTool(binary.path, ["check", path], timeout: 30)
        guard status != 0 else { return nil }
        let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? "配置检查失败（退出码 \(status)）" : detail
    }
}

enum Privileged {
    /// Runs a shell command as root behind the standard macOS administrator prompt.
    /// `prompt` is what the authorization dialog says it is for.
    static func run(_ command: String, prompt: String? = nil) async throws -> String {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let reason = prompt.map { " with prompt \"\($0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\"" } ?? ""
        let script = "do shell script \"\(escaped)\"\(reason) with administrator privileges"
        let (status, out) = await runTool("/usr/bin/osascript", ["-e", script])
        if status != 0 {
            if out.contains("-128") { throw APIError(message: "Cancelled") }
            throw APIError(message: out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out
    }
}

/// Reading the system proxy after wake, a quarter second apart: it is Sluice's again (back by
/// itself), or it stays missing for two readings while macOS has a primary service (changed for
/// real), or there is no primary service yet (keep waiting: the global settings are the primary
/// service's and read empty until DHCP finishes).
struct WakeProxyWatch {
    enum Verdict: Equatable { case restored, changed, waiting }
    private var missingWithPrimary = 0
    static let confirmations = 2

    mutating func observe(sluice: Bool, primary: Bool) -> Verdict {
        if sluice { return .restored }
        missingWithPrimary = primary ? missingWithPrimary + 1 : 0
        return missingWithPrimary >= Self.confirmations ? .changed : .waiting
    }
}

enum SystemProxy {
    static let defaultHTTP = "127.0.0.1:6252"
    static let defaultSOCKS = "127.0.0.1:6253"

    struct Status: Equatable {
        var isAvailable = true
        var isSluice = false
        var hasMatchingProxy = false
        var otherAddresses: [String] = []
        var otherOwners: [String] = []

        var otherProxy: String? {
            otherAddresses.isEmpty ? nil : "其他代理 (\((otherOwners + otherAddresses).joined(separator: ", ")))"
        }
        var hasSluiceProxy: Bool { isSluice || hasMatchingProxy }
    }

    static func status(http: String?, socks: String?, coreRunning: Bool) async -> Status {
        let (code, out) = await runTool("/usr/sbin/scutil", ["--proxy"], timeout: 2)
        guard code == 0 else { return Status(isAvailable: false) }
        let initial = parseStatus(out, http: http, socks: socks)
        guard !coreRunning, initial.hasSluiceProxy else { return initial }
        var listenerOutput: [Int: String] = [:]
        let ports = Set([split(http ?? defaultHTTP)?.1, split(socks ?? defaultSOCKS)?.1].compactMap { $0 })
        await withTaskGroup(of: (Int, String).self) { group in
            for port in ports { group.addTask { (port, await ListenConflict.output(port: port)) } }
            for await (port, output) in group { listenerOutput[port] = output }
        }
        return parseStatus(out, http: http, socks: socks, coreRunning: coreRunning, listenerOutput: listenerOutput)
    }

    /// Whether macOS has a primary network service. The global proxy settings (`scutil --proxy`)
    /// are the primary service's: right after wake, until DHCP finishes, there is none and the
    /// global settings read empty although every service still has Sluice's proxy saved.
    static func hasPrimaryService() async -> Bool {
        let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
            ?? SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv6" as CFString) as? [String: Any]
        return hasPrimaryService(global)
    }

    static func hasPrimaryService(_ global: [String: Any]?) -> Bool {
        (global?["PrimaryService"] as? String).map { !$0.isEmpty } ?? false
    }

    /// Every enabled proxy must match its corresponding listener, including the host.
    static func parseStatus(_ output: String, http: String?, socks: String?, coreRunning: Bool = true,
                            listenerOutput: [Int: String] = [:]) -> Status {
        var values: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            values[line[..<colon].trimmingCharacters(in: .whitespaces)] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var enabled = 0
        var other: [String] = []
        var owners: [String] = []
        var matching = false
        for (kind, listener) in [("HTTP", http ?? defaultHTTP), ("HTTPS", http ?? defaultHTTP), ("SOCKS", socks ?? defaultSOCKS)] {
            guard values["\(kind)Enable"] == "1" else { continue }
            enabled += 1
            let host = values["\(kind)Proxy"] ?? "?"
            let port = Int(values["\(kind)Port"] ?? "")
            if let expected = split(listener), host == expected.0, port == expected.1 {
                let foreign = coreRunning ? [] : ListenConflict.parseOwners(listenerOutput[expected.1] ?? "")
                    .filter { $0.process != "sluice" }
                if foreign.isEmpty { matching = true; continue }
                for owner in foreign where !owners.contains(owner.process) { owners.append(owner.process) }
            }
            let address = "\(host.contains(":") ? "[\(host)]" : host):\(values["\(kind)Port"] ?? "?")"
            if !other.contains(address) { other.append(address) }
        }
        // A PAC file or auto-discovery wins over the manual proxies for apps that read them:
        // another program turning one on takes the system proxy as surely as rewriting it.
        // (Sluice turns both off when it takes over.)
        if values["ProxyAutoConfigEnable"] == "1" {
            let pac = "PAC " + (values["ProxyAutoConfigURLString"].flatMap { $0.isEmpty ? nil : $0 } ?? "script")
            if !other.contains(pac) { other.append(pac) }
        }
        if values["ProxyAutoDiscoveryEnable"] == "1", !other.contains("WPAD") { other.append("WPAD") }
        return Status(isSluice: enabled > 0 && other.isEmpty, hasMatchingProxy: matching, otherAddresses: other, otherOwners: owners)
    }

    /// Points (or stops pointing) every network service's HTTP, HTTPS and SOCKS proxy at Sluice.
    /// In the caller's context: it only forwards to `send`.
    nonisolated(nonsending) static func set(enabled: Bool, http: (String, Int)?, socks: (String, Int)?,
                    send: (Bool, (String, Int)?, (String, Int)?) async throws -> Void = { try await HelperClient.setSystemProxy(enabled: $0, http: $1, socks: $2) }) async throws {
        // The transaction's prepare step has established an authenticated XPC
        // connection. Committing or rolling back must not re-enter registration.
        try await send(enabled, http, socks)
    }

    /// `127.0.0.1:6252` -> ("127.0.0.1", 6252); a bare port means localhost.
    static func split(_ listen: String?) -> (String, Int)? {
        guard let listen = listen?.trimmingCharacters(in: .whitespaces) else { return nil }
        let colon = listen.lastIndex(of: ":")
        let portText = colon.map { String(listen[listen.index(after: $0)...]) } ?? listen
        guard let port = Int(portText), (1...65535).contains(port) else { return nil }
        let host = colon.map { String(listen[..<$0]) } ?? "127.0.0.1"
        let unbracketed = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return (unbracketed == "0.0.0.0" ? "127.0.0.1" : unbracketed == "::" ? "::1" : unbracketed, port)
    }
}

enum ListenConflict {
    struct Owner: Equatable {
        let process: String
        let pid: Int

        func message(port: Int) -> String { "端口 \(port) 已被 \(process)(\(pid)) 占用" }
    }

    /// Parses the standard `lsof -nP -iTCP:<port> -sTCP:LISTEN` table.
    static func parseOwners(_ output: String) -> [Owner] {
        var owners: [Owner] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, let pid = Int(fields[1]), pid > 0,
                  fields.last == "(LISTEN)" else { continue }
            let owner = Owner(process: String(fields[0]), pid: pid)
            if !owners.contains(owner) { owners.append(owner) }
        }
        return owners
    }

    static func output(port: Int) async -> String {
        let (_, output) = await runTool("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN"], timeout: 3)
        return output
    }
}

/// Line-level edits to a INI-style config, kept as text so comments survive.
enum ConfigText {
    /// Appends `line` at the end of `[section]`, creating the section if needed.
    static func insert(_ line: String, into section: String, of text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        guard let header = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[\(section)]" }) else {
            return text.trimmingCharacters(in: .newlines) + "\n\n[\(section)]\n\(line)\n"
        }
        var end = lines[(header + 1)...].firstIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") } ?? lines.count
        while end > header + 1 && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
        lines.insert(line, at: end)
        return lines.joined(separator: "\n")
    }

    /// Sets `key = value` in [General], replacing an existing line for that key.
    /// Sets `key` in [General]. The core uses the last occurrence of a key, so the value goes
    /// there and earlier duplicates are removed: one line, the one that counts.
    static func setGeneral(_ key: String, _ value: String, in text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        var section = ""
        var found: [Int] = []
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { section = line; continue }
            if section == "[General]", let eq = line.firstIndex(of: "="), line[..<eq].trimmingCharacters(in: .whitespaces) == key { found.append(i) }
        }
        guard let last = found.last else { return insert("\(key) = \(value)", into: "General", of: text) }
        lines[last] = "\(key) = \(value)"
        for index in found.dropLast().reversed() { lines.remove(at: index) }
        return lines.joined(separator: "\n")
    }

    /// Names already used in [Proxy] and [Proxy Group].
    static func names(in text: String) -> Set<String> {
        var section = ""
        var out: Set<String> = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { section = line; continue }
            if ["[Proxy]", "[Proxy Group]", "[Subscription]"].contains(section), let eq = line.firstIndex(of: "="), !line.hasPrefix("#") {
                out.insert(line[..<eq].trimmingCharacters(in: .whitespaces))
            }
        }
        return out
    }

    /// Lines of one section, without comments or blanks.
    static func lines(of section: String, in text: String) -> [String] {
        var current = ""
        var out: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") { current = String(line.dropFirst().dropLast()); continue }
            if current == section && !line.isEmpty && !line.hasPrefix("#") && !line.hasPrefix(";") { out.append(line) }
        }
        return out
    }

    /// Removes the `name = …` line from `[section]` and drops `name` from every group's
    /// member list, so nothing keeps pointing at the removed node or subscription.
    static func remove(_ name: String, from section: String, of text: String) -> String {
        let source = section == "Subscription"
        var lines = text.components(separatedBy: "\n")
        var current = ""
        var out: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") { current = String(line.dropFirst().dropLast()); out.append(raw); continue }
            if let eq = line.firstIndex(of: "="), !line.hasPrefix("#") {
                let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                if current == section && key == name { continue }
                if current == "Proxy Group" {
                    if source, var group = StructuredConfig.Group(line: line) {
                        let before = group
                        let prefix = subscriptionNodeReference(source: name, name: "")
                        group.sources.removeAll { $0 == name }
                        group.members.removeAll { $0 == name || $0.hasPrefix(prefix) }
                        if group != before {
                            if group.members.isEmpty && group.sources.isEmpty { group.members = ["REJECT"] }
                            out.append(group.serialised)
                            continue
                        }
                    }
                    let fields = raw[raw.index(after: raw.firstIndex(of: "=")!)...].split(separator: ",", omittingEmptySubsequences: false)
                    let kept = fields.filter { $0.trimmingCharacters(in: .whitespaces) != name }
                    if kept.count != fields.count {
                        out.append("\(raw[..<raw.firstIndex(of: "=")!])=" + kept.joined(separator: ","))
                        continue
                    }
                }
            }
            out.append(raw)
        }
        lines = out
        return lines.joined(separator: "\n")
    }
}
