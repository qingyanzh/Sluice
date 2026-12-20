import AppKit
import CryptoKit
import Darwin
import Foundation
import Security
import SluiceCodexShared
import SluiceClaudeShared

/// The host contains UI and an installer; the account implementation is a removable executable.
@MainActor
final class CodexExtensionManager: ObservableObject {
    static let shared: CodexExtensionManager = {
        let manager = CodexExtensionManager()
        // Only the app's own manager alerts; previews and tests make their own without one.
        if NSClassFromString("XCTestCase") == nil { manager.quotaWatch = .shared }
        return manager
    }()
    /// Told about every change of the snapshot (quota alerts).
    var quotaWatch: CodexQuotaWatch?
    static let claude = CodexExtensionManager(kind: .claude)
    let kind: AccountExtensionKind
    static let feed = URL(string: "https://sluice.top/extensions/codex-desktop/manifest.json")!
    static let locationKey = "extensions.codex-desktop.installDirectory"
    nonisolated static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sluice/Extensions/codex-desktop")
    }
    @Published private(set) var installed = false
    @Published private(set) var enabled = false
    @Published private(set) var version: String?
    @Published private(set) var busy = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var progressMessage = "正在处理…"
    @Published private(set) var switchPhase: CodexAccountSwitching.Phase?
    @Published private(set) var waitingForDesktopLogin = false
    @Published private(set) var snapshot: CodexSnapshot? {
        didSet { quotaWatch?.evaluate(snapshot) }
    }
    #if DEBUG
    /// Offscreen page reviews only: a page reading the shared manager (the activity page's
    /// services) shows these accounts without the extension running.
    func previewSnapshot(_ snapshot: CodexSnapshot?) { self.snapshot = snapshot }
    #endif
    /// Re-judges the quota alert from the current snapshot (after the alert line changes).
    func checkQuota() { quotaWatch?.evaluate(snapshot) }
    @Published var error: String?
    @Published private(set) var feedback: String?
    @Published private(set) var installationDirectory: URL
    private var root: URL { installationDirectory }
    private let defaultRoot: URL
    private let defaults: UserDefaults
    private let desktop: any CodexDesktopSession
    private let launchVerifier: @Sendable (URL, AccountExtensionKind) throws -> VerifiedLaunch
    private var worker: CodexWorkerSession?
    private var downloadSession: URLSession?
    private var cancelRequested = false
    /// A preview (snapshots, window reviews): nothing is run, and nothing is read from the Mac.
    private(set) var previewMode = false
    private var refreshSchedule = AccountRefreshSchedule()
    private var compatibleClaudeDigest: String?
    private var enabledKey: String { kind.enabledKey }

    struct Receipt: Codable, Sendable {
        var version: String
        var sha256: String
        var size: Int
    }
    struct VerifiedLaunch: Sendable {
        let binary: URL
        let receipt: Receipt
    }

    init(root: URL? = nil, defaults: UserDefaults = .standard,
         desktop: (any CodexDesktopSession)? = nil, kind: AccountExtensionKind = .codex,
         launchVerifier: @escaping @Sendable (URL, AccountExtensionKind) throws -> VerifiedLaunch = {
             try CodexExtensionManager.verifyLaunch(in: $0, kind: $1)
         }) {
        self.kind = kind
        self.launchVerifier = launchVerifier
        let root = root ?? kind.defaultDirectory
        defaultRoot = root; self.defaults = defaults; self.desktop = desktop ?? LocalCodexDesktopSession()
        if let saved = defaults.string(forKey: kind.locationKey), saved.hasPrefix("/"),
           URL(fileURLWithPath: saved).lastPathComponent == kind.identifier {
            installationDirectory = URL(fileURLWithPath: saved, isDirectory: true)
        } else { installationDirectory = root }
        if let receipt = try? receipt() {
            installed = FileManager.default.isExecutableFile(atPath: executable(receipt).path)
            version = installed ? receipt.version : nil
        }
        enabled = installed && defaults.bool(forKey: enabledKey)
    }

    var usesDefaultDirectory: Bool { root.resolvingSymlinksInPath().path == defaultRoot.resolvingSymlinksInPath().path }
    /// Only operations the user started block the controls; a quota refresh in the
    /// background never dims or disables the page.
    var blocksInput: Bool { busy && !isRefreshing }

    /// A user action takes over from a background quota refresh: the refresh is cancelled
    /// (the last snapshot stays) and the action starts once it has stopped.
    func preemptRefresh() async {
        guard busy, isRefreshing else { return }
        cancelRequested = true; worker?.cancel()
        while busy && isRefreshing { try? await Task.sleep(for: .milliseconds(40)) }
        cancelRequested = false
    }

    var canCancel: Bool { switchPhase != .activating && switchPhase != .opening }
    private func receiptURL(in directory: URL) -> URL { directory.appendingPathComponent("installed.json") }
    private func receipt() throws -> Receipt { try Self.receipt(in: root) }
    nonisolated private static func receipt(in directory: URL) throws -> Receipt {
        let url = directory.appendingPathComponent("installed.json")
        try rejectSymlinks(url)
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: url))
        guard Self.validDigest(receipt.sha256) else { throw CodexFailure("安装记录损坏，重新安装") }
        return receipt
    }
    private func executable(_ receipt: Receipt, in directory: URL? = nil) -> URL {
        Self.executable(receipt, in: directory ?? root, kind: kind)
    }
    nonisolated private static func executable(_ receipt: Receipt, in directory: URL, kind: AccountExtensionKind) -> URL {
        directory.appendingPathComponent(receipt.sha256).appendingPathComponent(kind.executableName)
    }
    nonisolated static func validDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    nonisolated static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func trustedURL(_ url: URL) -> Bool {
        AccountExtensionKind.codex.trusts(url)
    }

    /// A dedicated child prevents uninstall from deleting files in the user's selected parent.
    static func directory(in parent: URL) -> URL {
        parent.lastPathComponent == "codex-desktop" ? parent : parent.appendingPathComponent("codex-desktop", isDirectory: true)
    }

    func chooseInstallationDirectory() async {
        guard !busy else { return }
        busy = true; error = nil; feedback = nil
        progressMessage = "更改安装位置…"
        defer { busy = false; progressMessage = "正在处理…" }
        let panel = NSOpenPanel()
        panel.title = L("扩展安装位置"); panel.prompt = L("选择位置")
        panel.message = kind == .codex ? L("在所选文件夹内创建 codex-desktop") : L("在所选文件夹内创建 claude-desktop")
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.directoryURL = root.deletingLastPathComponent()
        guard await panel.begin() == .OK, let parent = panel.url else { return }
        do { try relocate(to: kind.directory(in: parent)) }
        catch { self.error = (error as? CodexFailure)?.message ?? "位置未更改，检查文件夹权限" }
    }

    func changeInstallationDirectory(to parent: URL) throws {
        guard !busy else { throw CodexFailure("正在执行其他操作，稍后重试") }
        busy = true; error = nil; feedback = nil
        progressMessage = "更改安装位置…"
        defer { busy = false; progressMessage = "正在处理…" }
        try relocate(to: kind.directory(in: parent))
    }

    func restoreDefaultDirectory() {
        guard !busy else { return }
        busy = true; error = nil; feedback = nil
        progressMessage = "恢复安装位置…"
        defer { busy = false; progressMessage = "正在处理…" }
        do { try relocate(to: defaultRoot) }
        catch { self.error = (error as? CodexFailure)?.message ?? "位置未更改，检查文件夹权限" }
    }

    private func relocate(to target: URL) throws {
        let source = root
        guard target.isFileURL else { throw CodexFailure("目标非本地文件夹") }
        try rejectSymlinks(source); try rejectSymlinks(target)
        let sourcePath = source.resolvingSymlinksInPath().path
        let targetPath = target.resolvingSymlinksInPath().path
        if sourcePath == targetPath { return }
        guard !targetPath.hasPrefix(sourcePath + "/"), !sourcePath.hasPrefix(targetPath + "/") else {
            throw CodexFailure("新旧位置不能相互包含")
        }
        let fm = FileManager.default
        let existed = fm.fileExists(atPath: target.path)
        if existed {
            guard (try target.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
                  try fm.contentsOfDirectory(atPath: target.path).isEmpty else {
                throw CodexFailure("目标目录非空，改选其他位置")
            }
        }
        let record = installed ? try receipt() : nil
        if let record { try verify(record) }
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
            if let record {
                let binary = executable(record, in: target)
                try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                try fm.copyItem(at: executable(record), to: binary)
                try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: binary.path)
                try verify(record, in: target)
                try writeReceipt(record, in: target)
            }
        } catch {
            if let record { try? removeInstallation(record, in: target) }
            if !existed, (try? fm.contentsOfDirectory(atPath: target.path).isEmpty) == true { try? fm.removeItem(at: target) }
            throw error
        }
        installationDirectory = target
        if usesDefaultDirectory { defaults.removeObject(forKey: kind.locationKey) }
        else { defaults.set(target.path, forKey: kind.locationKey) }
        feedback = "安装位置已更改"
        if let record {
            do { try removeInstallation(record, in: source) }
            catch { feedback = "迁移完成，旧位置需手动清理" }
        }
    }

    private func writeReceipt(_ record: Receipt, in directory: URL) throws {
        let destination = receiptURL(in: directory)
        try rejectSymlinks(destination)
        let fm = FileManager.default, temp = directory.appendingPathComponent(".receipt-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        try JSONEncoder().encode(record).write(to: temp, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        guard Darwin.rename(temp.path, destination.path) == 0 else { throw CodexFailure("安装记录未保存，原扩展保留") }
    }

    /// Delete only files owned by this installation. Leave unrelated files and the chosen parent alone.
    private func removeInstallation(_ record: Receipt, in directory: URL) throws {
        let fm = FileManager.default
        try removeVersion(record, in: directory)
        let receipt = receiptURL(in: directory)
        try rejectSymlinks(receipt)
        if fm.fileExists(atPath: receipt.path) { try fm.removeItem(at: receipt) }
        if fm.fileExists(atPath: directory.path), try fm.contentsOfDirectory(atPath: directory.path).isEmpty {
            try fm.removeItem(at: directory)
        }
    }

    private func removeVersion(_ record: Receipt, in directory: URL) throws {
        let fm = FileManager.default, binary = executable(record, in: directory)
        try rejectSymlinks(binary)
        if fm.fileExists(atPath: binary.path) { try fm.removeItem(at: binary) }
        let versionDirectory = binary.deletingLastPathComponent()
        if fm.fileExists(atPath: versionDirectory.path), try fm.contentsOfDirectory(atPath: versionDirectory.path).isEmpty {
            try fm.removeItem(at: versionDirectory)
        }
    }

    /// Whether the user accepted what this extension reads (asked before its first install;
    /// an extension installed before the question existed was installed knowingly too).
    var credentialConsentGiven: Bool { installed || defaults.bool(forKey: kind.consentKey) }
    func recordCredentialConsent() { defaults.set(true, forKey: kind.consentKey) }

    func setEnabled(_ value: Bool) {
        guard installed, !busy else { return }
        enabled = value; defaults.set(value, forKey: enabledKey)
        snapshot = nil; error = nil; feedback = nil
        if value && kind == .codex { Task { await perform(CodexExtensionRequest(.status)) } }
    }

    /// 检查扩展更新: reads the published manifest first and downloads only a newer version;
    /// before, the menu item downloaded and reinstalled the same version every time (review 12-19).
    func checkForUpdate() async {
        guard !busy else { return }
        guard installed, let current = version else { await download(); return }
        busy = true; error = nil; feedback = nil; cancelRequested = false
        progressMessage = "检查扩展更新…"
        let latest: String
        do {
            let data = try await fetch(kind.feed, limit: 65_536)
            latest = try JSONDecoder().decode(CodexExtensionManifest.self, from: data).version
        } catch {
            self.error = (error as? CodexFailure)?.message ?? "无法检查更新，稍后重试"
            busy = false; progressMessage = "正在处理…"
            return
        }
        busy = false; progressMessage = "正在处理…"
        if latest == current {
            feedback = String(format: L("已是最新版本（%@）"), current)
        } else {
            await download()
        }
    }

    func download() async {
        guard !busy else { return }
        busy = true; error = nil; feedback = nil; cancelRequested = false
        progressMessage = "下载扩展…"
        defer { busy = false; progressMessage = "正在处理…" }
        do {
            let manifestData = try await fetch(kind.feed, limit: 65_536)
            let manifest = try JSONDecoder().decode(CodexExtensionManifest.self, from: manifestData)
            #if arch(arm64)
            let arch = "arm64"
            #else
            let arch = "x86_64"
            #endif
            guard manifest.protocolVersion == 1, !manifest.version.isEmpty,
                  let artifact = manifest.artifacts[arch], kind.trusts(artifact.url),
                  Self.validDigest(artifact.sha256), (1...104_857_600).contains(artifact.size) else {
                throw CodexFailure("扩展清单不兼容或来源不可信")
            }
            let data = try await fetch(artifact.url, limit: artifact.size)
            guard data.count == artifact.size, Self.digest(data) == artifact.sha256 else { throw CodexFailure("文件校验失败，重新下载") }
            try install(data: data, version: manifest.version)
            feedback = "扩展已安装"
        } catch {
            self.error = cancelRequested ? "已取消" : ((error as? CodexFailure)?.message ?? "下载失败，可从文件安装")
        }
    }

    private func fetch(_ url: URL, limit: Int) async throws -> Data {
        guard !cancelRequested else { throw CodexFailure("已取消") }
        guard kind.trusts(url) else { throw CodexFailure("扩展来源不可信") }
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: CodexDownloadPolicy(kind: kind), delegateQueue: nil)
        downloadSession = session
        defer { session.invalidateAndCancel(); downloadSession = nil }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url, kind.trusts(finalURL),
              response.expectedContentLength <= limit else { throw CodexFailure("扩展未发布或下载失败，可从文件安装") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw CodexFailure("文件超出大小限制，已取消") }
            data.append(byte)
        }
        guard !data.isEmpty else { throw CodexFailure("下载文件为空") }
        return data
    }

    func installFromFile() async {
        guard !busy else { return }
        busy = true; error = nil; feedback = nil; cancelRequested = false
        progressMessage = "安装扩展…"
        defer { busy = false; progressMessage = "正在处理…" }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.title = L("选择扩展文件"); panel.prompt = L("安装扩展")
        panel.message = L("选择官方扩展文件，⌘⇧G 可输入路径")
        guard await panel.begin() == .OK, let url = panel.url else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 104_857_600 else { throw CodexFailure("文件大小无效") }
            try install(data: Data(contentsOf: url), version: "本地安装")
            feedback = "扩展已安装"
        } catch { self.error = (error as? CodexFailure)?.message ?? "安装失败，原扩展保留" }
    }

    /// Validate without executing. The receipt points to an immutable, content-addressed installation.
    func install(data: Data, version: String) throws {
        guard data.count >= 4, data.count <= 104_857_600,
              [Data([0xcf, 0xfa, 0xed, 0xfe]), Data([0xce, 0xfa, 0xed, 0xfe]), Data([0xca, 0xfe, 0xba, 0xbe]), Data([0xca, 0xfe, 0xba, 0xbf])].contains(Data(data.prefix(4))) else {
            throw CodexFailure("不是 macOS 扩展文件")
        }
        try rejectSymlinks(root)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let sha = Self.digest(data), record = Receipt(version: version, sha256: sha, size: data.count)
        let directory = root.appendingPathComponent(sha)
        try rejectSymlinks(directory)
        let created = !fm.fileExists(atPath: directory.path)
        if created { try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        let binary = executable(record)
        let addedBinary = !fm.fileExists(atPath: binary.path)
        do {
            if addedBinary {
                try data.write(to: binary, options: .withoutOverwriting)
                try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: binary.path)
            }
            try verify(record)
            try writeReceipt(record, in: root)
        } catch {
            if created { try? fm.removeItem(at: directory) }
            else if addedBinary { try? fm.removeItem(at: binary) }
            throw error
        }
        installed = true; enabled = true; self.version = version; snapshot = nil
        defaults.set(true, forKey: enabledKey)
        // The previous version is removed only after a validated new receipt is committed.
        for entry in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where Self.validDigest(entry.lastPathComponent) && entry.lastPathComponent != sha {
            try? removeVersion(Receipt(version: "", sha256: entry.lastPathComponent, size: 0), in: root)
        }
    }

    private func rejectSymlinks(_ url: URL) throws { try Self.rejectSymlinks(url) }

    nonisolated private static func rejectSymlinks(_ url: URL) throws {
        var path = url
        while path.path != "/" {
            if let values = try? path.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                let systemAlias = ["/var": "/private/var", "/tmp": "/private/tmp"][path.path]
                if let systemAlias, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path.path),
                   target == systemAlias || "/" + target == systemAlias {
                    path.deleteLastPathComponent(); continue
                }
                throw CodexFailure("安装路径含符号链接，改选其他位置")
            }
            path.deleteLastPathComponent()
        }
    }

    private func verify(_ receipt: Receipt, in directory: URL? = nil) throws {
        try Self.verify(receipt, in: directory ?? root, kind: kind)
    }

    /// Receipt I/O, hashing and Security.framework validation run together on a worker.
    nonisolated static func verifyLaunch(in directory: URL, kind: AccountExtensionKind) throws -> VerifiedLaunch {
        let receipt = try receipt(in: directory)
        try verify(receipt, in: directory, kind: kind)
        return VerifiedLaunch(binary: executable(receipt, in: directory, kind: kind), receipt: receipt)
    }

    nonisolated private static func verify(_ receipt: Receipt, in directory: URL, kind: AccountExtensionKind) throws {
        let binary = executable(receipt, in: directory, kind: kind)
        try rejectSymlinks(binary)
        let attrs = try FileManager.default.attributesOfItem(atPath: binary.path)
        guard (attrs[.size] as? NSNumber)?.intValue == receipt.size,
              Self.digest(try Data(contentsOf: binary)) == receipt.sha256 else { throw CodexFailure("扩展文件已更改，重新安装") }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(binary as CFURL, [], &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil) == errSecSuccess else {
            throw CodexFailure("签名校验失败，改用官方扩展")
        }
        if kind == .claude {
            var info: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let identifier = (info as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String,
                  identifier == kind.executableName || identifier.hasPrefix(kind.executableName + "-") else {
                throw CodexFailure("扩展类型不匹配，改选 Claude 账号扩展")
            }
        }
        var host: SecCode?
        var hostStatic: SecStaticCode?
        var hostInfo: CFDictionary?, extensionInfo: CFDictionary?
        if SecCodeCopySelf([], &host) == errSecSuccess, let host,
           SecCodeCopyStaticCode(host, [], &hostStatic) == errSecSuccess, let hostStatic,
           SecCodeCopySigningInformation(hostStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &hostInfo) == errSecSuccess,
           let team = (hostInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String {
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &extensionInfo) == errSecSuccess,
                  (extensionInfo as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String == team else {
                throw CodexFailure("扩展开发者与 Sluice 不一致")
            }
        }
    }

    func perform(_ request: CodexExtensionRequest) async {
        guard kind == .codex else { return }
        await preemptRefresh()
        if request.action == .activate, let id = request.accountID {
            await switchAccount(to: id)
            return
        }
        if request.action == .login { await addDesktopAccount(); return }
        guard enabled, !busy, !previewMode else { return }
        if request.action == .status {
            let hadSnapshot = snapshot != nil
            do {
                _ = try await refresh(.init(.status))
                if !hadSnapshot { error = nil }
            }
            catch {
                if snapshot == nil { self.error = (error as? CodexFailure)?.message ?? "刷新状态失败，可重试" }
            }
            return
        }
        busy = true; error = nil; feedback = nil; cancelRequested = false
        progressMessage = "正在处理…"
        defer { busy = false; worker = nil; progressMessage = "正在处理…" }
        do {
            snapshot = try await execute(request)
            switch request.action {
            case .capture, .login: feedback = "账号已保存"
            case .remove: feedback = "已移除保存的账号"
            default: break
            }
        } catch { self.error = cancelRequested ? "已取消" : ((error as? CodexFailure)?.message ?? "操作失败，可重试") }
    }

    func refreshStatus() async throws {
        try beginRefresh()
        defer { endRefresh() }
        let hadSnapshot = snapshot != nil
        let reply = try await executeReply(.init(.status, refreshUsage: true)) { updated in
            self.snapshot = updated
        }
        guard let status = reply.snapshot else { throw CodexFailure("扩展未返回账号状态，可重试") }
        snapshot = status
        if !hadSnapshot { error = nil }
        let subscriptions = status.accounts.filter { !$0.usesAPIKey }
        if reply.remainingUsageAccounts == nil {
            // Older installed workers ignore the optional batch flag.
            let ordered = subscriptions.filter { $0.id == status.currentID } + subscriptions.filter { $0.id != status.currentID }
            var failures: [String: String] = [:]
            for account in ordered {
                try Task.checkCancellation()
                refreshSchedule.mark(account.id)
                do {
                    var updated = try await execute(.init(.refresh, accountID: account.id))
                    for index in updated.accounts.indices {
                        if let message = failures[updated.accounts[index].id] { updated.accounts[index].usageError = message }
                    }
                    snapshot = updated
                } catch {
                    try Task.checkCancellation()
                    let message = (error as? CodexFailure)?.message ?? "无法刷新用量，可重试"
                    failures[account.id] = message
                    if let index = snapshot?.accounts.firstIndex(where: { $0.id == account.id }) {
                        snapshot?.accounts[index].usageError = message
                    }
                }
            }
        } else {
            for account in subscriptions { refreshSchedule.mark(account.id) }
        }
        let errors = snapshot?.accounts.filter { !$0.usesAPIKey }.compactMap(\.usageError) ?? []
        try AccountRefreshPartialFailure.check(total: subscriptions.count, errors: errors)
    }

    func refreshUsage(for id: String) async throws {
        let updated = try await refresh(.init(.refresh, accountID: id))
        if let message = updated.accounts.first(where: { $0.id == id })?.usageError {
            throw CodexFailure(message)
        }
    }

    private func refresh(_ request: CodexExtensionRequest, now: Date = .now) async throws -> CodexSnapshot {
        try beginRefresh()
        defer { endRefresh() }
        if let id = request.accountID { refreshSchedule.mark(id, at: now) }
        let updated = try await execute(request)
        snapshot = updated
        return updated
    }

    private func beginRefresh() throws {
        guard kind == .codex, installed, enabled, !busy, !previewMode else {
            throw CodexFailure("正在执行其他操作，稍后重试")
        }
        isRefreshing = true
        cancelRequested = false
        busy = true
    }

    private func endRefresh() {
        busy = false; isRefreshing = false; worker = nil
    }

    /// `currentEvery` is how often the account in use is due (more often while the desktop
    /// account card shows it); the others follow the regular interval.
    func refreshDueAccounts(now: Date = .now, currentEvery: TimeInterval = AccountRefreshSchedule.interval) async {
        guard kind == .codex, installed, enabled, !busy, !previewMode else { return }
        if snapshot == nil { await perform(.init(.status)) }
        for account in snapshot?.accounts ?? [] where !account.usesAPIKey {
            guard enabled, !busy, !Task.isCancelled else { return }
            let every = account.id == snapshot?.currentID ? currentEvery : AccountRefreshSchedule.interval
            guard refreshSchedule.isDue(account.id, checkedAt: account.checkedAt, now: now, interval: every) else { continue }
            var request = CodexExtensionRequest(.refresh, accountID: account.id)
            request.reuseBilling = true
            do { _ = try await refresh(request, now: now) }
            catch { /* Keep the last quota snapshot; retry at the next interval. */ }
        }
    }

    private func addDesktopAccount() async {
        guard enabled, !busy, !previewMode else { return }
        busy = true; error = nil; feedback = nil; cancelRequested = false
        progressMessage = "打开 ChatGPT…"
        defer { busy = false; worker = nil; waitingForDesktopLogin = false; switchPhase = nil; progressMessage = "正在处理…" }
        do {
            snapshot = try await CodexAccountLogin.run(desktop: desktop,
                status: { try await self.execute(CodexExtensionRequest(.status)) },
                capture: { id in
                    let saved = try await self.execute(CodexExtensionRequest(.capture, accountID: id))
                    self.snapshot = saved
                    return saved
                }, prepare: {
                    let signedOut = try await self.execute(CodexExtensionRequest(.prepareLogin))
                    self.snapshot = signedOut
                    return signedOut
                }, restore: { id in
                    self.snapshot = try await self.execute(CodexExtensionRequest(.activate, accountID: id))
                }, cancelled: { self.cancelRequested }, phase: { phase in
                    switch phase {
                    case .closing: self.switchPhase = .closing; self.progressMessage = "等待 ChatGPT 退出…"
                    case .preparing: self.switchPhase = .activating; self.progressMessage = "准备桌面登录…"
                    case .opening: self.switchPhase = .opening; self.progressMessage = "打开 ChatGPT…"
                    case .waiting:
                        self.switchPhase = nil
                        self.waitingForDesktopLogin = true
                        self.progressMessage = "在 ChatGPT 中登录新账号"
                    }
                })
            feedback = "账号已保存"
        } catch {
            self.error = cancelRequested || error is CancellationError ? "已取消" :
                ((error as? CodexFailure)?.message ?? "登录未完成，可重试")
        }
    }

    private func switchAccount(to id: String) async {
        guard enabled, !busy, !previewMode else { return }
        busy = true; error = nil; feedback = nil; cancelRequested = false
        defer { busy = false; worker = nil; switchPhase = nil; progressMessage = "正在处理…" }
        do {
            let result = try await CodexAccountSwitching.run(to: id, desktop: desktop,
                status: { try await self.execute(CodexExtensionRequest(.status)) },
                activate: { try await self.execute(CodexExtensionRequest(.activate, accountID: $0)) },
                cancelled: { self.cancelRequested }, phase: { phase in
                    self.switchPhase = phase
                    switch phase {
                    case .checking: self.progressMessage = "检查账号…"
                    case .closing: self.progressMessage = "等待 ChatGPT 退出…"
                    case .activating: self.progressMessage = "切换账号…"
                    case .opening: self.progressMessage = "打开 ChatGPT…"
                    }
                })
            snapshot = result.snapshot
            if result.requiresManualOpen {
                error = "账号已切换，手动打开 ChatGPT"
            } else {
                feedback = result.alreadyCurrent ? "已是当前账号" : "账号已切换，ChatGPT 已打开"
            }
        } catch { self.error = cancelRequested ? "已取消" : ((error as? CodexFailure)?.message ?? "切换未完成，可重试") }
    }

    private func execute(_ request: CodexExtensionRequest) async throws -> CodexSnapshot {
        guard let snapshot = try await executeReply(request).snapshot else { throw CodexFailure("扩展未返回账号状态，可重试") }
        return snapshot
    }

    private func executeReply(_ request: CodexExtensionRequest,
                              onProgress: (@MainActor @Sendable (CodexSnapshot) -> Void)? = nil) async throws -> CodexExtensionReply {
        let directory = root, kind = kind, verify = launchVerifier
        let session = CodexWorkerSession()
        worker = session
        return try await withTaskCancellationHandler {
            try await Task.detached {
                let launch = try verify(directory, kind)
                return try await session.run(binary: launch.binary, request: request, open: { url in
                    await MainActor.run { _ = NSWorkspace.shared.open(url) }
                }, onProgress: onProgress)
            }.value
        } onCancel: { session.cancel() }
    }

    func executeClaude(_ requested: ClaudeExtensionRequest) async throws -> ClaudeExtensionReply {
        guard kind == .claude, installed, enabled else {
            throw ClaudeUsage.Failure(message: "Claude 账号扩展未安装或未启用")
        }
        let backgroundRead = requested.action == .desktopStatus || requested.action == .desktopUsage
        if !backgroundRead { await preemptRefresh() }
        guard !busy else { throw ClaudeUsage.Failure(message: "正在执行其他操作，稍后重试") }
        let queriesNetwork = [.desktopUsage, .codeUsage, .resolveSource].contains(requested.action)
        let desktopPID = queriesNetwork ? ClaudeDesktopSession.runningPID : nil
        if queriesNetwork && desktopPID == nil { throw ClaudeUsage.Failure.desktopNotRunning }
        var guarded = requested
        guarded.requiredDesktopPID = desktopPID
        let request = guarded
        isRefreshing = request.action == .desktopStatus || request.action == .desktopUsage
        busy = true
        if !isRefreshing {
            error = nil
            feedback = nil
        }
        cancelRequested = false
        progressMessage = "正在处理…"
        defer { busy = false; isRefreshing = false; worker = nil }
        do {
            let directory = root, kind = kind, verify = launchVerifier
            let session = CodexWorkerSession()
            worker = session
            let center = NSWorkspace.shared.notificationCenter
            let terminationObserver = desktopPID.map { pid in
                center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { notification in
                    if (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier == pid {
                        session.cancel()
                    }
                }
            }
            defer { if let terminationObserver { center.removeObserver(terminationObserver) } }
            return try await withTaskCancellationHandler {
                let launch = try await Task.detached { try verify(directory, kind) }.value
                try Task.checkCancellation()
                guard !cancelRequested else { throw CancellationError() }
                let binary = launch.binary, record = launch.receipt
                if request.action != .status && compatibleClaudeDigest != record.sha256 {
                    let hello = try await Task.detached { try await session.runClaude(binary: binary, request: .init(.status)) }.value
                    guard hello.supportsDesktopAccounts else {
                        throw ClaudeUsage.Failure(message: "Claude 扩展较旧，从本次 DMG 的“扩展”文件夹重新安装")
                    }
                    compatibleClaudeDigest = record.sha256
                }
                if let desktopPID, desktopPID != ClaudeDesktopSession.runningPID { throw ClaudeUsage.Failure.desktopNotRunning }
                return try await Task.detached { try await session.runClaude(binary: binary, request: request) }.value
            } onCancel: { session.cancel() }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let desktopPID, desktopPID != ClaudeDesktopSession.runningPID { throw ClaudeUsage.Failure.desktopNotRunning }
            throw ClaudeUsage.Failure(message: cancelRequested ? "已取消" : (error as? ClaudeUsage.Failure)?.message
                                     ?? (error as? CodexFailure)?.message ?? "扩展操作失败，检查授权或网络后重试")
        }
    }

    func cancel() {
        guard canCancel else { return }
        cancelRequested = true; worker?.cancel(); downloadSession?.invalidateAndCancel()
    }

    func uninstall(eraseAccounts: Bool) async {
        guard installed, !busy else { return }
        busy = true; error = nil; feedback = nil
        progressMessage = "卸载扩展…"
        defer { busy = false; worker = nil; progressMessage = "正在处理…" }
        do {
            let record = try receipt()
            if eraseAccounts && kind == .codex { _ = try await execute(CodexExtensionRequest(.erase)) }
            try removeInstallation(record, in: root)
            installed = false; enabled = false; version = nil; snapshot = nil
            defaults.removeObject(forKey: enabledKey)
            feedback = eraseAccounts ? "扩展与保存的账号已删除" : "扩展已卸载，账号已保留"
        } catch { self.error = (error as? CodexFailure)?.message ?? "卸载未完成，可重试" }
    }

    func openDesktop() {
        Task {
            self.error = nil
            self.feedback = nil
            do { try await desktop.open() }
            catch { self.error = (error as? CodexFailure)?.message ?? "无法打开 ChatGPT，手动打开" }
        }
    }

    #if DEBUG
    /// The window review's managers in place of the shared ones (`testNodesPageInTheRealWindow`).
    static var reviewCodex: CodexExtensionManager?
    static var reviewClaude: CodexExtensionManager?
    static func claudePreview(refreshing: Bool = false) -> CodexExtensionManager {
        let manager = CodexExtensionManager(root: URL(fileURLWithPath: "/Users/example/Library/Application Support/Sluice/Extensions/claude-desktop"),
                                            defaults: UserDefaults(suiteName: "ClaudePreview")!, kind: .claude)
        manager.installed = true; manager.enabled = true; manager.version = "1.0.0"; manager.previewMode = true
        manager.isRefreshing = refreshing; manager.busy = refreshing
        return manager
    }
    static func preview(_ snapshot: CodexSnapshot, refreshing: Bool = false) -> CodexExtensionManager {
        let manager = CodexExtensionManager(root: URL(fileURLWithPath: "/Users/example/Library/Application Support/Sluice/Extensions/codex-desktop"))
        manager.installed = true; manager.enabled = true; manager.version = "1.0.0"; manager.snapshot = snapshot; manager.previewMode = true
        manager.isRefreshing = refreshing; manager.busy = refreshing
        return manager
    }
    #endif
}

private final class CodexDownloadPolicy: NSObject, URLSessionTaskDelegate {
    let kind: AccountExtensionKind
    init(kind: AccountExtensionKind) { self.kind = kind }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(kind.trusts) == true ? request : nil)
    }
}

