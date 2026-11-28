import Foundation

@MainActor enum HelperRecovery {
    /// How long a newly registered or installed helper gets to answer as this build. launchd
    /// first ends the helper it ran before (after an app update, the old build), then starts
    /// the new one on the next connection; until then a check reaches the old helper (an
    /// older version) or nothing (a timeout).
    static let settleTime: Duration = .seconds(20)
    static let settlePause: Duration = .milliseconds(500)
    /// How long a registered helper gets to answer before its registration counts as stale.
    static let firstWait: Duration = .seconds(5)

    /// An SMAppService registration can outlive its app's executable. Check an
    /// actual XPC reply, refresh that registration once, then fail explicitly.
    static func ensure(check: () async throws -> Void, repair: () async throws -> Void, first: Duration = firstWait,
                       within: Duration = settleTime, pause: Duration = settlePause) async throws {
        // A helper just registered or approved takes a moment to start: not a stale
        // registration, and re-registering it could ask for approval again.
        // An older helper answering is certain at once (Sluice was just updated): no wait.
        do { try await check(); return }
        catch where !(error is HelperClient.Outdated) {
            do { try await settle(check: check, within: first, pause: pause); return } catch {}
        } catch {}
        try await repair()
        do { try await settle(check: check, within: within, pause: pause) }
        catch { throw APIError(message: "辅助程序已重新注册，但仍无法启动，请在设置中修复辅助程序\n\(error.localizedDescription)") }
    }

    /// Checks until the helper answers as this build or `within` has passed; the last
    /// failure when it never does. One check is not enough right after a registration or an
    /// install: it lands while launchd swaps the helpers.
    static func settle(check: () async throws -> Void, within: Duration = settleTime, pause: Duration = settlePause) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + within
        while true {
            do { try await check(); return }
            catch {
                if clock.now + pause >= deadline { throw error }
                try await Task.sleep(for: pause)
            }
        }
    }
}
