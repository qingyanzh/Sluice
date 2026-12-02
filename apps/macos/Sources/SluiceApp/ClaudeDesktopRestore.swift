import AppKit
import Foundation
import SluiceClaudeShared

/// Keeps Claude desktop on the account the user last chose in Sluice.
///
/// Claude opened from the Dock, Spotlight or at login takes no arguments and opens its own folder
/// `Application Support/Claude`. The last chosen account's folders are kept there
/// (`ClaudeDataLayout`): moved in on every switch, and again whenever Claude quits and when
/// Sluice starts, so the next ordinary launch opens the right account directly.
///
/// Only if the folders could not be moved (something still ran from them, or a conflict) does
/// the old fallback run: an instance that started moments ago on another account is quit and
/// the chosen one opened instead. It never touches an instance Sluice is opening itself.
@MainActor
final class ClaudeDesktopRestore {
    static let shared = ClaudeDesktopRestore()
    nonisolated static let bundleID = "com.anthropic.claudefordesktop"
    /// Off with `defaults write … claudeDesktop.restoreLast -bool false`.
    static let enabledKey = "claudeDesktop.restoreLast"

    private var observers: [NSObjectProtocol] = []
    let work = ClaudeRestoreWork()

    func stop() {
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers.removeAll()
        work.stop()
    }

    func start() {
        guard observers.isEmpty else { return }
        work.start()
        work.retired = { [weak self] in self?.align() }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.bundleID else { return }
            MainActor.assumeIsolated {
                self?.launched(app)
                // Claude saves a new Code session within moments of opening it; a refused save
                // shows in its log well before the session would go missing at a restart.
                self?.work.run("log-" + UUID().uuidString) {
                    do { try await Task.sleep(for: .seconds(60)); try Task.checkCancellation() } catch { return }
                    await ClaudeSessionSaveLog.check()
                }
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.bundleID else { return }
            MainActor.assumeIsolated {
                self?.align()
                self?.work.run("log-" + UUID().uuidString) { await ClaudeSessionSaveLog.check() }
            }
        })
        align()
    }

    /// The saved account to reopen, or nil when the default account is the one to keep.
    nonisolated static func target(lastOpened: String?, profiles: [UUID], enabled: Bool) -> UUID? {
        guard enabled, let last = lastOpened, let id = UUID(uuidString: last), profiles.contains(id) else { return nil }
        return id
    }

    private var savedProfiles: [UUID] {
        (UserDefaults.standard.data(forKey: "claudeDesktop.profiles").flatMap {
            try? JSONDecoder().decode([ClaudeAccountProfile].self, from: $0)
        } ?? []).map(\.id)
    }

    private var wanted: UUID? {
        let defaults = UserDefaults.standard
        return Self.target(lastOpened: defaults.string(forKey: "claudeDesktop.lastOpened"), profiles: savedProfiles,
                           enabled: defaults.object(forKey: Self.enabledKey) as? Bool ?? true)
    }

    /// With Claude closed, moves the account to open next into Claude's place.
    /// Nothing moves when it is already in place; otherwise this waits (up to 10 s) for Claude's
    /// helpers and Claude Code to exit, and usage reading pauses while folders move.
    func align() {
        let manager = CodexExtensionManager.claude
        guard manager.installed, manager.enabled, work.active, !ClaudeDesktopSwitch.shared.inProgress,
              ClaudeDesktopSession.runningPID == nil else { return }
        let id = wanted
        let refresher = AccountUsageRefresh.shared
        work.run("accounts") {
            guard !Task.isCancelled else { return }
            let paused = refresher.claudeSuspended
            refresher.claudeSuspended = true
            defer { refresher.claudeSuspended = paused }
            await ClaudeDesktopSession.makeDefault(id)
        }
    }

    private func launched(_ app: NSRunningApplication) {
        let defaults = UserDefaults.standard
        let profiles = (defaults.data(forKey: "claudeDesktop.profiles").flatMap {
            try? JSONDecoder().decode([ClaudeAccountProfile].self, from: $0)
        } ?? []).map(\.id)
        let manager = CodexExtensionManager.claude
        guard work.active, !ClaudeDesktopSwitch.shared.inProgress, manager.installed, manager.enabled,
              let target = Self.target(lastOpened: defaults.string(forKey: "claudeDesktop.lastOpened"), profiles: profiles,
                                       enabled: defaults.object(forKey: Self.enabledKey) as? Bool ?? true),
              // The usual case: Claude's folder already is that account, nothing to correct.
              !ClaudeDesktopSession.defaultOpens(target) else { return }
        work.run("accounts") {
            // The storage lock tells which directory the new instance opened; it appears within
            // a few seconds of launch. A saved account (opened by Sluice) needs nothing.
            var elsewhere = false
            for _ in 0..<16 {
                do { try await Task.sleep(for: .milliseconds(500)); try Task.checkCancellation() } catch { return }
                guard !app.isTerminated, !ClaudeDesktopSwitch.shared.inProgress else { return }
                if let active = await ClaudeDesktopSession.activeProfile(profiles) {
                    guard !Task.isCancelled else { return }
                    elsewhere = active.id != target && active.pid == app.processIdentifier
                    break
                }
            }
            guard !Task.isCancelled, elsewhere, let launched = app.launchDate, Date.now.timeIntervalSince(launched) < 20 else { return }
            do {
                try await ClaudeDesktopSwitch.shared.open(target.uuidString, replacingCurrent: true)
            } catch {
                guard !Task.isCancelled else { return }
                AppEvents.shared.post(NoticeCatalog.claudeRestoreFailed((error as? ClaudeDesktopSession.Failure)?.message))
            }
        }
    }
}


/// All automatic restore work belongs to one start/stop lifetime. Retiring tasks
/// remain registered until their synchronous transaction exits, preventing a new
/// generation from overlapping their cleanup or touching the same directories.
@MainActor
final class ClaudeRestoreWork {
    private(set) var active = false
    private var generation = 0
    private var tasks: [String: Task<Void, Never>] = [:]
    private var started: [String: Int] = [:]
    var retired: (() -> Void)?
    var pending: Int { tasks.count }

    func start() { active = true }
    func stop() {
        active = false
        generation += 1
        for task in tasks.values { task.cancel() }
    }
    func run(_ key: String, operation: @escaping @MainActor () async -> Void) {
        guard active, tasks[key] == nil, started.values.allSatisfy({ $0 == generation }) else { return }
        let started = generation
        self.started[key] = started
        tasks[key] = Task { @MainActor in
            defer {
                tasks[key] = nil
                self.started[key] = nil
                if active && generation != started { retired?() }
            }
            guard active, generation == started, !Task.isCancelled else { return }
            await operation()
        }
    }
}