/// Blocking pipe reads stay off the main actor. Credentials never enter this protocol.
final class CodexWorkerSession: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    func cancel() {
        lock.lock(); cancelled = true; let process = process; lock.unlock()
        if let process { Self.stop(process) }
    }
    private static func stop(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        // Codex workers establish their group before reading the request. A cancelled
        // pre-start worker has no descendants; the direct signal covers that race.
        _ = Darwin.kill(-pid, SIGTERM)
        if process.isRunning { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) {
            _ = Darwin.kill(-pid, SIGKILL)
            if process.isRunning { _ = Darwin.kill(pid, SIGKILL) }
        }
    }
    /// Whether any process of group `pgid` still exists. Only ESRCH says the group is empty:
    /// EPERM means members remain that cannot be signalled right now, which is what a process
    /// mid-exit after SIGKILL answers. Taking EPERM for "gone" returned while the account server
    /// was still exiting (and its scratch files still in use).
    static func groupExists(_ pgid: pid_t) -> Bool {
        guard pgid > 0 else { return false }
        if Darwin.kill(-pgid, 0) == 0 { return true }
        return errno != ESRCH
    }

    private func checkCancellation() throws {
        try Task.checkCancellation()
        lock.lock(); let stopped = cancelled; lock.unlock()
        if stopped { throw CodexFailure("已取消") }
    }
    private static func nonblocking(_ file: FileHandle) throws {
        let flags = fcntl(file.fileDescriptor, F_GETFL)
        guard flags >= 0, fcntl(file.fileDescriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw CodexFailure("无法连接扩展，可重试")
        }
    }
    private func launch(_ value: Process) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CodexFailure("已取消") }
        process = value; try value.run()
    }
    func run(binary: URL, request: CodexExtensionRequest, open: @escaping @Sendable (URL) async -> Void,
             onProgress: (@MainActor @Sendable (CodexSnapshot) -> Void)?) async throws -> CodexExtensionReply {
        try await stream(binary: binary, request: request, timeout: request.action == .login ? 270 : 70,
                         renewTimeoutOnProgress: request.refreshUsage == true) { (reply: CodexExtensionReply) in
            guard reply.protocolVersion == 1 else { throw CodexFailure("扩展不兼容，需更新") }
            if let error = reply.error { throw CodexFailure(ChatGPTAccountCopy.workerMessage(error)) }
            if let url = reply.loginURL {
                guard url.scheme == "https", url.user == nil, url.password == nil,
                      ["chatgpt.com", "auth.openai.com"].contains(url.host ?? "") else { throw CodexFailure("登录地址不可信") }
                await open(url)
            }
            guard var snapshot = reply.snapshot else { return nil }
            snapshot.credentialWarning = snapshot.credentialWarning.map(ChatGPTAccountCopy.workerMessage)
            for index in snapshot.accounts.indices {
                snapshot.accounts[index].usageError = snapshot.accounts[index].usageError.map(ChatGPTAccountCopy.workerMessage)
            }
            if let remaining = reply.remainingUsageAccounts, remaining > 0 {
                await onProgress?(snapshot)
                return nil
            }
            var normalized = reply
            normalized.snapshot = snapshot
            return normalized
        }
    }

    func runClaude(binary: URL, request: ClaudeExtensionRequest) async throws -> ClaudeExtensionReply {
        try await stream(binary: binary, request: request, timeout: 90) { (reply: ClaudeExtensionReply) in
            guard reply.protocolVersion == 1 else { throw CodexFailure("扩展不兼容，需更新") }
            if let error = reply.error { throw ClaudeUsage.Failure(message: error) }
            return reply
        }
    }

    func stream<Request: Encodable, Reply: Decodable, Result>(
        binary: URL, request: Request, timeout: TimeInterval, renewTimeoutOnProgress: Bool = false,
        handle: (Reply) async throws -> Result?) async throws -> Result {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = binary; process.standardInput = input; process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try launch(process)
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            Self.stop(process)
            let deadline = ContinuousClock.now + .seconds(2)
            // A worker can exit on TERM before its account server does. Wait for
            // the owned group as well, before another worker removes its scratch files.
            while (process.isRunning || Self.groupExists(process.processIdentifier)) && ContinuousClock.now < deadline { usleep(10_000) }
        }
        try Self.nonblocking(input.fileHandleForWriting)
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw CodexFailure("无法连接扩展，可重试")
        }
        try Self.nonblocking(output.fileHandleForReading)
        var deadline = ContinuousClock.now + .seconds(timeout)
        func checkDeadline() throws {
            try checkCancellation()
            guard ContinuousClock.now < deadline else { throw CodexFailure("扩展已退出或超时，可重试") }
        }
        let encoded = try JSONEncoder().encode(request)
        guard encoded.count <= 4_194_304 else { throw CodexFailure("扩展请求超出大小限制") }
        var sent = 0
        while sent < encoded.count {
            try checkDeadline()
            let count = encoded.withUnsafeBytes { raw in
                Darwin.write(input.fileHandleForWriting.fileDescriptor, raw.baseAddress!.advanced(by: sent), raw.count - sent)
            }
            if count > 0 { sent += count }
            else if count < 0 && [EAGAIN, EWOULDBLOCK, EINTR].contains(errno) { try await Task.sleep(for: .milliseconds(10)) }
            else { throw CodexFailure("扩展已退出或超时，可重试") }
        }
        try input.fileHandleForWriting.close()
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            try checkDeadline()
            if let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]; buffer.removeSubrange(...end)
                if let result = try await handle(JSONDecoder().decode(Reply.self, from: line)) { return result }
                if renewTimeoutOnProgress { deadline = .now + .seconds(timeout) }
                continue
            }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(output.fileHandleForReading.fileDescriptor, $0.baseAddress!, $0.count) }
            if count < 0 && [EAGAIN, EWOULDBLOCK, EINTR].contains(errno) {
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            guard count > 0, buffer.count + count <= 4_194_304 else { throw CodexFailure("扩展已退出或超时，可重试") }
            buffer.append(contentsOf: chunk.prefix(count))
        }
    }
}
