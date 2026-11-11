import AppKit
import CryptoKit
import Darwin
import Foundation
import Security
import SluiceCodexShared

struct CodexCredential: Sendable {
    let data: Data
    let id: String
    let accountID: String
    let accessToken: String
    let email: String
    let plan: String?
    let usesAPIKey: Bool

    init(_ data: Data) throws {
        guard data.count <= 1_048_576,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexFailure("无法识别桌面登录，请重新登录后重试")
        }
        if let key = root["OPENAI_API_KEY"] as? String, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard root["auth_mode"] == nil || root["auth_mode"] as? String == "apikey" else {
                throw CodexFailure("登录类型与凭据不一致，请重新登录")
            }
            self.data = data
            id = SHA256.hash(data: Data(("apiKey:" + key).utf8)).map { String(format: "%02x", $0) }.joined()
            accountID = ""; accessToken = ""; email = ""; plan = "API"; usesAPIKey = true
            return
        }
        guard root["OPENAI_API_KEY"] == nil || root["OPENAI_API_KEY"] is NSNull,
              let tokens = root["tokens"] as? [String: Any],
              let accountID = tokens["account_id"] as? String, !accountID.isEmpty,
              let access = tokens["access_token"] as? String, !access.isEmpty,
              let idToken = tokens["id_token"] as? String,
              let claims = Self.claims(idToken), let subject = claims["sub"] as? String, !subject.isEmpty else {
            throw CodexFailure("无法识别桌面登录，请重新登录后重试")
        }
        self.data = data; self.accountID = accountID; accessToken = access
        usesAPIKey = false
        id = SHA256.hash(data: Data((subject + ":" + accountID).utf8)).map { String(format: "%02x", $0) }.joined()
        let profile = claims["https://api.openai.com/profile"] as? [String: Any]
        email = (claims["email"] as? String) ?? (profile?["email"] as? String) ?? "ChatGPT"
        plan = (claims["https://api.openai.com/auth"] as? [String: Any])?["chatgpt_plan_type"] as? String
    }

    // JWT claims are labels only; Codex validates credentials with the service.
    static func claims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var value = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        guard let data = Data(base64Encoded: value) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

protocol CodexCredentialVault {
    func read(_ id: String) throws -> Data
    func write(_ id: String, data: Data) throws
    func delete(_ id: String) throws
}

struct CodexKeychainVault: CodexCredentialVault {
    private func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "top.sluice.codex.accounts", kSecAttrAccount as String: id]
    }
    func read(_ id: String) throws -> Data {
        var q = query(id); q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            throw CodexFailure("无法读取账号凭据，请允许钥匙串访问或重新添加账号。")
        }
        return data
    }
    func write(_ id: String, data: Data) throws {
        let attributes = [kSecValueData as String: data]
        let updated = SecItemUpdate(query(id) as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw CodexFailure("无法保存账号凭据，原登录信息未被替换。") }
        var q = query(id); q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else {
            throw CodexFailure("无法保存账号凭据，原登录信息未被替换。")
        }
    }
    func delete(_ id: String) throws {
        let result = SecItemDelete(query(id) as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw CodexFailure("无法删除钥匙串中的账号凭据，请稍后重试。") }
    }
}

/// Owns metadata and authentication only. It never opens sessions, SQLite, history, or config for writing.
final class CodexAccountStore {
    let directory: URL
    let codexHome: URL
    let vault: any CodexCredentialVault
    let running: () -> Bool
    var accounts: [CodexAccount] = []
    private let fm = FileManager.default

