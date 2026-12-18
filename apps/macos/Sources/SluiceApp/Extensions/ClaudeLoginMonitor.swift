import Foundation
import SluiceClaudeShared

@MainActor
enum ClaudeLoginMonitor {
    static func waitForAccount(
        fetch: () async throws -> ClaudeDesktopUsageResult,
        pause: () async throws -> Void = { try await Task.sleep(for: .seconds(5)) },
        deadline: ContinuousClock.Instant = .now + .seconds(300)
    ) async throws -> ClaudeDesktopUsageResult {
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            do {
                let account = try await fetch()
                try Task.checkCancellation()
                return account
            } catch let failure as ClaudeUsage.Failure where [ClaudeUsage.Failure.desktopLoginPending.message,
                                                              ClaudeUsage.Failure.desktopNotRunning.message].contains(failure.message) {
                try await pause()
            }
        }
        throw ClaudeUsage.Failure(message: "登录尚未完成，完成后点按刷新状态")
    }
}
