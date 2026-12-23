import AppKit
import Combine
import Foundation
import ServiceManagement
import os
import SluiceHelperShared

/// Presentation state is separate from whether enhanced mode is enabled in the config.
enum HelperStatus: Equatable {
    case notInstalled, needsApproval, needsUpdate, ready, failed(String)

    static func resolve(bundled: Bool, status: SMAppService.Status, error: String? = nil) -> Self {
        guard bundled else { return .failed("此构建未包含增强模式辅助程序，从完整的 Sluice.app 运行") }
        switch status {
        case .enabled: return .ready
        case .requiresApproval: return .needsApproval
        case .notRegistered, .notFound:
            // Service Management may not know an unregistered daemon yet. Bundle
            // validation above determines whether its files are actually missing;
            // preserve a real registration failure after the user tries installing.
            return error.map { .failed($0) } ?? .notInstalled
        @unknown default:
            return .failed(error ?? "无法识别辅助程序状态，可重试")
        }
    }

    var title: String {
        switch self {
        case .notInstalled: "未安装"
        case .needsApproval: "待批准"
        case .needsUpdate: "需要更新"
        case .ready: "已就绪"
        case .failed: "无法使用"
        }
    }

    var action: String {
        switch self {
        case .notInstalled: "安装辅助程序"
        case .needsApproval: "打开系统设置"
        case .needsUpdate: "更新辅助程序"
        case .ready: "刷新状态"
        case .failed: "修复辅助程序"
        }
    }

    var detail: String {
        switch self {
        case .notInstalled: "系统代理与增强模式共用辅助程序，首次批准后，切换模式无需重复输入管理员密码"
        case .needsApproval: "在系统设置 › 通用 › 登录项与扩展中允许 Sluice 在后台运行，然后返回此处"
        case .needsUpdate: "本次更新需重新授权辅助程序，之后切换模式无需输入密码"
        case .ready: "辅助程序已获授权，可切换系统代理和增强模式，无需重复输入密码"
        case .failed(let message): message
        }
    }
}

extension HelperStatus {
    /// What the settings row says after the state: what the helper is for, or why it does not work
    /// and what that costs.
    var explanation: String {
        guard case .failed(let message) = self else { return L("为系统代理和增强模式提供权限") }
        return NoticeCatalog.sentence(message) + L("。") + L("恢复前无法开启系统代理和增强模式")
    }
}

@MainActor
final class HelperSettings: ObservableObject {
    @Published private(set) var status = HelperStatus.resolve(bundled: HelperClient.bundled, status: HelperClient.service.status)
    @Published private(set) var busy = false
    private var registrationError: String?

    func refresh() {
        guard !busy else { return }
        busy = true
        Task { defer { busy = false }; await updateHealth() }
    }

    private func updateHealth() async {
        if CompatibilityHelper.installed {
            status = CompatibilityHelper.clientHashMatches ? .ready : .needsUpdate
        } else {
            status = .resolve(bundled: HelperClient.bundled, status: HelperClient.service.status, error: registrationError)
        }
        guard status == .ready else { return }
        registrationError = nil
        do { try await HelperClient.checkReady() }
        catch { status = .failed("辅助程序已注册，但无法连接或启动\n\(error.localizedDescription)") }
    }

    var canUninstall: Bool {
        CompatibilityHelper.installed || HelperClient.service.status == .enabled || HelperClient.service.status == .requiresApproval
    }

    func uninstall() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                if CompatibilityHelper.installed { try await CompatibilityHelper.uninstall() }
                else { try await HelperClient.unregisterManagedService() }
                registrationError = nil
                await updateHealth()
            }
            catch { status = .failed(error.localizedDescription) }
        }
    }

    func performAction() {
        guard !busy else { return }
        switch status {
        case .needsApproval: SMAppService.openSystemSettingsLoginItems()
        case .ready: refresh()
        case .needsUpdate, .notInstalled, .failed:
            busy = true
            Task {
                defer { busy = false }
                registrationError = nil
                do {
                    try await HelperClient.repairRegistration()
                    HelperUpgrade.markCurrent()
                    await updateHealth()
                } catch {
                    registrationError = error.localizedDescription
                    status = HelperStatus.resolve(bundled: HelperClient.bundled, status: HelperClient.service.status)
                    if status != .needsApproval { status = .failed(error.localizedDescription) }
                }
            }
        }
    }
}

