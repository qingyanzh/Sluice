import Foundation
import SluiceCodexShared

@main
enum CodexExtensionMain {
    static func emit(_ reply: CodexExtensionReply) throws {
        var data = try JSONEncoder().encode(reply); data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func main() {
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard input.count <= 65_536 else { throw CodexFailure("扩展请求过大。") }
            let request = try JSONDecoder().decode(CodexExtensionRequest.self, from: input)
            guard request.protocolVersion == 1 else { throw CodexFailure("扩展协议不兼容，请更新扩展。") }
            let userHome = FileManager.default.homeDirectoryForCurrentUser
            let root = userHome.appendingPathComponent("Library/Application Support/Sluice/ExtensionData/codex-desktop")
            let store = try CodexAccountStore(directory: root, codexHome: userHome.appendingPathComponent(".codex"),
                                               vault: CodexKeychainVault(), running: CodexDesktop.isRunning)
            let snapshot = try store.withLock {
                // Remove private scratch files left by an interrupted previous worker.
                for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where url.lastPathComponent.hasPrefix("run-") {
                    try FileManager.default.removeItem(at: url)
                }
                switch request.action {
                case .status: break
                case .capture:
                    try store.validateFileMode()
                    guard let credential = try store.currentCredential() else { throw CodexFailure("请先在 Codex 桌面应用中登录，再保存当前账号。") }
                    if let expected = request.accountID, credential.id != expected {
                        throw CodexFailure("登录信息刚刚发生变化，请刷新后重试")
                    }
                    try store.capture(credential, label: request.label)
                case .activate: try store.activate(try accountID(request))
                case .rename: try store.rename(try accountID(request), label: request.label ?? "")
                case .remove: try store.remove(try accountID(request))
                case .erase:
                    for account in store.accounts { try store.remove(account.id) }
                case .prepareLogin:
                    try store.beginDesktopLogin()
                case .login:
                    // Retain the browser action for older hosts; current hosts use prepareLogin.
                    let scratch = try makeScratch(root)
                    defer { try? FileManager.default.removeItem(at: scratch) }
                    let server = try CodexAccountServer(binary: CodexDesktop.binary(), home: scratch, timeout: 240)
                    defer { server.stop() }
                    try server.login { try emit(CodexExtensionReply(loginURL: $0)) }
                    let credential = try CodexCredential(Data(contentsOf: scratch.appendingPathComponent("auth.json")))
                    try store.capture(credential, label: request.label)
                case .refresh:
                    let id = try accountID(request)
                    guard let index = store.accounts.firstIndex(where: { $0.id == id }) else { throw CodexFailure("找不到这个账号。") }
                    let scratch = try makeScratch(root)
                    defer { try? FileManager.default.removeItem(at: scratch) }
                    // Quota checks are read-only for every account: never race the desktop's token renewal.
                    let current = try? store.currentCredential()
                    let credential = try current.flatMap { $0.id == id ? $0 : nil } ?? CodexCredential(store.vault.read(id))
                    guard credential.id == id else { throw CodexFailure("账号凭据与记录不一致，已取消切换。") }
                    if credential.usesAPIKey {
                        store.accounts[index].usage = []; store.accounts[index].checkedAt = nil
                        store.accounts[index].usageError = "API 按量计费，无五小时或周额度"
                        store.accounts[index].resetCredits = nil
                        try store.save()
                        break
                    }
                    do {
                        let server = try CodexAccountServer(binary: CodexDesktop.binary(), home: scratch)
                        defer { server.stop() }
                        try server.useReadOnlyToken(credential)
                        let result = try server.request("account/rateLimits/read", params: ["excludeResetCreditDetails": false])
                        let quotas = try CodexAccountServer.quotas(result)
                        guard !quotas.isEmpty else { throw CodexFailure("服务未提供该账号的用量数据。") }
                        store.accounts[index].usage = quotas; store.accounts[index].checkedAt = Date(); store.accounts[index].usageError = nil
                        store.accounts[index].resetCredits = CodexAccountServer.resetCredits(result)
                    } catch {
                        store.accounts[index].usageError = (error as? CodexFailure)?.message ?? "无法刷新用量，请检查授权和网络后重试。"
                    }
                    try store.save()
                }
                return store.snapshot()
            }
            try emit(CodexExtensionReply(snapshot: snapshot))
        } catch {
            // Never expose system error strings, paths, child stderr, or RPC payloads.
            try? emit(CodexExtensionReply(error: (error as? CodexFailure)?.message ?? "账号操作失败，请检查文件权限、钥匙串授权或重新安装扩展。"))
        }
    }

    static func accountID(_ request: CodexExtensionRequest) throws -> String {
        guard let id = request.accountID, id.count == 64, id.allSatisfy({ $0.isHexDigit }) else { throw CodexFailure("无效的账号标识。") }
        return id
    }

    static func makeScratch(_ root: URL) throws -> URL {
        let directory = root.appendingPathComponent("run-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
}