    init(directory: URL, codexHome: URL, vault: any CodexCredentialVault, running: @escaping () -> Bool) throws {
        self.directory = directory; self.codexHome = codexHome; self.vault = vault; self.running = running
        try Self.rejectSymlinks(directory)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    func withLock<T>(_ body: () throws -> T) throws -> T {
        let lockURL = directory.appendingPathComponent("accounts.lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CodexFailure("无法锁定账号存储。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CodexFailure("另一个账号操作正在进行，请稍后重试。") }
        defer { flock(fd, LOCK_UN) }
        try load()
        return try body()
    }

    private var index: URL { directory.appendingPathComponent("accounts.json") }
    var authFile: URL { codexHome.appendingPathComponent("auth.json") }

    func load() throws {
        try Self.rejectSymlinks(index)
        guard fm.fileExists(atPath: index.path) else { accounts = []; return }
        guard let data = try? Data(contentsOf: index), data.count <= 4_194_304,
              let saved = try? JSONDecoder().decode([CodexAccount].self, from: data),
              saved.allSatisfy({ $0.id.count == 64 && $0.id.allSatisfy(\.isHexDigit) }),
              Set(saved.map(\.id)).count == saved.count else { throw CodexFailure("账号列表损坏，已停止操作以保护现有凭据。") }
        accounts = saved
    }

    func save() throws { try Self.privateWrite(JSONEncoder().encode(accounts), to: index) }

    func currentCredential() throws -> CodexCredential? {
        try Self.rejectSymlinks(authFile)
        guard fm.fileExists(atPath: authFile.path) else { return nil }
        return try CodexCredential(Data(contentsOf: authFile))
    }

    func credentialWarning() -> String? {
        do { try validateFileMode(); return nil } catch let error as CodexFailure { return error.message }
        catch { return "无法读取 Codex 配置，请检查文件权限。" }
    }

    func validateFileMode() throws {
        let config = codexHome.appendingPathComponent("config.toml")
        try Self.rejectSymlinks(config)
        let text = fm.fileExists(atPath: config.path) ? try String(contentsOf: config, encoding: .utf8) : ""
        if let store = Self.rootString("cli_auth_credentials_store", in: text), store != "file" {
            throw CodexFailure("请在 Codex 配置中设置 cli_auth_credentials_store = \"file\"；此版本不切换系统钥匙串或临时凭据。")
        }
        // System/MDM policies are still enforced by Codex on launch; never rewrite them.
    }

    static func rootString(_ key: String, in text: String) -> String? {
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard !line.hasPrefix("#"), let equal = line.firstIndex(of: "="),
                  line[..<equal].trimmingCharacters(in: .whitespaces) == key else { continue }
            let value = line[line.index(after: equal)...].trimmingCharacters(in: .whitespaces)
            guard let quote = value.first, quote == "\"" || quote == "'",
                  let end = value.dropFirst().firstIndex(of: quote) else { return "unsupported" }
            return String(value[value.index(after: value.startIndex)..<end])
        }
        return nil
    }

    @discardableResult
    func capture(_ credential: CodexCredential, label: String? = nil) throws -> String {
        let previous = accounts
        let note = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldSecret = accounts.contains(where: { $0.id == credential.id }) ? try vault.read(credential.id) : nil
        if let i = accounts.firstIndex(where: { $0.id == credential.id }) {
            accounts[i].email = credential.email; accounts[i].plan = credential.plan
            if let note, !note.isEmpty { accounts[i].label = String(note.prefix(80)) }
        } else {
            let defaultLabel = credential.usesAPIKey ? "API Key \(accounts.filter(\.usesAPIKey).count + 1)" : credential.email
            accounts.append(CodexAccount(id: credential.id, label: note.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? defaultLabel,
                                         email: credential.email, workspace: credential.accountID, plan: credential.plan))
        }
        if let i = accounts.firstIndex(where: { $0.id == credential.id }) {
            accounts[i].authentication = credential.usesAPIKey ? "apiKey" : "chatgpt"
        }
        do {
            try vault.write(credential.id, data: credential.data)
            try save()
        } catch {
            accounts = previous
            if let oldSecret { try? vault.write(credential.id, data: oldSecret) } else { try? vault.delete(credential.id) }
            throw error
        }
        return credential.id
    }

