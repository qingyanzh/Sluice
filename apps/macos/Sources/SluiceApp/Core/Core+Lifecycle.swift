import Combine
import AppKit
import Foundation
import NetworkExtension
import ServiceManagement
import SwiftUI

// Starting, stopping and restarting the core, in either backend.
extension Core {
    /// Auto-start uses the same complete takeover action as the two UI switches.
    func startIfAutoStart() { requestAutoStart() }

    /// The Network Extension backend carries enhanced mode (it has its own kill switch).
    var networkExtensionUsed: Bool { networkExtensionActive }
    var isActive: Bool { networkExtensionActive || attachment != nil || process != nil || rootPID != nil }

    nonisolated static let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Sluice")

    func start(resetProblemHistory: Bool = true) {
        guard !discovering, !isActive else { return }
        if resetProblemHistory { resetProblemsForUserAction() }
        refreshSummary()
        guard FileManager.default.fileExists(atPath: configPath) else {
            failStart(NoticeCatalog.notice(for: CoreProblem(code: NoticeCode.configMissing.rawValue, raw: configPath)))
            return
        }
        guard summary.apiPort != nil else {
            failStart(NoticeCatalog.apiListenMissing)
            return
        }
        guard let binary = coreBinary else {
            failStart(NoticeCatalog.coreMissing)
            return
        }

        usesConnectionAPI = true
        outputLines = CoreLogLines()
        startupError = nil
        startupNotice = nil
        fatalProblem = nil
        enhancedEndedUnexpectedly = false
        resetStats()
        runningSummary = summary

        if summary.enhancedMode, summary.networkExtension {
            startNetworkExtension()
            return
        }
        if summary.enhancedMode {
            startPrivileged()
            return
        }
        let p = Process()
        p.executableURL = binary
        p.arguments = ["run", configPath]
        p.environment = coreEnvironment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
        } catch {
            failStart(NoticeCatalog.actionFailed(L("启动 Sluice"), error))
            return
        }
        process = p
        // A core run without the helper reaches the protected log store through the app.
        let forwarder = ProtectedLogForwarder.shared
        forwarder.append(.core, Data("\n=== Sluice started the core at \(ISO8601DateFormatter().string(from: Date())) ===\n".utf8))
        // Read through EOF before reporting exit, so short-lived startup errors are
        // always ingested before the failure is presented. The main queue preserves order.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                forwarder.append(.core, data)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === p else { return }
                    self.ingest(data)
                }
            }
            p.waitUntilExit()
            let code = p.terminationStatus
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === p else { return }
                self.exited(code: code)
            }
        }
        stopping = false
        state = .starting
        appendLog(level: "APP", message: "started core \(binary.path) with \(configPath)")
        events.post(NoticeCatalog.coreStarted)
        pollTask = Task { await self.poll() }
    }

    /// macOS's own kill switch for the system tunnel (`includeAllNetworks`): strict mode with
    /// the kill switch on and something to guard. Read only when the tunnel connects.
    var networkExtensionIncludesAll: Bool {
        let guards = guardSettings
        return KillSwitchPolicy.networkExtensionIncludesAll(blockIPv6Bypass: guards.blockIPv6Bypass,
            strict: guards.strict, killSwitch: guards.killSwitch, hasGuards: !guards.entries.isEmpty)
    }

    private func startNetworkExtension() {
        state = .starting; stopping = false; networkExtensionActive = true; privileged = true
        watchNetworkExtension()
        Task {
            do {
                try await EnhancedModePreflight.check(readConfig())
                try await NetworkExtensionController.shared.start(path: configPath, includeAllNetworks: networkExtensionIncludesAll)
                pollTask = Task { await self.poll() }
            } catch {
                networkExtensionActive = false; privileged = false
                lastActionError = error.localizedDescription
                failStart(NoticeCatalog.actionFailed(L("启动增强模式"), error))
            }
        }
    }

    /// The tunnel can end without Sluice: turned off in System Settings, replaced by another
    /// VPN, or the extension exiting. The app must not keep showing it as running.
    func watchNetworkExtension() {
        NetworkExtensionController.shared.onStatusChange = { [weak self] status in
            guard let self else { return }
            guard NetworkExtensionLiveness.ended(status: status, active: self.networkExtensionActive,
                                                 stopping: self.stopping, running: self.state == .running) else { return }
            self.startupNotice = NoticeCatalog.tunnelDisconnected
            self.appendLog(level: "WARN", message: "network extension tunnel disconnected outside Sluice")
            self.exited(code: 1)
        }
    }

    /// Strict mode or the kill switch changed while the system tunnel runs: macOS reads
    /// `includeAllNetworks` only when the tunnel connects, so it is restarted with the new value.
    func reconfigureNetworkExtensionIfNeeded() {
        guard networkExtensionActive, state == .running, !stopping, !restarting,
              let started = NetworkExtensionController.shared.startedIncludeAllNetworks,
              started != networkExtensionIncludesAll else { return }
        appendLog(level: "APP", message: "restarting the system tunnel: includeAllNetworks \(started) → \(!started)")
        restart()
    }

    /// Only the once-approved helper may start a privileged core. Do not silently
    /// fall back to a fresh administrator password prompt on every attempt.
    private func startPrivileged() {
        state = .starting
        stopping = false
        logTail = CoreLogTail(); logSessionID = UUID()
        Task {
            do {
                // The kill switch goes on before anything can fail, so a start that fails
                // (preflight, helper, the core itself) leaves guarded traffic held back.
                try await HelperClient.checkReady()
                await engageKillSwitchIfWanted()
                try await EnhancedModePreflight.check(readConfig())
                let (pid, log) = try await HelperClient.start(config: configPath)
                rootStarted(pid: pid, log: log, viaHelper: true)
            } catch {
                let message = "增强模式启动失败：\(error.localizedDescription)"
                appendLog(level: "ERROR", message: message)
                announceHeldKillSwitch()
                if !suppressProblemPopup, HelperPrompt.handle(error, retry: { self.start() }) { state = .stopped; return }
                lastActionError = message
                failStart(NoticeCatalog.actionFailed(L("启动增强模式"), error))
            }
        }
    }

    /// Adopts the helper's running core: same PID on the control API, same profile, and the
    /// helper hands over its ownership. Anything else falls back to stopping it.
    func adoptHelperCore(pid: Int32) async -> Bool {
        guard attachment == nil, let port = summary.apiPort else { return false }
        guard let status = try? await APIClient(port: port).status(), status.pid == pid,
              URL(fileURLWithPath: status.config).standardizedFileURL == URL(fileURLWithPath: configPath).standardizedFileURL,
              (try? await HelperClient.adopt()) == pid else { return false }
        runningSummary = summary
        runningSummary?.enhancedMode = status.enhancedMode
        logTail = CoreLogTail(); logSessionID = UUID()
        state = .starting
        rootStarted(pid: pid, log: HelperClient.coreLogPath, viaHelper: true)
        if status.enhancedMode == true { proxyClaimed = true }
        appendLog(level: "APP", message: "took over core \(pid) that kept running after the app ended")
        events.post(NoticeCatalog.coreAttached)
        return true
    }

    private func rootStarted(pid: Int32, log: String, viaHelper: Bool) {
        rootPID = pid
        rootLog = log
        rootViaHelper = viaHelper
        privileged = true
        appendLog(level: "APP", message: "started core as root (pid \(pid)\(viaHelper ? ", via helper" : "")) with \(configPath)")
        events.post(NoticeCatalog.coreStartedPrivileged)
        pollTask = Task { await self.poll() }
    }

    /// Asks whoever started the root core to stop it. Nonisolated: `stopForQuit` blocks the
    /// main thread waiting for it, so it must never need the main actor.
    nonisolated static func stopRoot(pid: Int32, viaHelper: Bool) async throws {
        // An invalid PID must not stop the helper's current core (or signal a
        // process group through the administrator-prompt fallback).
        guard pid > 0 else { throw APIError(message: "invalid core PID: \(pid)") }
        if viaHelper {
            try await HelperClient.stop()
        } else {
            _ = try await Privileged.run("kill -INT \(pid)")
        }
        try await waitForExit(pid: pid)
    }

    /// A shutdown response only acknowledges the request. Keep ownership until
    /// the actual core exits and releases its listeners, including during restart.
    nonisolated static func waitForExit(pid: Int32, timeout: Duration = .seconds(12)) async throws {
        guard pid > 0 else { throw APIError(message: "invalid core PID: \(pid)") }
        let deadline = ContinuousClock.now + timeout
        while alive(pid), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard !alive(pid) else { throw APIError(message: "内核停止超时 (pid \(pid))") }
    }

    /// Read and split a bounded tail away from the MainActor. A stale read can
    /// never append one process's output to the replacement process's session.
    func followLog(flush: Bool = false) async {
        guard let pid = rootPID else { return }
        let path = rootLog, session = logSessionID
        while let inFlight = logReadTask {
            await inFlight.value
            // Stopping must read again after an earlier poll, so the final error
            // and partial line are not lost when those two callers overlap.
            guard flush else { return }
        }
        guard rootPID == pid, logSessionID == session else { return }
        let cursor = logTail, readID = UUID()
        logReadID = readID
        let task = Task {
            defer {
                if logReadID == readID { logReadID = nil; logReadTask = nil }
            }
            let (next, result) = await Task.detached(priority: .utility) {
                var next = cursor
                let result = next.read(path: path, flush: flush)
                return (next, result)
            }.value
            guard rootPID == pid, rootLog == path, logSessionID == session else { return }
            logTail = next
            if result.skipped { appendLog(level: "INFO", message: "日志已轮转或积压过多，已从最近的日志继续") }
            for line in result.lines { parse(line) }
        }
        logReadTask = task
        await task.value
    }

    /// kill(pid, 0) on a root process from a user process fails with EPERM while it lives.
    nonisolated static func alive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    func stop() {
        guard attachment == nil, !stopping else { return }
        if networkExtensionActive {
            stopping = true
            Task {
                do { try await NetworkExtensionController.shared.waitUntilStopped(); networkExtensionActive = false; exited(code: 0) }
                catch { stopping = false; fail(L("停止系统隧道"), error) }
            }
            return
        }
        if let pid = rootPID {
            stopping = true
            let viaHelper = rootViaHelper
            Task {
                do {
                    if !viaHelper, let api, (try? await api.status())?.pid == pid {
                        try await api.shutdown()
                        try await Core.waitForExit(pid: pid)
                    } else {
                        try await Core.stopRoot(pid: pid, viaHelper: viaHelper)
                    }
                    if rootPID == pid {
                        await followLog(flush: true)
                        if rootPID == pid { exited(code: 0) }
                    }
                } catch {
                    guard rootPID == pid else { return }
                    stopping = false
                    fail(L("停止"), error)
                }
            }
            return
        }
        guard let p = process else { return }
        stopping = true
        p.interrupt()
        Task {
            let deadline = ContinuousClock.now + .seconds(3)
            while p.isRunning && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(100)) }
            if p.isRunning { p.terminate() }
            do { try await Core.waitForExit(pid: p.processIdentifier) }
            catch {
                guard process === p else { return }
                stopping = false
                fail(L("停止"), error)
            }
        }
    }

    func restart() {
        guard attachment == nil else { return }
        guard !restarting else { return }
        guard isActive else { return start() }
        restarting = true
        // The system proxy names the listener ports: after a restart that may have moved them,
        // point it at the new ones, or macOS keeps sending traffic to ports nobody listens on.
        let proxyWasOn = systemProxyOn
        stop()
        Task {
            defer { restarting = false }
            let deadline = Date().addingTimeInterval(20)
            while isActive && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
            guard !isActive else { lastActionError = L("内核停止超时"); report(NoticeCatalog.coreStopTimeout); return }
            start()
            guard proxyWasOn else { return }
            let ready = Date().addingTimeInterval(30)
            while state == .starting && Date() < ready { try? await Task.sleep(for: .milliseconds(100)) }
            await restoreSystemProxyAfterRestart()
        }
    }

    private func restoreSystemProxyAfterRestart() async {
        guard state == .running, !networkExtensionActive, pendingTakeover == nil else { return }
        do {
            try await HelperClient.ensureReady()
            try await writeSystemProxy(true, using: takeoverSystem)
            refreshSystemProxy()
        } catch {
            if !HelperPrompt.handle(error, retry: { [weak self] in Task { await self?.restoreSystemProxyAfterRestart() } }) {
                fail(L("重启后恢复系统代理"), error)
            }
        }
    }

    /// Synchronous stop used when the app quits, so the child never outlives it.
    func stopForQuit() {
        if let attachment {
            defaults.removePersistentDomain(forName: attachment.preferenceDomain)
            pollTask?.cancel()
            trafficPollTask?.cancel()
            eventTask?.cancel()
            eventRefreshTask?.cancel()
            return
        }
        HelperClient.restoreSystemProxySynchronously(ifNeeded: systemProxyOn)
        if EgressGuardState.shared.killSwitchOn, !keepKillSwitchAfterQuit { HelperClient.setKillSwitchSynchronously(enabled: false, tunnelSource: tunnelSource) }
        if networkExtensionActive { NetworkExtensionController.shared.stop(); return }
        if let pid = rootPID {
            if rootViaHelper {
                HelperClient.stopSynchronously()
                return
            }
            let sema = DispatchSemaphore(value: 0)
            let viaHelper = rootViaHelper
            Task.detached {
                try? await Core.stopRoot(pid: pid, viaHelper: viaHelper)
                sema.signal()
            }
            // Quitting must stay quick even if the root core hangs: give it 8 s, then go.
            _ = sema.wait(timeout: .now() + 8)
            return
        }
        guard let p = process else { return }
        stopping = true
        p.interrupt()
        let deadline = Date().addingTimeInterval(2)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate() }
        // SIGINT 2 s, SIGTERM 3 s, SIGKILL: quitting never waits more than ~7 s on a stuck core.
        let termDeadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < termDeadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        let killDeadline = Date().addingTimeInterval(2)
        while p.isRunning && Date() < killDeadline { usleep(50_000) }
        if !p.isRunning { p.waitUntilExit() }
    }

    func exited(code: Int32, statusKnown: Bool = true) {
        let wasStopping = stopping
        enhancedEndedUnexpectedly = !wasStopping && code != 0 && rootPID != nil && attachment == nil
        if let last = outputLines.finish() { parse(last) }
        pollTask?.cancel()
        eventTask?.cancel()
        eventTask = nil
        eventRefreshTask?.cancel()
        eventRefreshTask = nil
        runningSummary = nil
        setEventsConnected(false)
        activeConnections = []
        savePresentation()
        cancelAutomaticLatencyTests()
        process = nil
        networkExtensionActive = false
        rootPID = nil
        privileged = false
        stopping = false
        traffic = nil
        rateHistory = []
        displayedRates = DisplayedRates()
        resetStats()
        appendLog(level: "APP", message: statusKnown ? "core exited with status \(code)" : "core process ended; exit status unavailable")
        if wasStopping || code == 0 {
            state = .stopped
            if !wasStopping { events.post(NoticeCatalog.coreStopped) }
        } else {
            // What the core said as it ended (`@problem`), else that it exited.
            var notice = startupNotice ?? NoticeCatalog.coreExited(status: statusKnown ? code : nil)
            if startupNotice == nil { notice.raw = startupError }
            if attachment == nil {
                ReportCenter.shared.coreExited(status: statusKnown ? code : nil, reason: startupError)
                announceHeldKillSwitch(quietly: enhancedEndedUnexpectedly)
            }
            if notice.code == .listenInUse, let port = fatalProblem?.port {
                // Names the program that holds the port before saying so.
                state = .failed(notice.title)
                Task {
                    if let owner = ListenConflict.parseOwners(await ListenConflict.output(port: port)).first {
                        notice.reason = L("占用进程：\(owner.process)（\(owner.pid)）")
                    }
                    report(notice)
                }
            } else {
                failStart(notice)
            }
        }
        refreshSystemProxy()
        if !wasStopping { networkEnvironmentChanged() }
        // A crash or an outside shutdown keeps the kill switch on; only a stop the user
        // asked for (not a restart) lifts it.
        if wasStopping, !restarting, !holdKillSwitchThroughStop {
            Task { await releaseKillSwitch() }
            // A stop the user asked for: the system proxy is no longer Sluice's to keep.
            proxyClaimed = false
        }
    }

    private func resetStats() {
        setEventsConnected(false)
        stats = nil
        statsBeforeTraffic = true
        statsDue = false
        statsFallback = false
        statsHistory = []
        trafficPollTask?.cancel()
        trafficPollTask = nil
        pollHistory = TrafficHistory()
        lastEventTimeMs = nil
        policyRateHistory = []
        displayedRates = DisplayedRates()
        displayedConnectionRates = [:]
        connectionRatesSampleAt = nil
        activeConnectionsLoaded = false
        connectionsLoaded = false
        policiesLoaded = false
    }
}
