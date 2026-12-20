import CommonCrypto
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SQLite3
import SluiceClaudeShared

enum ClaudeDesktopUsage {
    struct Session: Equatable, Sendable {
        let key: String
        let organization: String?
    }

    typealias Result = ClaudeDesktopUsageResult

    private struct Organization: Decodable {
        let uuid: String
        let plan_display_name: String?
        let plan_display_label: String?
        let capabilities: [String]?

        var plan: String? {
            for display in [plan_display_name, plan_display_label] {
                if let display = display?.trimmingCharacters(in: .whitespacesAndNewlines), !display.isEmpty {
                    return display
                }
            }
            let plans = [("claude_enterprise", "Enterprise"), ("claude_team", "Team"),
                         ("claude_max", "Max"), ("claude_pro", "Pro"), ("claude_free", "Free")]
            return plans.first { capabilities?.contains($0.0) == true }?.1
        }
    }

    private struct Account: Decodable { let email_address: String }

    private static let missing = ClaudeUsage.Failure.desktopLoginPending

    static func query(directory: URL, cachedBilling: ClaudeBilling? = nil, now: Date = .now,
                      readSession: @escaping @Sendable (URL) throws -> Session = { try session(in: $0) },
                      readAPI: @escaping @Sendable (URL) throws -> Result? = { try ClaudeDesktopAPI.read(in: $0) },
                      requireDesktop: @escaping @Sendable () throws -> Void = {},
                      transport: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await ClaudeUsage.send($0) }) async throws -> Result {
        try requireDesktop()
        if let api = try await Task.detached(operation: { try readAPI(directory) }).value {
            try Task.checkCancellation()
            return api
        }
        let session = try await Task.detached { try readSession(directory) }.value
        try Task.checkCancellation()
        @Sendable func request(_ path: String) async throws -> Data {
            try Task.checkCancellation()
            try requireDesktop()
            var request = URLRequest(url: URL(string: "https://claude.ai/api/" + path)!)
            request.setValue("sessionKey=" + session.key, forHTTPHeaderField: "Cookie")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await transport(request)
            guard let response = response as? HTTPURLResponse else { throw ClaudeUsage.Failure.invalidResponse }
            switch response.statusCode {
            case 200: return data
            case 401: throw ClaudeUsage.Failure.desktopExpired
            case 403: throw ClaudeUsage.Failure(message: "Claude 拒绝查询，在桌面端确认登录后重试")
            case 429: throw ClaudeUsage.Failure(message: "查询过于频繁，稍后重试")
            default: throw ClaudeUsage.Failure.invalidResponse
            }
        }
        let organizationData = try await request("organizations")
        guard let organizations = try? JSONDecoder().decode([Organization].self, from: organizationData) else {
            throw ClaudeUsage.Failure.invalidResponse
        }
        let organization: Organization?
        if let id = session.organization {
            organization = organizations.first { $0.uuid.caseInsensitiveCompare(id) == .orderedSame }
        } else {
            organization = organizations.count == 1 ? organizations.first : nil
        }
        guard let organization, UUID(uuidString: organization.uuid) != nil else {
            throw ClaudeUsage.Failure(message: "先在 Claude 桌面端选择要查看的账号")
        }
        async let quotaData = request("organizations/\(organization.uuid)/usage?cedar_ember=1")
        let cached = cachedBilling?.reusable(for: organization.uuid, now: now) == true ? cachedBilling : nil
        async let billing: Data? = cached == nil ? try? request("organizations/\(organization.uuid)/subscription_details") : nil
        async let accountReply = request("account")
        let (data, accountData) = try await (quotaData, accountReply)
        let snapshot = try ClaudeUsage.decodeResponse(data)
        guard let account = try? JSONDecoder().decode(Account.self, from: accountData),
              account.email_address.contains("@") else { throw ClaudeUsage.Failure.invalidResponse }
        let subscription = await billing
        let after = try await Task.detached { try readSession(directory) }.value
        try requireDesktop()
        guard session == after else {
            throw ClaudeUsage.Failure(message: "Claude 桌面账号已变化，刷新")
        }
        var result = Result(snapshot: snapshot, email: account.email_address, plan: organization.plan, resetCredits: resetCredits(data))
        result.details = details(usage: data, subscription: subscription, account: accountData, organization: organization.uuid, now: now)
        if let cached { result.details?.billing = cached }
        return result
    }

    static func loginStatus(in directory: URL, allowInteraction: Bool = false,
                            readAPI: ((URL) throws -> Result?)? = nil,
                            readSession: ((URL) throws -> Session)? = nil) throws -> ClaudeDesktopLoginStatus {
        let readAPI = readAPI ?? { try ClaudeDesktopAPI.read(in: $0, allowInteraction: allowInteraction) }
        let readSession = readSession ?? { try session(in: $0, readPassword: { try storagePassword(allowInteraction: allowInteraction) }) }
        do {
            if try readAPI(directory) != nil { return .init(loggedIn: true, apiBilling: true) }
            let value = try readSession(directory)
            let id = SHA256.hash(data: Data((value.key + ":" + (value.organization ?? "")).utf8))
                .map { String(format: "%02x", $0) }.joined()
            return .init(loggedIn: true, credentialID: id)
        } catch let error as ClaudeUsage.Failure where [missing.message, ClaudeUsage.Failure.desktopAPIExpired.message].contains(error.message) {
            return .init(loggedIn: false)
        }
    }

    static func resetCredits(_ data: Data, now: Date = .now) -> ClaudeResetCredits? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let summary = root["cedar_ember"] as? [String: Any], let eligible = summary["eligible"] as? Bool else { return nil }
        guard eligible else { return .init(cards: []) }
        guard let grants = summary["grants"] as? [[String: Any]] else { return nil }
        let formatter = ISO8601DateFormatter()
        func date(_ value: Any?) -> Date? {
            guard let text = value as? String else { return nil }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: text) ?? { formatter.formatOptions = [.withInternetDateTime]; return formatter.date(from: text) }()
        }
        var seen = Set<String>()
        let cards = grants.compactMap { grant -> ClaudeResetCredits.Card? in
            guard let id = grant["id"] as? String, seen.insert(id).inserted,
                  grant["paused"] as? Bool != true, let count = grant["resets_left"] as? Int, (1...10_000).contains(count),
                  let expiry = date(grant["ends_at"]), expiry > now,
                  date(grant["starts_at"]).map({ $0 <= now }) ?? true else { return nil }
            let clears = Set(grant["clears"] as? [String] ?? [])
            let type = grant["gives_back_weekly"] as? Bool == true ? "fable" :
                clears.contains("five_hour") && clears.contains("seven_day") ? "full" :
                clears == ["five_hour"] ? "session" : clears == ["seven_day"] ? "weekly" : "unknown"
            return .init(type: type, title: grant["label"] as? String, expiresAt: expiry, count: count)
        }
        return .init(cards: cards)
    }

    static func session(in directory: URL, readPassword: () throws -> Data = { try storagePassword() }) throws -> Session {
        let file = directory.appendingPathComponent("Cookies")
        var database: OpaquePointer?
        guard sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let database else {
            if let database { sqlite3_close(database) }
            throw missing
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 1_000)
        var statement: OpaquePointer?
        let present = "SELECT 1 FROM cookies WHERE host_key IN ('claude.ai','.claude.ai') AND name='sessionKey' AND (expires_utc=0 OR expires_utc>?) AND (length(value)>0 OR length(encrypted_value)>0) LIMIT 1"
        guard sqlite3_prepare_v2(database, present, -1, &statement, nil) == SQLITE_OK else { throw missing }
        sqlite3_bind_double(statement, 1, (Date.now.timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
        let hasSession = sqlite3_step(statement) == SQLITE_ROW
        sqlite3_finalize(statement); statement = nil
        guard hasSession else { throw missing }
        guard sqlite3_prepare_v2(database, "SELECT value FROM meta WHERE key='version'", -1, &statement, nil) == SQLITE_OK else {
            throw missing
        }
        let version = sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement, 0) : 0
        sqlite3_finalize(statement)
        statement = nil
        let sql = """
        SELECT host_key,name,value,encrypted_value,expires_utc
        FROM cookies WHERE host_key IN ('claude.ai','.claude.ai') AND name IN ('sessionKey','lastActiveOrg')
        ORDER BY host_key
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw missing }
        defer { sqlite3_finalize(statement) }
        var values: [String: String] = [:]
        var password: Data?
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            let expires = sqlite3_column_int64(statement, 4)
            if expires == 0 || Double(expires) / 1_000_000 - 11_644_473_600 > Date.now.timeIntervalSince1970 {
                let host = String(cString: sqlite3_column_text(statement, 0))
                let name = String(cString: sqlite3_column_text(statement, 1))
                let plaintext = String(cString: sqlite3_column_text(statement, 2))
                let value: String
                if let bytes = sqlite3_column_blob(statement, 3), sqlite3_column_bytes(statement, 3) > 0 {
                    let encrypted = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 3)))
                    if password == nil { password = try readPassword() }
                    value = try decrypt(encrypted, host: host, databaseVersion: Int(version), password: password!)
                } else {
                    value = plaintext
                }
                if let existing = values[name], existing != value { throw missing }
                values[name] = value
            }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE, let key = values["sessionKey"], !key.isEmpty,
              key.utf8.allSatisfy({ (33...126).contains($0) && $0 != 59 }) else { throw missing }
        return Session(key: key, organization: values["lastActiveOrg"].flatMap { UUID(uuidString: $0)?.uuidString.lowercased() })
    }

    static func decrypt(_ encrypted: Data, host: String, databaseVersion: Int, password: Data) throws -> String {
        guard encrypted.starts(with: Data("v10".utf8)) else {
            throw ClaudeUsage.Failure(message: "不支持此 Claude 桌面版本的登录存储格式")
        }
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let salt = Array("saltysalt".utf8)
        let status = password.withUnsafeBytes { passwordBytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                passwordBytes.baseAddress?.assumingMemoryBound(to: CChar.self), passwordBytes.count,
                                salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, key.count)
        }
        guard status == kCCSuccess else { throw missing }
        let ciphertext = Data(encrypted.dropFirst(3))
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        var output = [UInt8](repeating: 0, count: ciphertext.count + kCCBlockSizeAES128)
        let capacity = output.count
        var length = 0
        let result = ciphertext.withUnsafeBytes { input in
            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    key, key.count, iv, input.baseAddress, input.count, &output, capacity, &length)
        }
        guard result == kCCSuccess else { throw missing }
        var decoded = Data(output.prefix(length))
        if databaseVersion >= 24 {
            let digest = Data(SHA256.hash(data: Data(host.utf8)))
            guard decoded.starts(with: digest) else { throw missing }
            decoded = decoded.dropFirst(digest.count)
        }
        guard let value = String(data: decoded, encoding: .utf8) else { throw missing }
        return value
    }

    static func storagePassword(allowInteraction: Bool = true) throws -> Data {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Claude Safe Storage",
            kSecAttrAccount as String: "Claude Key",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        if !allowInteraction {
            // Fail instead of asking: the context forbids any authentication prompt.
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            throw ClaudeUsage.Failure(message: "需允许 Sluice 读取 Claude 桌面登录的钥匙串")
        }
        return data
    }
}
