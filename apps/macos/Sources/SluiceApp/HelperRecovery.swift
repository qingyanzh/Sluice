import Foundation

@MainActor enum HelperRecovery {
    /// How long a newly registered or installed helper gets to answer as this build. launchd
    /// first ends the helper it ran before (after an app update, the old build), then starts
    /// the new one on the next connection; until then a check reaches the old helper (an
    /// older version) or nothing (a timeout).
    nonisolated static let settleTime: Duration = .seconds(20)
    nonisolated static let settlePause: Duration = .milliseconds(500)
    /// How long a registered helper gets to answer before its registration counts as stale.
    nonisolated static let firstWait: Duration = .seconds(5)

    /// An SMAppService registration can outlive its app's executable. Check an
    /// actual XPC reply, refresh that registration once, then fail explicitly.
    static func ensure(check: () async throws -> Void, repair: () async throws -> Void, first: Duration = firstWait,
                       within: Duration = settleTime, pause: Duration = settlePause) async throws {
        // A helper just registered or approved takes a moment to start: not a stale
        // registration, and re-registering it could ask for approval again.
        // An older helper answering is certain at once (Sluice was just updated): no wait.
        try Task.checkCancellation()
        do { try await check(); try Task.checkCancellation(); return }
        catch is CancellationError { throw CancellationError() }
        catch where !(error is HelperClient.Outdated) {
            try Task.checkCancellation()
            do { try await settle(check: check, within: first, pause: pause); return }
            catch is CancellationError { throw CancellationError() }
            catch {}
        } catch {}
        try Task.checkCancellation()
        try await repair()
        do { try await settle(check: check, within: within, pause: pause) }
        catch is CancellationError { throw CancellationError() }
        catch { throw APIError(message: "辅助程序已重新注册，但仍无法启动，请在设置中修复辅助程序\n\(error.localizedDescription)") }
    }

    /// Checks until the helper answers as this build or `within` has passed; the last
    /// failure when it never does. One check is not enough right after a registration or an
    /// install: it lands while launchd swaps the helpers.
    static func settle(check: () async throws -> Void, within: Duration = settleTime, pause: Duration = settlePause) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + within
        while true {
            try Task.checkCancellation()
            do { try await check(); try Task.checkCancellation(); return }
            catch is CancellationError { throw CancellationError() }
            catch {
                try Task.checkCancellation()
                if clock.now + pause >= deadline { throw error }
                try await Task.sleep(for: pause)
            }
        }
    }
}
