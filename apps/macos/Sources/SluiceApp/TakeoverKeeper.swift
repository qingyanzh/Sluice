import AppKit
import Foundation
import SystemConfiguration

/// Keeping the proxy once Sluice has it. macOS has one system proxy setting and one routing
/// table, and whichever program writes last wins: another proxy app starting or reconnecting
/// takes them over. While the user wants Sluice in charge, Sluice takes them back and says
/// which program it was. The kernel does the same for enhanced mode's routes (`takeover`
/// events, `sysnet::reclaim_routes`); the kill switch keeps traffic in meanwhile.

/// Which program a foreign proxy setting or route belongs to, by a name a person recognises.
enum ProxyIntruder {
    /// A process path: the app bundle's name, a system extension's app, else the executable.
    static func name(path: String?, running: [(String?, String?)] = NSWorkspace.shared.runningApplications.map { ($0.bundleIdentifier, $0.localizedName) }) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        if let app = parts.first(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
        if let ext = parts.first(where: { $0.hasSuffix(".systemextension") }) {
            let id = String(ext.dropLast(".systemextension".count)).lowercased()
            // com.nssurge.surge-mac.ne belongs to com.nssurge.surge-mac.
            if let owner = running.first(where: { bundle, _ in
                guard let bundle = bundle?.lowercased(), !bundle.isEmpty else { return false }
                return id == bundle || id.hasPrefix(bundle + ".")
            }), let name = owner.1 { return name }
            return id
        }
        return parts.last
    }

    /// The local listener a foreign proxy address points at (`127.0.0.1:6152`, a PAC served
    /// from `http://127.0.0.1:25601/…`): the process listening there.
    static func name(address: String) async -> String? {
        let text = address.replacingOccurrences(of: "PAC ", with: "")
        let hostPort = URL(string: text)?.host.map { host in "\(host):\(URL(string: text)?.port ?? 80)" } ?? text
        guard let colon = hostPort.lastIndex(of: ":"), let port = Int(hostPort[hostPort.index(after: colon)...]) else { return nil }
        let host = hostPort[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard ["127.0.0.1", "::1", "localhost"].contains(host) else { return nil }
        guard let owner = ListenConflict.parseOwners(await ListenConflict.output(port: port)).first else { return nil }
        return name(owner: owner, path: executable(pid: Int32(owner.pid)))
    }

    /// `lsof` cuts the command to nine characters ("easygpt-l" for EasyGPT.app's
    /// easygpt-locale-helper): the executable's path names the app instead.
    static func name(owner: ListenConflict.Owner, path: String?, running: [(String?, String?)] = NSWorkspace.shared.runningApplications.map { ($0.bundleIdentifier, $0.localizedName) }) -> String {
        name(path: path, running: running) ?? owner.process
    }

    static func executable(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard pid > 0, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}

/// How soon to take the system proxy back from a program that keeps writing it. Always at
/// once: every second it points elsewhere, guarded apps that read it send their traffic
/// there. Only a second apart at most, so two programs never rewrite it in a tight loop;
/// a program that keeps doing it gets a stronger notice instead of a pause.
struct ProxyReclaimPacer: Equatable {
    private(set) var recent: [Date] = []
    static let window: TimeInterval = 60
    static let quiet: TimeInterval = 300
    static let spacing: TimeInterval = 1

    /// Seconds to wait before taking it back now.
    func delay(now: Date) -> TimeInterval {
        guard let last = recent.last else { return 0 }
        return max(0, Self.spacing - now.timeIntervalSince(last))
    }

    /// Repeatedly taken: worth a stronger notice.
    func repeated(now: Date) -> Bool { recent.filter { now.timeIntervalSince($0) < Self.window }.count >= 3 }

    /// After a failed attempt (another program was still writing the settings, one network
    /// service after another, or held them locked): try again this many seconds later. Changes
    /// that arrive meanwhile are not lost either; after `maxFailures` in a row Sluice waits
    /// for the next change.
    static func retryDelay(failures: Int) -> TimeInterval {
        [1, 2, 4, 8, 15, 30][min(max(failures, 1), 6) - 1]
    }
    static let maxFailures = 8

    /// Runs `attempt` (given the failures so far; true when done) until it succeeds with no
    /// change in the meantime, waiting `retryDelay` after each failure.
    @MainActor static func keepTrying(attempt: (Int) async -> Bool, changedMeanwhile: () -> Bool,
                                      sleep: (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }) async {
        var failures = 0
        _ = changedMeanwhile()
        while !Task.isCancelled {
            if await attempt(failures) {
                failures = 0
                if !changedMeanwhile() { return }
            } else {
                failures += 1
                guard failures < maxFailures else { return }
                await sleep(retryDelay(failures: failures))
                _ = changedMeanwhile()
            }
        }
    }

    mutating func noteReclaim(now: Date) {
        if let last = recent.last, now.timeIntervalSince(last) > Self.quiet { recent = [] }
        recent.append(now)
        recent.removeAll { now.timeIntervalSince($0) > Self.quiet }
    }
}

/// Calls back on the main run loop whenever macOS's global proxy settings change.
@MainActor final class SystemProxyWatch {
    private var store: SCDynamicStore?
    private var source: CFRunLoopSource?
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        var context = SCDynamicStoreContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                            retain: nil, release: nil, copyDescription: nil)
        store = SCDynamicStoreCreate(nil, "Sluice.proxy-watch" as CFString, { _, _, info in
            guard let info else { return }
            let watch = Unmanaged<SystemProxyWatch>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { watch.onChange() }
        }, &context)
        guard let store else { return }
        SCDynamicStoreSetNotificationKeys(store, ["State:/Network/Global/Proxies"] as CFArray, nil)
        source = SCDynamicStoreCreateRunLoopSource(nil, store, 0)
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        source = nil; store = nil
    }
}

