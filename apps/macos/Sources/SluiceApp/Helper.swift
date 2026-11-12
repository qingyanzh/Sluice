import AppKit
import Combine
import Foundation
import ServiceManagement
import SluiceHelperShared

/// Presentation state is separate from whether enhanced mode is enabled in the config.
enum HelperStatus: Equatable {
    case notInstalled, needsApproval, needsUpdate, ready, failed(String)

    static func resolve(bundled: Bool, status: SMAppService.Status, error: String? = nil) -> Self {
        guard bundled else { return .failed("请从完整的 Sluice.app 运行，此构建未包含增强模式辅助程序") }
        switch status {
        case .enabled: return .ready
        case .requiresApproval: return .needsApproval
        case .notRegistered, .notFound:
            // Service Management may not know an unregistered daemon yet. Bundle
            // validation above determines whether its files are actually missing;
            // preserve a real registration failure after the user tries installing.
            return error.map { .failed($0) } ?? .notInstalled
        @unknown default:
            return .failed(error ?? "无法识别辅助程序状态，请重试")
        }
    }

    var title: String {
        switch self {
        case .notInstalled: "未安装"
        case .needsApproval: "待批准"
        case .needsUpdate: "需要更新"
        case .ready: "已就绪"
        case .failed: "错误"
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
        case .needsApproval: "请在系统设置 › 通用 › 登录项与扩展中允许 Sluice 在后台运行，然后返回此处"
        case .needsUpdate: "本次更新需要重新授权一次辅助程序，之后切换模式无需重复输入密码"
        case .ready: "辅助程序已获授权，可切换系统代理和增强模式，无需重复输入密码"
        case .failed(let message): message
        }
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
            let repair: Bool
            if case .failed = status { repair = true } else { repair = false }
            busy = true
            Task {
                defer { busy = false }
                registrationError = nil
                do {
                    if CompatibilityHelper.needed || CompatibilityHelper.installed { try await CompatibilityHelper.install() }
                    else if repair { try await HelperClient.repairRegistration() }
                    else { try await HelperClient.requireReady() }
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

/// Client for the privileged helper daemon that runs the core as root (docs/helper.md).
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
        if CompatibilityHelper.needed { return .unavailable("请安装兼容辅助程序，首次安装需要一次管理员授权，之后切换无需重复输入密码") }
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
            default: return .unavailable("辅助程序注册后仍不可用，请重试或重新安装 Sluice.app")
            }
        }
    }

    @MainActor static func requireReady() async throws {
        let readiness = await Task.detached(priority: .userInitiated) { prepare() }.value
        switch readiness {
        case .ready: return
        case .needsApproval:
            SMAppService.openSystemSettingsLoginItems()
            throw APIError(message: "请在系统设置 › 通用 › 登录项与扩展中批准 Sluice 辅助程序，然后重试，批准后无需每次输入密码")
        case .unavailable(let message):
            throw APIError(message: "辅助程序不可用：\(message)，请从已安装的 Sluice.app 运行，并在设置中修复辅助程序")
        }
    }

    @MainActor private static var compatibilityInstallAttempted = false
    @MainActor private static var recentlyReady = false
    @MainActor static func ensureReady() async throws {
        guard bundled else { throw APIError(message: "请从已安装的 Sluice.app 运行") }
        if recentlyReady {
            do { try await checkReady(); return }
            catch { recentlyReady = false }
        }
        let compatibility = await Task.detached(priority: .userInitiated) {
            (needed: CompatibilityHelper.needed, installed: CompatibilityHelper.installed,
             managed: service.status == .enabled)
        }.value
        if compatibility.needed || compatibility.installed {
            if compatibility.installed || compatibility.managed {
                do { try await checkReady(); recentlyReady = true; return } catch {}
            }
            guard !compatibilityInstallAttempted else {
                throw APIError(message: "兼容辅助程序安装未完成或仍不可用，请在设置的「代理辅助程序」中点击修复")
            }
            compatibilityInstallAttempted = true
            try await CompatibilityHelper.install()
            recentlyReady = true
            return
        }
        try await requireReady()
        try await HelperRecovery.ensure(check: checkReady, repair: repairRegistration)
        recentlyReady = true
    }

    @MainActor static func repairRegistration() async throws {
        guard bundled else { throw APIError(message: "请从已安装的 Sluice.app 修复辅助程序") }
        guard !Bundle.main.bundleURL.path.hasPrefix("/Volumes/") else { throw APIError(message: "请先将 Sluice 安装到应用程序文件夹，再修复辅助程序") }
        if CompatibilityHelper.installed { try await CompatibilityHelper.install(); return }
        try await unregisterManagedService()
        try await requireReady()
    }

