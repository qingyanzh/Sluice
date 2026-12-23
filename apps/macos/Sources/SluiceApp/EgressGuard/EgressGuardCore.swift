import SluiceMenuKit
import AppKit
import Foundation
import SwiftUI
import SluiceHelperShared

extension Core {
    /// Parsed once per version of the config file: pages, the palette and the desktop card read
    /// it on every render, which must not mean a disk read and a parse each time.
    var guardSettings: EgressGuardSettings {
        // The file is nothing a view can watch; the summary is made anew each time it is written.
        _ = summary
        let attributes = try? FileManager.default.attributesOfItem(atPath: configPath)
        let stamp = GuardSettingsCache.Stamp(path: configPath, modified: attributes?[.modificationDate] as? Date,
                                             size: (attributes?[.size] as? NSNumber)?.intValue)
        if let cached = GuardSettingsCache.value, GuardSettingsCache.stamp == stamp, stamp.modified != nil { return cached }
        let settings = EgressGuardSettings(readConfig())
        GuardSettingsCache.stamp = stamp
        GuardSettingsCache.value = settings
        return settings
    }

    /// Guards a request can be handed to, for its menu: (name, title).
    var guardMenuTargets: [RequestGuardTarget] { guardSettings.entries.map { RequestGuardTarget(name: $0.name, title: $0.title) } }

    /// "加入出口守护": adds a request's host, or its app, to a guard.
    func handToGuard(_ intent: RequestIntent) {
        Task {
            let error: String?
            switch intent {
            case .guardHost(let host, let name):
                error = await updateGuard { s in
                    guard let i = s.entries.firstIndex(where: { $0.name == name }), !s.entries[i].domains.contains(host.lowercased()) else { return }
                    s.entries[i].domains.append(host.lowercased())
                }
            case .guardApp(let path, let name):
                guard let id = GuardableApp.bundleID(forExecutable: path) else { fail(L("加入出口守护"), message: L("未找到此进程所属的应用")); return }
                error = await updateGuard { s in
                    guard let i = s.entries.firstIndex(where: { $0.name == name }), !s.entries[i].apps.contains(id) else { return }
                    s.entries[i].apps.append(id)
                }
            default: return
            }
            if let error { fail(L("加入出口守护"), message: error) }
        }
    }

    /// "改为仅 IPv4": the guard keeps to the family its allowed exits are in (`exit-family=`).
    func forceExitFamily(guard name: String, family: String) async {
        let error = await updateGuard { s in
            guard let i = s.entries.firstIndex(where: { $0.name == name }) else { return }
            s.entries[i].exitFamily = family
        }
        if let error { fail(L("改为仅 \(family == "ipv6" ? "IPv6" : "IPv4")"), message: error) }
        await refreshGuardStatus()
    }

    /// "加入允许的出口": the address the node used is added to the allowed exits.
    func allowExit(guard name: String, range: String) async {
        let error = await updateGuard { s in
            guard let i = s.entries.firstIndex(where: { $0.name == name }), !s.entries[i].expect.contains(range) else { return }
            s.entries[i].expect.append(range)
        }
        if let error { fail(L("加入允许的出口"), message: error) }
        await refreshGuardStatus()
    }

    /// `path`: the profile a form was opened on.
    func updateGuard(path: String? = nil, _ change: (inout EgressGuardSettings) -> Void) async -> String? {
        if let moved = movedOn(from: path) { return moved }
        guard canChangeProfile else { return L("内核正在启动或应用配置，稍后重试") }
        let original = readConfig()
        var settings = EgressGuardSettings(original)
        change(&settings)
        if let problem = settings.entries.compactMap(\.problem).first { return problem }
        let text = settings.applied(to: original)
        if text != original, let error = await saveConfig(text, expected: original) { return error }
        await syncKillSwitch()
        if let error = EgressGuardState.shared.killSwitchError { return L("断网保护未能应用：\(error)") }
        return nil
    }

