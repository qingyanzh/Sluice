import AppKit
import Foundation
import SluiceClaudeShared

/// Keeps Claude desktop on the account the user last chose in Sluice.
///
/// A saved account is a separate `--user-data-dir`; Claude opened from the Dock, Spotlight or at
/// login has no such argument and comes up on its own directory, which is the default account.
/// So after quitting a saved account, the next ordinary launch looked like a switch back. When
/// Claude starts on the default directory while the last choice is a saved account, this quits
/// that fresh instance and opens the saved one instead. It only touches an instance that started
/// moments ago (nothing unsaved in it) and never one Sluice is opening itself.
@MainActor
final class ClaudeDesktopRestore {
    static let shared = ClaudeDesktopRestore()
    static let bundleID = "com.anthropic.claudefordesktop"
    /// Off with `defaults write … claudeDesktop.restoreLast -bool false`.
    static let enabledKey = "claudeDesktop.restoreLast"

    private var observer: NSObjectProtocol?
    private var restoring = false

    func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.bundleID else { return }
            MainActor.assumeIsolated { ClaudeDesktopRestore.shared.launched(app) }
        }
    }

    /// The saved account to reopen, or nil when the default account is the one to keep.
    nonisolated static func target(lastOpened: String?, profiles: [UUID], enabled: Bool) -> UUID? {
        guard enabled, let last = lastOpened, let id = UUID(uuidString: last), profiles.contains(id) else { return nil }
        return id
    }

    private func launched(_ app: NSRunningApplication) {
        let defaults = UserDefaults.standard
        let profiles = (defaults.data(forKey: "claudeDesktop.profiles").flatMap {
            try? JSONDecoder().decode([ClaudeAccountProfile].self, from: $0)
        } ?? []).map(\.id)
        let manager = CodexExtensionManager.claude
        guard !restoring, !ClaudeDesktopSwitch.shared.inProgress, manager.installed, manager.enabled,
              let target = Self.target(lastOpened: defaults.string(forKey: "claudeDesktop.lastOpened"), profiles: profiles,
                                       enabled: defaults.object(forKey: Self.enabledKey) as? Bool ?? true) else { return }
        restoring = true
        Task { @MainActor in
            defer { restoring = false }
            // The storage lock tells which directory the new instance opened; it appears within
            // a few seconds of launch. A saved account (opened by Sluice) needs nothing.
            var onDefault = false
            for _ in 0..<16 {
                try? await Task.sleep(for: .milliseconds(500))
                guard !app.isTerminated, !ClaudeDesktopSwitch.shared.inProgress else { return }
                if let active = await ClaudeDesktopSession.activeProfile(profiles) {
                    onDefault = active.id == nil && active.pid == app.processIdentifier
                    break
                }
            }
            guard onDefault, let launched = app.launchDate, Date.now.timeIntervalSince(launched) < 20 else { return }
            let refresher = AccountUsageRefresh.shared
            refresher.claudeSuspended = true
            defer { refresher.claudeSuspended = false }
            do {
                try await ClaudeDesktopSwitch.shared.open(target.uuidString, replacingCurrent: true)
            } catch {
                AppEvents.shared.post(.error, title: "未能打开上次使用的 Claude 账号",
                                      hint: (error as? ClaudeDesktopSession.Failure)?.message ?? "请在「账号切换」里重新打开",
                                      key: "claudeDesktop.restoreFailed")
            }
        }
    }
}