/// Client for the privileged helper daemon that runs the core as root (docs/architecture.md section 8).
/// One approved daemon handles both enhanced mode and system proxy changes.
enum HelperClient {
    enum Readiness: Equatable, Sendable {
        case ready
        /// Registered, but the user still has to allow it in Login Items & Extensions.
        case needsApproval
        case unavailable(String)
    }

    static var service: SMAppService { .daemon(plistName: SluiceHelperInfo.plistName) }

    /// Only a built Sluice.app carries the daemon plist; `swift run` doesn't.
    static var bundled: Bool {
        bundled(in: Bundle.main.bundleURL)
    }

    static func bundled(in bundle: URL) -> Bool {
        let plist = bundle.appendingPathComponent("Contents/Library/LaunchDaemons/\(SluiceHelperInfo.plistName)")
        guard let data = try? Data(contentsOf: plist),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              info["Label"] as? String == SluiceHelperInfo.machService,
              info["BundleProgram"] as? String == "Contents/MacOS/SluiceHelper" else { return false }
        return FileManager.default.isExecutableFile(atPath: bundle.appendingPathComponent("Contents/MacOS/SluiceHelper").path)
    }

    /// Registers the daemon on first use; macOS then asks the user to approve it.
    static func prepare() -> Readiness {
        guard bundled else { return .unavailable("not running from Sluice.app") }
        if CompatibilityHelper.installed { return .ready }
        if CompatibilityHelper.needed { return .unavailable("需安装兼容辅助程序，首次安装需要一次管理员授权，之后切换无需重复输入密码") }
        switch service.status {
        case .enabled: return .ready
        case .requiresApproval: return .needsApproval
        default:
            do { try service.register() } catch {
                return service.status == .requiresApproval ? .needsApproval : .unavailable(error.localizedDescription)
            }
            switch service.status {
            case .enabled: return .ready
            case .requiresApproval: return .needsApproval
            default: return .unavailable("辅助程序注册后仍不可用，重试或重新安装 Sluice.app")
            }
        }
    }

    @MainActor static func requireReady() async throws {
        let readiness = await Task.detached(priority: .userInitiated) { prepare() }.value
        switch readiness {
        case .ready: return
        case .needsApproval:
            SMAppService.openSystemSettingsLoginItems()
            throw APIError(message: "在系统设置 › 通用 › 登录项与扩展中批准 Sluice 辅助程序，然后重试，批准后无需每次输入密码")
        case .unavailable(let message):
            throw APIError(message: "辅助程序不可用：\(message)，从已安装的 Sluice.app 运行，并在设置中修复辅助程序")
        }
    }

    @MainActor private static var recentlyReady = false
    /// Never asks for a password itself: a helper that needs one is reported as
    /// `HelperUnavailable`, and `HelperPrompt` asks, once.
    @MainActor static func ensureReady() async throws {
        guard bundled else { throw APIError(message: "须从已安装的 Sluice.app 运行") }
        if recentlyReady {
            do { try await checkReady(); return }
            catch { recentlyReady = false }
        }
        do { try await checkReady(); recentlyReady = true; return }
        catch let outdated as Outdated {
            throw HelperUnavailable(state: .needsUpdate, underlying: outdated.localizedDescription)
        } catch {}
        let compatibility = await Task.detached(priority: .userInitiated) {
            (needed: CompatibilityHelper.needed, installed: CompatibilityHelper.installed)
        }.value
        if compatibility.needed || compatibility.installed {
            guard compatibility.installed else {
                throw HelperUnavailable(state: .notInstalled, underlying: "未安装代理辅助程序")
            }
            guard CompatibilityHelper.clientHashMatches else {
                throw HelperUnavailable(state: .needsUpdate, underlying: "辅助程序属于旧版 Sluice，需要更新")
            }
            // Installed for this build: perhaps still starting.
            do { try await HelperRecovery.settle(check: checkFresh, within: HelperRecovery.firstWait) }
            catch { throw HelperUnavailable(state: .failed(error.localizedDescription), underlying: error.localizedDescription) }
            recentlyReady = true
            return
        }
        try await requireReady()
        try await HelperRecovery.ensure(check: checkFresh, repair: reregister)
        recentlyReady = true
    }

