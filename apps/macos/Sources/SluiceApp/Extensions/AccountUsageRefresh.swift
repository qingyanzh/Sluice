import Foundation
import SluiceClaudeShared
import SluiceCodexShared

/// JSON kept in UserDefaults, decoded once per distinct value. Pages and cards read these on
/// every redraw; decoding them each time made every redraw pay for it.
@MainActor enum DecodedJSON {
    private static var cache: [String: (data: Data, value: Any)] = [:]

    static func value<T: Decodable>(_ type: T.Type, from data: Data, slot: String) -> T? {
        let key = slot + "|" + String(describing: T.self)
        if let hit = cache[key], hit.data == data { return hit.value as? T }
        let value = try? JSONDecoder().decode(T.self, from: data)
        cache[key] = (data, value as Any)
        return value
    }
}

extension ClaudeAccountTimeline {
    /// The saved timeline, decoded once per change.
    @MainActor static var current: ClaudeAccountTimeline {
        DecodedJSON.value(ClaudeAccountTimeline.self, from: UserDefaults.standard.data(forKey: key) ?? Data(), slot: key) ?? .init()
    }
}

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
    var details: ClaudeAccountDetails?
    var usesCodeLogin: Bool?
    var usesAPIBilling: Bool { authentication == "apiKey" || authentication == "console" }
}

/// Time observed in this run of Sluice. Pauses do not change historical token attribution.
struct ClaudeSession: Equatable {
    private(set) var key: String?
    private var started: Date?
    private var accumulated: TimeInterval = 0

    mutating func observe(_ account: String?, paused: Bool, at now: Date) {
        if key != account {
            key = account
            accumulated = 0
            started = nil
        }
        if paused, let started {
            accumulated += max(0, now.timeIntervalSince(started))
            self.started = nil
        } else if !paused, account != nil, started == nil {
            started = now
        }
    }

    func elapsed(at now: Date) -> TimeInterval {
        accumulated + (started.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }
}

struct AccountRefreshSchedule {
    static let interval: TimeInterval = 180
    /// The accounts the desktop account card shows (the ones in use) while it is on.
    static let cardInterval: TimeInterval = 30
    private var attempts: [String: Date] = [:]
    mutating func mark(_ key: String, at date: Date = .now) { attempts[key] = date }
    func isDue(_ key: String, checkedAt: Date?, now: Date = .now, interval: TimeInterval = Self.interval) -> Bool {
        let latest = [attempts[key], checkedAt].compactMap { $0 }.max()
        return latest.map { now.timeIntervalSince($0) >= interval } ?? true
    }

    /// How often the account in use is refreshed: every 30 seconds while an account widget is on
    /// the desktop (`WidgetFeed`), otherwise with the rest.
    @MainActor static var currentInterval: TimeInterval {
        WidgetFeed.shared.accountsShown ? cardInterval : interval
    }
}

struct AccountRefreshPartialFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func check(total: Int, errors: [String]) throws {
        guard let first = errors.first else { return }
        guard errors.count < total else { throw CodexFailure(first) }
        throw Self(message: String(format: L("已更新 %d 个账号，%d 个账号刷新失败"), total - errors.count, errors.count))
    }
}

enum AccountRefreshResult {
    case refreshed, checkedLocally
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
    static let shared: AccountUsageRefresh = {
        let refresher = AccountUsageRefresh()
        refresher.quotaWatch = .shared
        return refresher
    }()
    /// Told about each reading of the account in use (quota alerts); off in tests.
    var quotaWatch: ClaudeQuotaWatch?
    @Published private(set) var gates: [String: ClaudeRefreshGate] = [:]
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var activeClaudeProfile: String?
    @Published private(set) var isRefreshingSavedClaude = false
    var canRefreshSavedClaude: Bool {
        activeClaudeProfile.flatMap { gates[$0]?.isLoggedIn } == true
    }
    var claudeSuspended = false
    /// The Mac or its display is asleep: nobody sees the quotas, and a dark wake must not
    /// spend the network on them. Refreshing resumes on wake.
    private(set) var paused = false
    @Published private(set) var session = ClaudeSession()

