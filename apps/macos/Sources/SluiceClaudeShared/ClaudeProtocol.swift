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
        public static let credentialsMissing = Failure(message: "仅有账号缓存，先在 Claude Code 中登录，或选择已登录的配置目录")
        public static let invalidCredentials = Failure(message: "Claude Code 登录格式无法识别，重新登录")
        public static let expired = Failure(message: "Claude Code 登录已过期，重新登录")
        public static let changed = Failure(message: "Claude Code 账号已更换，重新关联")
        public static let invalidResponse = Failure(message: "未能读取 Claude 额度")
        public static let desktopLoginPending = Failure(message: "未找到此 Claude 桌面账号的登录信息，在 Claude 中登录后重试")
        public static let desktopNotRunning = Failure(message: "先打开此 Claude 账号")
        public static let desktopExpired = Failure(message: "Claude 桌面登录已过期，重新登录")
        public static let desktopAPIExpired = Failure(message: "Claude API 登录已过期，在桌面端重新登录")
    }

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
    }
}


public struct ClaudeDesktopUsageResult: Codable, Sendable {
    public let snapshot: ClaudeUsage.Snapshot
    public let email: String
    public let plan: String?
    public let authentication: String?
    public let resetCredits: ClaudeResetCredits?
    public var details: ClaudeAccountDetails?
    public init(snapshot: ClaudeUsage.Snapshot, email: String, plan: String?, authentication: String? = nil, resetCredits: ClaudeResetCredits? = nil) {
        self.snapshot = snapshot; self.email = email; self.plan = plan; self.authentication = authentication; self.resetCredits = resetCredits
    }
}

public struct ClaudeResetCredits: Codable, Sendable {
    public let cards: [Card]
    public struct Card: Codable, Sendable {
        public let type: String
        public let title: String?
        public let expiresAt: Date
        public let count: Int
        public init(type: String, title: String?, expiresAt: Date, count: Int) {
            self.type = type; self.title = title; self.expiresAt = expiresAt; self.count = count
        }
    }
    public init(cards: [Card]) { self.cards = cards }
}

public struct ClaudeDesktopLoginStatus: Codable, Sendable {
    public let loggedIn: Bool
    public let credentialID: String?
    public let apiBilling: Bool
    public init(loggedIn: Bool, credentialID: String? = nil, apiBilling: Bool = false) {
        self.loggedIn = loggedIn; self.credentialID = credentialID; self.apiBilling = apiBilling
    }
}

public enum ClaudeDesktopPaths {
    /// Claude keeps its API deployment beside the subscription profile, with a -3p suffix.
    public static func storageDirectories(for directory: URL) -> [URL] {
        if directory.lastPathComponent.hasSuffix("-3p") { return [directory] }
        return [directory, directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + "-3p", isDirectory: true)]
    }
}

public struct ClaudeExtensionRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case status, desktopStatus, desktopUsage, codeUsage, resolveSource }
    public var protocolVersion = 1
    public let action: Action
    public var directory: URL?
    public var source: ClaudeUsage.Source?
    public var allowInteraction: Bool?
    public var cachedBilling: ClaudeBilling?
    public var requiredDesktopPID: Int32?
    public init(_ action: Action, directory: URL? = nil, source: ClaudeUsage.Source? = nil, allowInteraction: Bool = false) {
        self.action = action; self.directory = directory; self.source = source; self.allowInteraction = allowInteraction
    }
}

public struct ClaudeExtensionReply: Codable, Sendable {
    public static let requiredCapabilities = ["desktopStatus", "apiAccounts", "resetCredits", "nonInteractiveStatus"]
    public var protocolVersion = 1
    public var desktopUsage: ClaudeDesktopUsageResult?
    public var usage: ClaudeUsage.Snapshot?
    public var source: ClaudeUsage.Source?
    public var error: String?
    public var desktopStatus: ClaudeDesktopLoginStatus?
    public var capabilities: [String]?
    public var supportsDesktopAccounts: Bool {
        Set(Self.requiredCapabilities).isSubset(of: Set(capabilities ?? []))
    }
    public init(desktopUsage: ClaudeDesktopUsageResult? = nil, usage: ClaudeUsage.Snapshot? = nil,
                source: ClaudeUsage.Source? = nil, error: String? = nil, desktopStatus: ClaudeDesktopLoginStatus? = nil,
                capabilities: [String]? = nil) {
        self.desktopUsage = desktopUsage; self.usage = usage; self.source = source; self.error = error; self.desktopStatus = desktopStatus
        self.capabilities = capabilities
    }
}

public struct ClaudeBilling: Codable, Sendable {
    public let organization: String
    public let checkedAt: Date
    public var status: String?
    public var interval: String?
    public var charge: Date?
    public var ending: Date?
    public var appStore: Bool?
    public init(organization: String, checkedAt: Date) {
        self.organization = organization
        self.checkedAt = checkedAt
    }
    public func reusable(for id: String, now: Date) -> Bool {
        let available = status != nil || interval != nil || charge != nil || ending != nil || appStore != nil
        let lifetime: TimeInterval = available ? 1800 : 180
        return organization == id && (0..<lifetime).contains(now.timeIntervalSince(checkedAt))
    }
}

public struct ClaudeAccountDetails: Codable, Sendable {
    public struct Share: Codable, Sendable {
        public let name: String
        public let percent: Double
        public init(name: String, percent: Double) { self.name = name; self.percent = percent }
    }
    public var billing: ClaudeBilling?
    public var created: Date?
    public var extraEnabled: Bool?
    public var extraPercent: Double?
    public var warning: Double?
    public var critical: Double?
    public var shares: [Share]?
    public init() {}
}
