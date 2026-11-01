import Foundation

@MainActor enum HelperRecovery {
    /// An SMAppService registration can outlive its app's executable. Check an
    /// actual XPC reply, refresh that registration once, then fail explicitly.
    static func ensure(check: () async throws -> Void, repair: () async throws -> Void) async throws {
        do { try await check(); return } catch {}
        try await repair()
        do { try await check() }
        catch { throw APIError(message: "辅助程序已重新注册，但仍无法启动。请在设置中修复辅助程序。\n\(error.localizedDescription)") }
    }
}
