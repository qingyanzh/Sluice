import Foundation

/// Only non-secret metadata crosses the extension's stdout boundary.
public struct CodexAccount: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var email: String
    public var workspace: String
    public var plan: String?
    public var authentication: String?
    public var usesAPIKey: Bool { authentication == "apiKey" }
    public var usage: [CodexQuota]
    public var checkedAt: Date?
    public var usageError: String?
    public var resetCredits: CodexResetCredits?
    public var subscription: ChatGPTSubscription?
    public var billingCheckedAt: Date?

    public init(id: String, label: String, email: String, workspace: String, plan: String? = nil) {
        self.id = id; self.label = label; self.email = email; self.workspace = workspace
        self.plan = plan; usage = []; checkedAt = nil; usageError = nil
    }
}

public struct CodexResetCredits: Codable, Equatable, Sendable {
    public var availableCount: Int
    public var cards: [Card]?
    public struct Card: Codable, Equatable, Sendable {
        public var type: String
        public var title: String?
        public var expiresAt: Date?
        public var noExpiry: Bool?
        public init(type: String, title: String?, expiresAt: Date?, noExpiry: Bool? = nil) {
            self.type = type; self.title = title; self.expiresAt = expiresAt; self.noExpiry = noExpiry
        }
    }
    public init(availableCount: Int, cards: [Card]?) { self.availableCount = availableCount; self.cards = cards }
}

public struct CodexQuota: Codable, Equatable, Sendable {
    public var name: String
    public var usedPercent: Double
    public var windowMinutes: Int?
    public var resetsAt: Date?
    public var warning: Double?
    public var critical: Double?
    public var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }

    public init(name: String, usedPercent: Double, windowMinutes: Int?, resetsAt: Date?, warning: Double? = nil, critical: Double? = nil) {
        self.warning = warning; self.critical = critical
        self.name = name; self.usedPercent = usedPercent
        self.windowMinutes = windowMinutes; self.resetsAt = resetsAt
    }
}

public struct CodexSnapshot: Codable, Sendable {
    public var accounts: [CodexAccount]
    public var currentID: String?
    public var desktopRunning: Bool
    public var credentialWarning: String?
    public init(accounts: [CodexAccount], currentID: String?, desktopRunning: Bool, credentialWarning: String?) {
        self.accounts = accounts; self.currentID = currentID; self.desktopRunning = desktopRunning
        self.credentialWarning = credentialWarning
    }
}

public struct CodexExtensionRequest: Codable, Sendable {
    public enum Action: String, Codable, Sendable { case status, capture, login, prepareLogin, activate, rename, remove, refresh, erase }
    public var protocolVersion: Int = 1
    public var action: Action
    public var accountID: String?
    public var label: String?
    public var refreshUsage: Bool?
    public var reuseBilling: Bool?
    public init(_ action: Action, accountID: String? = nil, label: String? = nil, refreshUsage: Bool? = nil) {
        self.action = action; self.accountID = accountID; self.label = label; self.refreshUsage = refreshUsage
    }
}

public struct CodexExtensionReply: Codable, Sendable {
    public var protocolVersion: Int = 1
    public var snapshot: CodexSnapshot?
    public var error: String?
    public var loginURL: URL?
    public var remainingUsageAccounts: Int?
    public init(snapshot: CodexSnapshot? = nil, error: String? = nil, loginURL: URL? = nil, remainingUsageAccounts: Int? = nil) {
        self.snapshot = snapshot; self.error = error; self.loginURL = loginURL
        self.remainingUsageAccounts = remainingUsageAccounts
    }
}

public struct CodexExtensionManifest: Codable, Sendable {
    public let protocolVersion: Int
    public let version: String
    public let artifacts: [String: Artifact]
    public struct Artifact: Codable, Sendable {
        public let url: URL
        public let sha256: String
        public let size: Int
    }
}

public struct CodexFailure: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

public struct ChatGPTSubscription: Codable, Equatable, Sendable {
    public var expires: Date?
    public var renews: Date?
    public var cancels: Date?
    public var willRenew: Bool?
    public var period: String?
    public var currency: String?
    public var plan: String?
    public var delinquent: Bool?
    public var trial: Bool?
    public var structure: String?
    public var role: String?
    public var created: Date?
    public var cancelled: Bool { willRenew == false || cancels != nil }
    public init() {}
}