    /// A check on a new connection: one made before a re-registration may still lead to the
    /// helper launchd ran before.
    @MainActor static func checkFresh() async throws {
        resetConnection()
        try await checkReady()
    }

    /// After a registration or an install: waits until the helper answers as this build
    /// (`HelperRecovery.settle`).
    @MainActor static func waitUntilReady() async throws {
        try await HelperRecovery.settle(check: checkFresh)
        recentlyReady = true
    }

    /// The repair under way; a second caller (the launch check, a takeover, the settings
    /// button) waits for it, so one repair runs and the administrator is asked once.
    @MainActor private static var repairing: Task<Void, Error>?

    @MainActor static func once(_ repair: @escaping @MainActor () async throws -> Void) async throws {
        if let repairing { return try await repairing.value }
        let task = Task { @MainActor in try await repair() }
        repairing = task
        defer { repairing = nil }
        try await task.value
    }

    /// Fixes a missing, outdated or unresponsive helper, whichever kind this build uses.
    /// May ask for the administrator password, once.
    @MainActor static func repairRegistration() async throws {
        try await once {
            try checkRepairable()
            if CompatibilityHelper.needed || CompatibilityHelper.installed { try await CompatibilityHelper.install(); return }
            do {
                try await unregisterManagedService()
                try await requireReady()
                try await waitUntilReady()
            } catch {
                // The background-item registration can be refused outright (for example
                // "Requestor lacks required entitlement" when macOS still knows the helper by
                // an older build's signature): install the compatibility helper instead.
                guard service.status != .requiresApproval else { throw error }
                try await CompatibilityHelper.install()
            }
        }
    }

    /// Registers the managed daemon again; no password.
    @MainActor static func reregister() async throws {
        try await once {
            try checkRepairable()
            try await unregisterManagedService()
            try await requireReady()
        }
    }

    @MainActor private static func checkRepairable() throws {
        guard bundled else { throw APIError(message: "须从已安装的 Sluice.app 修复辅助程序") }
        guard !Bundle.main.bundleURL.path.hasPrefix("/Volumes/") else { throw APIError(message: "先将 Sluice 安装到应用程序文件夹，再修复辅助程序") }
    }

    @MainActor static func unregisterManagedService() async throws {
        recentlyReady = false
        resetConnection()
        if service.status == .enabled || service.status == .requiresApproval {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = Once()
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    once.run { continuation.resume(throwing: APIError(message: "注销旧辅助程序超时，重新打开应用后重试")) }
                }
                service.unregister { error in
                    once.run {
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
            }
        }
    }

    /// The helper answered, but it is an older build than this app speaks to.
    struct Outdated: LocalizedError {
        let version: String
        var errorDescription: String? { "辅助程序版本过旧（\(version)），需要更新" }
    }

    static func checkReady() async throws {
        let (version, uid): (String, Int32) = try await call(timeout: 3) { p, done in p.hello { done(($0, $1)) } }
        guard version == SluiceHelperInfo.version else { throw Outdated(version: version) }
        guard uid == 0 else { throw APIError(message: "辅助程序未以管理员权限运行，重新安装辅助程序") }
    }

    static func setSystemProxy(enabled: Bool, http: (String, Int)?, socks: (String, Int)?) async throws {
        let error: String? = try await call(timeout: 30) { p, done in
            p.setSystemProxy(enabled: enabled, httpHost: http?.0 ?? "", httpPort: http?.1 ?? 0,
                             socksHost: socks?.0 ?? "", socksPort: socks?.1 ?? 0, reply: done)
        }
        if error == SystemProxyPreferencesBusy.reply { throw SystemProxyPreferencesBusy() }
        if let error { throw APIError(helperReply: error) }
    }

