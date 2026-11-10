import AppKit
import Foundation
import SluiceCodexShared

@MainActor
protocol CodexDesktopSession {
    var isRunning: Bool { get }
    func quitAndWait(cancelled: @escaping @MainActor () -> Bool) async throws
    func open() async throws
}

/// Uses normal application termination so Codex can handle its own quit confirmation.
@MainActor
struct LocalCodexDesktopSession: CodexDesktopSession {
    var isRunning: Bool { !applications.isEmpty }
    private var applications: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
    }
    func quitAndWait(cancelled: @escaping @MainActor () -> Bool) async throws {
        guard !cancelled() else { throw CodexFailure("已取消") }
        for app in applications {
            guard app.terminate() else { throw CodexFailure("Codex 未退出，请保存工作后重试") }
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while isRunning {
            guard !cancelled() else { throw CodexFailure("已取消") }
            guard ContinuousClock.now < deadline else { throw CodexFailure("仍在等待 Codex 退出，请检查确认窗口") }
            try await Task.sleep(for: .milliseconds(200))
        }
    }
    func open() async throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") else {
            throw CodexFailure("未找到 Codex，请先安装")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.openApplication(at: url, configuration: .init()) { app, _ in
                if app != nil { continuation.resume() }
                else { continuation.resume(throwing: CodexFailure("无法打开 Codex，请手动打开")) }
            }
        }
    }
}

@MainActor
enum CodexAccountSwitching {
    enum Phase: Equatable { case checking, closing, activating, opening }
    struct Outcome {
        let snapshot: CodexSnapshot
        var alreadyCurrent = false
        var requiresManualOpen = false
    }

    static func canSwitch(to id: String, in snapshot: CodexSnapshot) -> Bool {
        snapshot.credentialWarning == nil && snapshot.currentID != id && snapshot.accounts.contains { $0.id == id }
    }

    /// Keeps a final fresh process check in the extension. Independent CLI sessions still block activation.
    static func run(to id: String, desktop: any CodexDesktopSession,
                    status: () async throws -> CodexSnapshot,
                    activate: (String) async throws -> CodexSnapshot,
                    cancelled: @escaping @MainActor () -> Bool,
                    pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) },
                    phase: (Phase) -> Void) async throws -> Outcome {
        phase(.checking)
        let current = try await status()
        guard !cancelled() else { throw CodexFailure("已取消") }
        guard current.accounts.contains(where: { $0.id == id }) else { throw CodexFailure("找不到这个账号") }
        if current.currentID == id { return Outcome(snapshot: current, alreadyCurrent: true) }
        if let warning = current.credentialWarning { throw CodexFailure(warning) }
        let wasRunning = desktop.isRunning
        do {
            if wasRunning {
                phase(.closing)
                try await desktop.quitAndWait(cancelled: cancelled)
                // The desktop may exit just before its app-server children finish flushing state.
                var settled = false
                for attempt in 0..<13 {
                    guard !cancelled() else { throw CodexFailure("已取消") }
                    if !(try await status()).desktopRunning { settled = true; break }
                    if attempt < 12 { try await pause() }
                }
                guard settled else { throw CodexFailure("Codex CLI 或后台进程仍在运行，请先结束任务") }
            } else if current.desktopRunning {
                throw CodexFailure("Codex CLI 或后台进程仍在运行，请先结束任务")
            }
            guard !cancelled() else { throw CodexFailure("已取消") }
            phase(.activating)
            var updated = try await activate(id)
            guard updated.currentID == id else { throw CodexFailure("账号未切换，请刷新状态后重试") }
            phase(.opening)
            do { try await desktop.open() }
            catch { return Outcome(snapshot: updated, requiresManualOpen: true) }
            updated.desktopRunning = desktop.isRunning
            return Outcome(snapshot: updated)
        } catch {
            // Activation is atomic in the extension; recover the desktop after a rejected/cancelled switch.
            if wasRunning && !desktop.isRunning { try? await desktop.open() }
            throw error
        }
    }
}
