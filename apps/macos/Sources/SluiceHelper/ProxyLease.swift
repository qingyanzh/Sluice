import Foundation
import SluiceHelperShared

/// Confined to the helper's proxy queue. A proxy lease is independent of the
/// core process: restarting the core must not discard the original preferences.
/// `@unchecked Sendable`: every call, and every callback it schedules, runs on that serial queue.
final class ProxyLease: @unchecked Sendable {
    typealias Watch = (Int32, @escaping @Sendable () -> Void) -> (() -> Void)?
    private let watch: Watch
    private let restore: () throws -> Void
    private let schedule: (TimeInterval, @escaping @Sendable () -> Void) -> Void
    private let report: (String) -> Void
    private var cancelWatch: (() -> Void)?
    private var generation = UUID()
    private var owner: UUID?
    private var recovering = false
    /// The owner went away while the helper's core still runs: the proxy stays pointed at that
    /// core until an app adopts it, or the core ends.
    private(set) var kept = false
    /// Whether the helper's core is running, read when the owner goes away.
    var coreRunning: () -> Bool = { false }

    init(watch: @escaping Watch, restore: @escaping () throws -> Void,
         schedule: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> Void,
         report: @escaping (String) -> Void) {
        self.watch = watch; self.restore = restore
        self.schedule = schedule; self.report = report
    }

    /// Even a failed transaction can have left a recovery journal (for example
    /// when both applying and rolling back SCPreferences fail). Keep its owner
    /// watched and start recovery before reporting the operation's error.
    func change(enabled: Bool, owner: UUID, pid: Int32, apply: () throws -> Void) throws {
        do {
            try apply()
            if enabled { acquired(by: owner, pid: pid) }
            else { released() }
        } catch let busy as SystemProxyPreferencesBusy {
            // No transaction began. Preserve the current owner and any pending recovery.
            throw busy
        } catch {
            if enabled { acquired(by: owner, pid: pid) }
            beginRecovery(token: generation)
            throw error
        }
    }

    func restoreExplicitly() throws {
        do {
            try restore()
            released()
        } catch {
            beginRecovery(token: generation)
            throw error
        }
    }

    func acquired(by owner: UUID, pid: Int32) {
        released()
        self.owner = owner
        let token = generation
        cancelWatch = watch(pid) { [weak self] in self?.ownerEnded(token: token) }
    }

    /// The app is gone. With the core still running, dropping the proxy would send apps that
    /// read it straight out: keep it for the core instead.
    private func ownerEnded(token: UUID) {
        guard generation == token else { return }
        guard coreRunning() else { return beginRecovery(token: token) }
        cancelWatch?(); cancelWatch = nil
        owner = nil
        kept = true
        report("app ended; system proxy kept for the running core")
    }

    /// A relaunched app takes over a kept lease.
    func adopt(owner: UUID, pid: Int32) {
        guard kept else { return }
        kept = false
        self.owner = owner
        let token = generation
        cancelWatch = watch(pid) { [weak self] in self?.ownerEnded(token: token) }
    }

    /// The core ended: a lease kept only for it is restored now.
    func coreEnded() {
        guard kept else { return }
        kept = false
        beginRecovery(token: generation)
    }

    /// Called only after a successful explicit restore. Invalidates pending retries.
    func released() {
        cancelWatch?(); cancelWatch = nil
        owner = nil
        recovering = false
        kept = false
        generation = UUID()
    }

    func connectionEnded(_ id: UUID) {
        guard owner == id else { return }
        ownerEnded(token: generation)
    }

    /// On daemon restart the journal may describe a previous, interrupted lease.
    func recoverOrphanedState() { beginRecovery(token: generation) }

    private func beginRecovery(token: UUID) {
        guard generation == token, !recovering else { return }
        recovering = true
        recover(token: token, attempt: 0)
    }

    private func recover(token: UUID, attempt: Int) {
        guard generation == token else { return }
        do {
            try restore()
            released()
        } catch {
            report("system proxy restore failed (will retry): \(error.localizedDescription)")
            let delay = min(30.0, pow(2.0, Double(min(attempt, 5))))
            schedule(delay) { [weak self] in self?.recover(token: token, attempt: attempt + 1) }
        }
    }
}
