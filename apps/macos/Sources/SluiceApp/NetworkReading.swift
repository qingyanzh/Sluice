import AppKit
import Foundation
import SwiftUI

// The core's network reading as `Core` keeps it, and the notices it leads to. The network's
// conclusion is the core's verdict, put into words in one model (`Core.networkVerdict`,
// `NetworkVerdictPresentation`); nothing here judges the network. The app keeps only two facts
// of its own: the link (`Core.linkUp`) for when no core reading speaks for it, and whether the
// network itself was down since it last worked (`Core.networkWasDown`), so that it working
// again rechecks the guard.

/// Both physical monitors must report before an initial “disconnected”; a path
/// change on the unused interface must not mark a working connection offline.
struct PhysicalNetworkAvailability {
    private var paths: [String: Bool] = [:]
    mutating func update(_ interface: String, connected: Bool) -> Bool? {
        paths[interface] = connected
        if paths.values.contains(true) { return true }
        return paths["wifi"] != nil && paths["ethernet"] != nil ? false : nil
    }
}

extension Core {
    /// The network's conclusion in words, with its evidence and source: the one model every
    /// page reads (stage 2b). The core's verdict while it runs; otherwise only the link.
    var networkVerdict: NetworkVerdictPresentation {
        NetworkVerdictPresentation.make(running: state == .running, path: corePath, connectivity: coreConnectivity,
                                        link: linkUp)
    }

    /// A running core that reports the network: NWPath (the fallback in `SluiceApp.swift`) is
    /// then ignored, link and network changes included.
    var coreOwnsTheNetwork: Bool { state == .running && coreConnectivity != nil }

    /// The running core is authoritative. A failed request keeps the last reading;
    /// the epoch includes the control generation so replacement cores cannot look stale.
    func refreshCoreNetwork(_ api: APIClient) async {
        let control = controlGeneration, path = configPath
        guard let status = try? await api.status(), !Task.isCancelled,
              controlGeneration == control, configPath == path, state == .running else { return }
        receiveCoreNetwork(connectivity: status.connectivity, path: status.path)
    }

    /// A `connectivity` event: its path is applied at once; the gate fields come with the
    /// next status reading.
    func receiveCoreNetworkEvent(_ event: CoreConnectivityEvent) {
        guard let path = event.path else { return }
        receiveCoreNetwork(connectivity: coreConnectivity, path: path)
    }

    /// The core's reading. Takeover recovery and the guard's recheck follow a change of the
    /// network's generation only (design rule 6), never a layer's result: a check that starts
    /// to succeed again is not a new network.
    func receiveCoreNetwork(connectivity: CoreConnectivity?, path: CoreNetworkPath?) {
        var changed = false
        if let generation = path?.generation ?? connectivity?.generation {
            let next = CoreNetworkEpoch(control: controlGeneration, generation: generation)
            guard next.accepts(after: coreNetworkEpoch) else { return }
            changed = next.changed(from: coreNetworkEpoch)
            coreNetworkEpoch = next
        } else {
            coreNetworkEpoch = nil
        }
        let verdictBefore = networkVerdict
        coreConnectivity = connectivity
        let exitBefore = corePath?.verdict
        corePath = path
        if !networkSleeping {
            let announced = networkNoticeOut, wasDown = networkWasDown
            noteCoreLink(path: path, connectivity: connectivity)
            noteNetworkOutage()
            publishNetworkChange(from: verdictBefore)
            // The network or the exit came back on the same network: the guard's exits are
            // checked again (“网络已恢复，正在重新验证守护出口” when that notice went out).
            // Never takeover recovery: that follows a new generation only.
            let networkBack = wasDown && networkVerdict.networkWorks
            let exitBack = exitBefore == .init(layer: .exit, state: .failed) && path?.verdict.state == .ok
            if !changed, networkBack || exitBack { networkRecovered(announce: !announced) }
        }
        if changed { networkGenerationChanged() }
    }

    /// A new network under this Mac (the core's generation): takeover recovery and the guard.
    /// After an announced outage “网络已恢复，正在重新验证守护出口” follows once the new network
    /// works, so the guard's recheck does not announce itself as well.
    func networkGenerationChanged() {
        let announce = !networkNoticeOut
        if let override = networkReactionOverride { override(.newGeneration(announce: announce)); return }
        networkEnvironmentChanged()
        networkChangedForGuard(announce: announce)
    }

    /// The network or the exit works again on the same network: only the guard rechecks.
    func networkRecovered(announce: Bool) {
        if let override = networkReactionOverride { override(.recovered); return }
        networkChangedForGuard(announce: announce)
    }

    func hasPrimaryNetworkService() async -> Bool {
        if state == .running, let api, let status = try? await api.status(), let primary = status.primaryService { return primary }
        return await SystemProxy.hasPrimaryService()
    }