    /// Inactive desktop profiles normally have no running process. Only known failures
    /// disqualify them, so a successful cached reading can still be proposed.
    func candidates(_ keys: [String]) -> [String] {
        keys.filter { key in
            guard errors[key] == nil else { return false }
            return gates[key]?.status?.loggedIn != false
        }
    }
    private let defaults: UserDefaults
    private let claudeRequest: (ClaudeExtensionRequest) async throws -> ClaudeExtensionReply
    private let claudeAvailable: () -> Bool
    private let activeClaudeKey: () async -> String?
    /// Where an account's data is now (the live Claude folder for the one in use).
    private let claudeDirectory: (UUID?) throws -> URL
    private let codex: CodexExtensionManager
    private var schedule = AccountRefreshSchedule()
    private var task: Task<Void, Never>?
    private var codexTask: Task<Void, Never>?
    private var refreshing = Set<String>()

    init(defaults: UserDefaults = .standard, codex: CodexExtensionManager? = nil,
         claudeAvailable: (() -> Bool)? = nil,
         activeClaudeKey: (() async -> String?)? = nil,
         claudeRequest: ((ClaudeExtensionRequest) async throws -> ClaudeExtensionReply)? = nil,
         claudeDirectory: ((UUID?) throws -> URL)? = nil) {
        self.defaults = defaults; self.codex = codex ?? .shared
        self.claudeDirectory = claudeDirectory ?? { try ClaudeDesktopSession.dataDirectory(profile: $0) }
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
                if self?.paused == false, await NetworkGate.shared.isReady(), !Task.isCancelled { await self?.tickClaude() }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        codexTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self, !self.paused, await NetworkGate.shared.isReady(), !Task.isCancelled, !self.paused { await self.codex.refreshDueAccounts(currentEvery: AccountRefreshSchedule.currentInterval) }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    func stop() {
        session = ClaudeSession()
        task?.cancel(); task = nil
        codexTask?.cancel(); codexTask = nil
    }

    /// The system or the display went to sleep (true) or woke (false).
    func setPaused(_ asleep: Bool, now: Date = .now) {
        paused = asleep
        if asleep { session.observe(session.key, paused: true, at: now) }
        // Resume once detection has confirmed which profile is still open.
    }

    func tick(now: Date = .now) async {
        guard !paused, !Task.isCancelled else { return }
        if codex.installed && codex.enabled && !codex.busy {
            await codex.refreshDueAccounts(now: now, currentEvery: AccountRefreshSchedule.currentInterval)
        }
        await tickClaude(now: now)
    }

    private func tickClaude(now: Date = .now) async {
        guard !Task.isCancelled, !paused, !claudeSuspended, !isRefreshingSavedClaude, refreshing.isEmpty, claudeAvailable() else { return }
        let keys = savedClaudeKeys
        let active = await detectClaudeProfile()
        guard !Task.isCancelled else { return }
        for key in keys where key != active { markInactive(key) }
        guard let active, keys.contains(active), !Task.isCancelled, !claudeSuspended,
              !isRefreshingSavedClaude, refreshing.isEmpty, claudeAvailable() else { return }
        refreshing.insert(active)
        defer { refreshing.remove(active) }
        do {
            let status = try await inspectClaude(active, activeProfile: active)
            guard status.loggedIn, !status.apiBilling, gates[active]?.canRefresh == true,
                  !claudeSuspended, !paused,
                  schedule.isDue(active, checkedAt: usage[active]?.snapshot?.checkedAt, now: now, interval: AccountRefreshSchedule.currentInterval) else { return }
            _ = try await queryClaude(active, whileActive: active, now: now, allowInteraction: false)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            errors[active] = (error as? ClaudeUsage.Failure)?.message ?? "未能检查 Claude 登录"
        }
    }

    var usage: [String: ClaudeAccountUsageEntry] {
        defaults.data(forKey: "claudeDesktop.directUsage").flatMap {
            DecodedJSON.value([String: ClaudeAccountUsageEntry].self, from: $0, slot: "claudeDesktop.directUsage")
        } ?? [:]
    }
    private var savedClaudeKeys: [String] {
        let profiles = defaults.data(forKey: "claudeDesktop.profiles").flatMap {
            try? JSONDecoder().decode([ClaudeAccountProfile].self, from: $0)
        } ?? []
        let includeDefault = ClaudeDefaultAccount(defaults).saved
        return (includeDefault ? ["default"] : []) + profiles.map { $0.id.uuidString }
    }
    private func directory(_ key: String) throws -> URL {
        guard key == "default" || UUID(uuidString: key) != nil else { throw ClaudeUsage.Failure.desktopLoginPending }
        return try claudeDirectory(UUID(uuidString: key))
    }

    private func markInactive(_ key: String) {
        if let gate = gates[key], !gate.isLoggedIn { return }
        var gate = gates[key] ?? .init()
        gate.setRunning(false); gates[key] = gate
    }

    /// Keeps `ClaudeAccountTimeline` current, so the app's Code tokens can be told apart by account.
    private func noteClaudeAccount(_ key: String?) {
        var timeline = ClaudeAccountTimeline.load(defaults)
        if timeline.note(key) { timeline.save(defaults) }
    }

    func desktopClosed() {
        session = ClaudeSession()
        noteClaudeAccount(nil)
        if let activeClaudeProfile { markInactive(activeClaudeProfile) }
        activeClaudeProfile = nil
    }

    private func detectClaudeProfile() async -> String? {
        guard !Task.isCancelled else { return nil }
        let active = await activeClaudeKey()
        guard !Task.isCancelled else { return nil }
        var observed = session
        observed.observe(active, paused: paused, at: .now)
        if observed != session { session = observed }
        noteClaudeAccount(active)
        if activeClaudeProfile != active {
            if let activeClaudeProfile { markInactive(activeClaudeProfile) }
            activeClaudeProfile = active
            // Another account is open: judge it from its cached reading at once.
            if active != nil { checkQuota() }
        }
        return active
    }

    @discardableResult func inspectClaude(_ key: String, allowInteraction: Bool = false) async throws -> ClaudeDesktopLoginStatus {
        try await inspectClaude(key, activeProfile: detectClaudeProfile(), allowInteraction: allowInteraction)
    }

    private func inspectClaude(_ key: String, activeProfile: String?, allowInteraction: Bool = false) async throws -> ClaudeDesktopLoginStatus {
        try Task.checkCancellation()
        guard claudeAvailable() else { throw ClaudeUsage.Failure(message: "正在执行其他操作，稍后重试") }
        guard activeProfile == key else {
            markInactive(key)
            return .init(loggedIn: false)
        }
        do {
            let reply = try await claudeRequest(.init(.desktopStatus, directory: directory(key), allowInteraction: allowInteraction))
            try Task.checkCancellation()
            guard let status = reply.desktopStatus else { throw ClaudeUsage.Failure(message: "Claude 账号扩展需更新") }
            var gate = gates[key] ?? .init(); gate.update(status); gates[key] = gate
            if !status.loggedIn { errors[key] = "未登录，先在 Claude 中登录" }
            else if gate.canRefresh || status.apiBilling {
                if ["先打开此 Claude 账号", "未登录，先在 Claude 中登录", ClaudeUsage.Failure.desktopExpired.message,
                    ClaudeUsage.Failure.desktopLoginPending.message].contains(errors[key] ?? "") {
                    errors.removeValue(forKey: key)
                }
            }
            return status
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            gates[key] = .init()
            if !(error is CancellationError) { errors[key] = (error as? ClaudeUsage.Failure)?.message ?? "未能检查 Claude 登录" }
            throw error
        }
    }

    @discardableResult func refreshClaude(_ key: String, now: Date = .now, allowInteraction: Bool = true) async throws -> ClaudeDesktopUsageResult {
        guard !isRefreshingSavedClaude, refreshing.isEmpty, claudeAvailable() else {
            throw ClaudeUsage.Failure(message: "正在执行其他操作，稍后重试")
        }
        refreshing.insert(key)
        defer { refreshing.remove(key) }
        let active = await detectClaudeProfile()
        let status = try await inspectClaude(key, activeProfile: active, allowInteraction: allowInteraction)
        guard status.loggedIn, status.apiBilling || gates[key]?.canRefresh == true else {
            if active != key {
                errors[key] = ClaudeUsage.Failure.desktopNotRunning.message
                throw ClaudeUsage.Failure.desktopNotRunning
            }
            throw ClaudeUsage.Failure.desktopLoginPending
        }
        return try await queryClaude(key, whileActive: key, now: now, allowInteraction: allowInteraction)
    }

    func refreshSavedClaude() async throws -> AccountRefreshResult {
        guard !isRefreshingSavedClaude, refreshing.isEmpty, claudeAvailable() else {
            throw ClaudeUsage.Failure(message: "正在执行其他操作，稍后重试")
        }
        isRefreshingSavedClaude = true
        defer { isRefreshingSavedClaude = false }
        guard let active = await detectClaudeProfile() else { return .checkedLocally }
        _ = try await inspectClaude(active, activeProfile: active, allowInteraction: true)
        guard canRefreshSavedClaude else { return .checkedLocally }
        let keys = savedClaudeKeys
        let ordered = keys.filter { $0 == active } + keys.filter { $0 != active }
        var failures: [String] = []
        for key in ordered {
            try Task.checkCancellation()
            do {
                _ = try await queryClaude(key, whileActive: active, now: .now, allowInteraction: true)
            } catch let error as ClaudeUsage.Failure {
                if error.message == ClaudeUsage.Failure.desktopNotRunning.message { throw error }
                failures.append(error.message)
            } catch {
                try Task.checkCancellation()
                failures.append("未能刷新 Claude 用量")
            }
        }
        try AccountRefreshPartialFailure.check(total: ordered.count, errors: failures)
        return ordered.isEmpty ? .checkedLocally : .refreshed
    }

    private func queryClaude(_ key: String, whileActive active: String, now: Date, allowInteraction: Bool) async throws -> ClaudeDesktopUsageResult {
        try Task.checkCancellation()
        schedule.mark(key, at: now)
        do {
            guard await detectClaudeProfile() == active else { throw ClaudeUsage.Failure.desktopNotRunning }
            try Task.checkCancellation()
            var request = ClaudeExtensionRequest(.desktopUsage, directory: try directory(key), allowInteraction: allowInteraction)
            if !allowInteraction { request.cachedBilling = usage[key]?.details?.billing }
            let reply = try await claudeRequest(request)
            guard let result = reply.desktopUsage else { throw ClaudeUsage.Failure.invalidResponse }
            try Task.checkCancellation()
            guard await detectClaudeProfile() == active else { throw ClaudeUsage.Failure.desktopNotRunning }
            try Task.checkCancellation()
            if savedClaudeKeys.contains(key) { record(result, for: key) }
            return result
        } catch {
            try Task.checkCancellation()
            if error is CancellationError { throw error }
            if key == active, let failure = error as? ClaudeUsage.Failure,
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
                           authentication: result.authentication, resetCredits: result.resetCredits, details: result.details)
        if let data = try? JSONEncoder().encode(cache) { defaults.set(data, forKey: "claudeDesktop.directUsage") }
        errors.removeValue(forKey: key)
        if key == activeClaudeProfile { checkQuota() }
    }

    /// Re-judges the quota alert from the cached readings (after a reading, a switch or a
    /// change of the alert line).
    func checkQuota() {
        quotaWatch?.evaluate(active: activeClaudeProfile, keys: candidates(savedClaudeKeys), usage: usage)
    }
    func clearError(_ key: String) { errors.removeValue(forKey: key) }
}