    @MainActor static func unregisterManagedService() async throws {
        recentlyReady = false
        resetConnection()
        if service.status == .enabled || service.status == .requiresApproval {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = Once()
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    once.run { continuation.resume(throwing: APIError(message: "注销旧辅助程序超时，请重新打开应用后重试")) }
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

    static func checkReady() async throws {
        let (version, uid): (String, Int32) = try await call(timeout: 3) { p, done in p.hello { done(($0, $1)) } }
        guard version == SluiceHelperInfo.version else {
            throw APIError(message: "后台辅助程序版本过旧，请在系统设置中关闭再开启 Sluice 后台项，然后重试")
        }
        guard uid == 0 else { throw APIError(message: "辅助程序未以管理员权限运行，请重新安装辅助程序") }
    }

    static func setSystemProxy(enabled: Bool, http: (String, Int)?, socks: (String, Int)?) async throws {
        let error: String? = try await call(timeout: 30) { p, done in
            p.setSystemProxy(enabled: enabled, httpHost: http?.0 ?? "", httpPort: http?.1 ?? 0,
                             socksHost: socks?.0 ?? "", socksPort: socks?.1 ?? 0, reply: done)
        }
        if error == SystemProxyPreferencesBusy.reply { throw SystemProxyPreferencesBusy() }
        if let error { throw APIError(message: error) }
    }

    /// Command-line entry used by tests and CI (`Sluice --helper <cmd>`); returns the exit status.
    static func command(_ cmd: String) -> Int32 {
        let sema = DispatchSemaphore(value: 0)
        var status: Int32 = 0
        switch cmd {
        case "status":
            print("bundled \(bundled), status \(describe(service.status))")
            status = bundled ? 0 : 1
        case "register":
            print("\(prepare()), status \(describe(service.status))")
        case "unregister":
            service.unregister { error in
                if let error { print("error: \(error.localizedDescription)"); status = 1 } else { print("unregistered") }
                sema.signal()
            }
            sema.wait()
        case "hello":
            Task.detached {
                do { let (v, uid) = try await hello(); print("helper version \(v), uid \(uid)") } catch {
                    print("error: \(error.localizedDescription)"); status = 1
                }
                sema.signal()
            }
            sema.wait()
        case "verify":
            Task.detached {
                do { try await HelperLiveCheck.run() }
                catch { print("error: \(error.localizedDescription)"); status = 1 }
                sema.signal()
            }
            sema.wait()
        default:
            print("usage: Sluice --helper status|register|unregister|hello|verify")
            status = 2
        }
        return status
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
    private static let connectionLock = NSLock()
    private static var connection: NSXPCConnection?

    private static func resetConnection() {
        connectionLock.lock()
        let stale = connection
        connection = nil
        connectionLock.unlock()
        stale?.invalidate()
    }

    private static func liveConnection() -> NSXPCConnection {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        if let connection { return connection }
        let c = NSXPCConnection(machServiceName: SluiceHelperInfo.machService, options: .privileged)
        c.remoteObjectInterface = SluiceHelperInfo.interface()
        c.invalidationHandler = { [weak c] in
            connectionLock.lock()
            defer { connectionLock.unlock() }
            if connection === c { connection = nil }
        }
        c.resume()
        connection = c
        return c
    }

    // A timeout belongs to one request. Invalidating the shared XPC connection
    // would revoke its ownership lease and stop an otherwise healthy root core.
    static func awaitReply<T>(timeout: TimeInterval, send: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let finish: (Result<T, Error>) -> Void = { result in once.run { continuation.resume(with: result) } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.failure(APIError(message: "helper: timed out")))
            }
            send(finish)
        }
    }

    private static func call<T>(timeout: TimeInterval = 15, _ body: @escaping (SluiceHelperProtocol, @escaping (T) -> Void) -> Void) async throws -> T {
        let connection = liveConnection()
        return try await awaitReply(timeout: timeout) { finish in
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                finish(.failure(APIError(message: "helper: \(error.localizedDescription)")))
            } as! SluiceHelperProtocol
            body(proxy) { finish(.success($0)) }
        }
    }

    static func status() async throws -> Int32 { try await call(timeout: 2) { p, done in p.status(reply: done) } }

