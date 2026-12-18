import CryptoKit
import Security
import Foundation
import XCTest
@testable import SluiceApp

// All state and HTTP live in memory; no account defaults, Keychain or sockets are used.
private final class LicenseMemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}

private final class LicenseResponseStub: URLProtocol {
    @MainActor static var started: ((LicenseResponseStub) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // Handed to the main actor, where the test answers it; a URL protocol's client may be
        // called from any thread, so the hand-over is safe.
        nonisolated(unsafe) let stub = self
        Task { @MainActor in Self.started?(stub) }
    }
    override func stopLoading() {}
    func respond(_ status: Int, body: [String: Any]) throws {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class LicenseRefreshTests: XCTestCase {
    private final class Tokens { var token: String? = "old" }
    private func signed(_ key: Curve25519.Signing.PrivateKey, email: String) throws -> String {
        let payload = try JSONEncoder().encode(LicenseManager.Claims(v: 1, email: email, device: "test-mac", kind: "paid", seats: 1, expires: 4_000_000_000, issued: 1, validUntil: 4_000_000_000))
        let b64: (Data) -> String = { $0.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
        return b64(payload) + "." + b64(try key.signature(for: payload))
    }

    func testOldSuccessfulAndUnauthorizedRefreshesCannotReplaceTheNewAccount() async throws {
        for oldStatus in [200, 401] {
            let key = Curve25519.Signing.PrivateKey()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LicenseResponseStub.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel(); LicenseResponseStub.started = nil }
            let tokens = Tokens()
            let manager = LicenseManager(info: ["SluiceLicensePublicKey": key.publicKey.rawRepresentation.base64EncodedString()], defaults: LicenseMemoryDefaults(),
                                         credentials: .init(read: { tokens.token }, write: { tokens.token = $0 }, remove: { tokens.token = nil }), session: session, device: "test-mac")
            let oldStarted = expectation(description: "old request")
            let newStarted = expectation(description: "new request")
            var pending: [String: LicenseResponseStub] = [:]
            LicenseResponseStub.started = { stub in
                let token = stub.request.value(forHTTPHeaderField: "Authorization")!
                pending[token] = stub
                (token == "Bearer old" ? oldStarted : newStarted).fulfill()
            }
            let old = Task { await manager.refresh() }
            await fulfillment(of: [oldStarted], timeout: 2)
            tokens.token = "new"
            let fresh = Task { await manager.refresh() }
            await fulfillment(of: [newStarted], timeout: 2)
            try XCTUnwrap(pending["Bearer new"]).respond(200, body: ["token": signed(key, email: "new@example.test"), "used": 1])
            await fresh.value
            try XCTUnwrap(pending["Bearer old"]).respond(oldStatus, body: oldStatus == 200 ? ["token": signed(key, email: "old@example.test"), "used": 9] : [:])
            await old.value
            XCTAssertEqual(manager.claims?.email, "new@example.test")
            XCTAssertEqual(manager.used, 1)
            XCTAssertEqual(tokens.token, "new")
            XCTAssertNil(manager.syncError)
            XCTAssertFalse(manager.syncing)
        }
    }
    func testOldDeactivationCannotClearANewerSignIn() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LicenseResponseStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); LicenseResponseStub.started = nil }
        let tokens = Tokens()
        let manager = LicenseManager(info: ["SluiceLicensePublicKey": key.publicKey.rawRepresentation.base64EncodedString()], defaults: LicenseMemoryDefaults(),
                                     credentials: .init(read: { tokens.token }, write: { tokens.token = $0 }, remove: { tokens.token = nil }), session: session, device: "test-mac")
        let oldStarted = expectation(description: "deactivation started")
        let newStarted = expectation(description: "new login refresh")
        var pending: [String: LicenseResponseStub] = [:]
        LicenseResponseStub.started = { stub in
            let token = stub.request.value(forHTTPHeaderField: "Authorization")!
            pending[token] = stub
            (token == "Bearer old" ? oldStarted : newStarted).fulfill()
        }
        let old = Task { try await manager.deactivate() }
        await fulfillment(of: [oldStarted], timeout: 2)
        tokens.token = "new"
        let fresh = Task { await manager.refresh() }
        await fulfillment(of: [newStarted], timeout: 2)
        try XCTUnwrap(pending["Bearer new"]).respond(200, body: ["token": signed(key, email: "new@example.test"), "used": 1])
        await fresh.value
        try XCTUnwrap(pending["Bearer old"]).respond(200, body: [:])
        try await old.value
        XCTAssertEqual(tokens.token, "new")
        XCTAssertEqual(manager.claims?.email, "new@example.test")
        XCTAssertTrue(manager.allowsUse)
    }

}