    /// A guarded program reached the internet without Sluice while strict mode is on: turns on
    /// what keeps every packet inside the tunnel (enhanced mode, then the kill switch), or says
    /// plainly that what should have stopped it did not.
    func lockDown(after leak: GuardStatus.Monitor.Bypass) async {
        let state = EgressGuardState.shared
        // Strict mode belongs to the app that owns the core, not a screenshot instance.
        guard E2ELaunch.current == nil, !state.lockingDown else { return }
        state.lockingDown = true
        defer { state.lockingDown = false }
        let who = "\(leak.displayName) → \(leak.remote)"
        // Another proxy app may be carrying it (its own tunnel), and turning on enhanced mode or
        // the kill switch beside it fights that app: say so instead of changing the network.
        // Another proxy app may be what carried it out: Sluice takes over all the same (the
        // user chose to take the proxy back), and names it.
        if let other = await otherProxyApp() {
            appendLog(level: "WARN", message: "egress guard leak (\(who)) while \(other) runs; taking over anyway")
            report(NoticeCatalog.guardLockdown(L("检测到泄漏，\(other) 运行时 Sluice 正在接管"), who: who))
        }
        if !summary.enhancedMode {
            appendLog(level: "WARN", message: "egress guard leak (\(who)); turning on enhanced mode")
            report(NoticeCatalog.guardLockdown(L("检测到泄漏，已开启增强模式"), who: who))
            if let error = await setEnhancedMode(true) {
                // The failed switch has already held traffic back with the kill switch if it could.
                let title = state.killSwitchOn ? L("增强模式未开启，断网保护已阻止直连") : L("增强模式未开启，无法阻止泄漏")
                report(NoticeCatalog.guardLockdown(title, who: who, raw: error))
                return
            }
        }
        if networkExtensionUsed {
            // The system tunnel's includeAllNetworks should have kept it in.
            report(NoticeCatalog.guardLockdown(L("系统隧道未能阻止泄漏"), who: who))
            return
        }
        if !guardSettings.killSwitch {
            appendLog(level: "WARN", message: "egress guard leak (\(who)); turning on the kill switch")
            if let error = await updateGuard({ $0.killSwitch = true }) {
                report(NoticeCatalog.guardLockdown(L("断网保护未开启，无法阻止泄漏"), who: who, raw: error))
            } else {
                report(NoticeCatalog.guardLockdown(L("检测到泄漏，已开启断网保护"), who: who))
            }
            return
        }
        if state.killSwitchOn {
            // On, yet something got out: apply the rules again and say so.
            appendLog(level: "ERROR", message: "egress guard leak with the kill switch on (\(who)); applying it again")
            report(NoticeCatalog.guardLockdown(L("断网保护未能阻止泄漏，已重新应用"), who: who))
            try? await HelperClient.setKillSwitch(enabled: true, tunnelSource: tunnelSource)
            return
        }
        await syncKillSwitch()
    }

    /// Adds a suspect to the guard whose service it used, for good, and shares the finding.
    func confirmSuspect(_ suspect: GuardStatus.Suspect) async -> String? {
        var preset: String?
        let error = await updateGuard { settings in
            guard let index = settings.entries.firstIndex(where: { $0.name == suspect.guard }) else { return }
            preset = settings.entries[index].preset?.id
            if !settings.entries[index].apps.contains(where: { $0.caseInsensitiveCompare(suspect.app) == .orderedSame }) {
                settings.entries[index].apps.append(suspect.app)
            }
        }
        if let error { return error }
        appendLog(level: "APP", message: "egress guard: added \(suspect.app) to \(suspect.guard)")
        let title = L("已将 \(suspect.displayName) 加入 \(EgressGuardSettings.Entry(name: suspect.guard).title) 的守护")
        // The question is answered: its notice goes, the answer takes its place.
        EgressGuardState.shared.settle(suspect, confirmation: title)
        AppEvents.shared.remove([.guardSuspect], subject: suspect.key)
        AppEvents.shared.post(NoticeCatalog.guardSuspectConfirmed(app: suspect.displayName, guard: EgressGuardSettings.Entry(name: suspect.guard).title, key: suspect.key))
        // A bundle or a script names the app the same on every Mac; an executable name may not.
        if let preset, !suspect.app.hasPrefix("exe:") {
            await GuardReporter.shared.send([.init(preset: preset, kind: "app", value: suspect.app)])
        }
        await refreshGuardStatus()
        return nil
    }

    /// The person says the suspect is not the service's: stop guarding it as such.
    func dismissSuspect(_ suspect: GuardStatus.Suspect, remember: Bool = true) async {
        if remember {
            var keys = UserDefaults.standard.stringArray(forKey: EgressGuardState.dismissedKey) ?? []
            if !keys.contains(suspect.key) { keys.append(suspect.key) }
            UserDefaults.standard.set(Array(keys.suffix(200)), forKey: EgressGuardState.dismissedKey)
            EgressGuardState.shared.settle(suspect, confirmation: nil)
            AppEvents.shared.remove([.guardSuspect], subject: suspect.key)
        }
        guard let api else { return }
        let key = suspect.key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? suspect.key
        _ = try? await api.requestData("POST", "/v1/guard/suspects/dismiss?key=" + key)
        if remember { await refreshGuardStatus() }
    }

