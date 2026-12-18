import Foundation
import XCTest
import os
@testable import SluiceApp

final class APITests: XCTestCase {
    func testGroupDeadlineAllowsEveryFourOptionProbeBatchToFinish() {
        XCTAssertEqual(APIClient.groupTestTimeout(optionCount: 1), 15)
        XCTAssertEqual(APIClient.groupTestTimeout(optionCount: 4), 15)
        XCTAssertEqual(APIClient.groupTestTimeout(optionCount: 5), 25)
        XCTAssertEqual(APIClient.groupTestTimeout(optionCount: 49), 135)
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ControlAPIStub.self]
        return URLSession(configuration: configuration)
    }

    func testIPLookupPreservesPolicyFamilyAndChineseLanguage() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        let info = try await APIClient(port: 200, session: session).ipInfo(policy: "Chain & 中文/入口", family: .ipv6, language: "zh-CN")
        XCTAssertEqual(info.ip, "2001:db8::1"); XCTAssertEqual(info.flag, "🇯🇵")
    }

    func testConnectionsOnlyFallBackFor404() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let connections = try await APIClient(port: 200, session: session).connections()
        XCTAssertNotNil(connections)
        XCTAssertTrue(connections?.isEmpty == true)
        let missing = try await APIClient(port: 404, session: session).connections()
        XCTAssertNil(missing)

        for status in [405, 500] {
            do {
                _ = try await APIClient(port: status, session: session).connections()
                XCTFail("HTTP \(status) must not enable log fallback")
            } catch let error as APIError {
                XCTAssertEqual(error.status, status)
            }
        }
    }

    func testMalformedConnectionsRemainAnError() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        do {
            _ = try await APIClient(port: 201, session: session).connections()
            XCTFail("An invalid successful response must not enable log fallback")
        } catch is DecodingError {
            // The caller retains the last good API snapshot.
        }
    }

    func testDNSReadAndFlushUseTheirRealEndpoints() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let api = APIClient(port: 200, session: session)
        let cache = try await api.dns()
        XCTAssertEqual(cache.entries.first?.name, "example.com")
        let result = try await api.flushDNS()
        XCTAssertEqual(result.flushed, 1)
    }

    func testStatsUseRealEndpointAndOnlyFallBackFor404() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let stats = try await APIClient(port: 200, session: session).stats()
        XCTAssertEqual(stats?.up, 123)
        XCTAssertEqual(stats?.down, 456)
        let missing = try await APIClient(port: 404, session: session).stats()
        XCTAssertNil(missing)
        for status in [405, 500] {
            do {
                _ = try await APIClient(port: status, session: session).stats()
                XCTFail("HTTP \(status) must not enable overall-only fallback")
            } catch let error as APIError {
                XCTAssertEqual(error.status, status)
            }
        }
        do {
            _ = try await APIClient(port: 201, session: session).stats()
            XCTFail("Malformed stats must not enable fallback")
        } catch is DecodingError {}
    }

    func testReloadAllowsRemoteDownloadsToFinish() async throws {
        let session = session(); defer { session.invalidateAndCancel() }
        try await APIClient(port: 200, session: session).reload()
    }

    /// The core only answers `POST /v1/diag` and picks the path itself.
    func testDiagnosticsExportPostsAndUsesThePathTheCoreReturns() async throws {
        let session = session()
        defer { session.invalidateAndCancel() }
        let file = try await APIClient(port: 200, session: session).exportDiagnostics()
        XCTAssertEqual(file.path, "/tmp/Sluice 诊断 &?#.zip")
        do {
            _ = try await APIClient(port: 500, session: session).exportDiagnostics()
            XCTFail("Server failures must reach the export UI")
        } catch let error as APIError {
            XCTAssertEqual(error.status, 500)
            XCTAssertEqual(error.message, "export failed")
        }
        do {
            _ = try await APIClient(port: 201, session: session).exportDiagnostics()
            XCTFail("A relative path cannot be revealed in Finder")
        } catch let error as APIError {
            XCTAssertTrue(error.message.contains("无效"))
        }
    }
}

