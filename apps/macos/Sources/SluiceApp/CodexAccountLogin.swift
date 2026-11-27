import Foundation
import SluiceCodexShared

/// Login stays in the desktop app; only account metadata reaches the host.
@MainActor
enum CodexAccountLogin {
    enum Phase { case closing, preparing, opening, waiting }
    static func run(
        desktop: any CodexDesktopSession,
        status: () async throws -> CodexSnapshot,
        capture: (String) async throws -> CodexSnapshot,
        prepare: () async throws -> CodexSnapshot,
        restore: (String) async throws -> Void,
        cancelled: @escaping @MainActor () -> Bool,
        pause: () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
        deadline: ContinuousClock.Instant = .now + .seconds(300),
        phase: (Phase) -> Void = { _ in }
    ) async throws -> CodexSnapshot {
        let initial = try await status()
        if let warning = initial.credentialWarning { throw CodexFailure(warning) }
        guard !cancelled() else { throw CancellationError() }
        let wasRunning = desktop.isRunning
        var originalID = initial.currentID
        var prepared = false
        var opened = false
        do {
            phase(.closing)
            if wasRunning { try await desktop.quitAndWait(cancelled: cancelled) }
            var settled = false
            for attempt in 0..<13 {
                guard !cancelled() else { throw CancellationError() }
                let latest = try await status()
                if !latest.desktopRunning { originalID = latest.currentID; settled = true; break }
                if attempt < 12 { try await pause() }
            }
            guard settled else { throw CodexFailure("Codex CLI 或后台进程仍在运行，请先结束任务") }
            guard !cancelled() else { throw CancellationError() }
            phase(.preparing)
            let signedOut = try await prepare()
            prepared = true
            guard signedOut.currentID == nil else { throw CodexFailure("未进入桌面登录页，请更新账号扩展后重试") }
            guard !cancelled() else { throw CancellationError() }
            phase(.opening)
            try await desktop.open()
            opened = true
        } catch {
            // Before launch, restore the backed-up login if preparation or opening fails.
            if prepared, !opened, let id = originalID {
                do { try await restore(id) }
                catch { throw CodexFailure("原账号已保存，请在账号卡片中切换恢复") }
            }
            if wasRunning && !desktop.isRunning { try? await desktop.open() }
            throw error
        }
        phase(.waiting)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard !cancelled() else { throw CancellationError() }
            let updated = try await status()
            if let warning = updated.credentialWarning { throw CodexFailure(warning) }
            guard !cancelled() else { throw CancellationError() }
            if let id = updated.currentID {
                let saved = try await capture(id)
                guard saved.currentID == id else { throw CodexFailure("登录信息刚刚发生变化，请刷新后重试") }
                return saved
            }
            try await pause()
        }
        throw CodexFailure("登录尚未完成，完成后点击保存当前账号")
    }
}
