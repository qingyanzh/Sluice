import SQLite3
import XCTest
import SluiceClaudeShared
@testable import SluiceClaudeExtension

final class ClaudeDesktopUsageTests: XCTestCase {
    func testDecryptsDesktopCookieAndRejectsAnotherHost() throws {
        let hex = "763130cba8d8b3b813f784aae46dea9258b58b3d19f5f789dc4778df01527afd73e93e6095cf3ae71479f11c282a01ffb8bdb0"
        let bytes = stride(from: 0, to: hex.count, by: 2).map { offset -> UInt8 in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        }
        let password = Data("test-password".utf8)
        XCTAssertEqual(try ClaudeDesktopUsage.decrypt(Data(bytes), host: ".claude.ai", databaseVersion: 24, password: password),
                       "fixture-session")
        XCTAssertThrowsError(try ClaudeDesktopUsage.decrypt(Data(bytes), host: "other.test", databaseVersion: 24, password: password))
    }

    func testCookieReaderUsesOnlyClaudeHostAndUnexpiredSession() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("Cookies").path, &database), SQLITE_OK)
        defer { sqlite3_close(database) }
        let sql = """
        CREATE TABLE meta(key TEXT, value TEXT);
        INSERT INTO meta VALUES ('version', '24');
        CREATE TABLE cookies(host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, expires_utc INTEGER);
        INSERT INTO cookies VALUES ('.claude.ai', 'sessionKey', 'fixture-session', X'', 0);
        INSERT INTO cookies VALUES ('.claude.ai', 'lastActiveOrg', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', X'', 0);
        INSERT INTO cookies VALUES ('.other.test', 'sessionKey', 'wrong-session', X'', 0);
        """
        XCTAssertEqual(sqlite3_exec(database, sql, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(try ClaudeDesktopUsage.session(in: directory),
                       .init(key: "fixture-session", organization: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"))
        XCTAssertEqual(sqlite3_exec(database, "UPDATE cookies SET expires_utc=1 WHERE host_key='.claude.ai'", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try ClaudeDesktopUsage.session(in: directory))
    }

    func testQueriesTheSelectedDesktopOrganizationWithoutCodeLogin() async throws {
        let organization = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let result = try await ClaudeDesktopUsage.query(directory: URL(fileURLWithPath: "/fixture"),
                                                       readSession: { _ in .init(key: "fixture-session", organization: organization) }) { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionKey=fixture-session")
            XCTAssertEqual(request.url?.host, "claude.ai")
            let data: Data
            switch request.url?.path {
            case "/api/organizations":
                data = Data(#"[{"uuid":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","plan_display_name":"Max"},{"uuid":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","name":"Hidden organization","capabilities":["claude_pro"]}]"#.utf8)
            case "/api/organizations/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/usage":
                data = Data(#"{"five_hour":{"utilization":12},"seven_day":{"utilization":34}}"#.utf8)
            case "/api/account":
                data = Data(#"{"email_address":"person@example.test"}"#.utf8)
            default:
                XCTFail("Unexpected request")
                throw ClaudeUsage.Failure.invalidResponse
            }
            return (data, try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        XCTAssertEqual(result.email, "person@example.test")
        XCTAssertEqual(result.plan, "Pro")
        XCTAssertEqual(result.snapshot.session?.remaining, 88)
        XCTAssertEqual(result.snapshot.week?.remaining, 66)
    }

    func testOfficialPlanDisplayNameTakesPrecedenceOverSharedCapabilities() async throws {
        let organization = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let result = try await ClaudeDesktopUsage.query(directory: URL(fileURLWithPath: "/fixture"),
                                                       readSession: { _ in .init(key: "fixture-session", organization: organization) }) { request in
            let data: Data
            switch request.url?.path {
            case "/api/organizations":
                data = Data(#"[{"uuid":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","plan_display_name":"Max 5x","capabilities":["claude_pro"]}]"#.utf8)
            case "/api/account":
                data = Data(#"{"email_address":"person@example.test"}"#.utf8)
            default:
                data = Data(#"{"five_hour":{"utilization":12}}"#.utf8)
            }
            return (data, try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        XCTAssertEqual(result.plan, "Max 5x")
    }
}
