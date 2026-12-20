import Foundation
import SluiceCodexShared

@main
enum CodexExtensionMain {
    static func emit(_ reply: CodexExtensionReply) throws {
        var data = try JSONEncoder().encode(reply); data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    static func main() {
        // Descendants inherit this group; the host owns cancellation of all of them.
        guard getpgrp() == getpid() || setpgid(0, 0) == 0 else { return }
        do {
            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard input.count <= 65_536 else { throw CodexFailure("扩展请求过大") }
            let request = try JSONDecoder().decode(CodexExtensionRequest.self, from: input)
            guard request.protocolVersion == 1 else { throw CodexFailure("扩展协议不兼容，更新扩展") }
            let userHome = FileManager.default.homeDirectoryForCurrentUser
            let root = userHome.appendingPathComponent("Library/Application Support/Sluice/ExtensionData/codex-desktop")
            let store = try CodexAccountStore(directory: root, codexHome: userHome.appendingPathComponent(".codex"),
                                               vault: CodexKeychainVault(), running: CodexDesktop.isRunning)
            let reply = try store.withLock {
                // Remove private scratch files left by an interrupted previous worker, and any
                // process still working in them (see CodexStragglers).
                CodexStragglers.kill(under: root.path + "/run-")
                for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where url.lastPathComponent.hasPrefix("run-") {
                    try FileManager.default.removeItem(at: url)
                }
                switch request.action {
                case .status:
                    if request.refreshUsage == true {
                        var snapshot = store.snapshot()
                        let indices = store.accounts.indices.filter { !store.accounts[$0].usesAPIKey }
                        if !indices.isEmpty {
                            try emit(.init(snapshot: snapshot, remainingUsageAccounts: indices.count))
                            try refresh(store, indices: indices) { remaining in
                                guard remaining > 0 else { return }
                                snapshot.accounts = store.accounts
                                try emit(.init(snapshot: snapshot, remainingUsageAccounts: remaining))
                            }
                        }
                        return CodexExtensionReply(snapshot: store.snapshot(), remainingUsageAccounts: 0)
                    }
                case .capture:
                    try store.validateFileMode()
                    guard let credential = try store.currentCredential() else { throw CodexFailure("先在 Codex 桌面应用中登录，再保存当前账号") }
                    if let expected = request.accountID, credential.id != expected {
                        throw CodexFailure("登录信息已变化，刷新后重试")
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
                    guard let index = store.accounts.firstIndex(where: { $0.id == id }) else { throw CodexFailure("找不到此账号") }
                    try refresh(store, indices: [index], reuseBilling: request.reuseBilling == true) { _ in }
                }
                return CodexExtensionReply(snapshot: store.snapshot())
            }
            try emit(reply)
        } catch {
            // Never expose system error strings, paths, child stderr, or RPC payloads.
            try? emit(CodexExtensionReply(error: (error as? CodexFailure)?.message ?? "账号操作失败，检查文件权限、钥匙串授权或重新安装扩展"))
        }
    }

    static func refresh(_ store: CodexAccountStore, indices: [Int], reuseBilling: Bool = false, didUpdate: (Int) throws -> Void) throws {
        let binary = Result { try CodexDesktop.binary() }
        let root = store.directory
        try CodexUsageRefresh.run(in: store, indices: indices, query: { credential in
            let executable = try binary.get()
            let scratch = try makeScratch(root)
            defer { try? FileManager.default.removeItem(at: scratch) }
            let server = try CodexAccountServer(binary: executable, home: scratch)
            defer { server.stop() }
            // Use the read-only token flow, so refreshing quotas cannot rotate the desktop login.
            try server.useReadOnlyToken(credential)
            let result = try server.request("account/rateLimits/read", params: ["excludeResetCreditDetails": false])
            return (try CodexAccountServer.quotas(result), CodexAccountServer.resetCredits(result))
        }, reuseBilling: reuseBilling, billing: ChatGPTBilling.read, didUpdate: didUpdate)
    }

    static func accountID(_ request: CodexExtensionRequest) throws -> String {
        guard let id = request.accountID, id.count == 64, id.allSatisfy({ $0.isHexDigit }) else { throw CodexFailure("无效的账号标识") }
        return id
    }

    static func makeScratch(_ root: URL) throws -> URL {
        let directory = root.appendingPathComponent("run-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
}