/// The kernel's `takeover` event: enhanced mode's routes another program had taken.
struct RouteTakeoverEvent: Decodable, Equatable {
    struct Item: Decodable, Equatable {
        let net: String
        let interface: String
        let restored: Bool
        let pid: Int32?
        let processPath: String?
        enum CodingKeys: String, CodingKey { case net, interface, restored, pid, processPath = "process_path" }
    }
    let kind: String
    let items: [Item]

    /// The notice: who took the routes, and whether Sluice has them back.
    func notice(name: (String?) -> String?, killSwitchOn: Bool) -> (title: String, hint: String, critical: Bool) {
        let names = items.compactMap { name($0.processPath) ?? $0.interface }
        let who = names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: L("、"))
        if items.allSatisfy(\.restored) {
            return (L("\(who) 抢占了增强模式的路由，已改回"), L("流量继续经过 Sluice"), false)
        }
        let hint = killSwitchOn ? L("断网保护阻止这部分流量直连；退出 \(who) 后恢复")
            : L("这部分流量会经 \(who) 出去；退出 \(who) 后恢复，或开启断网保护")
        return (L("\(who) 的路由比 Sluice 更具体，无法改回"), hint, true)
    }
}

extension Core {
    /// Starts watching the system proxy; the app does this once, the screenshot instance never.
    func startProxyKeeper() {
        guard !attachedToOtherCore, E2ELaunch.current == nil, systemProxyWatch == nil else { return }
        systemProxyWatch = SystemProxyWatch { [weak self] in self?.systemProxySettingsChanged() }
    }

    /// The global proxy settings changed: if Sluice should hold them and does not, take them back.
    /// A change that arrives while an attempt runs is remembered and checked once it ends, and
    /// a failed attempt is tried again: EasyGPT's helper ran `networksetup` on each service in
    /// turn, the attempt in the middle of that failed, and with no later change to react to
    /// the PAC file stayed (2026-11-25).
    func systemProxySettingsChanged() {
        guard proxyClaimed == true, !attachedToOtherCore else { return }
        guard proxyReclaimTask == nil else { proxyReclaimAgain = true; return }
        proxyReclaimTask = Task { [weak self] in
            await ProxyReclaimPacer.keepTrying(
                attempt: { failures in await self?.reclaimSystemProxy(reportFailure: failures > 0) ?? true },
                changedMeanwhile: {
                    guard let self else { return false }
                    defer { self.proxyReclaimAgain = false }
                    return self.proxyReclaimAgain
                })
            self?.proxyReclaimTask = nil
        }
    }

