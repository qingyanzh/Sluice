import SluiceMenuKit
import AppKit
import Foundation
import SwiftUI
import SluiceHelperShared

/// `POST /v1/guard/exits`: one node's exit.
struct NodeExit: Decodable {
    let node: String
    /// As the guard's check sees it, the node picking the family.
    let ip: String?
    let error: String?
    /// Each family on its own (nil with an error: the node has no such exit, or it failed).
    var v4: String? = nil
    var v6: String? = nil
    var v4Error: String? = nil
    var v6Error: String? = nil
    enum CodingKeys: String, CodingKey { case node, ip, error, v4, v6, v4Error = "v4_error", v6Error = "v6_error" }
    /// The server has both addresses and they differ from what the check sees in one of them.
    var dualStack: Bool { v4 != nil && v6 != nil }
}

extension APIClient {
    /// The exit IP of every node `policy` leads to (a group, or one node).
    func measureExits(policy: String, guard name: String? = nil) async throws -> [NodeExit] {
        struct Answer: Decodable { let exits: [NodeExit] }
        let escape = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
        let path = "/v1/guard/exits?policy=" + escape(policy) + (name.map { "&guard=" + escape($0) } ?? "")
        return try JSONDecoder().decode(Answer.self, from: await requestData("POST", path, timeout: 180)).exits
    }

    func guardStatus() async throws -> GuardStatus {
        try JSONDecoder().decode(GuardStatus.self, from: await requestData("GET", "/v1/guard"))
    }