    /// The system's link report (NWPath), the fallback in `SluiceApp.swift`: it decides only
    /// while no core reading speaks for the link (no core, or a core that sends no reading).
    func physicalNetworkAvailabilityChanged(_ connected: Bool) {
        guard !networkSleeping, corePath == nil, coreConnectivity == nil, linkUp != connected else { return }
        let before = networkVerdict
        linkUp = connected
        noteNetworkOutage()
        publishNetworkChange(from: before)
    }

    /// The core's link layer, kept as the link so that a core that stops leaves the link it
    /// last saw (the system's monitor stays quiet while the core reports the network). A core
    /// older than the path states the link in `connectivity`.
    private func noteCoreLink(path: CoreNetworkPath?, connectivity: CoreConnectivity?) {
        if let path {
            if let link = path.report(.link), link.state != .unknown { linkUp = link.state == .ok }
        } else if let connectivity {
            switch connectivity.state {
            case "offline": linkUp = false
            case "online", "connected": linkUp = true
            default: break
            }
        }
    }

    /// Layers 1–3 failed since the network last worked (`networkWasDown`): set while the
    /// verdict says the network is down, kept while the core is still confirming it, cleared
    /// once the network works again.
    private func noteNetworkOutage() {
        let verdict = networkVerdict
        if verdict.networkDown { networkWasDown = true } else if verdict.networkWorks { networkWasDown = false }
    }

    /// “重新检测”: asks the running core to check the path again (`POST /v1/network/check`);
    /// the results come back as `connectivity` events. Without a core there is nothing to ask:
    /// the app never checks the network itself. It never starts takeover recovery.
    func recheckNetwork() async {
        guard state == .running, let api else { return }
        await requestNetworkCheck { try await api.checkNetwork() }
    }

    /// The activity page appeared (design rule 5): while the exit layer is unknown and the
    /// network below it works, the core is asked once for its exit check alone. At most once per
    /// appearance and not again within two minutes (the core's own demand window); never for a
    /// core without the endpoint, until another core runs.
    func demandExitCheck(now: Date = Date()) async {
        // Only for a page someone can see: never from a hidden or minimised window.
        guard state == .running, windowVisible, exitCheckOverride != nil || api != nil else { return }
        guard networkVerdict.wantsExitCheck, exitCheckDemand.allows(control: controlGeneration, now: now) else { return }
        let control = controlGeneration
        exitCheckDemand.asked(control: control, now: now)
        // A missing API is no answer about the core (it throws); only a real 404 is “unsupported”.
        let check = exitCheckOverride ?? { [weak self] in
            guard let api = self?.api else { throw CancellationError() }
            return try await api.checkExit()
        }
        let answer: CoreNetworkPath??
        do { answer = try await check() } catch { return }
        guard !Task.isCancelled, controlGeneration == control else { return }
        guard let path = answer ?? nil else { exitCheckDemand.unsupported(control: control); return }
        receiveCoreNetwork(connectivity: coreConnectivity, path: path)
    }

    /// The core left `.running` (stopped, exited, failed, restarting): its verdict goes with
    /// it and only the system's link is left. A notice about the core's verdict is withdrawn
    /// without a “网络已恢复”: nothing came back, Sluice just no longer judges.
    func coreLeftRunning() {
        let reported = corePath != nil || coreConnectivity != nil
        corePath = nil; coreConnectivity = nil; coreNetworkEpoch = nil
        if let systemLink { linkUp = systemLink }
        networkWasDown = networkVerdict.networkDown
        guard reported, !networkVerdict.networkDown else { return }
        networkNoticeTask?.cancel(); networkNoticeTask = nil
        if networkNoticeOut {
            networkNoticeOut = false
            events.remove([.networkOffline, .networkRestored])
        }
    }

    /// Asks the core for a new check and applies the path it answers with.
    func requestNetworkCheck(_ check: () async throws -> CoreNetworkPath) async {
        guard !networkChecking, !networkSleeping else { return }
        let control = controlGeneration
        networkChecking = true
        defer { networkChecking = false }
        guard let path = try? await check(), !Task.isCancelled, controlGeneration == control else { return }
        receiveCoreNetwork(connectivity: coreConnectivity, path: path)
    }