    /// XPC replies arrive on its own queue, so applicationWillTerminate can wait
    /// synchronously without needing the main actor to resume an async Task.
    static func stopSynchronously() {
        let done = DispatchSemaphore(value: 0)
        let c = liveConnection()
        let proxy = c.remoteObjectProxyWithErrorHandler { _ in done.signal() } as! SluiceHelperProtocol
        proxy.stop { _ in done.signal() }
        _ = done.wait(timeout: .now() + 15)
    }

    /// Restore before closing listeners. Replies run off the main actor, including
    /// while applicationWillTerminate is waiting synchronously.
    static func restoreSystemProxySynchronously(ifNeeded: Bool) {
        connectionLock.lock()
        let existing = connection
        connectionLock.unlock()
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
        if let error { throw APIError(message: error) }
        return (pid, log)
    }

    static func stop() async throws {
        let error: String? = try await call { p, done in p.stop { done($0) } }
        if let error { throw APIError(message: error) }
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

/// Explains a missing, unapproved or broken helper in a dialog with the one action that fixes
/// it, then retries what the user asked for.
@MainActor
enum HelperPrompt {
    private static var presenting = false
    private static var installing = false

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

    static func ask(_ state: HelperStatus, detail: String? = nil, retry: @escaping @MainActor () -> Void) {
        // One dialog at a time: repeated failures while it's open just wait for it.
        guard !presenting, !installing else { return }
        presenting = true
        defer { presenting = false }
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        switch state {
        case .needsApproval:
            alert.messageText = L("请允许 Sluice 在后台运行")
            alert.informativeText = L("在「系统设置 › 通用 › 登录项与扩展」中打开 Sluice 的开关，然后回到 Sluice 再试一次。")
            alert.addButton(withTitle: L("打开系统设置"))
        case .needsUpdate:
            alert.messageText = L("代理辅助程序需要更新")
            alert.informativeText = L("本次更新需要重新授权一次辅助程序，之后切换代理不再需要输入密码。")
            alert.addButton(withTitle: L("更新"))
        case .failed(let message):
            alert.messageText = L("代理辅助程序需要修复")
            alert.informativeText = L("辅助程序已安装，但现在无法响应，常见原因是更新 Sluice 后旧的辅助程序仍在运行。点「修复」重新安装，macOS 会请求一次管理员授权。")
                + "\n\n" + (detail ?? message)
            alert.addButton(withTitle: L("修复"))
        default:
            alert.messageText = L("需要安装代理辅助程序")
            alert.informativeText = L("系统代理和增强模式通过辅助程序切换网络设置。安装时 macOS 会请求一次管理员授权，之后切换不再需要输入密码。")
            alert.addButton(withTitle: L("安装"))
        }
        alert.addButton(withTitle: L("取消"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if state == .needsApproval { SMAppService.openSystemSettingsLoginItems(); return }
        installing = true
        Task { @MainActor in
            defer { installing = false }
            do {
                switch state {
                case .failed: try await HelperClient.repairRegistration()
                case .needsUpdate: try await CompatibilityHelper.install()
                default: try await HelperClient.ensureReady()
                }
                if blockingState() == nil { try await HelperClient.checkReady() }
                if blockingState() == .needsApproval { installing = false; ask(.needsApproval, retry: retry); return }
                guard blockingState() == nil else { throw APIError(message: "辅助程序安装后仍未就绪，请在设置中修复辅助程序") }
                retry()
            } catch {
                if blockingState() == .needsApproval { installing = false; ask(.needsApproval, retry: retry); return }
                let failure = NSAlert()
                failure.messageText = L("辅助程序未能安装")
                failure.informativeText = error.localizedDescription + "\n\n" + L("请检查网络后重试，或在「设置 › 代理辅助程序」中手动修复。")
                failure.addButton(withTitle: L("重试"))
                failure.addButton(withTitle: L("取消"))
                NSApp.activate(ignoringOtherApps: true)
                if failure.runModal() == .alertFirstButtonReturn {
                    installing = false
                    Task { @MainActor in ask(state, detail: error.localizedDescription, retry: retry) }
                }
            }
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
        let message = error.localizedDescription
        guard isHelperMessage(message) else { return error }
        return HelperUnavailable(state: HelperPrompt.blockingState() ?? .failed(message), underlying: message)
    }
}

extension HelperPrompt {
    /// Shows the fix for a helper failure and returns true; false for any other error.
    /// The dialog appears after the current transaction has unwound.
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