    func activate(_ id: String) throws {
        try validateFileMode()
        guard !running() else { throw CodexFailure("请先退出 Codex 桌面应用和正在运行的 Codex CLI，再切换账号。") }
        guard accounts.contains(where: { $0.id == id }) else { throw CodexFailure("找不到这个账号。") }
        let target = try CodexCredential(vault.read(id))
        guard target.id == id else { throw CodexFailure("账号凭据与记录不一致，已取消切换。") }
        let configURL = codexHome.appendingPathComponent("config.toml")
        let config = fm.fileExists(atPath: configURL.path) ? try String(contentsOf: configURL, encoding: .utf8) : ""
        if let method = Self.rootString("forced_login_method", in: config),
           method != (target.usesAPIKey ? "api" : "chatgpt") {
            throw CodexFailure("目标登录方式与 Codex 配置限制不符，已取消切换")
        }
        if !target.usesAPIKey, let workspace = Self.rootString("forced_chatgpt_workspace_id", in: config), workspace != target.accountID {
            throw CodexFailure("目标账号不属于 Codex 配置指定的工作区，已取消切换。")
        }
        // Capture the latest tokens written by the desktop, not an old saved copy.
        let original = try currentCredential()
        if let original { try capture(original) }
        guard !running() else { throw CodexFailure("Codex 已重新启动，已取消切换。") }
        let latest = try currentCredential()
        guard latest?.data == original?.data else { throw CodexFailure("登录信息刚刚发生变化，请刷新后重试。") }
        // Same-account activation must not overwrite refreshed tokens with a stale snapshot.
        if original?.id == id { return }
        guard fm.fileExists(atPath: codexHome.path) else { throw CodexFailure("未找到 Codex 数据目录，请先启动并登录 Codex。") }
        try Self.privateWrite(target.data, to: authFile)
    }

    /// Only signed-out state is prepared here; the desktop owns the official login UI.
    func beginDesktopLogin() throws {
        try validateFileMode()
        guard !running() else { throw CodexFailure("请先退出 Codex 桌面应用和正在运行的 Codex CLI，再添加账号") }
        let original = try currentCredential()
        if let original { try capture(original) }
        guard !running() else { throw CodexFailure("Codex 已重新启动，已取消添加账号") }
        guard try currentCredential()?.data == original?.data else {
            throw CodexFailure("登录信息刚刚发生变化，请刷新后重试")
        }
        if original != nil { try fm.removeItem(at: authFile) }
    }

    func rename(_ id: String, label: String) throws {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, let i = accounts.firstIndex(where: { $0.id == id }) else { throw CodexFailure("请输入账号备注。") }
        accounts[i].label = String(label.prefix(80)); try save()
    }

    func remove(_ id: String) throws {
        guard accounts.contains(where: { $0.id == id }) else { return }
        // Keep the index until Keychain deletion succeeds so a retry can still find the item.
        try vault.delete(id)
        accounts.removeAll { $0.id == id }; try save()
    }

    func snapshot() -> CodexSnapshot {
        CodexSnapshot(accounts: accounts, currentID: (try? currentCredential())?.id,
                      desktopRunning: running(), credentialWarning: credentialWarning())
    }

    static func rejectSymlinks(_ url: URL) throws {
        var path = url
        while path.path != "/" {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path.path), attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                // Foundation preserves macOS's /var and /tmp aliases even after resolvingSymlinksInPath.
                let systemAlias = ["/var": "/private/var", "/tmp": "/private/tmp"][path.path]
                if let systemAlias, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path.path),
                   target == systemAlias || "/" + target == systemAlias {
                    path.deleteLastPathComponent(); continue
                }
                throw CodexFailure("账号路径包含符号链接，已停止操作以保护原文件。")
            }
            path.deleteLastPathComponent()
        }
    }

    /// O_EXCL + rename prevents partial credentials and gives the destination mode 0600.
    static func privateWrite(_ data: Data, to url: URL) throws {
        try rejectSymlinks(url)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".sluice-" + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CodexFailure("无法写入账号文件，原文件保持不变。") }
        defer { close(fd); unlink(temp.path) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < data.count {
                let count = write(fd, bytes.baseAddress!.advanced(by: offset), data.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw CodexFailure("无法写入账号文件，原文件保持不变。") }
                offset += count
            }
        }
        guard fsync(fd) == 0, Darwin.rename(temp.path, url.path) == 0 else { throw CodexFailure("无法写入账号文件，原文件保持不变。") }
    }
}
