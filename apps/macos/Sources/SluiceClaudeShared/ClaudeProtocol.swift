import Foundation

public enum ClaudeUsage {
    public struct Identity: Codable, Equatable, Sendable {
        public init(accountUuid: String, organizationUuid: String?, emailAddress: String?, organizationName: String?) {
            self.accountUuid = accountUuid; self.organizationUuid = organizationUuid
            self.emailAddress = emailAddress; self.organizationName = organizationName
        }
        public let accountUuid: String
        public let organizationUuid: String?
        public let emailAddress: String?
        public let organizationName: String?

        public func matches(_ other: Identity) -> Bool {
            accountUuid == other.accountUuid && organizationUuid == other.organizationUuid
        }

        public var detail: String {
            [emailAddress, organizationName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    public struct Source: Codable, Equatable, Sendable {
        public init(directory: URL, identity: Identity) { self.directory = directory; self.identity = identity }
        public let directory: URL
        public let identity: Identity
    }

    public struct Window: Codable, Equatable, Sendable {
        public init(remaining: Double, reset: Date?) { self.remaining = remaining; self.reset = reset }
        public let remaining: Double
        public let reset: Date?
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public init(session: Window?, week: Window?, checkedAt: Date) {
            self.session = session; self.week = week; self.checkedAt = checkedAt
        }
        public let session: Window?
        public let week: Window?
        public let checkedAt: Date
    }

    public struct Failure: Error, Sendable {
        public init(message: String) { self.message = message }
        public let message: String

        public static let missing = Failure(message: "未找到 Claude Code 登录")
        public static let credentialsMissing = Failure(message: "只有账号缓存，请先在 Claude Code 登录或选择已登录的配置目录")
        public static let invalidCredentials = Failure(message: "Claude Code 登录格式无法识别，请重新登录")
        public static let expired = Failure(message: "Claude Code 登录已过期，请重新登录")
        public static let changed = Failure(message: "Claude Code 账号已更换，请重新关联")
        public static let invalidResponse = Failure(message: "未能读取 Claude 额度")
    }

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
    }
}


public struct ClaudeDesktopUsageResult: Codable, Sendable {
    public let snapshot: ClaudeUsage.Snapshot
    public let email: String
    public let plan: String?
    public init(snapshot: ClaudeUsage.Snapshot, email: String, plan: String?) {
        self.snapshot = snapshot; self.email = email; self.plan = plan
    }
}

public struct ClaudeExtensionRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case status, desktopUsage, codeUsage, resolveSource }
    public var protocolVersion = 1
    public let action: Action
    public var directory: URL?
    public var source: ClaudeUsage.Source?
    public init(_ action: Action, directory: URL? = nil, source: ClaudeUsage.Source? = nil) {
        self.action = action; self.directory = directory; self.source = source
    }
}

public struct ClaudeExtensionReply: Codable, Sendable {
    public var protocolVersion = 1
    public var desktopUsage: ClaudeDesktopUsageResult?
    public var usage: ClaudeUsage.Snapshot?
    public var source: ClaudeUsage.Source?
    public var error: String?
    public init(desktopUsage: ClaudeDesktopUsageResult? = nil, usage: ClaudeUsage.Snapshot? = nil,
                source: ClaudeUsage.Source? = nil, error: String? = nil) {
        self.desktopUsage = desktopUsage; self.usage = usage; self.source = source; self.error = error
    }
}
