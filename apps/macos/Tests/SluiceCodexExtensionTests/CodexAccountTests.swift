import Foundation
import XCTest
import SluiceCodexShared
@testable import SluiceCodexExtension

private final class MemoryVault: CodexCredentialVault {
    var values: [String: Data] = [:]
    var failWrite = false
    func read(_ id: String) throws -> Data { try XCTUnwrap(values[id]) }
    func write(_ id: String, data: Data) throws {
        if failWrite { throw CodexFailure("vault unavailable") }
        values[id] = data
    }
    func delete(_ id: String) throws { values.removeValue(forKey: id) }
}

final class CodexAccountTests: XCTestCase {
    func testBillingSelectsOnlyTheRequestedAccount() throws {
        let fixture = Data(#"""
        {"accounts":{"other":{"subscription":{"will_renew":true}},"a":{
          "entitlement":{"expires_at":"2027-01-08T09:12:00.000Z","renews_at":{},"billing_period":"monthly",
                         "is_delinquent":true,"billing_currency":"USD","subscription_plan":"Plus"},
          "account":{"created_time":1700000000,"structure":"personal","account_user_role":"owner"},
          "subscription":{"will_renew":false}}}}
        """#.utf8)
        let value = try XCTUnwrap(ChatGPTBilling.parse(fixture, accountID: "a"))
        XCTAssertTrue(value.cancelled)
        XCTAssertEqual(value.plan, "Plus")
        XCTAssertEqual(value.delinquent, true)
        XCTAssertEqual(value.role, "owner")
        XCTAssertEqual(value.created, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNotNil(value.expires)
        XCTAssertNil(value.renews)
        XCTAssertNil(ChatGPTBilling.parse(fixture, accountID: "unknown"))
        XCTAssertNil(ChatGPTBilling.parse(Data(), accountID: "a"))
    }

    private var root: URL!
    private var home: URL!
    private var vault: MemoryVault!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        home = root.appendingPathComponent("codex")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        vault = MemoryVault()
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func store(running: @escaping () -> Bool = { false }) throws -> CodexAccountStore {
        try CodexAccountStore(directory: root.appendingPathComponent("store"), codexHome: home, vault: vault, running: running)
    }
    private func credential(_ subject: String, workspace: String = "personal", token: String = "access-secret") throws -> CodexCredential {
        let claims: [String: Any] = ["sub": subject, "email": subject + "@example.com", "https://api.openai.com/auth": ["chatgpt_plan_type": "plus"]]
        let encoded = try JSONSerialization.data(withJSONObject: claims).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return try CodexCredential(JSONSerialization.data(withJSONObject: ["OPENAI_API_KEY": NSNull(), "tokens": ["id_token": "header." + encoded + ".signature", "account_id": workspace, "access_token": token, "refresh_token": "refresh-secret"]]))
    }

    func testAutomaticRefreshReusesBillingButManualRefreshBypassesIt() throws {
        let store = try store()
        try store.capture(credential("one", token: "fixture"))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func refresh(_ seconds: Double, reuse: Bool) throws {
            try CodexUsageRefresh.run(in: store, indices: [0], query: { _ in
                ([CodexQuota(name: "primary", usedPercent: 10, windowMinutes: 300, resetsAt: nil)], nil)
            }, reuseBilling: reuse, now: date.addingTimeInterval(seconds), billing: { _ in
                var value = ChatGPTSubscription()
                value.plan = String(seconds)
                return value
            }, didUpdate: { _ in })
        }
        try refresh(0, reuse: true)
        try refresh(1799, reuse: true)
        XCTAssertEqual(store.accounts[0].subscription?.plan, "0.0")
        XCTAssertEqual(store.accounts[0].checkedAt, date.addingTimeInterval(1799))
        try refresh(1800, reuse: true)
        XCTAssertEqual(store.accounts[0].subscription?.plan, "1800.0")
        try refresh(1801, reuse: false)
        XCTAssertEqual(store.accounts[0].subscription?.plan, "1801.0")
    }

    func testBatchQuotaRefreshUpdatesAllAccountsAndKeepsCacheForFailedAccount() throws {
        let current = try credential("current", token: "latest")
        let other = try credential("other", token: "other-token")
        let expired = try credential("expired", token: "expired-token")
        try current.data.write(to: home.appendingPathComponent("auth.json"))
        let store = try store()
        for account in [other, expired, current] { try store.capture(account) }
        let expiredIndex = try XCTUnwrap(store.accounts.firstIndex { $0.id == expired.id })
        let cached = CodexQuota(name: "cached", usedPercent: 15, windowMinutes: 300, resetsAt: nil)
        store.accounts[expiredIndex].usage = [cached]
        vault.values[current.id] = nil
        let quotas = [CodexQuota(name: "5h", usedPercent: 30, windowMinutes: 300, resetsAt: nil),
                      CodexQuota(name: "week", usedPercent: 40, windowMinutes: 10_080, resetsAt: nil)]
        let credits = CodexResetCredits(availableCount: 1, cards: [
            .init(type: "codexRateLimits", title: nil, expiresAt: .now.addingTimeInterval(60)),
        ])
        var remaining: [Int] = []
        try CodexUsageRefresh.run(in: store, indices: Array(store.accounts.indices), query: { credential in
            if credential.id == expired.id { throw CodexFailure("expired") }
            XCTAssertTrue(["latest", "other-token"].contains(credential.accessToken))
            return (quotas, credits)
        }, didUpdate: { remaining.append($0) })
        XCTAssertEqual(remaining, [1, 0])
        try store.load()
        for account in store.accounts where account.id != expired.id {
            XCTAssertEqual(account.usage, quotas)
            XCTAssertEqual(account.resetCredits, credits)
            XCTAssertNil(account.usageError)
        }
        XCTAssertEqual(store.accounts[expiredIndex].usage, [cached])
        XCTAssertEqual(store.accounts[expiredIndex].usageError, "expired")
        XCTAssertEqual(try Data(contentsOf: store.authFile), current.data)
    }

    func testSwitchPreservesAllConversationAndConfigurationFilesAndLatestOriginalTokens() throws {
        let a = try credential("a", token: "new-access"), b = try credential("b")
        try a.data.write(to: home.appendingPathComponent("auth.json"))
        let sentinels = ["config.toml", "state_5.sqlite", "history.jsonl", "sessions/session.jsonl"]
        for path in sentinels {
            let file = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("original-\(path)".utf8).write(to: file)
        }
        let store = try store(); try store.capture(b)
        try store.activate(b.id)
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("auth.json")), b.data)
        XCTAssertEqual(vault.values[a.id], a.data)
        for path in sentinels { XCTAssertEqual(try String(contentsOf: home.appendingPathComponent(path), encoding: .utf8), "original-\(path)") }
        let attrs = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent("auth.json").path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testRunningDesktopBlocksSwitchWithoutTouchingCredentials() throws {
        let a = try credential("a"), b = try credential("b")
        try a.data.write(to: home.appendingPathComponent("auth.json"))
        let store = try store(running: { true }); try store.capture(b)
        XCTAssertThrowsError(try store.activate(b.id))
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("auth.json")), a.data)
        XCTAssertNil(vault.values[a.id])
    }

    func testKeychainFailureAndInvalidTargetNeverOverwriteCurrentAuth() throws {
        let a = try credential("a"), b = try credential("b")
        try a.data.write(to: home.appendingPathComponent("auth.json"))
        let store = try store(); try store.capture(b)
        vault.failWrite = true
        XCTAssertThrowsError(try store.activate(b.id))
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("auth.json")), a.data)
        vault.failWrite = false; vault.values[b.id] = a.data
        XCTAssertThrowsError(try store.activate(b.id))
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("auth.json")), a.data)
    }

    func testSameAccountDoesNotRestoreStaleTokens() throws {
        let stale = try credential("a", token: "stale"), latest = try credential("a", token: "latest")
        let store = try store(); try store.capture(stale)
        try latest.data.write(to: home.appendingPathComponent("auth.json"))
        try store.activate(stale.id)
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("auth.json")), latest.data)
        XCTAssertEqual(vault.values[stale.id], latest.data)
    }

    func testWorkspaceIsPartOfIdentityAndRestrictionsBlockSwitch() throws {
        let a = try credential("a"), work = try credential("a", workspace: "work")
        XCTAssertNotEqual(a.id, work.id)
        let store = try store(); try store.capture(work)
        try a.data.write(to: home.appendingPathComponent("auth.json"))
        try "forced_chatgpt_workspace_id = 'personal'\n".write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try store.activate(work.id))
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("auth.json")), a.data)
    }

    func testNonFileModesAndUnsupportedCredentialsAreRejected() throws {
        let store = try store()
        for mode in ["auto", "keyring", "ephemeral"] {
            try "cli_auth_credentials_store = \"\(mode)\"\n".write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try store.validateFileMode())
        }
        XCTAssertThrowsError(try CodexCredential(Data("{\"OPENAI_API_KEY\":\"\"}".utf8)))
        XCTAssertNil(CodexCredential.claims("not-a-jwt"))
    }

    private func apiCredential(_ key: String = "test-api-secret") throws -> CodexCredential {
        try CodexCredential(JSONSerialization.data(withJSONObject: ["auth_mode": "apikey", "OPENAI_API_KEY": key]))
    }

    func testAPIKeysCaptureSwitchRoundTripAndNeverEnterMetadata() throws {
        let store = try store(), chat = try credential("a"), api = try apiCredential(), second = try apiCredential("second-test-secret")
        try chat.data.write(to: store.authFile)
        try store.capture(api); try store.capture(second); try store.capture(api)
        XCTAssertEqual(store.accounts.count, 2)
        XCTAssertEqual(store.accounts.map(\.label), ["API Key 1", "API Key 2"])
        XCTAssertTrue(store.accounts.allSatisfy(\.usesAPIKey))
        XCTAssertEqual(store.accounts[0].plan, "API")
        try store.activate(api.id)
        XCTAssertEqual(try Data(contentsOf: store.authFile), api.data)
        XCTAssertEqual(vault.values[chat.id], chat.data)
        let metadata = String(decoding: try JSONEncoder().encode(CodexExtensionReply(snapshot: store.snapshot())), as: UTF8.self)
        XCTAssertFalse(metadata.contains("test-api-secret")); XCTAssertFalse(metadata.contains("second-test-secret"))
        XCTAssertFalse(metadata.contains("OPENAI_API_KEY"))
        try store.activate(chat.id)
        XCTAssertEqual(try Data(contentsOf: store.authFile), chat.data)
        XCTAssertEqual(vault.values[api.id], api.data)
    }

    func testAuthenticationPoliciesAllowMatchingLoginAndRejectOtherKinds() throws {
        let store = try store(), chat = try credential("a"), api = try apiCredential()
        try store.capture(chat); try store.capture(api)
        let config = home.appendingPathComponent("config.toml")
        try "forced_login_method = 'api'\n".write(to: config, atomically: true, encoding: .utf8)
        try store.activate(api.id)
        XCTAssertThrowsError(try store.activate(chat.id))
        XCTAssertEqual(try Data(contentsOf: store.authFile), api.data)
        try "forced_login_method = 'chatgpt'\n".write(to: config, atomically: true, encoding: .utf8)
        try store.activate(chat.id)
        XCTAssertThrowsError(try store.activate(api.id))
        XCTAssertEqual(try Data(contentsOf: store.authFile), chat.data)
    }

    func testPreparingDesktopLoginBacksUpLatestCredentialsAndPreservesOtherFiles() throws {
        let store = try store(), chat = try credential("a", token: "latest-access")
        try chat.data.write(to: store.authFile)
        let history = home.appendingPathComponent("history.jsonl")
        try Data("unchanged-history".utf8).write(to: history)
        try store.beginDesktopLogin()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.authFile.path))
        XCTAssertEqual(vault.values[chat.id], chat.data)
        XCTAssertNil(store.snapshot().currentID)
        XCTAssertEqual(try String(contentsOf: history, encoding: .utf8), "unchanged-history")
        try store.activate(chat.id)
        XCTAssertEqual(try Data(contentsOf: store.authFile), chat.data)
    }

    func testPreparingLoginRejectsRunningClientsAndBackupFailureWithoutRemovingAuth() throws {
        let chat = try credential("a")
        let running = try store(running: { true })
        try chat.data.write(to: running.authFile)
        XCTAssertThrowsError(try running.beginDesktopLogin())
        XCTAssertEqual(try Data(contentsOf: running.authFile), chat.data)
        let stopped = try store(); vault.failWrite = true
        XCTAssertThrowsError(try stopped.beginDesktopLogin())
        XCTAssertEqual(try Data(contentsOf: stopped.authFile), chat.data)
    }

    func testAuthSymlinkIsRejectedWithoutChangingItsTarget() throws {
        let target = root.appendingPathComponent("original.json"), a = try credential("a")
        try a.data.write(to: target)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("auth.json"), withDestinationURL: target)
        let store = try store(); let b = try credential("b"); try store.capture(b)
        XCTAssertThrowsError(try store.activate(b.id))
        XCTAssertEqual(try Data(contentsOf: target), a.data)
    }

    func testCaptureDeduplicatesAndMetadataContainsNoCredentials() throws {
        let store = try store(), a = try credential("a")
        try store.capture(a, label: "工作账号"); try store.capture(a)
        XCTAssertEqual(store.accounts.count, 1); XCTAssertEqual(store.accounts[0].label, "工作账号")
        let metadata = try String(contentsOf: root.appendingPathComponent("store/accounts.json"), encoding: .utf8)
        XCTAssertFalse(metadata.contains("access-secret")); XCTAssertFalse(metadata.contains("refresh-secret"))
        let reply = try JSONEncoder().encode(CodexExtensionReply(snapshot: store.snapshot()))
        XCTAssertFalse(String(decoding: reply, as: UTF8.self).contains("refresh_token"))
        try store.remove(a.id)
        XCTAssertTrue(store.accounts.isEmpty); XCTAssertTrue(vault.values.isEmpty)
    }

    func testQuotaSupportsMultipleBucketsAndMissingOptionalWindows() throws {
        let quotas = try CodexAccountServer.quotas(["rateLimitsByLimitId": [
            "codex": ["meter": ["warning": 72, "critical": 91], "primary": ["usedPercent": 25.0, "windowDurationMins": 300, "resetsAt": 1_800_000_000.0], "secondary": NSNull()],
            "other": ["primary": ["usedPercent": 99.0]]
        ]])
        XCTAssertEqual(quotas[0].warning, 72); XCTAssertEqual(quotas[0].critical, 91)
        XCTAssertNil(quotas[1].warning)
        XCTAssertEqual(quotas.count, 2); XCTAssertEqual(quotas[0].remainingPercent, 75)
        XCTAssertEqual(quotas[0].windowMinutes, 300); XCTAssertNil(quotas[1].resetsAt)
        XCTAssertThrowsError(try CodexAccountServer.quotas([:]))
    }

    func testBankedResetCardsKeepOfficialTypesAndExpiryAndDistinguishMissingDetails() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let result = try XCTUnwrap(CodexAccountServer.resetCredits(["rateLimitResetCredits": [
            "availableCount": 3, "credits": [
                ["resetType": "codexRateLimits", "title": "Launch offer", "status": "available", "expiresAt": 1_800_003_600],
                ["resetType": "unknown", "status": "available", "expiresAt": NSNull()],
                ["resetType": "codexRateLimits", "status": "redeemed", "expiresAt": 1_800_003_600],
                ["resetType": "codexRateLimits", "status": "available", "expiresAt": 1_700_000_000]
            ] as [[String: Any]]
        ]], now: now))
        XCTAssertEqual(result.availableCount, 3)
        XCTAssertEqual(result.cards?.count, 2)
        XCTAssertEqual(result.cards?.first?.expiresAt, now.addingTimeInterval(3600))
        XCTAssertEqual(result.cards?.first?.type, "codexRateLimits")
        XCTAssertEqual(result.cards?.last?.noExpiry, true)
        XCTAssertNil(CodexAccountServer.resetCredits([:]))
        XCTAssertNil(CodexAccountServer.resetCredits(["rateLimitResetCredits": ["availableCount": 1]])?.cards)
        XCTAssertEqual(CodexAccountServer.resetCredits(["rateLimitResetCredits": ["availableCount": 0, "credits": []]])?.cards, [])
    }

    func testStoreLockRejectsConcurrentWritersAndCorruptionIsNotSilentlyReset() throws {
        let first = try store(), second = try store(), a = try credential("a")
        try first.withLock {
            try first.capture(a)
            XCTAssertThrowsError(try second.withLock { try second.capture(a) })
        }
        try second.withLock { XCTAssertEqual(second.accounts.map(\.id), [a.id]) }
        let index = root.appendingPathComponent("store/accounts.json")
        try Data("corrupt-index".utf8).write(to: index)
        XCTAssertThrowsError(try first.withLock {})
        XCTAssertEqual(try String(contentsOf: index, encoding: .utf8), "corrupt-index")
        XCTAssertEqual(vault.values[a.id], a.data)
    }
}
