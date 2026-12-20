import SQLite3
import XCTest
import SluiceClaudeShared
@testable import SluiceClaudeExtension

final class ClaudeDesktopUsageTests: XCTestCase {
    func testOptionalBillingAndModelShares() {
        let usage = Data(#"""
        {"meter":{"warning":70,"critical":85},"extra_usage":{"is_enabled":false},
         "seven_day_breakdown":{"rows":[null,{"display_name":"Opus","percent_of_limit":58},
            {"display_name":"bad","percent_of_limit":-1}]}}
        """#.utf8)
        let billing = Data(#"{"status":"active","billing_interval":"month","app_store_app":"ios","next_charge_date":false}"#.utf8)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let details = ClaudeDesktopUsage.details(usage: usage, subscription: billing,
            account: Data(#"{"created_at":"2024-03-11T10:12:15Z"}"#.utf8), organization: "a", now: now)
        XCTAssertEqual(details.shares?.map(\.name), ["Opus"])
        XCTAssertEqual(details.warning, 70)
        XCTAssertEqual(details.critical, 85)
        XCTAssertEqual(details.extraEnabled, false)
        XCTAssertEqual(details.billing?.appStore, true)
        XCTAssertNil(details.billing?.charge)
        XCTAssertNotNil(details.created)
        XCTAssertNil(ClaudeDesktopUsage.details(usage: usage, subscription: nil, account: Data(), organization: "a", now: now).billing?.status)
        XCTAssertTrue(details.billing?.reusable(for: "a", now: now.addingTimeInterval(1799)) == true)
        XCTAssertFalse(details.billing?.reusable(for: "b", now: now) == true)
        XCTAssertFalse(details.billing?.reusable(for: "a", now: now.addingTimeInterval(1800)) == true)
    }

    func testBankedResetCardsAreReadFromOfficialGrantsWithTheirOwnExpiry() throws {
        let data = Data(#"{"cedar_ember":{"eligible":true,"grants":[{"id":"full","clears":["five_hour","seven_day"],"resets_left":2,"ends_at":"2027-01-01T10:00:00.000Z","label":"Official offer"},{"id":"weekly","clears":["seven_day"],"resets_left":1,"ends_at":"2027-01-02T10:00:00Z"},{"id":"fable","clears":["five_hour"],"gives_back_weekly":true,"resets_left":1,"ends_at":"2027-01-01T10:00:00Z"},{"id":"expired","resets_left":1,"ends_at":"2020-01-01T00:00:00Z"},{"id":"paused","resets_left":1,"paused":true,"ends_at":"2027-01-01T10:00:00Z"},{"id":"used","resets_left":0,"ends_at":"2027-01-01T10:00:00Z"}]}}"#.utf8)
        let result = try XCTUnwrap(ClaudeDesktopUsage.resetCredits(data, now: Date(timeIntervalSince1970: 1_790_000_000)))
        XCTAssertEqual(result.cards.map(\.type), ["full", "weekly", "fable"])
        XCTAssertEqual(result.cards.first?.count, 2)
        XCTAssertEqual(result.cards.first?.title, "Official offer")
        XCTAssertEqual(result.cards.first?.expiresAt, try Date.ISO8601FormatStyle().parse("2027-01-01T10:00:00Z"))
        XCTAssertNil(ClaudeDesktopUsage.resetCredits(Data("{}".utf8)))
        XCTAssertEqual(ClaudeDesktopUsage.resetCredits(Data(#"{"cedar_ember":{"eligible":false}}"#.utf8))?.cards.count, 0)
    }

    func testLoginStatusUsesLocalCredentialsOnlyAndDoesNotExposeThem() throws {
        let loggedOut = try ClaudeDesktopUsage.loginStatus(in: URL(fileURLWithPath: "/fixture"), readAPI: { _ in nil },
            readSession: { _ in throw ClaudeUsage.Failure.desktopLoginPending })
        XCTAssertFalse(loggedOut.loggedIn)
        let loggedIn = try ClaudeDesktopUsage.loginStatus(in: URL(fileURLWithPath: "/fixture"), readAPI: { _ in nil },
            readSession: { _ in .init(key: "fixture-session-secret", organization: nil) })
        XCTAssertTrue(loggedIn.loggedIn)
        XCTAssertEqual(loggedIn.credentialID?.count, 64)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(loggedIn), as: UTF8.self).contains("fixture-session-secret"))
    }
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
        XCTAssertEqual(sqlite3_exec(database, "DELETE FROM cookies WHERE name='sessionKey'; UPDATE cookies SET expires_utc=0,encrypted_value=X'76313000'", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try ClaudeDesktopUsage.session(in: directory, readPassword: {
            XCTFail("A signed-out profile must not request Keychain access to another cookie")
            return Data()
        })) { error in
            XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, ClaudeUsage.Failure.desktopLoginPending.message)
        }
    }

    func testQueriesTheSelectedDesktopOrganizationWithoutCodeLogin() async throws {
        let organization = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let result = try await ClaudeDesktopUsage.query(directory: URL(fileURLWithPath: "/fixture"),
                                                       readSession: { _ in .init(key: "fixture-session", organization: organization) }, transport: { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionKey=fixture-session")
            XCTAssertEqual(request.url?.host, "claude.ai")
            let data: Data
            switch request.url?.path {
            case "/api/organizations":
                data = Data(#"[{"uuid":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","plan_display_name":"Max"},{"uuid":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","name":"Hidden organization","capabilities":["claude_pro"]}]"#.utf8)
            case "/api/organizations/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/subscription_details":
                throw ClaudeUsage.Failure.invalidResponse
            case "/api/organizations/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/usage":
                XCTAssertEqual(request.url?.query, "cedar_ember=1")
                data = Data(#"{"five_hour":{"utilization":12},"seven_day":{"utilization":34}}"#.utf8)
            case "/api/account":
                data = Data(#"{"email_address":"person@example.test"}"#.utf8)
            default:
                XCTFail("Unexpected request")
                throw ClaudeUsage.Failure.invalidResponse
            }
            return (data, try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
        })
        XCTAssertEqual(result.email, "person@example.test")
        XCTAssertEqual(result.plan, "Pro")
        XCTAssertEqual(result.snapshot.session?.remaining, 88)
        XCTAssertEqual(result.snapshot.week?.remaining, 66)
    }

    func testOfficialPlanDisplayNameTakesPrecedenceOverSharedCapabilities() async throws {
        let organization = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
        let result = try await ClaudeDesktopUsage.query(directory: URL(fileURLWithPath: "/fixture"),
                                                       readSession: { _ in .init(key: "fixture-session", organization: organization) }, transport: { request in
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
        })
        XCTAssertEqual(result.plan, "Max 5x")
    }

    func testDesktopProcessGuardBlocksTransportBeforeAnyRequest() async throws {
        do {
            _ = try await ClaudeDesktopUsage.query(directory: URL(fileURLWithPath: "/fixture"),
                readSession: { _ in .init(key: "fixture-session", organization: nil) },
                readAPI: { _ in nil }, requireDesktop: { throw ClaudeUsage.Failure.desktopNotRunning },
                transport: { _ in
                    XCTFail("Closed Claude desktop must never reach the network")
                    throw ClaudeUsage.Failure.invalidResponse
                })
            XCTFail("The closed desktop must stop quota refresh")
        } catch {
            XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, ClaudeUsage.Failure.desktopNotRunning.message)
        }
    }
}