    /// Command-line entry used by tests and CI (`Sluice --helper <cmd>`); returns the exit status.
    static func command(_ cmd: String) -> Int32 {
        let sema = DispatchSemaphore(value: 0)
        // Set from the reply and task callbacks while this thread waits on `sema`.
        let status = OSAllocatedUnfairLock(initialState: Int32(0))
        switch cmd {
        case "status":
            print("bundled \(bundled), status \(describe(service.status))")
            status.withLock { $0 = bundled ? 0 : 1 }
        case "register":
            print("\(prepare()), status \(describe(service.status))")
        case "unregister":
            service.unregister { error in
                if let error { print("error: \(error.localizedDescription)"); status.withLock { $0 = 1 } } else { print("unregistered") }
                sema.signal()
            }
            sema.wait()
        case "hello":
            Task.detached {
                do { let (v, uid) = try await hello(); print("helper version \(v), uid \(uid)") } catch {
                    print("error: \(error.localizedDescription)"); status.withLock { $0 = 1 }
                }
                sema.signal()
            }
            sema.wait()
        case "verify":
            Task.detached {
                do { try await HelperLiveCheck.run() }
                catch { print("error: \(error.localizedDescription)"); status.withLock { $0 = 1 } }
                sema.signal()
            }
            sema.wait()
        default:
            print("usage: Sluice --helper status|register|unregister|hello|verify")
            status.withLock { $0 = 2 }
        }
        return status.withLock { $0 }
    }

    private static func describe(_ s: SMAppService.Status) -> String {
        switch s {
        case .notRegistered: "notRegistered"
        case .enabled: "enabled"
        case .requiresApproval: "requiresApproval"
        case .notFound: "notFound"
        @unknown default: "unknown"
        }
    }

    // Keep the ownership connection alive for the app's lifetime. Its invalidation
    // is a second stop trigger alongside the helper's process-exit watch.
    // Only actual invalidation or deliberate unregistration releases it;
    // an individual request's timeout must not revoke this ownership lease.
    // An XPC connection may be used from any thread; it is not marked `Sendable`, hence the
    // unchecked lock calls.
    private static let connection = OSAllocatedUnfairLock<NSXPCConnection?>(uncheckedState: nil)

    private static func resetConnection() {
        let stale = connection.withLockUnchecked { current in
            defer { current = nil }
            return current
        }
        stale?.invalidate()
    }

    private static func liveConnection() -> NSXPCConnection {
        connection.withLockUnchecked { current in
            if let current { return current }
            let c = NSXPCConnection(machServiceName: SluiceHelperInfo.machService, options: .privileged)
            c.remoteObjectInterface = SluiceHelperInfo.interface()
            c.invalidationHandler = { [weak c] in
                connection.withLockUnchecked { if $0 === c { $0 = nil } }
            }
            c.resume()
            current = c
            return c
        }
    }

    // A timeout belongs to one request. Invalidating the shared XPC connection
    // would revoke its ownership lease and stop an otherwise healthy root core.
    nonisolated(nonsending) static func awaitReply<T: Sendable>(timeout: TimeInterval, send: (@escaping @Sendable (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let finish: @Sendable (Result<T, Error>) -> Void = { result in once.run { continuation.resume(with: result) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(APIError(message: "helper: timed out")))
            }
            send(finish)
        }
    }

    /// For operations defined beside their feature (the egress guard's kill switch).
    static func awaitReplyFromHelper<T: Sendable>(timeout: TimeInterval, _ body: @escaping (SluiceHelperProtocol, @escaping @Sendable (T) -> Void) -> Void) async throws -> T {
        try await call(timeout: timeout, body)
    }

    private static func call<T: Sendable>(timeout: TimeInterval = 15, _ body: @escaping (SluiceHelperProtocol, @escaping @Sendable (T) -> Void) -> Void) async throws -> T {
        let connection = liveConnection()
        return try await awaitReply(timeout: timeout) { finish in
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                finish(.failure(APIError(message: "helper: \(error.localizedDescription)")))
            } as! SluiceHelperProtocol
            body(proxy) { finish(.success($0)) }
        }
    }

