import AppKit
import Foundation
import SwiftUI

/// The phase the pages read today (stage 2b moves them to `NetworkVerdictPresentation`).
/// While the core runs, the phase is its verdict and nothing else: layers 1–3 failing are the
/// network's problems, a failed exit is not (it is the node's). Without a core the app has no
/// verdict of its own: the phase is the system's link report (NWPath) and nothing more.
struct NetworkHealth: Equatable {
    enum Phase { case unknown, checking, available, disconnected, unavailable, recovering }
    /// What decides the phase while the core runs. nil: no core; the system's link decides.
    enum CoreReading: Equatable {
        case path(CoreNetworkPath)
        /// A core older than the path: its `connectivity` states the link only.
        case legacy(CoreConnectivity)
        /// A core that sends no network reading at all: the system's link report.
        case silent
    }
    private(set) var phase: Phase = .unknown
    private(set) var physicalConnected: Bool?
    private(set) var core: CoreReading?

    var needsAttention: Bool { [.disconnected, .unavailable, .recovering].contains(phase) }
    var title: String {
        switch phase {
        case .disconnected: "网络已断开"
        case .unavailable: "已连接网络，但暂时无法联网"
        case .recovering: "网络已连接，正在检查联网状态"
        case .unknown, .checking: "正在检查网络"
        case .available: "网络可用"
        }
    }

    /// The link alone: no core, or a core that reports nothing about the network.
    private var linkPhase: Phase { physicalConnected.map { $0 ? .available : .disconnected } ?? .unknown }

    /// The system's link report (NWPath): the whole story only without a core reading.
    mutating func physicalPath(_ connected: Bool) {
        switch core {
        case .path, .legacy: return   // the core's link layer speaks for the link
        case .silent, nil: physicalConnected = connected; phase = linkPhase
        }
    }

    /// The running core's reading. The phase follows the core's verdict: the lowest failed
    /// layer; a layer still being proven after an outage keeps “recovering”.
    mutating func receive(core reading: CoreReading) {
        core = reading
        let confirming: Phase = needsAttention ? .recovering : .checking
        switch reading {
        case .path(let path):
            if let link = path.report(.link), link.state != .unknown { physicalConnected = link.state == .ok }
            switch (path.verdict.state, path.verdict.layer) {
            case (.ok, _), (.failed, .exit?): phase = .available
            case (.failed, .link?): phase = .disconnected
            case (.failed, .captive?), (.failed, .internet?): phase = .unavailable
            case (.failed, nil), (.unknown, _): phase = confirming
            }
        case .legacy(let connectivity):
            switch connectivity.state {
            case "offline": physicalConnected = false; phase = .disconnected
            case "online": physicalConnected = true; phase = .available
            case "connected": physicalConnected = true; phase = confirming
            default: phase = .unknown
            }
        case .silent:
            phase = linkPhase
        }
    }

    /// The core stopped: only the link is left (design decision 3).
    mutating func coreStopped() {
        guard core != nil else { return }
        core = nil
        phase = linkPhase
    }
}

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
                                        link: networkHealth.physicalConnected)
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
        if !networkHealthSleeping {
            let before = networkHealth, announced = networkHealthAnnounced
            networkHealth.receive(core: path.map { .path($0) } ?? connectivity.map { .legacy($0) } ?? .silent)
            publishNetworkChange(from: verdictBefore)
            // The network or the exit came back on the same network: the guard's exits are
            // checked again (“网络已恢复，正在重新验证守护出口” when that notice went out).
            // Never takeover recovery: that follows a new generation only.
            let networkBack = before.needsAttention && networkHealth.phase == .available
            let exitBack = exitBefore == .init(layer: .exit, state: .failed) && path?.verdict.state == .ok
            if !changed, networkBack || exitBack { networkRecovered(announce: !announced) }
        }
        if changed { networkGenerationChanged() }
    }

    /// A new network under this Mac (the core's generation): takeover recovery and the guard.
    func networkGenerationChanged() {
        if let override = networkReactionOverride { override(.newGeneration); return }
        networkEnvironmentChanged()
        networkChangedForGuard()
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

    func physicalNetworkAvailabilityChanged(_ connected: Bool) {
        guard !networkHealthSleeping, networkHealth.physicalConnected != connected else { return }
        let before = networkVerdict
        networkHealth.physicalPath(connected)
        publishNetworkChange(from: before)
    }

    /// “重新检测”: asks the running core to check the path again (`POST /v1/network/check`);
    /// the results come back as `connectivity` events. Without a core there is nothing to ask:
    /// the app never checks the network itself. It never starts takeover recovery.
    func checkNetworkHealth() async {
        guard state == .running, let api else { return }
        await requestNetworkCheck { try await api.checkNetwork() }
    }

    /// The core left `.running` (stopped, exited, failed, restarting): its verdict goes with
    /// it and only the system's link is left. A notice about the core's verdict is withdrawn
    /// without a “网络已恢复”: nothing came back, Sluice just no longer judges.
    func coreLeftRunning() {
        corePath = nil; coreConnectivity = nil; coreNetworkEpoch = nil
        guard networkHealth.core != nil else { return }
        networkHealth.coreStopped()
        guard !networkVerdict.networkDown else { return }
        networkNoticeTask?.cancel(); networkNoticeTask = nil
        if networkHealthAnnounced {
            networkHealthAnnounced = false
            events.remove([.networkOffline, .networkRestored])
        }
    }

    /// Asks the core for a new check and applies the path it answers with.
    func requestNetworkCheck(_ check: () async throws -> CoreNetworkPath) async {
        guard !networkHealthChecking, !networkHealthSleeping else { return }
        let control = controlGeneration
        networkHealthChecking = true
        defer { networkHealthChecking = false }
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
            guard networkNoticeTask == nil, !networkHealthAnnounced else { return }
            let grace = networkNoticeGraceOverride ?? NetworkNoticeGrace.seconds(sinceWake: lastWakeAt.map { Date().timeIntervalSince($0) })
            networkNoticeTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(grace)) } catch { return }
                guard let self else { return }
                self.networkNoticeTask = nil
                let verdict = self.networkVerdict
                guard verdict.networkDown, !self.networkHealthSleeping, !self.networkHealthAnnounced else { return }
                self.networkHealthAnnounced = true
                self.events.remove([.networkOffline, .networkRestored])
                self.events.post(NoticeCatalog.networkOffline(verdict))
            }
        } else if now.networkWorks, !before.networkWorks {
            networkNoticeTask?.cancel(); networkNoticeTask = nil
            guard networkHealthAnnounced else { return }
            networkHealthAnnounced = false
            events.remove([.networkOffline, .networkRestored])
            events.post(NoticeCatalog.networkRestored(rechecking: state == .running))
        }
    }

    /// Whether background network work (account sync, shared lists, update checks) may run
    /// now: what the core says while it runs; otherwise the physical link, and not in the
    /// first seconds after a wake.
    func networkReadyForBackground() async -> Bool {
        guard !networkHealthSleeping else { return false }
        if state == .running, let api, let connectivity = (try? await api.status())?.connectivity {
            return Self.coreAllowsBackground(connectivity)
        }
        return NetworkNoticeGrace.backgroundMayRun(sinceWake: lastWakeAt.map { Date().timeIntervalSince($0) },
                                                   physicalConnected: networkHealth.physicalConnected)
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
