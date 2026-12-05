import Combine
import AppKit
import Foundation
import NetworkExtension
import ServiceManagement
import SwiftUI

/// The system proxy and enhanced mode: taking over, keeping and releasing them.
extension Core {
    // MARK: system proxy

    /// The system proxy points at Sluice while nothing is listening: apps that read it cannot
    /// reach the network. One definition for every place that warns about it.
    var proxyWithoutCore: Bool { pendingTakeover == nil && systemProxyOn && state != .running && state != .starting }

    /// What takes over traffic now, in words: the one source for the activity page, settings
    /// and anything else that says it. Enhanced mode sets the system proxy as part of itself,
    /// so it is one takeover, never "系统代理 + 增强模式".
    var takeoverDescription: (title: String, problem: String?, on: Bool) {
        if proxyWithoutCore { return (L("系统代理"), L("内核未运行"), false) }
        if displayedEnhancedModeOn { return (L("增强模式"), nil, true) }
        if displayedSystemProxyOn { return (L("系统代理"), nil, true) }
        return (L("未接管"), nil, false)
    }

    func refreshSystemProxy() {
        guard attachment == nil, !settingSystemProxy else { return }
        let config = isActive ? (runningSummary ?? summary) : summary
        let coreRunning = state == .running
        let refreshID = UUID()
        systemProxyRefreshID = refreshID
        Task {
            let status = await systemProxyStatus(config.httpListen, config.socksListen, coreRunning)
            guard status.isAvailable, systemProxyRefreshID == refreshID, !settingSystemProxy, (state == .running) == coreRunning else { return }
            if systemProxyOn != status.hasSluiceProxy { systemProxyOn = status.hasSluiceProxy }
            if otherSystemProxy != status.otherProxy { otherSystemProxy = status.otherProxy }
            if proxyClaimed == nil, coreRunning, status.isSluice { proxyClaimed = true }
        }
    }

    func setSystemProxy(_ on: Bool) {
        _ = requestSystemProxy(on)
    }

    @discardableResult
    func requestSystemProxy(_ on: Bool, system: TakeoverSystem? = nil) -> Task<Void, Never>? {
        let target: TakeoverMode = on ? (displayedEnhancedModeOn ? .enhanced : .system) : .off
        let keepCore = !on && !displayedEnhancedModeOn && isActive
        return requestTakeover(target, control: .systemProxy, keepCoreOnDisable: keepCore, system: system)
    }

