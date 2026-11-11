import Foundation
import SluiceClaudeShared
import SluiceCodexShared

struct ClaudeAccountProfile: Codable, Identifiable {
    let id: UUID
    var label: String
}

struct ClaudeAccountUsageEntry: Codable {
    var snapshot: ClaudeUsage.Snapshot?
    var email: String?
    var plan: String?
    var authentication: String?
    var resetCredits: ClaudeResetCredits?
    var usesCodeLogin: Bool?
    var usesAPIBilling: Bool { authentication == "apiKey" || authentication == "console" }
}

struct AccountRefreshSchedule {
    static let interval: TimeInterval = 180
    private var attempts: [String: Date] = [:]
    mutating func mark(_ key: String, at date: Date = .now) { attempts[key] = date }
    func isDue(_ key: String, checkedAt: Date?, now: Date = .now) -> Bool {
        let latest = [attempts[key], checkedAt].compactMap { $0 }.max()
        return latest.map { now.timeIntervalSince($0) >= Self.interval } ?? true
    }
}

struct ClaudeRefreshGate {
    private(set) var status: ClaudeDesktopLoginStatus?
    private var desktopRunning = false
    private var rejectedCredential: String?
    var isLoggedIn: Bool {
        guard desktopRunning, let status, status.loggedIn else { return false }
        if status.apiBilling { return true }
        return status.credentialID != nil && status.credentialID != rejectedCredential
    }
    var canRefresh: Bool { isLoggedIn && status?.apiBilling != true }
    mutating func update(_ status: ClaudeDesktopLoginStatus) {
        desktopRunning = true
        self.status = status
        if status.credentialID != rejectedCredential { rejectedCredential = nil }
    }
    mutating func reject() { rejectedCredential = status?.credentialID }
    mutating func setRunning(_ value: Bool) { desktopRunning = value }
}

/// One application-lifetime loop, so navigation and closing the main window do not stop refreshes.
@MainActor
final class AccountUsageRefresh: ObservableObject {
    static let shared = AccountUsageRefresh()
    @Published private(set) var gates: [String: ClaudeRefreshGate] = [:]
    @Published private(set) var errors: [String: String] = [:]
    var claudeSuspended = false
    private let defaults: UserDefaults
    private let claudeRequest: (ClaudeExtensionRequest) async throws -> ClaudeExtensionReply
    private let claudeAvailable: () -> Bool
    private let activeClaudeKey: () async -> String?
    private let codex: CodexExtensionManager
    private var schedule = AccountRefreshSchedule()
    private var task: Task<Void, Never>?
    private var codexTask: Task<Void, Never>?
    private var refreshing = Set<String>()

