import Foundation
import XCTest
import SluiceCodexShared
@testable import SluiceCodexExtension

final class CodexRPCTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func mock(_ body: String) throws -> URL {
        let file = root.appendingPathComponent("mock-codex")
        let script = """
        #!/usr/bin/python3
        import json, sys
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get("method")
            def reply(result):
                print(json.dumps({"id": msg["id"], "result": result}), flush=True)
            if method == "initialize":
                reply({})
            elif method == "initialized":
                pass
        """ + "\n" + body.components(separatedBy: "\n").map { "    " + $0 }.joined(separator: "\n") + "\n"
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    func testLoginUsesOfficialBrowserURLAndWaitsForCompletion() throws {
        let binary = try mock("""
        elif method == "account/login/start":
            reply({"type": "chatgpt", "authUrl": "https://auth.openai.com/authorize"})
            print(json.dumps({"method": "account/login/completed", "params": {"success": True}}), flush=True)
        """)
        let server = try CodexAccountServer(binary: binary, home: root, timeout: 3)
        defer { server.stop() }
        var opened: URL?
        try server.login { opened = $0 }
        XCTAssertEqual(opened?.absoluteString, "https://auth.openai.com/authorize")
    }

    func testLoginRejectsUnofficialURLWithoutOpeningBrowser() throws {
        let binary = try mock("""
        elif method == "account/login/start":
            reply({"type": "chatgpt", "authUrl": "https://example.com/steal"})
        """)
        let server = try CodexAccountServer(binary: binary, home: root, timeout: 3)
        defer { server.stop() }
        var opened = false
        XCTAssertThrowsError(try server.login { _ in opened = true })
        XCTAssertFalse(opened)
    }

    func testProviderErrorsNeverExposeRawCredentialPayloads() throws {
        let binary = try mock("""
        elif method == "account/rateLimits/read":
            print(json.dumps({"id": msg["id"], "error": {"message": "access_token=private-secret"}}), flush=True)
        """)
        let server = try CodexAccountServer(binary: binary, home: root, timeout: 3)
        defer { server.stop() }
        XCTAssertThrowsError(try server.request("account/rateLimits/read")) { error in
            XCTAssertFalse(error.localizedDescription.contains("private-secret"))
        }
    }

    func testTokenRefreshChallengeFailsWithoutRotatingCredentials() throws {
        let binary = try mock("""
        elif method == "account/rateLimits/read":
            print(json.dumps({"id": 80, "method": "account/chatgptAuthTokens/refresh", "params": {"reason": "unauthorized"}}), flush=True)
        """)
        let server = try CodexAccountServer(binary: binary, home: root, timeout: 3)
        defer { server.stop() }
        XCTAssertThrowsError(try server.request("account/rateLimits/read")) { error in
            XCTAssertTrue(error.localizedDescription.contains("重新登录"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("auth.json").path))
    }
}