    static func status() async throws -> Int32 { try await call(timeout: 2) { p, done in p.status(reply: done) } }

    /// One chunk for the protected log store (`ProtectedLogForwarder`).
    static func appendLog(stream: HelperLogStream, data: Data) async throws {
        let error: String? = try await call(timeout: 5) { p, done in p.appendLog(stream: stream.rawValue, data: data, reply: done) }
        if let error { throw APIError(message: error) }
    }

    /// XPC replies arrive on its own queue, so applicationWillTerminate can wait
    /// synchronously without needing the main actor to resume an async Task.
    static func stopSynchronously() {
        let done = DispatchSemaphore(value: 0)
        let c = liveConnection()
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in done.signal() } as! SluiceHelperProtocol
        proxy.stop { _ in done.signal() }
        _ = done.wait(timeout: .now() + 15)
    }

    /// For quitting: the reply arrives off the main actor while applicationWillTerminate waits.
    static func setKillSwitchSynchronously(enabled: Bool, tunnelSource: String) {
        let done = DispatchSemaphore(value: 0)
        let proxy = liveConnection().remoteObjectProxyWithErrorHandler { _ in done.signal() } as! SluiceHelperProtocol
        proxy.setKillSwitch(enabled: enabled, tunnelSource: tunnelSource) { _ in done.signal() }
        _ = done.wait(timeout: .now() + 10)
    }

    /// Restore before closing listeners. Replies run off the main actor, including
    /// while applicationWillTerminate is waiting synchronously.
    static func restoreSystemProxySynchronously(ifNeeded: Bool) {
        let existing = connection.withLockUnchecked { $0 }
        guard existing != nil || ifNeeded else { return }
        let c = existing ?? liveConnection()
        let done = DispatchSemaphore(value: 0)
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in done.signal() } as! SluiceHelperProtocol
        proxy.restoreSystemProxy { _ in done.signal() }
        _ = done.wait(timeout: .now() + 5)
        // If restore timed out, connection invalidation/process exit still makes
        // the helper retry from its durable journal after this process exits.
    }

    static func hello() async throws -> (String, Int32) {
        try await call { p, done in p.hello { done(($0, $1)) } }
    }

    static func start(config: String) async throws -> (pid: Int32, log: String) {
        let (pid, log, error): (Int32, String, String?) = try await call { p, done in
            p.start(config: config, appPID: getpid()) { done(($0, $1, $2)) }
        }
        if let error { throw APIError(helperReply: error) }
        return (pid, log)
    }

    static func stop() async throws {
        let error: String? = try await call { p, done in p.stop { done($0) } }
        if let error { throw APIError(helperReply: error) }
    }

    /// Where the helper's core writes its output.
    static var coreLogPath: String { SluiceHelperInfo.logPath }

    /// Takes over the core (and the system proxy kept for it) that a previous instance of the
    /// app left running when it ended without stopping it. The core's PID, or 0.
    static func adopt() async throws -> Int32 {
        try await call(timeout: 5) { p, done in p.adopt(appPID: getpid()) { done($0) } }
    }
}

/// Guards a continuation against the reply and the error handler both firing.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ f: () -> Void) {
        lock.lock(); defer { lock.unlock() }
        if !done { done = true; f() }
    }
}

/// Gets a missing, unapproved or broken helper fixed and then retries what the user asked
/// for, with one question: the system's administrator prompt (which says what it is for)
/// when a password is needed, or a dialog when only System Settings can do it.
@MainActor
enum HelperPrompt {
    private static var installing = false
    /// What to do once the repair under way succeeds: every request that ran into the same
    /// broken helper is carried out, not only the one that started the repair.
    private static var waiting: [@MainActor () -> Void] = []