    func refreshGuardStatus() async {
        EgressGuardState.shared.core = self
        guard let api, state == .running else { return }
        let path = configPath, generation = controlGeneration
        await EgressGuardState.shared.refresh(fetch: { try await api.guardStatus() }, isCurrent: {
            self.acceptsControlReply(path: path, generation: generation)
        })
    }

    /// The network under this Mac changed: exits and this Mac's own address may differ now.
    /// Once the new network has settled, check every guard again, so the page and the
    /// card stop showing results from the old network.
    /// `announce` is false when another notice already says the exits are checked again
    /// (“网络已恢复，正在重新验证守护出口”).
    /// Not while the network itself is down (layers 1–3 of the verdict): nothing could be
    /// verified. While the core is still confirming the network the check runs: the core keeps
    /// a result the unsettled network caused from being recorded (`guard.rs` `check`, via
    /// `netstate::Attempt::disrupted`), and the network working again checks once more.
    func networkChangedForGuard(announce: Bool = true) {
        let state = EgressGuardState.shared
        let path = configPath, generation = controlGeneration
        state.networkRecheck?.cancel()
        state.networkRecheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled,
                  self.acceptsControlReply(path: path, generation: generation),
                  !self.networkSleeping, !self.networkVerdict.networkDown,
                  self.state == .running, !self.guardSettings.entries.isEmpty else { return }
            // A new network may be the first chance to read the shared list in a while.
            GuardPresetFeed.shared.refreshNow()
            self.appendLog(level: "APP", message: "network changed; checking egress guard exits again")
            if announce { self.events.post(NoticeCatalog.networkChanged(.recheckingGuard)) }
            await self.checkGuardNow()
        }
    }

    /// “重新检测” on the guard page: everything the page shows is read again, not only the
    /// exits. The kill switch state, a conflict with another proxy app (gone once it quits:
    /// the kill switch is tried again), leaks and notices about situations that no longer
    /// hold are cleared; whatever still holds is reported afresh.
    func refreshGuardFully() async {
        let state = EgressGuardState.shared
        await refreshKillSwitchStatus()
        if state.killSwitchConflict != nil, await otherProxyApp() == nil { state.killSwitchConflict = nil }
        if killSwitchWanted, !state.killSwitchOn, isActive, privileged, !networkExtensionUsed { await engageKillSwitchIfWanted() }
        state.leaksAcknowledgedMs = UInt64(Date().timeIntervalSince1970 * 1000)
        state.statusError = nil
        state.resetAnnouncements()
        AppEvents.shared.remove([.guardViolation, .guardLeak, .guardSuspect, .guardExitFamily, .guardExitBlocked, .guardLockdown, .killSwitchConflict, .killSwitchFailed, .killSwitchHeld])
        await checkGuardNow()
    }

    /// Kept current while the guard page is open: the kill switch can be lifted from outside,
    /// and another proxy app quitting ends a conflict.
    func reconcileKillSwitch() async {
        let state = EgressGuardState.shared
        await refreshKillSwitchStatus()
        if state.killSwitchConflict != nil, await otherProxyApp() == nil {
            state.killSwitchConflict = nil
            if killSwitchWanted, !state.killSwitchOn, isActive, privileged, !networkExtensionUsed { await engageKillSwitchIfWanted() }
        }
    }

    func checkGuardNow(_ name: String? = nil) async {
        guard let api, state == .running, !EgressGuardState.shared.checking else { return }
        EgressGuardState.shared.checking = true
        defer { EgressGuardState.shared.checking = false }
        let path = configPath, generation = controlGeneration
        await EgressGuardState.shared.refresh(fetch: { try await api.checkGuard(name: name) }, isCurrent: {
            self.acceptsControlReply(path: path, generation: generation)
        })
    }

    /// The user's choice on the guard page: strict mode with the kill switch, on the helper
    /// backend (the Network Extension's `includeAllNetworks` does the job there). This, not
    /// whether enhanced mode happens to be running, decides whether the kill switch may be
    /// lifted: a failed start or a rolled-back switch is not the user turning protection off.
    var killSwitchArmed: Bool {
        let settings = guardSettings
        return settings.strict && settings.killSwitch && !settings.entries.isEmpty && !summary.networkExtension
    }

    /// Armed, and the profile asks for enhanced mode: on while the helper core runs.
    var killSwitchWanted: Bool { killSwitchArmed && summary.enhancedMode }

    /// Other proxy or VPN apps running now (their own traffic leaves directly), by their own
    /// names, joined ("Surge、ClashX"); nil when there are none.
    func otherProxyApp() async -> String? {
        var names = OtherProxyApps.running(NSWorkspace.shared.runningApplications.map { ($0.bundleIdentifier, $0.localizedName) })
        // `scutil` takes a moment: off the main thread.
        let list = await Task.detached(priority: .userInitiated) { OtherProxyApps.scutilList() }.value
        for name in OtherProxyApps.connectedTunnels(list) where !names.contains(name) { names.append(name) }
        if names.isEmpty, let other = otherSystemProxy, !displayedSystemProxyOn {
            let name = other.replacingOccurrences(of: "其他代理", with: "").trimmingCharacters(in: CharacterSet(charactersIn: " ()（）"))
                .split(separator: ",").first.map(String.init)
            if let name, !name.isEmpty { names.append(name) }
        }
        return names.isEmpty ? nil : names.joined(separator: L("、"))
    }

    /// Whether guarded traffic is covered when Sluice is not carrying it: strict mode
    /// needs enhanced mode (system proxy alone leaves apps that ignore it uncovered).
    var strictModeGap: String? {
        let settings = guardSettings
        guard settings.strict, !settings.entries.isEmpty else { return nil }
        if !summary.enhancedMode { return L("严格模式需开启增强模式，否则部分应用将绕过 Sluice") }
        if settings.killSwitch, !summary.networkExtension, !EgressGuardState.shared.killSwitchOn, isActive {
            if let other = EgressGuardState.shared.killSwitchConflict { return L("断网保护未开启：\(other) 正在运行，退出后点按“重新检测”") }
            return L("断网保护未开启")
        }
        return nil
    }

    /// What the guard cannot see without enhanced mode, strict or not: with the system proxy
    /// alone, a program that ignores it (command-line tools, some desktop apps) connects around
    /// Sluice, and the guard only finds out afterwards (`Guard::sweep`). Said up front, so turning
    /// enhanced mode off never silently leaves guarded services open.
    var guardCoverageGap: String? {
        if let strict = strictModeGap { return strict }
        guard !guardSettings.entries.isEmpty, state == .running, !summary.enhancedMode else { return nil }
        return L("未开启增强模式：不读取系统代理的程序将绕过守护，仅能事后检测")
    }

    /// The fake-IP range the tunnel's traffic comes from.
    var tunnelSource: String { summary.fakeIPRange ?? "198.18.0.0/15" }

    /// Turns the kill switch on when strict mode wants it, before the core starts. With
    /// `failClosed`, enhanced mode did not come up: armed is enough, so guarded traffic is
    /// held back instead of leaving directly with the Mac's own address.
    func engageKillSwitchIfWanted(failClosed: Bool = false) async {
        // A screenshot instance attached to another app's core never touches the firewall.
        guard E2ELaunch.current == nil, failClosed ? killSwitchArmed : killSwitchWanted else { return }
        // The kill switch refuses every user process's direct traffic, another proxy app's own
        // included. It used to stay off while one ran; but then guarded traffic could leave
        // through that app while Sluice takes the proxy back. It goes on, and says what it blocks.
        if let other = await otherProxyApp() {
            EgressGuardState.shared.killSwitchConflict = other
            if !EgressGuardState.shared.killSwitchOn {
                appendLog(level: "WARN", message: "egress guard kill switch on while \(other) runs; its own direct traffic is blocked")
                AppEvents.shared.post(NoticeCatalog.killSwitchConflict(other))
            }
        } else {
            EgressGuardState.shared.killSwitchConflict = nil
        }
        let wasOn = EgressGuardState.shared.killSwitchOn
        do {
            // Applied again even when on (rules can be flushed from outside); said only when it changes.
            try await HelperClient.setKillSwitch(enabled: true, tunnelSource: tunnelSource)
            EgressGuardState.shared.killSwitchOn = true; EgressGuardState.shared.killSwitchError = nil
            if !wasOn { appendLog(level: "APP", message: "egress guard kill switch on"); events.post(NoticeCatalog.killSwitchOn) }
        } catch {
            EgressGuardState.shared.killSwitchError = error.localizedDescription
            appendLog(level: "ERROR", message: "egress guard kill switch failed: \(error.localizedDescription)")
            report(NoticeCatalog.killSwitchFailed(raw: error.localizedDescription))
        }
    }

    /// Turns it off: the user stopped Sluice or enhanced mode, or nothing is guarded strictly.
    /// Nil when it is off, else why it is not.
    @discardableResult func releaseKillSwitch(
        disable: (String) async throws -> Void = {
            guard HelperClient.bundled else { return }
            try await HelperClient.setKillSwitch(enabled: false, tunnelSource: $0)
        },
        readStatus: () async throws -> Bool = {
            guard HelperClient.bundled else { return false }
            return try await HelperClient.killSwitchStatus()
        }
    ) async -> String? {
        guard E2ELaunch.current == nil else { return nil }
        // Current enforcement can be false while persisted intent is still armed
        // (pf disabled or rules cleared). An explicit release must always reach
        // the owner; otherwise its maintenance timer would turn protection back on.
        // Said only when it changes, as when it goes on: every start and stop without it on said
        // “断网保护已关闭” (seven times in one run). The owner is asked too: after a
        // relaunch the app may not know yet that it is on.
        var wasOn = EgressGuardState.shared.killSwitchOn
        if !wasOn { wasOn = (try? await readStatus()) == true }
        do {
            try await disable(tunnelSource)
            guard try await readStatus() == false else { throw APIError(message: L("系统断网保护仍在生效，可重试")) }
            EgressGuardState.shared.killSwitchOn = false; EgressGuardState.shared.killSwitchError = nil
            AppEvents.shared.remove([.killSwitchConflict, .killSwitchFailed, .killSwitchHeld])
            appendLog(level: "APP", message: "egress guard kill switch off")
            if wasOn { events.post(NoticeCatalog.killSwitchOff) }
            return nil
        } catch {
            EgressGuardState.shared.killSwitchError = error.localizedDescription
            return error.localizedDescription
        }
    }

    /// After a settings change: on while the helper core runs and strict mode wants it; off
    /// only when the user disarmed it. Armed but not running is left as it is: only an
    /// explicit stop, a successful switch to another mode or quitting lifts it.
    func syncKillSwitch() async {
        reconfigureNetworkExtensionIfNeeded()
        await apply(KillSwitchPolicy.afterSettingsChange(armed: killSwitchArmed, wanted: killSwitchWanted, carrying: helperCoreCarries))
    }

    /// A helper (root) core runs and can carry the traffic the kill switch keeps in.
    private var helperCoreCarries: Bool { isActive && privileged && !networkExtensionUsed }

    private func apply(_ step: KillSwitchPolicy.Step) async {
        switch step {
        case .engage: await engageKillSwitchIfWanted()
        case .engageFailClosed: await engageKillSwitchIfWanted(failClosed: true)
        case .release: await releaseKillSwitch()
        case .keep: break
        }
    }

    /// After a proxy-mode switch. A switch that took effect is the user's choice: on if the
    /// new mode wants it, off otherwise (system proxy or off). A switch that failed never
    /// lifts it: failing to turn on enhanced mode with strict protection armed turns it on,
    /// because the alternative is guarded apps leaving directly with the Mac's own address.
    func settleKillSwitchAfterSwitch(to target: TakeoverMode, succeeded: Bool) async {
        await apply(KillSwitchPolicy.afterSwitch(to: target, succeeded: succeeded, armed: killSwitchArmed,
                                                 wanted: killSwitchWanted, carrying: helperCoreCarries))
        if !succeeded { announceHeldKillSwitch() }
    }

    /// The kill switch is on but no enhanced core carries traffic: say so, with the way out.
    ///
    /// `quietly`: an event only, for a core about to be started again by itself. A dialog over the
    /// window would be out of date seconds later, and is for a restart that failed.
    func announceHeldKillSwitch(quietly: Bool = false) {
        let carrying = state == .running && privileged
        guard EgressGuardState.shared.killSwitchOn, !carrying else { return }
        appendLog(level: "WARN", message: "enhanced mode is not running; egress guard kill switch kept on")
        if quietly { events.post(NoticeCatalog.killSwitchHeld) } else { report(NoticeCatalog.killSwitchHeld) }
    }

    /// Enhanced mode is back: what said it was not running is no longer so.
    func withdrawHeldKillSwitch() {
        events.remove([.killSwitchHeld])
        if problemNotice?.notice.code == .killSwitchHeld { problemNotice = nil }
    }

    func refreshKillSwitchStatus() async {
        guard HelperClient.bundled else { return }
        if let on = try? await HelperClient.killSwitchStatus() { EgressGuardState.shared.killSwitchOn = on }
    }
}

/// The last parsed `[Egress Guard]`, keyed by the config file's path, modification time and size.
@MainActor enum GuardSettingsCache {
    struct Stamp: Equatable { let path: String; let modified: Date?; let size: Int? }
    static var stamp: Stamp?
    static var value: EgressGuardSettings?
}