extension LicenseRefreshTests {
    func testOlderAndAbandonedSignInsCannotReplaceTheNewAccount() async throws {
        for abandon in [false, true] {
            let key = Curve25519.Signing.PrivateKey()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LicenseResponseStub.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel(); LicenseResponseStub.started = nil }
            let tokens = Tokens()
            let manager = LicenseManager(info: ["SluiceLicensePublicKey": key.publicKey.rawRepresentation.base64EncodedString()], defaults: LicenseMemoryDefaults(),
                                         credentials: .init(read: { tokens.token }, write: { tokens.token = $0 }, remove: { tokens.token = nil }), session: session, device: "test-mac")
            let firstStarted = expectation(description: "first sign-in"), secondStarted = expectation(description: "second sign-in")
            var pending: [LicenseResponseStub] = []
            let signedNew = try signed(key, email: "new@example.test")
            LicenseResponseStub.started = { stub in
                if stub.request.url!.path.hasSuffix("/auth/session") {
                    pending.append(stub)
                    (pending.count == 1 ? firstStarted : secondStarted).fulfill()
                } else { try! stub.respond(200, body: ["token": signedNew, "used": 1]) }
            }
            let first = Task { try await manager.signIn(email: "old@example.test", key: "old") }
            await fulfillment(of: [firstStarted], timeout: 2)
            if abandon { manager.abandonSignIn(); secondStarted.fulfill(); await fulfillment(of: [secondStarted], timeout: 2) }
            else {
                let second = Task { try await manager.signIn(email: "new@example.test", key: "new") }
                await fulfillment(of: [secondStarted], timeout: 2)
                try pending[1].respond(200, body: ["token": "new"])
                try await second.value
            }
            try pending[0].respond(200, body: ["token": "obsolete"])
            do { try await first.value; XCTFail("superseded authentication must be discarded") }
            catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(tokens.token, abandon ? "old" : "new")
            if !abandon { XCTAssertEqual(manager.claims?.email, "new@example.test") }
        }
    }

    func testCredentialPersistenceFailureDoesNotPublishOrRefreshTheReplacement() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LicenseResponseStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel(); LicenseResponseStub.started = nil }
        let tokens = Tokens()
        let manager = LicenseManager(info: [:], defaults: LicenseMemoryDefaults(), credentials: .init(read: { tokens.token }, write: { _ in throw APIError(message: "persistence denied") }, remove: { tokens.token = nil }), session: session, device: "test-mac")
        LicenseResponseStub.started = { stub in
            XCTAssertTrue(stub.request.url!.path.hasSuffix("/auth/session"))
            try! stub.respond(200, body: ["token": "replacement"])
        }
        do { try await manager.signIn(email: "new@example.test", key: "new"); XCTFail() }
        catch { XCTAssertEqual(error.localizedDescription, "persistence denied") }
        XCTAssertEqual(tokens.token, "old")
        var added = false
        XCTAssertThrowsError(try Keychain.persist("fixture", "new", update: { _, _ in errSecAuthFailed }, add: { _ in added = true; return errSecSuccess }))
        XCTAssertFalse(added, "a denied update must preserve the existing item")
        XCTAssertThrowsError(try Keychain.persist("fixture", "new", update: { _, _ in errSecItemNotFound }, add: { _ in errSecAuthFailed }))
    }
}

extension LicenseRefreshTests {
    func testAutomaticSyncWaitsAndDiscardsAChangedAccountOrCancelledTask() async throws {
        for cancel in [false, true] {
            let key = Curve25519.Signing.PrivateKey()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [LicenseResponseStub.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel(); LicenseResponseStub.started = nil }
            let tokens = Tokens()
            let manager = LicenseManager(info: ["SluiceLicensePublicKey": key.publicKey.rawRepresentation.base64EncodedString()],
                                         defaults: LicenseMemoryDefaults(),
                                         credentials: .init(read: { tokens.token }, write: { tokens.token = $0 }, remove: { tokens.token = nil }),
                                         session: session, device: "test-mac")
            var requests = 0
            LicenseResponseStub.started = { stub in
                requests += 1
                try! stub.respond(401, body: [:])
            }
            var gate: CheckedContinuation<Void, Never>?
            let task = Task { await manager.refreshAutomatically(waitForNetwork: {
                await withCheckedContinuation { gate = $0 }
            }) }
            for _ in 0..<1000 where gate == nil { await Task.yield() }
            XCTAssertNotNil(gate)
            XCTAssertEqual(requests, 0)
            if cancel { task.cancel() } else { tokens.token = "replacement" }
            gate?.resume()
            await task.value
            XCTAssertEqual(requests, 0)
            XCTAssertEqual(tokens.token, cancel ? "old" : "replacement")
        }
    }

    func testAutomaticSyncDoesLocalSignedOutWorkWithoutWaiting() async {
        let key = Curve25519.Signing.PrivateKey()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LicenseResponseStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let manager = LicenseManager(info: ["SluiceLicensePublicKey": key.publicKey.rawRepresentation.base64EncodedString()],
                                     defaults: LicenseMemoryDefaults(), credentials: .init(read: { nil }, write: { _ in }, remove: {}),
                                     session: session, device: "test-mac")
        var waited = false
        await manager.refreshAutomatically(waitForNetwork: { waited = true })
        XCTAssertFalse(waited)
        XCTAssertEqual(manager.status, .signedOut)
    }
}