    /// A TUN core pins its physical interface and upstream DNS at startup. After
    /// sleep or a physical path change, restart it once the network has settled.
    /// A stale system proxy with no core is also recovered so it cannot strand the Mac.
    /// Failures back off exponentially and successes apply a short cooldown, so a
    /// flapping path neither restarts the core nor reopens the error popup in a loop.
    /// A network loss caused by system sleep is not an error: wake resumes silently.
    func networkEnvironmentChanged() {
        invalidateNetworkHealth()
        guard attachment == nil, !networkExtensionActive else { return }
        guard !systemSleeping else { return }   // wake drives the resume instead
        lastNetworkChangeAt = Date()
        // Background recovery failures stay in the log, even after slow DHCP.
        guard networkRecoveryTask == nil else { return }
        runNetworkRecovery { [self] in
            // Debounce wake and physical-path notifications to avoid starting on
            // a half-configured Wi-Fi/DHCP state. Cap the wait so a storm of
            // changes cannot starve the task forever.
            var debounceWaits = 0
            while Date().timeIntervalSince(lastNetworkChangeAt) < 3 && debounceWaits < 40 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                debounceWaits += 1
            }
            var waits = 0
            while !canToggleTakeover && waits < 60 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                waits += 1
            }
            // Wait out the backoff or the cooldown after a successful switch rather than giving
            // up: a core that crashes a few seconds after starting must still come back.
            while !recoveryGate.allowsAttempt() {
                let wait = max(recoveryGate.retryAfter, recoveryGate.cooldownUntil).timeIntervalSinceNow
                do { try await Task.sleep(for: .seconds(min(max(wait, 0.1), 300))) } catch { return }
            }
            guard canToggleTakeover, !Task.isCancelled else { return }
            let config = isActive ? (runningSummary ?? summary) : summary
            // Enhanced mode is asked first and on its own: it may run without the system proxy,
            // and its route still has to follow the network (Wi-Fi back after sleep, another router).
            let enhanced = isActive && config.enhancedMode
            if enhanced, state == .running, let api, let verdict = await Self.networkVerdict(api), verdict != "restart" {
                if verdict == "repaired" {
                    appendLog(level: "APP", message: "network changed on the same interface; enhanced mode moved its route to the new gateway and keeps running")
                    events.post(NoticeCatalog.networkChanged(.sameInterface))
                }
                return
            }
            let status = await SystemProxy.status(http: config.httpListen, socks: config.socksListen, coreRunning: state == .running)
            let endedUnexpectedly = !isActive && enhancedEndedUnexpectedly
            guard status.isAvailable, NetworkRecoveryGate.recovers(sluiceProxy: status.hasSluiceProxy, enhancedRunning: enhanced,
                                                                   enhancedEndedUnexpectedly: endedUnexpectedly), !Task.isCancelled else { return }
            let target: TakeoverMode
            let forceRestart: Bool
            let reason: String
            if enhanced {
                // The core follows DNS and egress itself; only the interface it pinned matters.
                // Same interface (another Wi-Fi, a DHCP change, another VPN's routes): it re-points
                // its own route and keeps running (handled above). Here it is another interface.
                target = .enhanced
                forceRestart = true
                reason = "network changed to another interface; restarting enhanced mode to refresh egress and DNS"
            } else if !isActive || state != .running {
                forceRestart = false
                let last = preferences.string(forKey: "takeover.lastMode").flatMap(TakeoverMode.init(rawValue:))
                target = endedUnexpectedly || last == .enhanced || (last == nil && config.enhancedMode) ? .enhanced : .system
                reason = endedUnexpectedly ? "enhanced mode ended unexpectedly; starting it again (the kill switch holds traffic meanwhile)"
                    : "network changed; restarting stopped core with an active system proxy"
            } else {
                return
            }
            appendLog(level: "APP", message: reason)
            events.post(NoticeCatalog.networkChanged(enhanced ? .otherInterface : .restartingCore))
            let error = await recoverTakeover(to: target, forceRestart: forceRestart)
            guard !Task.isCancelled, !systemSleeping else { return }
            if let error {
                let seconds = recoveryGate.noteFailure()
                appendLog(level: "APP", message: "自动恢复代理失败，\(Int(seconds)) 秒后重试：\(error)")
                events.post(NoticeCatalog.recoveryRetrying(after: Int(seconds), raw: error))
            } else if resumeAfterWake == nil {
                wakeRecoveryPending = false
            }
        }
    }

    /// `POST /v1/network/refresh`: what the network change means for the running core
    /// (`unchanged`, `repaired`, `restart`, or `not-enhanced`); nil when it cannot say.
    nonisolated static func networkVerdict(_ api: APIClient) async -> String? {
        struct Answer: Decodable { let result: String }
        guard let data = try? await api.requestData("POST", "/v1/network/refresh", timeout: 10) else { return nil }
        return (try? JSONDecoder().decode(Answer.self, from: data))?.result
    }

    /// The Mac is going to sleep, so the interfaces will drop. The takeover stays in place:
    /// stopping it here would leave a window after wake (and during dark wakes) where apps
    /// reconnect straight to the network, on the real address, before Sluice is back. The
    /// core is suspended with everything else; a sleep-driven disconnect must neither restart
    /// it nor pop up an error. `systemDidWake` checks it is still in charge.
    func systemWillSleep() {
        guard !systemSleeping else { return }
        networkHealthSleeping = true
        invalidateNetworkHealth()
        networkNoticeTask?.cancel(); networkNoticeTask = nil
        systemSleeping = true
        proxyBeforeSleep = systemProxyOn
        wakeRecoveryPending = true
        problemNotice = nil
        cancelNetworkRecovery()
        guard attachment == nil, !networkExtensionActive else { resumeAfterWake = nil; return }
        if let requested = pendingTakeover?.target {
            resumeAfterWake = requested == .off ? nil : requested
        } else if resumeAfterWake == nil, isActive || state == .starting {
            resumeAfterWake = (runningSummary ?? summary).enhancedMode ? .enhanced : .system
        }
        if isActive, resumeAfterWake != nil {
            appendLog(level: "APP", message: "系统即将休眠，代理保持接管，唤醒后检查")
        }
    }

    /// The Mac woke up. If the core came through sleep, the proxy never stopped: only check
    /// the system proxy still points here. Otherwise restore what sleep interrupted —
    /// silently, retrying with backoff until the physical path is usable again. A changed
    /// network restarts enhanced mode through the path monitors, as at any other time.
    func systemDidWake() {
        networkHealthSleeping = false
        invalidateNetworkHealth()
        lastWakeAt = Date()
        systemSleeping = false
        wakeRecoveryPending = true
        lastNetworkChangeAt = Date()
        recoveryGate = NetworkRecoveryGate()
        guard let target = resumeAfterWake else {
            networkEnvironmentChanged()
            return
        }
        if isActive, state == .running, pendingTakeover == nil {
            appendLog(level: "APP", message: "系统已唤醒，代理一直保持接管")
            resumeAfterWake = nil
            // Bound to this recovery: a user action meanwhile (turning the proxy off, a mode
            // switch) starts a new one, and this check must then change nothing.
            let recovery = UUID()
            networkRecoveryID = recovery
            Task { [self] in
                let config = runningSummary ?? summary
                let read = { await SystemProxy.status(http: config.httpListen, socks: config.socksListen, coreRunning: self.state == .running) }
                var status = await read()
                // The global proxy settings are the primary service's, and right after wake there
                // is none until DHCP finishes (seconds): they read empty though every service
                // still has Sluice saved, and come back by themselves. Judge only once there is a
                // primary service; without one in 30 s the network is down and setting the proxy
                // again would change nothing (a later network change is handled as usual).
                var primary = true
                if proxyBeforeSleep, status.isAvailable, !status.hasSluiceProxy {
                    // Every quarter second: back by itself (done), or missing for two readings in a
                    // row with a primary service (configd publishes the proxies together with the
                    // primary address, so half a second is enough) — then it really changed and is
                    // set again at once, so the network is never up for long without Sluice.
                    primary = false
                    var watch = WakeProxyWatch()
                    for _ in 0..<120 {
                        guard !systemSleeping, networkRecoveryID == recovery else { return }
                        let hasPrimary = await hasPrimaryNetworkService()
                        status = await read()
                        let verdict = watch.observe(sluice: status.hasSluiceProxy, primary: hasPrimary)
                        if verdict == .restored { break }
                        if verdict == .changed { primary = true; break }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                guard !systemSleeping, networkRecoveryID == recovery else { return }
                guard proxyBeforeSleep, primary, status.isAvailable, !status.hasSluiceProxy, isActive, state == .running else {
                    wakeRecoveryPending = false
                    refreshSystemProxy()
                    return
                }
                // Something replaced the system proxy while asleep. The core came through sleep
                // and is fine: point macOS at it again instead of restarting it (a restart drops
                // every connection, lifts and re-applies the kill switch and resets the guard).
                appendLog(level: "APP", message: "唤醒后系统代理已不是 Sluice，重新设置系统代理，内核继续运行")
                do {
                    try await HelperClient.ensureReady()
                    guard networkRecoveryID == recovery, !systemSleeping else { return }
                    try await writeSystemProxy(true, using: takeoverSystem)
                    wakeRecoveryPending = false
                    refreshSystemProxy()
                } catch {
                    appendLog(level: "APP", message: "重新设置系统代理失败（\(error.localizedDescription)），恢复接管")
                    resumeAfterWake = target
                    resumeSessionProxy(target)
                }
            }
            return
        }
        appendLog(level: "APP", message: "系统已唤醒，恢复代理")
        resumeSessionProxy(target)
    }

    private func resumeSessionProxy(_ target: TakeoverMode) {
        guard attachment == nil, !networkExtensionActive, networkRecoveryTask == nil else { return }
        runNetworkRecovery { [self] in
            // Let the physical path and DHCP settle before starting, but cap the
            // wait so a persistently-down network cannot starve the resume.
            var settle = 0
            while Date().timeIntervalSince(lastNetworkChangeAt) < 3 && settle < 40 {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                settle += 1
            }
            while true {
                while !canToggleTakeover {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
                guard !Task.isCancelled, !systemSleeping else { return }
                let error = await recoverTakeover(to: target, forceRestart: target == .enhanced)
                guard !Task.isCancelled, !systemSleeping else { return }
                if let error {
                    let seconds = recoveryGate.noteFailure()
                    appendLog(level: "APP", message: "唤醒后恢复代理失败，\(Int(seconds)) 秒后重试：\(error)")
                    events.post(NoticeCatalog.recoveryRetrying(after: Int(seconds), raw: error))
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                } else {
                    resumeAfterWake = nil
                    wakeRecoveryPending = false
                    return
                }
            }
        }
    }

    private func recoverTakeover(to target: TakeoverMode, forceRestart: Bool) async -> String? {
        // Sleep can cancel the retry loop. A transaction already in progress must
        // finish or roll back before the next wake attempts another switch.
        let id = networkRecoveryID
        let attempt = Task { () -> String? in
            guard networkRecoveryID == id, !systemSleeping else { return nil }
            return await changeTakeover(to: target, forceRestart: forceRestart, silent: true)
        }
        return await attempt.value
    }

    private func cancelNetworkRecovery() {
        networkRecoveryID = UUID()
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
    }

    func resetProblemsForUserAction() {
        cancelNetworkRecovery()
        resumeAfterWake = nil
        wakeRecoveryPending = false
        recentProblems = [:]
    }

    private func runNetworkRecovery(_ recover: @escaping @MainActor () async -> Void) {
        let id = UUID()
        networkRecoveryID = id
        networkRecoveryTask = Task {
            defer { if networkRecoveryID == id { networkRecoveryTask = nil } }
            await recover()
        }
    }

    func writeSystemProxy(_ on: Bool, using system: TakeoverSystem) async throws {
        let config = isActive ? (runningSummary ?? summary) : summary
        let http = SystemProxy.split(config.httpListen)
        let socks = SystemProxy.split(config.socksListen)
        guard !on || http != nil || socks != nil else { throw APIError(message: "配置中没有 http-listen 或 socks5-listen") }
        try await system.set(on, http, socks)
        var confirmed = await system.status(config.httpListen, config.socksListen, state == .running)
        let deadline = ContinuousClock.now + .seconds(2)
        while (!confirmed.isAvailable || (on ? !confirmed.isSluice : confirmed.hasSluiceProxy)), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            confirmed = await system.status(config.httpListen, config.socksListen, state == .running)
        }
        guard confirmed.isAvailable else { throw APIError(message: "无法确认系统代理状态，请检查系统网络设置") }
        systemProxyOn = confirmed.hasSluiceProxy
        otherSystemProxy = confirmed.otherProxy
        guard on ? confirmed.isSluice : !confirmed.hasSluiceProxy else { throw APIError(message: "系统代理状态与请求不一致，请检查系统网络设置") }
    }


    /// Runs `sluice diag export` (logs, crash reports incl. the app's own from DiagnosticReports,
    /// redacted config, network snapshot) and reveals the zip in Finder.
    func exportDiagnostics() {
        guard !exportingDiagnostics else { return }
        guard let binary = coreBinary else {
            fail(L("导出诊断信息"), message: L("找不到 Sluice 内核"))
            return
        }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let out = Core.logDir.appendingPathComponent("Sluice-diag-\(stamp).zip")
        let args = ["diag", "export", out.path] + (FileManager.default.fileExists(atPath: configPath) ? [configPath] : [])
        exportingDiagnostics = true
        Task.detached {
            let result = Result { () throws -> String in
                let p = Process()
                p.executableURL = binary
                p.arguments = args
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                try p.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let text = String(data: data, encoding: .utf8) ?? ""
                guard p.terminationStatus == 0 else { throw APIError(message: text.trimmingCharacters(in: .whitespacesAndNewlines)) }
                return text
            }
            await MainActor.run {
                self.exportingDiagnostics = false
                switch result {
                case .success:
                    self.lastActionError = nil
                    NSWorkspace.shared.activateFileViewerSelecting([out])
                case .failure(let error):
                    self.fail(L("导出诊断信息"), error)
                }
            }
        }
    }

    /// The request list after a refresh. The core keeps only its latest few hundred, and a
    /// restarted core starts over from nothing: what it no longer has stays here (up to
    /// `limit`), so the list never empties itself. Requests from an earlier run of the core
    /// get negative ids (they can no longer be asked about).
    ///
    /// The list is kept in id order (earlier runs first), so a refresh updates rows in place
    /// by binary search and appends what is new: it costs the size of the refresh, not of the
    /// list.
    nonisolated static func mergedConnections(old: [Connection], fresh: [Connection], limit: Int) -> [Connection] {
        guard !fresh.isEmpty else { return old }
        var kept = old.filter { $0.id < 0 }
        let shown = old.filter { $0.id > 0 }
        var current = shown
        if !zip(current, current.dropFirst()).allSatisfy({ $0.id < $1.id }) {
            // Not from an earlier merge: put it in order once (the later of equal ids wins).
            current = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest }).values.sorted { $0.id < $1.id }
        }
        func index(of id: Int) -> Int? {
            var low = 0, high = current.count
            while low < high {
                let mid = (low + high) / 2
                if current[mid].id < id { low = mid + 1 } else { high = mid }
            }
            return low < current.count && current[low].id == id ? low : nil
        }
        // A lower maximum can be a delayed/partial snapshot. Only a later request
        // reusing an ID, or later timestamps with reset IDs, establish a new run.
        let reusedID = fresh.contains { request in
            guard let i = index(of: request.id), current[i].startMs > 0 else { return false }
            return request.startMs > current[i].startMs
        }
        let resetIDs = (fresh.map(\.id).max() ?? 0) < (current.last?.id ?? 0)
            && (fresh.map(\.startMs).min() ?? 0) > (shown.map(\.startMs).max() ?? 0)
        if reusedID || resetIDs {
            // A new core: everything shown so far belongs to the earlier one.
            var next = (kept.map(\.id).min() ?? 0) - 1
            // Their core is gone, so a request still open in its last snapshot ended with it:
            // closed by the earliest start of the new run (or its own last known time).
            let ended = fresh.map(\.startMs).filter { $0 > 0 }.min()
            for var connection in shown {
                connection.id = next; connection.hasHTTP = false
                if connection.endMs == nil { connection.endMs = max(connection.startMs, ended ?? connection.startMs) }
                kept.append(connection); next -= 1
            }
            current = []
        }
        // Update in place by identity; a snapshot's omissions never delete rows.
        var added: [Int: Connection] = [:]
        for request in fresh {
            if let i = index(of: request.id) {
                if current[i].startMs > request.startMs { continue }
                current[i] = request
            } else {
                if let previous = added[request.id], previous.startMs > request.startMs { continue }
                added[request.id] = request
            }
        }
        if !added.isEmpty {
            let new = added.values.sorted { $0.id < $1.id }
            if let last = current.last, new[0].id < last.id {
                // Rare: an id below the newest one shown (a partial snapshot filling a gap).
                current = (current + new).sorted { $0.id < $1.id }
            } else {
                current += new
            }
        }
        return Array((kept + current).suffix(limit))
    }

    func clearLogs() { logFlushTask?.cancel(); logFlushTask = nil; pendingLogs = []; logs = [] }
    func clearConnections() {
        if usesConnectionAPI { clearedConnectionIDs.formUnion(connections.map(\.id)) }
        connections = []
        connectionsLoaded = true
    }
}
