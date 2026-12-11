import CryptoKit
import Foundation
import Security

import SluiceClaudeShared

extension ClaudeUsage {
    private struct AccountConfig: Decodable { let oauthAccount: Identity? }
    private struct Credentials: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let expiresAt: Double
        }
        let claudeAiOauth: OAuth?
        let legacyOAuth: OAuth?
        enum CodingKeys: String, CodingKey {
            case claudeAiOauth
            case legacyOAuth = "claude.ai_oauth"
        }
    }
    private struct Response: Decodable {
        struct Limit: Decodable {
            let utilization: Double?
            let resets_at: String?
        }
        let five_hour: Limit?
        let seven_day: Limit?
    }

    static func source(at directory: URL) throws -> Source {
        let directory = directory.standardizedFileURL
        return try Source(directory: directory, identity: identity(at: directory))
    }

    static func query(_ source: Source,
                      readCredentials: @escaping @Sendable (URL) throws -> Data = { try credentials(at: $0) },
                      transport: @escaping (URLRequest) async throws -> (Data, URLResponse) = { try await send($0) }) async throws -> Snapshot {
        let token = try await accessToken(for: source, readCredentials: readCredentials)
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport(request)
        guard let response = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        switch response.statusCode {
        case 200: break
        case 401: throw Failure.expired
        case 403: throw Failure(message: "Claude 拒绝查询额度，请在 Claude Code 中重新登录")
        case 429: throw Failure(message: "查询过于频繁，请稍后重试")
        default: throw Failure.invalidResponse
        }
        let snapshot = try decodeResponse(data)
        try verifyIdentity(source)
        return snapshot
    }

    static func validate(_ source: Source,
                         readCredentials: @escaping @Sendable (URL) throws -> Data = { try credentials(at: $0) }) async throws {
        _ = try await accessToken(for: source, readCredentials: readCredentials)
    }

    private static func accessToken(for source: Source,
                                    readCredentials: @escaping @Sendable (URL) throws -> Data) async throws -> String {
        // Keychain access can wait for the user to approve the system prompt.
        let token = try await Task.detached(priority: .userInitiated) {
            try verifyIdentity(source)
            let token = try validToken(from: readCredentials(source.directory))
            try verifyIdentity(source)
            return token
        }.value
        try Task.checkCancellation()
        return token
    }

    static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    static func validToken(from data: Data, now: Date = .now) throws -> String {
        guard let document = try? JSONDecoder().decode(Credentials.self, from: data),
              let login = document.claudeAiOauth ?? document.legacyOAuth,
              !login.accessToken.isEmpty,
              login.accessToken.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Failure.invalidCredentials
        }
        guard login.expiresAt.isFinite, login.expiresAt > now.timeIntervalSince1970 * 1000 else {
            throw Failure.expired
        }
        return login.accessToken
    }

    static func decodeResponse(_ data: Data, now: Date = .now) throws -> Snapshot {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { throw Failure.invalidResponse }
        func window(_ limit: Response.Limit?) -> Window? {
            guard let used = limit?.utilization, used.isFinite, used >= 0 else { return nil }
            let reset = limit?.resets_at.flatMap { text in
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
                    ?? (try? Date.ISO8601FormatStyle().parse(text))
            }
            return Window(remaining: max(0, 100 - used), reset: reset)
        }
        let session = window(response.five_hour)
        let week = window(response.seven_day)
        guard session != nil || week != nil else { throw Failure.invalidResponse }
        return Snapshot(session: session, week: week, checkedAt: now)
    }

    private static func verifyIdentity(_ source: Source) throws {
        guard try identity(at: source.directory).matches(source.identity) else { throw Failure.changed }
    }

    private static func identity(at directory: URL) throws -> Identity {
        let legacy = directory.appendingPathComponent(".config.json")
        let modern = directory.path == defaultDirectory.path
            ? directory.deletingLastPathComponent().appendingPathComponent(".claude.json")
            : directory.appendingPathComponent(".claude.json")
        let data = readFile(legacy, limit: 16 * 1024 * 1024).flatMap { $0.isEmpty ? nil : $0 }
            ?? readFile(modern, limit: 16 * 1024 * 1024)
        guard let data, let config = try? JSONDecoder().decode(AccountConfig.self, from: data),
              let account = config.oauthAccount, !account.accountUuid.isEmpty else {
            throw Failure.missing
        }
        return account
    }

    private static func credentials(at directory: URL) throws -> Data {
        let service: String
        if directory.path == defaultDirectory.path {
            service = "Claude Code-credentials"
        } else {
            let suffix = SHA256.hash(data: Data(directory.path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
            service = "Claude Code-credentials-" + suffix
        }
        let username = NSUserName()
        let account = username.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil ? username : "claude-code-user"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var item: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &item) {
        case errSecSuccess:
            guard let data = item as? Data else { throw Failure.credentialsMissing }
            return data
        case errSecItemNotFound:
            guard let data = readFile(directory.appendingPathComponent(".credentials.json"), limit: 128 * 1024) else {
                throw Failure.credentialsMissing
            }
            return data
        default:
            throw Failure(message: "无法读取 Claude Code 钥匙串，请检查授权")
        }
    }

    private static func readFile(_ url: URL, limit: Int) -> Data? {
        guard let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, size <= limit,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