    init(defaults: UserDefaults = .standard, codex: CodexExtensionManager? = nil,
         claudeAvailable: (() -> Bool)? = nil,
         activeClaudeKey: (() async -> String?)? = nil,
         claudeRequest: ((ClaudeExtensionRequest) async throws -> ClaudeExtensionReply)? = nil) {
        self.defaults = defaults; self.codex = codex ?? .shared
        self.claudeAvailable = claudeAvailable ?? {
            let manager = CodexExtensionManager.claude
            return manager.installed && manager.enabled && !manager.busy
        }
        self.claudeRequest = claudeRequest ?? { try await CodexExtensionManager.claude.executeClaude($0) }
        self.activeClaudeKey = activeClaudeKey ?? {
            let profiles = defaults.data(forKey: "claudeDesktop.profiles").flatMap {
                try? JSONDecoder().decode([ClaudeAccountProfile].self, from: $0)
            } ?? []
            guard let active = await ClaudeDesktopSession.activeProfile(profiles.map(\.id)) else { return nil }
            return active.id?.uuidString ?? "default"
        }
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tickClaude()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        codexTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.codex.refreshDueAccounts()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    func tick(now: Date = .now) async {
        if codex.installed && codex.enabled && !codex.busy {
            await codex.refreshDueAccounts(now: now)
        }
        await tickClaude(now: now)
    }

    private func tickClaude(now: Date = .now) async {
        guard !claudeSuspended, claudeAvailable() else { return }
        let keys = savedClaudeKeys
        let active = await activeClaudeKey()
        for key in keys where key != active { markInactive(key) }
        guard let active, keys.contains(active), !Task.isCancelled, !claudeSuspended, claudeAvailable() else { return }
        do {
            let status = try await inspectClaude(active)
            guard status.loggedIn, !status.apiBilling, gates[active]?.canRefresh == true,
                  schedule.isDue(active, checkedAt: usage[active]?.snapshot?.checkedAt, now: now) else { return }
            _ = try await refreshClaude(active, now: now, allowInteraction: false)
        } catch { errors[active] = (error as? ClaudeUsage.Failure)?.message ?? "未能检查 Claude 登录" }
    }

    var usage: [String: ClaudeAccountUsageEntry] {
        defaults.data(forKey: "claudeDesktop.directUsage").flatMap {
            try? JSONDecoder().decode([String: ClaudeAccountUsageEntry].self, from: $0)
        } ?? [:]
    }
    private var savedClaudeKeys: [String] {
        let profiles = defaults.data(forKey: "claudeDesktop.profiles").flatMap {
            try? JSONDecoder().decode([ClaudeAccountProfile].self, from: $0)
        } ?? []
        let includeDefault = defaults.string(forKey: "claudeDesktop.defaultLabel").map { !$0.isEmpty } ?? true
        return (includeDefault ? ["default"] : []) + profiles.map { $0.id.uuidString }
    }
    private func directory(_ key: String) throws -> URL {
        guard key == "default" || UUID(uuidString: key) != nil else { throw ClaudeUsage.Failure.desktopLoginPending }
        return try ClaudeDesktopSession.dataDirectory(profile: UUID(uuidString: key))
    }

    private func markInactive(_ key: String) {
        var gate = gates[key] ?? .init(); gate.setRunning(false); gates[key] = gate
    }

    @discardableResult func inspectClaude(_ key: String, allowInteraction: Bool = false) async throws -> ClaudeDesktopLoginStatus {
        guard claudeAvailable() else { throw ClaudeUsage.Failure(message: "操作进行中，稍后重试") }
        guard await activeClaudeKey() == key else {
            markInactive(key)
            return .init(loggedIn: false)
        }
        do {
            let reply = try await claudeRequest(.init(.desktopStatus, directory: directory(key), allowInteraction: allowInteraction))
            guard let status = reply.desktopStatus else { throw ClaudeUsage.Failure(message: "请更新 Claude 账号扩展") }
            var gate = gates[key] ?? .init(); gate.update(status); gates[key] = gate
            if !status.loggedIn { errors[key] = "未登录，请先在 Claude 登录" }
            else if gate.canRefresh || status.apiBilling {
                if ["请先打开此 Claude 账号", "未登录，请先在 Claude 登录", ClaudeUsage.Failure.desktopExpired.message,
                    ClaudeUsage.Failure.desktopLoginPending.message].contains(errors[key] ?? "") {
                    errors.removeValue(forKey: key)
                }
            }
            return status
        } catch {
            gates[key] = .init()
            if !(error is CancellationError) { errors[key] = (error as? ClaudeUsage.Failure)?.message ?? "未能检查 Claude 登录" }
            throw error
        }
    }

    @discardableResult func refreshClaude(_ key: String, now: Date = .now, allowInteraction: Bool = true) async throws -> ClaudeDesktopUsageResult {
        guard !refreshing.contains(key), claudeAvailable() else { throw ClaudeUsage.Failure(message: "操作进行中，稍后重试") }
        refreshing.insert(key)
        defer { refreshing.remove(key) }
        let status = try await inspectClaude(key, allowInteraction: allowInteraction)
        guard status.loggedIn, status.apiBilling || gates[key]?.canRefresh == true else {
            if await activeClaudeKey() != key {
                errors[key] = ClaudeUsage.Failure.desktopNotRunning.message
                throw ClaudeUsage.Failure.desktopNotRunning
            }
            throw ClaudeUsage.Failure.desktopLoginPending
        }
        schedule.mark(key, at: now)
        do {
            guard await activeClaudeKey() == key else { markInactive(key); throw ClaudeUsage.Failure.desktopNotRunning }
            let reply = try await claudeRequest(.init(.desktopUsage, directory: directory(key), allowInteraction: allowInteraction))
            guard let result = reply.desktopUsage else { throw ClaudeUsage.Failure.invalidResponse }
            try Task.checkCancellation()
            guard await activeClaudeKey() == key else { markInactive(key); throw ClaudeUsage.Failure.desktopNotRunning }
            if savedClaudeKeys.contains(key) { record(result, for: key) }
            return result
        } catch {
            if let failure = error as? ClaudeUsage.Failure,
               [ClaudeUsage.Failure.desktopExpired.message, ClaudeUsage.Failure.desktopLoginPending.message].contains(failure.message) {
                var gate = gates[key] ?? .init(); gate.reject(); gates[key] = gate
            }
            errors[key] = (error as? ClaudeUsage.Failure)?.message ?? "未能刷新 Claude 用量"
            throw error
        }
    }

    func record(_ result: ClaudeDesktopUsageResult, for key: String) {
        var cache = usage
        cache[key] = .init(snapshot: result.snapshot, email: result.email, plan: result.plan,
                           authentication: result.authentication, resetCredits: result.resetCredits)
        if let data = try? JSONEncoder().encode(cache) { defaults.set(data, forKey: "claudeDesktop.directUsage") }
        errors.removeValue(forKey: key)
    }
    func clearError(_ key: String) { errors.removeValue(forKey: key) }
}
