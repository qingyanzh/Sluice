import Foundation
import SluiceClaudeShared

/// Reads only the selected desktop API configuration. No CLI login or model request is involved.
enum ClaudeDesktopAPI {
    private static let sealedPrefix = "__sealed__:v1:"

    static func read(in directory: URL, now: Date = .now, allowInteraction: Bool = true,
                     decrypt: ((Data) throws -> String)? = nil) throws -> ClaudeDesktopUsageResult? {
        let decrypt = decrypt ?? {
                         try ClaudeDesktopUsage.decrypt($0, host: "", databaseVersion: 23,
                                                        password: ClaudeDesktopUsage.storagePassword(allowInteraction: allowInteraction))
        }
        // The sibling stores the deployment choice even while the subscription app is running.
        for root in ClaudeDesktopPaths.storageDirectories(for: directory).reversed() {
            let appConfig = try object(root.appendingPathComponent("claude_desktop_config.json"))
            if appConfig?["deploymentMode"] as? String == "1p" { return nil }
            let library = root.appendingPathComponent("configLibrary", isDirectory: true)
            let settings: [String: Any]?
            if let meta = try object(library.appendingPathComponent("_meta.json")) {
                guard let id = meta["appliedId"] as? String, UUID(uuidString: id) != nil,
                      let entries = meta["entries"] as? [[String: Any]], entries.contains(where: { $0["id"] as? String == id }) else {
                    throw invalid
                }
                settings = try object(library.appendingPathComponent(id + ".json"))
            } else {
                settings = appConfig
            }
            guard let settings, settings["inferenceProvider"] as? String == "anthropic" else { continue }
            let kind = settings["inferenceCredentialKind"] as? String
            if kind == "static", let stored = settings["inferenceAnthropicApiKey"] as? String {
                let key: String
                if stored.hasPrefix(sealedPrefix) {
                    guard let encrypted = Data(base64Encoded: String(stored.dropFirst(sealedPrefix.count))),
                          let data = try decrypt(encrypted).data(using: .utf8),
                          let content = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let field = content["configLibrary"] as? [String: Any],
                          field["key"] as? String == "inferenceAnthropicApiKey",
                          let value = field["value"] as? String else { throw invalid }
                    key = value
                } else { key = stored }
                guard key.hasPrefix("sk-ant-"), key.count > 7,
                      key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw invalid }
                return result(authentication: "apiKey", email: nil, now: now)
            }
            guard kind == nil || kind == "interactive" else { continue }
            guard let store = try object(root.appendingPathComponent("custom3p-anthropic-console.json")) else { continue }
            for name in ["custom3pAnthropicConsoleOAuth", "custom3pAnthropicConsoleToken"] {
                guard let text = store[name] as? String, !text.isEmpty else { continue }
                guard let encrypted = Data(base64Encoded: text),
                      let data = try decrypt(encrypted).data(using: .utf8),
                      let credential = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw invalid }
                if let token = credential["accessToken"] as? String, !token.isEmpty {
                    guard let expiry = credential["expiresAt"] as? Double, expiry.isFinite,
                          expiry > now.timeIntervalSince1970 * 1_000 else {
                        throw ClaudeUsage.Failure.desktopAPIExpired
                    }
                } else if let key = credential["apiKey"] as? String, !key.isEmpty {
                    // Older desktop releases retained a Console-minted API key instead of an OAuth token.
                } else { throw invalid }
                return result(authentication: "console", email: credential["accountEmail"] as? String, now: now)
            }
        }
        return nil
    }

    private static func result(authentication: String, email: String?, now: Date) -> ClaudeDesktopUsageResult {
        .init(snapshot: .init(session: nil, week: nil, checkedAt: now),
              email: email.flatMap { $0.contains("@") ? $0 : nil } ?? "", plan: "API", authentication: authentication)
    }

    private static var invalid: ClaudeUsage.Failure {
        .init(message: "无法识别 Claude API 登录，请在桌面端重新登录")
    }

    private static func object(_ url: URL) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue <= 1_048_576,
              let data = try? Data(contentsOf: url),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw invalid }
        return value
    }
}