/// Port selects the HTTP status; all requests are intercepted without opening sockets.
private final class ControlAPIStub: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let status = url.port ?? 500
        let body: String
        switch (request.httpMethod, url.path) {
        case ("GET", "/v1/ip-info"):
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertEqual(query.first { $0.name == "policy" }?.value, "Chain & 中文/入口")
            XCTAssertEqual(query.first { $0.name == "family" }?.value, "6")
            XCTAssertEqual(query.first { $0.name == "lang" }?.value, "zh-CN")
            body = #"{"ip":"2001:db8::1","country":"日本","country_code":"JP","region":"东京","city":"东京","policy":"Chain","provider":"fixture"}"#
        case ("GET", "/v1/connections"):
            body = status == 200 ? "[]" : "{}"
        case ("GET", "/v1/dns"):
            body = #"{"entries":[{"name":"example.com","type":"A","ttl":30,"answers":["192.0.2.1"]}]}"#
        case ("POST", "/v1/dns/flush"):
            body = #"{"flushed":1}"#
        case ("GET", "/v1/stats"):
            body = status == 200
                ? #"{"up":123,"down":456,"active":2,"policies":[],"nodes":[],"history":[]}"#
                : "{}"
        case ("POST", "/v1/reload"):
            XCTAssertEqual(request.timeoutInterval, 120)
            body = "{}"
        case ("POST", "/v1/diag"):
            XCTAssertNil(url.query, "the core chooses the output path")
            XCTAssertEqual(request.timeoutInterval, 180)
            body = status == 200 ? #"{"path":"/tmp/Sluice 诊断 &?#.zip"}"#
                : status == 201 ? #"{"path":"relative.zip"}"# : #"{"error":"export failed"}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension APITests {
    func testControlRequestsRetryOnlyAfterCredentialRotation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let token = directory.appendingPathComponent("api-token-200")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RotatingCredentialStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        RotatingCredentialStub.tokenFile = token
        let api = APIClient(port: 200, session: session, tokenDirectory: directory)
        for streaming in [false, true] {
            for rotates in [false, true] {
                RotatingCredentialStub.rotates = rotates
                RotatingCredentialStub.requests = 0
                try "old".write(to: token, atomically: true, encoding: .utf8)
                do {
                    if streaming { _ = try await api.testGroupStream("P", optionCount: 1) { _ in } }
                    else { try await api.setMode("rule") }
                    XCTAssertTrue(rotates)
                } catch let error as APIError {
                    XCTAssertFalse(rotates)
                    XCTAssertEqual(error.status, 401)
                    XCTAssertTrue(error.message.contains("内核控制凭据"))
                }
                XCTAssertEqual(RotatingCredentialStub.requests, rotates ? 2 : 1)
            }
        }
        try FileManager.default.removeItem(at: token)
        RotatingCredentialStub.rotates = false
        RotatingCredentialStub.requests = 0
        do { try await api.setMode("rule"); XCTFail("Missing credentials must fail") }
        catch let error as APIError { XCTAssertEqual(error.status, 401) }
        XCTAssertEqual(RotatingCredentialStub.requests, 1)
    }
}

private final class RotatingCredentialStub: URLProtocol {
    /// Set by the test, read on the URL loading threads.
    private struct State { var tokenFile: URL?; var rotates = false; var requests = 0 }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    static var tokenFile: URL! {
        get { state.withLock { $0.tokenFile } }
        set { state.withLock { $0.tokenFile = newValue } }
    }
    static var rotates: Bool {
        get { state.withLock { $0.rotates } }
        set { state.withLock { $0.rotates = newValue } }
    }
    static var requests: Int {
        get { state.withLock { $0.requests } }
        set { state.withLock { $0.requests = newValue } }
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.state.withLock { $0.requests += 1 }
        let authorized = request.value(forHTTPHeaderField: "Authorization") == "Bearer new"
        if Self.rotates && !authorized { try! "new\n".write(to: Self.tokenFile, atomically: true, encoding: .utf8) }
        let response = HTTPURLResponse(url: request.url!, statusCode: authorized ? 200 : 401,
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = authorized ? #"{"tested":"P","selected":"DIRECT","results":[]}"# : #"{"error":"unauthorized"}"#
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
