import Foundation
import Security
import SluiceHelperShared

// Privileged helper: a launchd daemon (registered by the app with SMAppService) that runs the
// Rust core as root for enhanced mode. See docs/helper.md for the security model.
//
//   SluiceHelper                 run as the daemon (launchd starts it this way)
//   SluiceHelper client <cmd>    talk to a running daemon: hello | status | start <config> | stop

/// Directory holding this executable (Contents/MacOS inside the app bundle).
let selfDir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
let env = ProcessInfo.processInfo.environment

/// The core binary: fixed by the daemon, never chosen by the caller.
let coreBinary = env["SLUICE_HELPER_CORE"]
    ?? selfDir.deletingLastPathComponent().appendingPathComponent("Resources/sluice").path
/// The only executable allowed to connect when the bundle isn't Developer ID signed.
let allowedClient = env["SLUICE_HELPER_CLIENT"] ?? selfDir.appendingPathComponent("Sluice").path

/// Where the core's output goes; overridable only through the daemon's own plist.
let coreLog = env["SLUICE_HELPER_LOG"] ?? SluiceHelperInfo.logPath
/// Configured by launchd's plist, never by an XPC caller.
let coreStageDirectory = env["SLUICE_HELPER_STAGE_DIR"] ?? "/Library/Application Support/Sluice/Helper"

func log(_ s: String) { FileHandle.standardError.write("SluiceHelper: \(s)\n".data(using: .utf8)!) }

/// Team ID this helper is signed with, nil for ad-hoc/unsigned builds.
func ownTeamID() -> String? {
    var code: SecCode?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
    var staticCode: SecStaticCode?
    guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any] else { return nil }
    return dict[kSecCodeInfoTeamIdentifier as String] as? String
}

func executablePath(of pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
    return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
}

/// The Rust core writes this file before pointing every network service's DNS at the
/// fake-IP resolver (see `sysnet::DNS_BACKUP`). If the core is killed before its
/// `SystemGuard` restores DNS, the settings stay pointed at a dead resolver and the
/// Mac loses name resolution. The helper is root, so it can finish that job here.
private let coreDNSBackup = "/var/tmp/sluice-dns-backup"

/// Restores DNS from the core's backup when the core itself didn't (crash, SIGKILL).
/// Kept idempotent: a normal core exit already removed the file, so this is a no-op.
@discardableResult
func restoreStaleDNS() -> Bool { restoreDNSBackup(at: coreDNSBackup, set: setDNSServers) }

private func safeDNSFile(_ fd: Int32) -> Bool {
    var value = stat()
    return fstat(fd, &value) == 0 && value.st_mode & S_IFMT == S_IFREG
        && value.st_uid == geteuid() && value.st_mode & 0o022 == 0 && value.st_nlink == 1
}