    private var keepsProxy: Bool {
        proxyClaimed == true && state == .running && canToggleTakeover && !settingSystemProxy && !sleepingNow
    }

    /// False only when writing the proxy failed; nothing to do counts as done. The first
    /// failure is only logged: it is tried again a second later, usually once the other
    /// program has finished writing.
    private func reclaimSystemProxy(reportFailure: Bool) async -> Bool {
        guard keepsProxy else { return true }
        let config = effectiveSummary
        var status = await SystemProxy.status(http: config.httpListen, socks: config.socksListen, coreRunning: true)
        guard status.isAvailable, !status.isSluice else { return true }
        if status.otherAddresses.isEmpty {
            // Empty, not pointing elsewhere: right after wake the global settings read empty
            // until DHCP gives macOS a primary service, which is not another program. Two
            // readings, half a second apart, with one. Pointing at another program's address
            // is taken back at once: guarded apps would be sending there meanwhile.
            try? await Task.sleep(for: .milliseconds(500))
            guard keepsProxy, await SystemProxy.hasPrimaryService() else { return true }
            status = await SystemProxy.status(http: config.httpListen, socks: config.socksListen, coreRunning: true)
            guard status.isAvailable, !status.isSluice else { return true }
        }
        var who: [String] = status.otherOwners
        for address in status.otherAddresses {
            if let owner = await ProxyIntruder.name(address: address), !who.contains(owner) { who.append(owner) }
        }
        let name = who.isEmpty ? (status.otherAddresses.isEmpty ? L("其他程序") : status.otherAddresses.joined(separator: L("、"))) : who.joined(separator: L("、"))
        let wait = proxyReclaimPacer.delay(now: Date())
        if wait > 0 {
            appendLog(level: "WARN", message: "system proxy taken again by \(name); taking it back in \(Int(wait)) s", recordEvent: false)
            try? await Task.sleep(for: .seconds(wait))
            guard keepsProxy else { return true }
            let again = await SystemProxy.status(http: config.httpListen, socks: config.socksListen, coreRunning: true)
            guard again.isAvailable, !again.isSluice else { return true }
        }
        proxyReclaimPacer.noteReclaim(now: Date())
        do {
            try await writeSystemProxy(true, using: .live)
            appendLog(level: "WARN", message: "system proxy had been changed by \(name); pointed it back at Sluice", recordEvent: false)
            let repeated = proxyReclaimPacer.repeated(now: Date())
            events.post(.warning, title: repeated ? L("\(name) 反复改写系统代理，Sluice 持续改回") : L("系统代理被 \(name) 改走，已改回"),
                        hint: repeated ? L("两个代理软件同时运行会互相争抢，建议退出 \(name)") : L("流量继续经过 Sluice"),
                        key: "takeover.proxy")
            return true
        } catch {
            appendLog(level: reportFailure ? "ERROR" : "WARN", message: "could not take the system proxy back from \(name): \(error.localizedDescription)", recordEvent: false)
            if reportFailure { events.post(.critical, title: L("系统代理被 \(name) 改走，未能改回"), hint: L("读取系统代理的应用会经 \(name) 联网"),
                        detail: error.localizedDescription, key: "takeover.proxy") }
            return false
        }
    }

    /// `takeover` from the kernel: routes another program had taken in enhanced mode.
    func receiveRouteTakeover(_ data: Data) {
        guard let event = try? JSONDecoder().decode(RouteTakeoverEvent.self, from: data), event.kind == "routes", !event.items.isEmpty else { return }
        let notice = event.notice(name: { ProxyIntruder.name(path: $0) }, killSwitchOn: EgressGuardState.shared.killSwitchOn)
        appendLog(level: "WARN", message: "enhanced mode routes taken: " + event.items.map { "\($0.net) on \($0.interface)\($0.restored ? " (restored)" : "")" }.joined(separator: ", "), recordEvent: false)
        events.post(notice.critical ? .critical : .warning, title: notice.title, hint: notice.hint, key: "takeover.routes")
    }
}
