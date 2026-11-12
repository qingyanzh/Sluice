import Foundation
import SluiceHelperShared

/// Confined to the helper's proxy queue. A proxy lease is independent of the
/// core process: restarting the core must not discard the original preferences.
final class ProxyLease {
    typealias Watch = (Int32, @escaping () -> Void) -> (() -> Void)?
    private let watch: Watch
    private let restore: () throws -> Void
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let report: (String) -> Void
    private var cancelWatch: (() -> Void)?
    private var generation = UUID()
    private var owner: UUID?
    private var recovering = false

    init(watch: @escaping Watch, restore: @escaping () throws -> Void,
         schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void,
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
        cancelWatch = watch(pid) { [weak self] in self?.beginRecovery(token: token) }
    }

    /// Called only after a successful explicit restore. Invalidates pending retries.
    func released() {
        cancelWatch?(); cancelWatch = nil
        owner = nil
        recovering = false
        generation = UUID()
    }

    func connectionEnded(_ id: UUID) {
        guard owner == id else { return }
        beginRecovery(token: generation)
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