    /// The helper's state when it would stop a takeover; nil when it's ready.
    static func blockingState() -> HelperStatus? {
        if CompatibilityHelper.needed || CompatibilityHelper.installed {
            if CompatibilityHelper.installed {
                return CompatibilityHelper.clientHashMatches ? nil : .needsUpdate
            }
            return .notInstalled
        }
        switch HelperClient.service.status {
        case .enabled: return nil
        case .requiresApproval: return .needsApproval
        default: return .notInstalled
        }
    }

    /// Tests replace these: they must not touch this Mac's helper.
    static var repair: @MainActor (HelperStatus) async throws -> Void = { _ in
        try await HelperClient.repairRegistration()
    }
    static var state: @MainActor () -> HelperStatus? = { blockingState() }
    static var confirm: @MainActor () async throws -> Void = {
        try await HelperClient.waitUntilReady()
        HelperUpgrade.markCurrent()
    }

    static func ask(_ requested: HelperStatus, detail: String? = nil, retry: @escaping @MainActor () -> Void) {
        if installing { waiting.append(retry); return }
        let title: String
        let hint: String
        let action: String
        switch requested {
        case .needsApproval:
            title = L("Sluice 需要在后台运行")
            hint = L("在「登录项与扩展」中允许 Sluice 后重试")
            action = L("打开系统设置")
        case .needsUpdate:
            title = L("代理辅助程序需要更新")
            hint = L("更新时授权一次，之后切换代理无需密码")
            action = L("更新")
        case .failed:
            title = L("代理辅助程序需要修复")
            hint = L("已安装但无响应，通常因旧版仍在运行，修复时需授权一次")
            action = L("修复")
        default:
            title = L("需要安装代理辅助程序")
            hint = L("切换系统代理和增强模式需要辅助程序，安装时需授权一次")
            action = L("安装")
        }
        let failureDetail: String?
        if case .failed(let message) = requested { failureDetail = detail ?? message } else { failureDetail = detail }
        let fix: @MainActor () -> Void = {
            if requested == .needsApproval { SMAppService.openSystemSettingsLoginItems(); return }
            install(requested, retry: retry)
        }
        // Kept in the event history (read, so it is not also a notice), with the same fix.
        AppEvents.shared.post(NoticeCatalog.helperNeeded(title: title, reason: hint, raw: failureDetail),
                              action: .init(title: action, perform: fix), unread: false)
        // Once per episode: an automatic restart, or the check after an update, must not bring
        // another helper question a moment later (approval is the one follow-up only the user
        // can do). The button in the event list always works.
        let topic = requested == .needsApproval ? "approval" : "helper"
        guard !presenting, lastAsked[topic].map({ Date().timeIntervalSince($0) > 120 }) ?? true else { return }
        lastAsked[topic] = Date()
        guard requested == .needsApproval else { return fix() }
        presenting = true
        let accepted = present(Prompt(title: title, hint: hint, detail: failureDetail, action: action))
        presenting = false
        if accepted { fix() }
    }