    func checkGuard(name: String?) async throws -> GuardStatus {
        let path = "/v1/guard/check" + (name.map { "?name=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0) } ?? "")
        return try JSONDecoder().decode(GuardStatus.self, from: await requestData("POST", path, timeout: 180))
    }
}

/// When the pf kill switch goes on or off. Only the user lifts it: a failed start, a
/// rolled-back switch or a core that exited is never a reason to let guarded traffic out.
enum KillSwitchPolicy {
    enum Step: Equatable { case engage, engageFailClosed, release, keep }

    /// IPv6 protection also needs the system's complete routing scope while IPv6 settings
    /// are absent or being replaced. It does not depend on having a named guard.
    static func networkExtensionIncludesAll(blockIPv6Bypass: Bool, strict: Bool, killSwitch: Bool, hasGuards: Bool) -> Bool {
        blockIPv6Bypass || (strict && killSwitch && hasGuards)
    }

    static func keepOnQuit(installingUpdate: Bool, userChoice: Bool?) -> Bool {
        installingUpdate || (userChoice ?? true)
    }

    /// `armed`: strict mode with the kill switch chosen on the guard page. `wanted`: armed and
    /// the profile asks for enhanced mode. `carrying`: a helper core is running.
    static func afterSettingsChange(armed: Bool, wanted: Bool, carrying: Bool) -> Step {
        if wanted && carrying { return .engage }
        return armed ? .keep : .release
    }

    /// After a proxy-mode or profile switch. One that took effect is the user's choice; one
    /// that failed while turning enhanced mode on holds traffic back instead.
    static func afterSwitch(to target: TakeoverMode, succeeded: Bool, armed: Bool, wanted: Bool, carrying: Bool) -> Step {
        if succeeded { return wanted && carrying ? .engage : .release }
        if target == .enhanced && armed { return .engageFailClosed }
        return afterSettingsChange(armed: armed, wanted: wanted, carrying: carrying)
    }
}

extension HelperClient {
    static func setKillSwitch(enabled: Bool, tunnelSource: String) async throws {
        let error: String? = try await awaitReplyFromHelper(timeout: 20) { p, done in
            p.setKillSwitch(enabled: enabled, tunnelSource: tunnelSource, reply: done)
        }
        if let error { throw APIError(message: error) }
    }

    static func killSwitchStatus() async throws -> Bool {
        try await awaitReplyFromHelper(timeout: 5) { p, done in p.killSwitchStatus(reply: done) }
    }
}

/// Live guard state for the views: the core's report and the kill switch.
@MainActor final class EgressGuardState: ObservableObject {
    /// Node states that mean something is wrong; only leaving one of them is a recovery.
    nonisolated static let problemStates: Set<String> = ["mismatch", "unstable", "leak"]
    /// Guard nodes ("guard/node") last seen in a problem state, until they verify again.
    private var troubled = Set<String>()
    static let shared = EgressGuardState()
    @Published var status: GuardStatus?
    @Published var statusError: String?
    @Published var checking = false
    /// The pending recheck after a network change.
    var networkRecheck: Task<Void, Never>?
    /// The helper's pf kill switch is on (helper backend).
    @Published var killSwitchOn = false
    @Published var killSwitchError: String?
    /// The kill switch stayed off because this proxy app is running.
    @Published var killSwitchConflict: String?
    /// Results already announced, so each change is reported once.
    private(set) var announced: [String: String] = [:]
    private var refreshRevision = UUID()
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func refresh(fetch: () async throws -> GuardStatus, isCurrent: () -> Bool) async {
        let revision = UUID()
        refreshRevision = revision
        do {
            let fresh = try await fetch()
            guard !Task.isCancelled, revision == refreshRevision, isCurrent() else { return }
            receive(fresh)
        } catch {
            guard !Task.isCancelled, revision == refreshRevision, isCurrent() else { return }
            statusError = error.localizedDescription
        }
    }
    weak var core: Core?
    /// A leak is being answered (`Core.lockDown`).
    var lockingDown = false
    static let dismissedKey = "guard.dismissedSuspects"

    /// Suspects the person has not dismissed.
    var suspects: [GuardStatus.Suspect] {
        let dismissed = Set(defaults.stringArray(forKey: Self.dismissedKey) ?? [])
        return (status?.suspects ?? []).filter { !dismissed.contains($0.key) }
    }

    /// What was just confirmed, shown on the page for a few seconds.
    @Published var confirmation: String?
    private var confirmationTask: Task<Void, Never>?

    /// A suspect answered (added, or ignored): off the page at once, before the core reports
    /// again; an addition is confirmed on the page.
    func settle(_ suspect: GuardStatus.Suspect, confirmation: String?) {
        status?.suspects?.removeAll { $0.key == suspect.key }
        guard let confirmation else { return }
        self.confirmation = confirmation
        confirmationTask?.cancel()
        confirmationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.confirmation = nil
        }
    }

    /// Leaks already seen when the page was last checked again (`Core.refreshGuardFully`).
    var leaksAcknowledgedMs: UInt64 = 0

    /// Forgets what was announced, so a check announces what still holds, once.
    func resetAnnouncements() { announced = [:] }

    /// Leaks seen in the last ten minutes and not before the last full check, newest first.
    var recentLeaks: [GuardStatus.Monitor.Bypass] {
        let since = max(leaksAcknowledgedMs, UInt64(max(0, Date().timeIntervalSince1970 - 600) * 1000))
        return (status?.monitor?.leaks ?? []).filter { $0.lastMs >= since && left($0) }.sorted { $0.lastMs > $1.lastMs }
    }

    /// Whether a bypass the core found can have left this Mac. TCP is reported only once the peer
    /// answered (`process::tcp_reached_peer`), so it did. UDP has no handshake: while the kill
    /// switch is on, pf drops every datagram outside the tunnel, so a connected UDP socket then
    /// shows an attempt, not a leak.
    func left(_ bypass: GuardStatus.Monitor.Bypass) -> Bool {
        !(killSwitchOn && bypass.network.lowercased() == "udp")
    }

    func receive(_ status: GuardStatus) {
        self.status = status; statusError = nil
        let nodeKeys = Set(status.guards.flatMap { g in g.nodes.map { "\(g.name)/\($0.node)" } })
        let currentKeys = nodeKeys.union((status.monitor?.violations ?? []).map { "audit/" + $0.id })
            .union((status.monitor?.leaks ?? []).map { "leak/" + $0.id })
            .union((status.suspects ?? []).map { "suspect/" + $0.key })
        announced = announced.filter { currentKeys.contains($0.key) }
        troubled.formIntersection(nodeKeys)
        for violation in status.monitor?.violations ?? [] {
            guard announced["audit/" + violation.id] == nil else { continue }
            announced["audit/" + violation.id] = violation.guard
            let title = EgressGuardSettings.Entry(name: violation.guard).title
            core?.appendLog(level: "WARN", message: "egress guard audit closed \(violation.target) via \(violation.outbound): \(violation.kind) (\(violation.why))")
            AppEvents.shared.post(NoticeCatalog.guardViolation(guard: title, target: violation.target, kind: violation.kindText))
        }
        for leak in status.monitor?.leaks ?? [] where left(leak) {
            guard let name = leak.guard, announced["leak/" + leak.id] == nil else { continue }
            announced["leak/" + leak.id] = name
            // Strict mode promises no leak: the first one turns on whatever was missing.
            if let core, core.guardSettings.strict { Task { await core.lockDown(after: leak) } }
            let title = EgressGuardSettings.Entry(name: name).title
            let enhanced = core?.summary.enhancedMode ?? false
            AppEvents.shared.post(NoticeCatalog.guardLeak(app: leak.displayName, guard: title, remote: leak.remote, enhanced: enhanced,
                                                          key: "\(name).\(leak.path ?? leak.process)"),
                                  action: enhanced ? nil : AppEventAction(title: L("开启增强模式")) { [weak self] in Task { _ = await self?.core?.setEnhancedMode(true) } })
        }
        let dismissed = Set(defaults.stringArray(forKey: Self.dismissedKey) ?? [])
        for suspect in status.suspects ?? [] {
            // Dismissed before (the core forgets on reload): tell it again.
            if dismissed.contains(suspect.key) { Task { await core?.dismissSuspect(suspect, remember: false) }; continue }
            guard announced["suspect/" + suspect.key] == nil else { continue }
            announced["suspect/" + suspect.key] = suspect.guard
            let title = EgressGuardSettings.Entry(name: suspect.guard).title
            core?.appendLog(level: "APP", message: "egress guard: \(suspect.path) reached \(suspect.guard) without being guarded; guarding it until confirmed")
            AppEvents.shared.post(NoticeCatalog.guardSuspect(app: suspect.displayName, guard: title, key: suspect.key),
                                  action: AppEventAction(title: L("加入守护")) { [weak self] in Task { _ = await self?.core?.confirmSuspect(suspect) } })
        }
        for g in status.guards {
            for node in g.nodes {
                let key = "\(g.name)/\(node.node)", state = node.state ?? ""
                guard announced[key] != state else { continue }
                announced[key] = state
                let title = EgressGuardSettings.Entry(name: g.name).title
                // The events keep the real addresses; the list masks them as drawn (`PrivacyDisplay.redact`).
                let exits = node.ips.joined(separator: ", ")
                if node.isProblem, let dual = node.dualStackExit {
                    troubled.insert(key)
                    let guardName = g.name
                    AppEvents.shared.post(NoticeCatalog.guardExitFamily(guard: title, title: L("\(dual.title(node.node))，请求已拦截"), detail: dual.detail(PrivacyDisplay())),
                                          action: AppEventAction(title: dual.forceLabel) { [weak self] in
                                              Task { await self?.core?.forceExitFamily(guard: guardName, family: dual.wanted) }
                                          })
                } else if node.isProblem {
                    troubled.insert(key)
                    AppEvents.shared.post(NoticeCatalog.guardExitBlocked(guard: title, node: subscriptionNodeLabel(node.node),
                                                                         state: "\(node.stateText) \(exits)", leak: state == "leak"))
                } else if state == "verified", troubled.remove(key) != nil {
                    // Only after a problem: a check that starts over (a restart, a reload, a new
                    // network) passes through no state at all and is not a recovery.
                    AppEvents.shared.post(NoticeCatalog.guardExitRestored(guard: title, node: "\(subscriptionNodeLabel(node.node))：\(exits)"))
                }
            }
        }
    }
}
