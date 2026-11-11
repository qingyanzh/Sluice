import CommonCrypto
import XCTest
import SluiceClaudeShared
@testable import SluiceClaudeExtension

final class ClaudeDesktopAPITests: XCTestCase {
    private var root: URL!
    private var profile: URL { root.appendingPathComponent("Claude") }
    private var api: URL { root.appendingPathComponent("Claude-3p") }
    private let selected = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func write(_ object: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }
    private func settings(_ values: [String: Any]) throws {
        try write(["deploymentMode": "3p"], to: api.appendingPathComponent("claude_desktop_config.json"))
        try write(["appliedId": selected, "entries": [["id": selected, "name": "Claude API"]]],
                  to: api.appendingPathComponent("configLibrary/_meta.json"))
        try write(values, to: api.appendingPathComponent("configLibrary/" + selected + ".json"))
    }

    func testAPIKeyIsReadFromSelectedDesktopProfileWithoutReturningTheKey() throws {
        try settings(["inferenceProvider": "anthropic", "inferenceCredentialKind": "static",
                      "inferenceAnthropicApiKey": "sk-ant-fixture-secret"])
        let before = try Data(contentsOf: api.appendingPathComponent("configLibrary/" + selected + ".json"))
        let result = try XCTUnwrap(ClaudeDesktopAPI.read(in: profile, decrypt: { _ in XCTFail("Plaintext needs no decryption"); return "" }))
        XCTAssertEqual(result.authentication, "apiKey")
        XCTAssertEqual(result.plan, "API"); XCTAssertEqual(result.email, "")
        XCTAssertNil(result.snapshot.session); XCTAssertNil(result.snapshot.week)
        let reply = String(decoding: try JSONEncoder().encode(ClaudeExtensionReply(desktopUsage: result)), as: UTF8.self)
        XCTAssertFalse(reply.contains("sk-ant-fixture-secret"))
        XCTAssertFalse(reply.contains("inferenceAnthropicApiKey"))
        XCTAssertEqual(try Data(contentsOf: api.appendingPathComponent("configLibrary/" + selected + ".json")), before)
        XCTAssertNil(try ClaudeDesktopAPI.read(in: root.appendingPathComponent("AnotherAccount")))
    }

    func testSealedKeyMustBeBoundToTheAPIKeyField() throws {
        try settings(["inferenceProvider": "anthropic", "inferenceCredentialKind": "static",
                      "inferenceAnthropicApiKey": "__sealed__:v1:" + Data("fixture".utf8).base64EncodedString()])
        let result = try ClaudeDesktopAPI.read(in: profile, decrypt: { _ in
            #"{"configLibrary":{"key":"inferenceAnthropicApiKey","value":"sk-ant-fixture-secret"}}"#
        })
        XCTAssertEqual(result?.authentication, "apiKey")
        XCTAssertThrowsError(try ClaudeDesktopAPI.read(in: profile, decrypt: { _ in
            #"{"configLibrary":{"key":"anotherSetting","value":"sk-ant-fixture-secret"}}"#
        }))
    }

    func testUnselectedKeysAndKeysFromSubscriptionModeAreIgnored() throws {
        try settings(["inferenceProvider": "anthropic", "inferenceCredentialKind": "interactive"])
        try write(["inferenceProvider": "anthropic", "inferenceCredentialKind": "static",
                   "inferenceAnthropicApiKey": "sk-ant-unused-secret"],
                  to: api.appendingPathComponent("configLibrary/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb.json"))
        XCTAssertNil(try ClaudeDesktopAPI.read(in: profile))
        try settings(["inferenceProvider": "anthropic", "inferenceCredentialKind": "static",
                      "inferenceAnthropicApiKey": "sk-ant-fixture-secret"])
        try write(["deploymentMode": "1p"], to: api.appendingPathComponent("claude_desktop_config.json"))
        XCTAssertNil(try ClaudeDesktopAPI.read(in: profile))
    }

    func testConsoleLoginReturnsEmailAndExpiredLoginRequiresDesktopSignIn() throws {
        try settings(["inferenceProvider": "anthropic", "inferenceCredentialKind": "interactive"])
        try write(["custom3pAnthropicConsoleToken": Data("fixture".utf8).base64EncodedString()],
                  to: api.appendingPathComponent("custom3p-anthropic-console.json"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let decode: (Data) throws -> String = { _ in
            #"{"accessToken":"console-fixture-secret","expiresAt":1800003600000,"accountEmail":"person@example.test"}"#
        }
        let result = try ClaudeDesktopAPI.read(in: profile, now: now, decrypt: decode)
        XCTAssertEqual(result?.email, "person@example.test"); XCTAssertEqual(result?.authentication, "console")
        XCTAssertThrowsError(try ClaudeDesktopAPI.read(in: profile, now: now.addingTimeInterval(7200), decrypt: decode)) { error in
            XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, "Claude API 登录已过期，请在桌面端重新登录")
        }
    }

    func testAPIAccountsDoNotQuerySubscriptionCookiesOrNetwork() async throws {
        let result = try await ClaudeDesktopUsage.query(directory: profile, readSession: { _ in
            XCTFail("API mode must not require a subscription cookie")
            throw ClaudeUsage.Failure.desktopLoginPending
        }, readAPI: { _ in
            .init(snapshot: .init(session: nil, week: nil, checkedAt: .now), email: "", plan: "API", authentication: "apiKey")
        }, transport: { _ in
            XCTFail("API detection must not make a quota or model request")
            throw ClaudeUsage.Failure.invalidResponse
        })
        XCTAssertEqual(result.authentication, "apiKey")
    }

    func testDesktopSafeStorageDecryptionHasNoCookieHostPrefix() throws {
        let password = Data("fixture-password".utf8)
        let plaintext = Data(#"{"configLibrary":{"key":"inferenceAnthropicApiKey","value":"sk-ant-fixture-secret"}}"#.utf8)
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let salt = Array("saltysalt".utf8)
        let status = password.withUnsafeBytes { bytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                                bytes.count, salt, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, key.count)
        }
        XCTAssertEqual(status, Int32(kCCSuccess))
        var encrypted = [UInt8](repeating: 0, count: plaintext.count + kCCBlockSizeAES128)
        let capacity = encrypted.count
        var written = 0
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let encryptedStatus = plaintext.withUnsafeBytes { bytes in
            CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                    key, key.count, iv, bytes.baseAddress, bytes.count, &encrypted, capacity, &written)
        }
        XCTAssertEqual(encryptedStatus, CCCryptorStatus(kCCSuccess))
        let ciphertext = Data("v10".utf8) + Data(encrypted.prefix(written))
        XCTAssertEqual(try ClaudeDesktopUsage.decrypt(ciphertext, host: "", databaseVersion: 23, password: password),
                       String(decoding: plaintext, as: UTF8.self))
    }
}