    /// One notice per outage of the network itself (layers 1–3 of the verdict, `networkDown`),
    /// and none for a network that comes back within its grace period (`NetworkNoticeGrace`):
    /// waking up, the interface takes a few seconds. A failed exit is the node's problem and
    /// never announces one (design-notes “单个节点坏，直连正常”). The words are the verdict's
    /// (`NoticeCatalog.networkOffline`); “网络已恢复” only once the network works again, not
    /// while the core is still confirming it.
    private func publishNetworkChange(from before: NetworkVerdictPresentation) {
        let now = networkVerdict
        if now.networkDown, !before.networkDown {
            guard networkNoticeTask == nil, !networkNoticeOut else { return }
            let grace = networkNoticeGraceOverride ?? NetworkNoticeGrace.seconds(sinceWake: lastWakeAt.map { Date().timeIntervalSince($0) })
            networkNoticeTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(grace)) } catch { return }
                guard let self else { return }
                self.networkNoticeTask = nil
                let verdict = self.networkVerdict
                guard verdict.networkDown, !self.networkSleeping, !self.networkNoticeOut else { return }
                self.networkNoticeOut = true
                self.events.remove([.networkOffline, .networkRestored])
                self.events.post(NoticeCatalog.networkOffline(verdict))
            }
        } else if now.networkWorks, !before.networkWorks {
            networkNoticeTask?.cancel(); networkNoticeTask = nil
            guard networkNoticeOut else { return }
            networkNoticeOut = false
            events.remove([.networkOffline, .networkRestored])
            events.post(NoticeCatalog.networkRestored(rechecking: state == .running))
        }
    }

    /// Whether background network work (account sync, shared lists, update checks) may run
    /// now: what the core says while it runs; otherwise the physical link, and not in the
    /// first seconds after a wake.
    func networkReadyForBackground() async -> Bool {
        guard !networkSleeping else { return false }
        if state == .running, let api, let connectivity = (try? await api.status())?.connectivity {
            return Self.coreAllowsBackground(connectivity)
        }
        return NetworkNoticeGrace.backgroundMayRun(sinceWake: lastWakeAt.map { Date().timeIntervalSince($0) },
                                                   physicalConnected: linkUp)
    }
}

extension Core {
    /// The core's background gate: `ready` (closed by a login page or an outage too), or
    /// `settled` from a core older than the path; never in a dark wake.
    nonisolated static func coreAllowsBackground(_ connectivity: CoreConnectivity) -> Bool {
        (connectivity.ready ?? connectivity.settled) && connectivity.darkWake != true
    }
}

/// How long a network problem lasts before it is announced, and when background work may run
/// without the core's word. Pure, for tests.
enum NetworkNoticeGrace {
    /// After a wake the interface, DHCP and the proxy sessions take seconds to come back.
    static func seconds(sinceWake: TimeInterval?) -> Double {
        if let sinceWake, sinceWake < 60 { return max(10, 30 - sinceWake) }
        return 10
    }

    static func backgroundMayRun(sinceWake: TimeInterval?, physicalConnected: Bool?) -> Bool {
        if let sinceWake, sinceWake < 10 { return false }
        return physicalConnected != false
    }
}

/// The one place background network work waits for a network that works
/// (`Core.networkReadyForBackground`). Without a core (tests, previews) it never waits.
@MainActor final class NetworkGate {
    static let shared = NetworkGate()
    weak var core: Core?

    func isReady() async -> Bool { await core?.networkReadyForBackground() ?? true }

    /// Returns once background work may run, checking every few seconds.
    func wait() async {
        while !Task.isCancelled, !(await isReady()) {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }
}

/// First reading (including a replacement core) establishes a baseline. Only the
/// same core's generation change denotes a network transition.
struct CoreNetworkEpoch: Equatable {
    let control: UUID
    let generation: UInt64
    func accepts(after previous: Self?) -> Bool {
        previous.map { $0.control != control || generation >= $0.generation } ?? true
    }
    func changed(from previous: Self?) -> Bool {
        previous.map { $0.control == control && $0.generation < generation } ?? false
    }
}

/// When the activity page may ask the core for its exit check: once per two minutes for one core
/// (`Core.controlGeneration`), never again for a core that does not have the endpoint.
struct ExitCheckDemand: Equatable {
    static let spacing: TimeInterval = 120
    private var lastAsked: (control: UUID, at: Date)?
    private var unsupportedControl: UUID?

    static func == (a: Self, b: Self) -> Bool {
        a.lastAsked?.control == b.lastAsked?.control && a.lastAsked?.at == b.lastAsked?.at && a.unsupportedControl == b.unsupportedControl
    }

    func allows(control: UUID, now: Date) -> Bool {
        if unsupportedControl == control { return false }
        guard let last = lastAsked, last.control == control else { return true }
        let elapsed = now.timeIntervalSince(last.at)
        return elapsed < 0 || elapsed >= Self.spacing
    }
    mutating func asked(control: UUID, now: Date) { lastAsked = (control, now) }
    mutating func unsupported(control: UUID) { unsupportedControl = control }
}

/// Asks the core for its exit check alone; nil from a core without the endpoint.
typealias ExitCheckRequest = () async throws -> CoreNetworkPath?