    struct Prompt: Equatable { let title: String; let hint: String; let detail: String?; let action: String }
    private static var presenting = false
    private static var lastAsked: [String: Date] = [:]
    /// Tests start each question afresh.
    static func forgetAsked() { lastAsked = [:] }
    /// Shows the approval dialog and says whether the user chose to open System Settings;
    /// tests replace it.
    static var present: @MainActor (Prompt) -> Bool = { prompt in
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.hint
        alert.addButton(withTitle: prompt.action)
        alert.addButton(withTitle: L("稍后"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func install(_ requested: HelperStatus, retry: @escaping @MainActor () -> Void) {
        if installing { waiting.append(retry); return }
        installing = true
        waiting = [retry]
        Task { @MainActor in
            do {
                try await repair(requested)
                guard state() != .needsApproval else { throw APIError(message: "requiresApproval") }
                guard state() == nil else { throw APIError(message: "辅助程序安装后仍未就绪，在设置中修复辅助程序") }
                try await confirm()
                let retries = waiting
                waiting = []
                installing = false
                retries.forEach { $0() }
            } catch {
                waiting = []
                installing = false
                if state() == .needsApproval { ask(.needsApproval, retry: retry); return }
                // The user declined the password: nothing more to say beyond the event above.
                guard error.localizedDescription != "Cancelled" else { return }
                AppEvents.shared.post(NoticeCatalog.helperRepairFailed(raw: error.localizedDescription),
                                      action: .init(title: L("重试"), perform: { install(.failed(error.localizedDescription), retry: retry) }))
            }
        }
    }
}

/// After Sluice itself is updated, the helper registered for the previous build may still be
/// the one macOS runs (or knows by the old signature), and the new app cannot talk to it. The
/// first launch of a new build checks once and refreshes the registration before anything
/// needs the helper, instead of failing later in the middle of a takeover.
@MainActor enum HelperUpgrade {
    static let key = "helper.registeredForBuild"
    static var build: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "" }

    static func markCurrent(_ defaults: UserDefaults = .standard) { defaults.set(build, forKey: key) }

    static func refreshAfterAppUpdate(_ defaults: UserDefaults = .standard) async {
        guard HelperClient.bundled, !build.isEmpty, defaults.string(forKey: key) != build else { return }
        let compatibility = CompatibilityHelper.needed || CompatibilityHelper.installed
        guard compatibility || HelperClient.service.status == .enabled else { return }   // not installed yet: nothing to refresh
        if compatibility {
            // A helper still starting is given its moment; an older one needs reinstalling,
            // which asks for an administrator once.
            do {
                try await HelperClient.checkFresh()
                markCurrent(defaults); return
            } catch where !(error is HelperClient.Outdated) {
                if (try? await HelperRecovery.settle(check: HelperClient.checkFresh, within: HelperRecovery.firstWait)) != nil { markCurrent(defaults); return }
            } catch {}
            HelperPrompt.ask(.needsUpdate) {}
            return
        }
        do {
            // The managed daemon re-registers without a password, once, and is waited for.
            try await HelperRecovery.ensure(check: HelperClient.checkFresh, repair: HelperClient.reregister)
            markCurrent(defaults)
        } catch {
            HelperPrompt.ask(HelperPrompt.blockingState() ?? .failed(error.localizedDescription), detail: error.localizedDescription) {}
        }
    }
}

/// The helper is missing, unapproved, outdated, not running as root or not answering.
/// Thrown in place of the raw error wherever a takeover needs the helper, so the UI offers
/// the fix (install, approve, repair) instead of reporting that the proxy didn't switch.
struct HelperUnavailable: LocalizedError {
    let state: HelperStatus
    let underlying: String
    var errorDescription: String? { underlying }

    /// Whether `message` came from the helper or its registration.
    nonisolated static func isHelperMessage(_ message: String) -> Bool {
        let text = message.lowercased()
        return ["helper:", "辅助程序", "requiresapproval", "登录项与扩展", "xpc", "launchd"].contains { text.contains($0) }
    }

    /// `error` as HelperUnavailable when it came from the helper; otherwise unchanged.
    @MainActor static func wrap(_ error: Error) -> Error {
        if error is HelperUnavailable { return error }
        if let outdated = error as? HelperClient.Outdated { return HelperUnavailable(state: .needsUpdate, underlying: outdated.localizedDescription) }
        let message = error.localizedDescription
        guard isHelperMessage(message) else { return error }
        return HelperUnavailable(state: HelperPrompt.blockingState() ?? .failed(message), underlying: message)
    }
}

extension HelperPrompt {
    /// Shows the fix for a helper failure and returns true; false for any other error.
    /// The event appears after the current transaction has unwound.
    @discardableResult
    static func handle(_ error: Error, retry: @escaping @MainActor () -> Void) -> Bool {
        guard let failure = HelperUnavailable.wrap(error) as? HelperUnavailable else { return false }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            ask(failure.state, detail: failure.underlying, retry: retry)
        }
        return true
    }
}