private func readDNSJournal(at path: String) throws -> Data? {
    let dnsJournalLimit = 1024 * 1024
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if fd < 0 {
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var value = stat()
    guard safeDNSFile(fd), fstat(fd, &value) == 0, value.st_size <= dnsJournalLimit else {
        throw CocoaError(.fileReadNoPermission)
    }
    var data = Data()
    while let bytes = try handle.read(upToCount: min(64 * 1024, dnsJournalLimit + 1 - data.count)), !bytes.isEmpty {
        data.append(bytes)
        guard data.count <= dnsJournalLimit else { throw CocoaError(.fileReadTooLarge) }
    }
    return data
}

/// This lock file is permanent: unlinking it would create two independent locks.
/// Both the lock and journal must belong to this effective user (root in production).
func restoreDNSBackup(at path: String, set: (String, [String]) -> Bool) -> Bool {
    let fd = open(path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    guard safeDNSFile(fd), flock(fd, LOCK_EX | LOCK_NB) == 0 else { return false }
    defer { flock(fd, LOCK_UN) }
    do {
        guard let snapshot = try readDNSJournal(at: path) else { return true }
        guard let text = String(data: snapshot, encoding: .utf8) else { return false }
        let entries = parseDNSBackup(text)
        guard text.isEmpty || !entries.isEmpty else { return false }
        var allOK = true
        for (service, servers) in entries {
            if !set(service, servers) { allOK = false }
        }
        // Recheck through the same no-follow/owner boundary before removing this generation.
        guard allOK, try readDNSJournal(at: path) == snapshot else {
            log("restoring DNS failed or backup changed; keeping \(path)")
            return false
        }
        try FileManager.default.removeItem(atPath: path)
        return true
    } catch { return false }
}

/// The core's backup is `service<TAB>dns1<TAB>dns2…` per line. Empty DNS lists mean
/// "back to automatic" and are restored with `networksetup … Empty`.
func parseDNSBackup(_ text: String) -> [(service: String, servers: [String])] {
    text.split(separator: "\n").compactMap { line in
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard let service = fields.first, !service.isEmpty else { return nil }
        return (service, Array(fields.dropFirst().filter { !$0.isEmpty }))
    }
}

private func setDNSServers(service: String, servers: [String]) -> Bool {
    var args = ["-setdnsservers", service]
    if servers.isEmpty { args.append("Empty") } else { args.append(contentsOf: servers) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do {
        try p.run()
        let deadline = ContinuousClock.now + .seconds(2)
        while p.isRunning && ContinuousClock.now < deadline { usleep(10_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit(); return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    } catch { return false }
}

/// Confined to the pipe's reader. At most two files of `limit` bytes, including
/// during a single run; reopening checks inode identity so external cleanup heals
/// on the next write. Opening never follows a planted file or directory symlink.
///
/// Rotation is by size only. A new run appends to the current file after a marker line, so
/// the core restarts that network changes and profile switches cause do not push earlier runs
/// out of a diagnostics bundle: the two files always hold the latest `2 × limit` bytes.
final class RotatingCoreLog {
    let path: String
    let previousPath: String
    let limit: Int
    private var handle: FileHandle?
    private var size = 0

    init(path: String, limit: Int = 10 * 1024 * 1024, runMarker: String? = nil) throws {
        precondition(limit > 0)
        self.path = path
        self.previousPath = URL(fileURLWithPath: path).deletingPathExtension().appendingPathExtension("previous.log").path
        self.limit = limit
        try ensureDirectory()
        var st = stat()
        if lstat(path, &st) == 0, st.st_size >= limit { try rotate() }
        try reopenIfNeeded()
        if let runMarker { try write(Data(((size > 0 ? "\n" : "") + runMarker + "\n").utf8)) }
    }

    deinit { try? handle?.close() }

    private func ensureDirectory() throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        var st = stat()
        guard lstat(directory, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              st.st_uid == geteuid(), st.st_mode & 0o022 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private func rotate() throws {
        try? handle?.close(); handle = nil
        if rename(path, previousPath) != 0, errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // A previous installation may have produced an unbounded log. Keep only
        // a bounded prefix when adopting it so the budget applies immediately.
        let fd = open(previousPath, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 {
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_uid == geteuid(), st.st_nlink == 1 else { throw CocoaError(.fileWriteNoPermission) }
            if st.st_size > limit, ftruncate(fd, off_t(limit)) != 0 { throw POSIXError(.EIO) }
        }
        size = 0
    }

    private func reopenIfNeeded() throws {
        var named = stat(), opened = stat()
        if let handle, lstat(path, &named) == 0,
           fstat(handle.fileDescriptor, &opened) == 0,
           named.st_dev == opened.st_dev, named.st_ino == opened.st_ino {
            size = Int(opened.st_size)
            return
        }
        try? handle?.close(); handle = nil
        try ensureDirectory()
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              opened.st_uid == geteuid(), opened.st_nlink == 1 else {
            close(fd); throw CocoaError(.fileWriteNoPermission)
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        size = Int(opened.st_size)
    }

    func write(_ data: Data) throws {
        var offset = 0
        do {
            while offset < data.count {
                try reopenIfNeeded()
                if size >= limit { try rotate(); try reopenIfNeeded() }
                let count = min(data.count - offset, limit - size)
                try handle?.write(contentsOf: data.subdata(in: offset..<(offset + count)))
                size += count; offset += count
            }
        } catch {
            try? handle?.close(); handle = nil
            throw error
        }
    }
}

/// Hands over whatever a pipe holds as soon as it arrives, until EOF. `FileHandle.read(upToCount:)`
/// waits for the full count on a pipe, which held up to that much of the core's log back from
/// the file (and from diagnostics bundles) for as long as the core kept running.
func drainPipe(_ handle: FileHandle, chunk: Int = 64 * 1024, into consume: (Data) throws -> Void) throws {
    var buffer = [UInt8](repeating: 0, count: chunk)
    while true {
        let count = buffer.withUnsafeMutableBytes { read(handle.fileDescriptor, $0.baseAddress, chunk) }
        if count > 0 { try consume(Data(buffer[0..<count])); continue }
        if count == 0 { return }
        if errno == EINTR { continue }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

// MARK: daemon

final class CoreRunner: NSObject {
    private let queue = DispatchQueue(label: "core")
    private let proxyQueue = DispatchQueue(label: "system-proxy")
    private lazy var proxyLease: ProxyLease = {
        let lease = ProxyLease(watch: { [unowned self] pid, onExit in
            guard let watch = ProcessWatch(pid: pid, queue: self.proxyQueue, onExit: onExit) else { return nil }
            return { watch.cancel() }
        }, restore: {
            try HelperSystemProxy.restore()
        }, schedule: { [unowned self] delay, action in
            self.proxyQueue.asyncAfter(deadline: .now() + delay, execute: action)
        }, report: log)
        lease.coreRunning = { [unowned self] in self.isCoreAlive() }
        return lease
    }()
    private var process: Process?
    /// Whether `process` runs, for the proxy queue (which must not wait on `queue`).
    private let coreAlive = NSLock()
    private var coreAliveValue = false
    private func setCoreAlive(_ alive: Bool) { coreAlive.lock(); coreAliveValue = alive; coreAlive.unlock() }
    private func isCoreAlive() -> Bool { coreAlive.lock(); defer { coreAlive.unlock() }; return coreAliveValue }
    private var outputDrain: DispatchGroup?
    private let recoverDNS: () -> Bool
    private var dnsRetry: DispatchWorkItem?
    private var dnsRecoveryPending = false
    private var dnsRetryDelay: TimeInterval = 1

    /// Recovery survives clearing process ownership and retries independently,
    /// backing off from 1 s to 60 s while it keeps failing.
    @discardableResult private func attemptDNSRecovery(retrying: Bool = false) -> Bool {
        dnsRetry?.cancel(); dnsRetry = nil
        if !retrying { dnsRetryDelay = 1 }
        dnsRecoveryPending = !recoverDNS()
        if !dnsRecoveryPending { dnsRetryDelay = 1; return true }
        let retry = DispatchWorkItem { [weak self] in
            guard let self, self.process?.isRunning != true else { return }
            self.attemptDNSRecovery(retrying: true)
        }
        dnsRetry = retry
        queue.asyncAfter(deadline: .now() + dnsRetryDelay, execute: retry)
        dnsRetryDelay = min(dnsRetryDelay * 2, 60)
        return false
    }
    private var appWatch: ProcessWatch?
    private var owner: UUID?
    private var stopReplies: [(String?) -> Void] = []

    override convenience init() { self.init(recoverDNS: restoreStaleDNS) }

    init(recoverDNS: @escaping () -> Bool, recoverAuxiliaryState: Bool = true) {
        self.recoverDNS = recoverDNS
        super.init()
        // A previous enhanced-mode run may have left DNS pointing at the dead
        // fake-IP resolver (core killed before restoring). Recover it up front.
        queue.async { _ = self.attemptDNSRecovery() }
        if recoverAuxiliaryState {
            proxyQueue.async { self.proxyLease.recoverOrphanedState() }
            // A kill switch that was on stays on after a reboot.
            killSwitchQueue.async { KillSwitch.restoreAtLaunch() }
            let timer = DispatchSource.makeTimerSource(queue: killSwitchQueue)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { KillSwitch.reconcile() }
            killSwitchTimer = timer
            timer.resume()
        }
    }

    private var killSwitchTimer: DispatchSourceTimer?
    private let killSwitchQueue = DispatchQueue(label: "kill-switch")

    func setKillSwitch(enabled: Bool, tunnelSource: String, reply: @escaping (String?) -> Void) {
        killSwitchQueue.async {
            do {
                // `tunnelSource` is ignored: the helper finds its own core's utun (KillSwitch.core).
                if enabled { try KillSwitch.engage() } else { try KillSwitch.release() }
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }

    func killSwitchStatus(reply: @escaping (Bool) -> Void) {
        killSwitchQueue.async { reply(KillSwitch.verification() == .passed) }
    }

    func hello(reply: @escaping (String, Int32) -> Void) {
        reply(SluiceHelperInfo.version, Int32(bitPattern: getuid()))
    }

    func status(reply: @escaping (Int32) -> Void) {
        queue.async { reply(self.process.flatMap { $0.isRunning ? $0.processIdentifier : nil } ?? 0) }
    }

    func setSystemProxyOwned(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int,
                             owner: UUID, pid: Int32, reply: @escaping (String?) -> Void) {
        proxyQueue.async {
            do {
                try self.proxyLease.change(enabled: enabled, owner: owner, pid: pid) {
                    try HelperSystemProxy.apply(enabled: enabled, httpHost: httpHost, httpPort: httpPort,
                                                socksHost: socksHost, socksPort: socksPort)
                }
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }

    func restoreSystemProxy(reply: @escaping (String?) -> Void) {
        proxyQueue.async {
            do {
                try self.proxyLease.restoreExplicitly()
                reply(nil)
            } catch { reply(error.localizedDescription) }
        }
    }

    func start(config: String, appPID: Int32, reply: @escaping (Int32, String, String?) -> Void) {
        startOwned(config: config, appPID: appPID, owner: nil, reply: reply)
    }

    func startOwned(config: String, appPID: Int32, owner: UUID?, reply: @escaping (Int32, String, String?) -> Void) {
        queue.async {
            guard self.stopReplies.isEmpty else { return reply(0, "", "the core is still stopping") }
            if let p = self.process, p.isRunning {
                return reply(p.processIdentifier, coreLog, "the core is already running")
            }
            // A termination callback may still be queued after isRunning turned false.
            // Finish the old output and recovery here before launching a replacement;
            // that callback must check identity before touching the next generation.
            self.outputDrain?.wait()
            guard self.attemptDNSRecovery() else { return reply(0, "", "DNS recovery is incomplete; retry after recovery") }
            self.process = nil
            self.appWatch?.cancel(); self.appWatch = nil
            let stagedCore: URL
            do {
                stagedCore = try stageCore(from: coreBinary, in: coreStageDirectory, teamID: ownTeamID())
            } catch {
                log("refused core: \(error.localizedDescription)")
                return reply(0, "", "refused core: \(error.localizedDescription)")
            }
            var launched = false
            defer { if !launched { try? FileManager.default.removeItem(at: stagedCore.deletingLastPathComponent()) } }
            let writer: RotatingCoreLog
            do { writer = try RotatingCoreLog(path: coreLog, runMarker: "=== Sluice Helper started the core at \(ISO8601DateFormatter().string(from: Date())) ===") }
            catch { return reply(0, "", "can't write \(coreLog): \(error.localizedDescription)") }
            let output = Pipe()
            let drained = DispatchGroup()
            let p = Process()
            p.executableURL = stagedCore
            // The core gives up root for the profile's owner and keeps it only in its netops
            // half (`privileged::prepare`); a root-owned profile runs as root as before.
            p.arguments = ["run", "--as-owner", config]
            p.currentDirectoryURL = URL(fileURLWithPath: config).deletingLastPathComponent()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = output
            p.standardError = output
            do { try p.run() } catch { return reply(0, "", "couldn't launch the core: \(error.localizedDescription)") }
            // No work is enqueued per chunk: one background reader drains the pipe,
            // keeping memory bounded even when the core logs faster than disk can write.
            try? output.fileHandleForWriting.close()
            drained.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { drained.leave() }
                defer { try? output.fileHandleForReading.close() }
                do {
                    try drainPipe(output.fileHandleForReading) { data in
                        do { try writer.write(data) } catch { log("core log write failed: \(error.localizedDescription)") }
                    }
                } catch { log("core output read failed: \(error.localizedDescription)") }
                p.waitUntilExit()
                let reason = p.terminationReason == .uncaughtSignal ? "signal" : "exit"
                try? writer.write(Data("\nSluiceHelper: core \(p.processIdentifier) ended: \(reason) \(p.terminationStatus)\n".utf8))
                // Its utun is gone (or about to be reused by anyone): stop letting it through.
                self.killSwitchQueue.async { KillSwitch.adopt(core: nil) }
                self.setCoreAlive(false)
                // A proxy kept for this core after its app went away is restored now.
                self.proxyQueue.async { self.proxyLease.coreEnded() }
                try? FileManager.default.removeItem(at: stagedCore.deletingLastPathComponent())
                log("core \(p.processIdentifier) exited with \(p.terminationStatus)")
                self.queue.async {
                    guard self.process === p else { return }
                    _ = self.attemptDNSRecovery()
                    self.process = nil; self.outputDrain = nil
                    self.appWatch?.cancel(); self.appWatch = nil
                }
            }
            self.outputDrain = drained
            launched = true
            self.process = p
            self.setCoreAlive(true)
            self.watchTunnel(of: p)
            self.owner = owner
            self.watch(appPID)
            log("started core \(p.processIdentifier) for app \(appPID) with \(config)")
            reply(p.processIdentifier, coreLog, nil)
        }
    }

    /// Hands the kill switch the utun this core creates while starting, as the core's own
    /// control sockets show it (and, for a core that runs as a user, its group), and follows
    /// them while the core runs.
    private func watchTunnel(of p: Process) {
        let pid = p.processIdentifier
        killSwitchQueue.async { KillSwitch.adopt(core: nil) }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var last: TunnelOwner.Core?
            let started = Date()
            while p.isRunning {
                let found = TunnelOwner.core(launched: pid)
                if found != last, let self {
                    last = found
                    self.killSwitchQueue.async { if p.isRunning { KillSwitch.adopt(core: found) } }
                }
                // Often while the core starts (its utun appears within seconds), then every 2 s
                // whether or not it has one: a core in system-proxy mode never has a utun, and
                // reading all of a busy core's descriptors five times a second for hours costs
                // real CPU. 2 s also bounds how long a replaced utun stays let through.
                Thread.sleep(forTimeInterval: Date().timeIntervalSince(started) < 10 && last?.tunnel == nil ? 0.2 : 2)
            }
        }
    }

    /// Notes when the app goes away. A quit stops the core first (`stop`); an app that ends
    /// without asking (a crash, a force quit) leaves the core running, with its routes, DNS and
    /// kill switch, until a relaunched app adopts it or asks to stop. Stopping it here would
    /// drop the proxy the user turned on because the app crashed.
    private func watch(_ pid: Int32) {
        appWatch?.cancel()
        appWatch = nil
        guard let watchedCore = process else { return }
        // A core the CLI started for some other process to watch (tests) still stops with it.
        let appOwned = owner != nil
        appWatch = ProcessWatch(pid: pid, queue: queue) { [weak self, weak watchedCore] in
            guard let self, let watchedCore, self.process === watchedCore else { return }
            guard appOwned else {
                log("watched process \(pid) exited; stopping the core")
                return self.stopLocked { _ in }
            }
            log("app \(pid) ended without stopping the core; keeping it running until the app returns")
            self.appWatch = nil
            self.owner = nil
        }
    }

    func connectionEnded(_ id: UUID) {
        proxyQueue.async { self.proxyLease.connectionEnded(id) }
        queue.async {
            guard self.owner == id else { return }
            log("owner connection ended; keeping the core running until the app returns")
            self.owner = nil
        }
    }

    /// A relaunched app takes the running core and the proxy kept for it.
    func adopt(appPID: Int32, owner: UUID, reply: @escaping (Int32) -> Void) {
        queue.async {
            guard let p = self.process, p.isRunning else { return reply(0) }
            self.owner = owner
            self.watch(appPID)
            self.proxyQueue.async { self.proxyLease.adopt(owner: owner, pid: appPID) }
            log("app \(appPID) adopted core \(p.processIdentifier)")
            reply(p.processIdentifier)
        }
    }

    func stop(reply: @escaping (String?) -> Void) {
        queue.async { self.stopLocked(reply) }
    }

    /// SIGTERM lets the core restore routes and DNS; SIGKILL only if it hangs for 10 s
    /// (the utun closes with the process and the next start restores the DNS backup).
    private func stopLocked(_ reply: @escaping (String?) -> Void) {
        appWatch?.cancel()
        appWatch = nil
        owner = nil
        if !stopReplies.isEmpty { stopReplies.append(reply); return }
        guard let p = process else { return reply(attemptDNSRecovery() ? nil : "DNS recovery is incomplete; retry after recovery") }
        guard p.isRunning else {
            p.waitUntilExit(); outputDrain?.wait()
            let recovered = attemptDNSRecovery()
            process = nil; outputDrain = nil
            return reply(recovered ? nil : "DNS recovery is incomplete; retry after recovery")
        }
        stopReplies.append(reply)
        p.terminate()
        let drained = outputDrain
        DispatchQueue.global().async {
            let deadline = ContinuousClock.now + .seconds(10)
            while p.isRunning && ContinuousClock.now < deadline { usleep(50_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            let killDeadline = ContinuousClock.now + .seconds(2)
            while p.isRunning && ContinuousClock.now < killDeadline { usleep(50_000) }
            let error = p.isRunning ? HelperReply.coreNotExited(p.processIdentifier) : nil
            if error == nil { p.waitUntilExit(); drained?.wait() }
            self.queue.async {
                var error = error
                if error == nil, self.process === p {
                    if !self.attemptDNSRecovery() { error = "DNS recovery is incomplete; retry after recovery" }
                    self.process = nil; self.outputDrain = nil
                }
                // The exit callback may already have cleared `process` while its
                // DNS restore failed. Explicit stop must still report that failure.
                if error == nil, self.dnsRecoveryPending { error = "DNS recovery is incomplete; retry after recovery" }
                let replies = self.stopReplies
                self.stopReplies = []
                for reply in replies { reply(error) }
            }
        }
    }
}

/// Only the connection that started this core owns its lifetime. Short-lived status,
/// stop and CLI connections must never stop somebody else's core on invalidation.
final class ClientSession: NSObject, SluiceHelperProtocol {
    let runner: CoreRunner
    let id = UUID()
    let pid: Int32
    init(runner: CoreRunner, pid: Int32) { self.runner = runner; self.pid = pid }
    func hello(reply: @escaping (String, Int32) -> Void) { runner.hello(reply: reply) }
    func status(reply: @escaping (Int32) -> Void) { runner.status(reply: reply) }
    func stop(reply: @escaping (String?) -> Void) { runner.stop(reply: reply) }
    func restoreSystemProxy(reply: @escaping (String?) -> Void) { runner.restoreSystemProxy(reply: reply) }
    func setKillSwitch(enabled: Bool, tunnelSource: String, reply: @escaping (String?) -> Void) {
        runner.setKillSwitch(enabled: enabled, tunnelSource: tunnelSource, reply: reply)
    }
    func killSwitchStatus(reply: @escaping (Bool) -> Void) { runner.killSwitchStatus(reply: reply) }
    func adopt(appPID: Int32, reply: @escaping (Int32) -> Void) {
        // Only the app itself, on its own long-lived connection, can become the owner.
        guard appPID == pid else { return reply(0) }
        runner.adopt(appPID: appPID, owner: id, reply: reply)
    }
    func setSystemProxy(enabled: Bool, httpHost: String, httpPort: Int, socksHost: String, socksPort: Int,
                        reply: @escaping (String?) -> Void) {
        runner.setSystemProxyOwned(enabled: enabled, httpHost: httpHost, httpPort: httpPort,
                                   socksHost: socksHost, socksPort: socksPort,
                                   owner: id, pid: pid, reply: reply)
    }
    func start(config: String, appPID: Int32, reply: @escaping (Int32, String, String?) -> Void) {
        // CLI can explicitly watch a separate test process; normal apps own the XPC lease.
        runner.startOwned(config: config, appPID: appPID, owner: appPID == pid ? id : nil, reply: reply)
    }
}

final class Listener: NSObject, NSXPCListenerDelegate {
    let runner = CoreRunner()
    let teamID = ownTeamID()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        if let hash = env["SLUICE_HELPER_CLIENT_CDHASH"] {
            // Compatibility installs pin the exact app build using a kernel-backed
            // per-message requirement, rather than trusting a writable app path. The build on
            // disk must be that one and hardened: an unhardened app accepts injected code.
            guard let requirement = SluiceHelperInfo.pinnedRequirement(hash), hardenedCDHash(of: allowedClient) == hash else {
                log("rejected pid \(c.processIdentifier): \(allowedClient) is not the hardened build \(hash) this helper was installed for")
                return false
            }
            c.setCodeSigningRequirement(requirement)
        } else if let teamID {
            // Signed build: the kernel-backed check on every message, immune to PID reuse.
            c.setCodeSigningRequirement(
                "anchor apple generic and identifier \"dev.sluice.Sluice\" and certificate leaf[subject.OU] = \"\(teamID)\"")
        } else {
            // Ad-hoc build: no identity to check. The caller must be the app's own program
            // (path, at connect) and, on every message, exactly the hardened build now on disk
            // (cdhash, checked by the kernel: no PID reuse, no injected code). Whoever can
            // rewrite the app bundle still wins; see docs/helper.md.
            let path = executablePath(of: c.processIdentifier)
            guard path == URL(fileURLWithPath: allowedClient).resolvingSymlinksInPath().path,
                  let hash = hardenedCDHash(of: allowedClient), let requirement = SluiceHelperInfo.pinnedRequirement(hash) else {
                log("rejected pid \(c.processIdentifier) (\(path ?? "?")): expected the hardened build of \(allowedClient)")
                return false
            }
            c.setCodeSigningRequirement(requirement)
        }
        c.exportedInterface = SluiceHelperInfo.interface()
        let session = ClientSession(runner: runner, pid: c.processIdentifier)
        c.exportedObject = session
        c.invalidationHandler = { [runner] in runner.connectionEnded(session.id) }
        c.interruptionHandler = { [runner] in runner.connectionEnded(session.id) }
        c.resume()
        return true
    }
}

// MARK: client (tests and CI)

func client(_ args: [String]) -> Int32 {
    // SLUICE_HELPER_USER_DOMAIN=1 talks to a copy loaded as a user agent (local tests without root).
    let options: NSXPCConnection.Options = env["SLUICE_HELPER_USER_DOMAIN"] == "1" ? [] : .privileged
    let c = NSXPCConnection(machServiceName: SluiceHelperInfo.machService, options: options)
    c.remoteObjectInterface = SluiceHelperInfo.interface()
    c.resume()
    let done = DispatchSemaphore(value: 0)
    var code: Int32 = 0
    let proxy = c.remoteObjectProxyWithErrorHandler { error in
        print("error: \(error.localizedDescription)")
        code = 1
        done.signal()
    } as! SluiceHelperProtocol
    switch args.first {
    case "hello":
        proxy.hello { version, uid in print("helper version \(version), uid \(uid)"); done.signal() }
    case "status":
        proxy.status { pid in print("core pid \(pid)"); done.signal() }
    case "start" where args.count >= 2:
        let watch = args.count >= 3 ? Int32(args[2]) ?? 0 : 0
        proxy.start(config: args[1], appPID: watch) { pid, logPath, error in
            if let error { print("error: \(error)"); code = 1 } else { print("core pid \(pid), log \(logPath)") }
            done.signal()
        }
    case "killswitch" where args.count >= 2:
        if args[1] == "status" {
            proxy.killSwitchStatus { on in print(on ? "on" : "off"); done.signal() }
        } else {
            proxy.setKillSwitch(enabled: args[1] == "on", tunnelSource: args.count >= 3 ? args[2] : "198.18.0.0/15") { error in
                if let error { print("error: \(error)"); code = 1 } else { print("kill switch \(args[1])") }
                done.signal()
            }
        }
    case "stop":
        proxy.stop { error in
            if let error { print("error: \(error)"); code = 1 } else { print("stopped") }
            done.signal()
        }
    default:
        print("usage: SluiceHelper client hello | status | start <config> [watch-pid] | stop | killswitch on [cidr] | off | status")
        return 2
    }
    if done.wait(timeout: .now() + 30) == .timedOut { print("error: timed out"); return 1 }
    return code
}

if CommandLine.arguments.dropFirst().first == "client" {
    exit(client(Array(CommandLine.arguments.dropFirst(2))))
}
let delegate = Listener()
let listener = NSXPCListener(machServiceName: SluiceHelperInfo.machService)
listener.delegate = delegate
listener.resume()
log("listening on \(SluiceHelperInfo.machService) (core \(coreBinary), \(delegate.teamID.map { "team \($0)" } ?? "ad-hoc: client \(allowedClient)"))")
dispatchMain()
