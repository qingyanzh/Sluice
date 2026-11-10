import XCTest
import SluiceClaudeShared
@testable import SluiceClaudeExtension

final class ClaudeUsageTests: XCTestCase {
    private func temporarySource() throws -> ClaudeUsage.Source {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"account","organizationUuid":"org-a"}}"#.utf8).write(to: config)
        return try ClaudeUsage.source(at: directory)
    }

    func testValidLoginQueriesUsageAndExpiredLoginDoesNotSendARequest() async throws {
        let source = try temporarySource()
        let credentials = Data(#"{"claudeAiOauth":{"accessToken":"fixture-token","expiresAt":4102444800000}}"#.utf8)
        let snapshot = try await ClaudeUsage.query(source, readCredentials: { _ in credentials }) { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/api/oauth/usage")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "oauth-2025-04-20")
            return (Data(#"{"five_hour":{"utilization":27},"seven_day":{"utilization":8}}"#.utf8),
                    try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        XCTAssertEqual(snapshot.session?.remaining, 73)
        XCTAssertEqual(snapshot.week?.remaining, 92)

        do {
            _ = try await ClaudeUsage.query(source, readCredentials: { _ in
                Data(#"{"claudeAiOauth":{"accessToken":"fixture-token","expiresAt":1}}"#.utf8)
            }) { _ in
                XCTFail("Expired credentials must be rejected before a request is sent")
                throw ClaudeUsage.Failure.invalidResponse
            }
            XCTFail("Expected an expired login failure")
        } catch {
            XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, ClaudeUsage.Failure.expired.message)
        }
    }

    func testUnauthorizedResponseDoesNotExposeServerBodyOrRefreshLogin() async throws {
        let source = try temporarySource()
        do {
            _ = try await ClaudeUsage.query(source, readCredentials: { _ in
                Data(#"{"claudeAiOauth":{"accessToken":"fixture-token","expiresAt":4102444800000}}"#.utf8)
            }) { request in
                (Data("sensitive server error".utf8),
                 try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)))
            }
            XCTFail("Expected an unauthorized login failure")
        } catch {
            XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, ClaudeUsage.Failure.expired.message)
        }
    }

    func testReadsOnlyGeneralFiveHourAndWeeklyLimits() throws {
        let now = Date(timeIntervalSince1970: 12_345)
        let data = Data(#"""
        {
            "five_hour": {"utilization": 18, "resets_at": "2026-11-10T11:00:00.000Z"},
            "seven_day": {"utilization": 40, "resets_at": "2026-11-15T11:00:00+00:00"},
            "seven_day_sonnet": {"utilization": 99}
        }
        """#.utf8)
        let snapshot = try ClaudeUsage.decodeResponse(data, now: now)
        XCTAssertEqual(snapshot.session?.remaining, 82)
        XCTAssertEqual(snapshot.week?.remaining, 60)
        XCTAssertEqual(snapshot.checkedAt, now)
        XCTAssertNotNil(snapshot.session?.reset)
        XCTAssertNotNil(snapshot.week?.reset)
        XCTAssertThrowsError(try ClaudeUsage.decodeResponse(Data(#"{"seven_day_sonnet":{"utilization":99}}"#.utf8)))
    }

    func testRejectsExpiredLoginBeforeItCanBeUsed() throws {
        let data = Data(#"{"claudeAiOauth":{"accessToken":"fixture-token","expiresAt":2000}}"#.utf8)
        XCTAssertEqual(try ClaudeUsage.validToken(from: data, now: Date(timeIntervalSince1970: 1)), "fixture-token")
        XCTAssertThrowsError(try ClaudeUsage.validToken(from: data, now: Date(timeIntervalSince1970: 2))) {
            XCTAssertEqual(($0 as? ClaudeUsage.Failure)?.message, ClaudeUsage.Failure.expired.message)
        }
    }

    func testAssociationRequiresCredentialsAsWellAsCachedAccountDetails() async throws {
        let source = try temporarySource()
        do {
            try await ClaudeUsage.validate(source, readCredentials: { _ in throw ClaudeUsage.Failure.credentialsMissing })
            XCTFail("Cached account details must not pass login validation")
        } catch {
            XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, ClaudeUsage.Failure.credentialsMissing.message)
        }
        try await ClaudeUsage.validate(source, readCredentials: { _ in
            Data(#"{"claudeAiOauth":{"accessToken":"fixture-token","expiresAt":4102444800000}}"#.utf8)
        })
    }

    func testChangedOrganizationIsRejectedBeforeReadingCredentials() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"account","organizationUuid":"org-a"}}"#.utf8).write(to: config)
        let source = try ClaudeUsage.source(at: directory)
        try Data(#"{"oauthAccount":{"accountUuid":"account","organizationUuid":"org-b"}}"#.utf8).write(to: config)

        do {
            _ = try await ClaudeUsage.query(source)
            XCTFail("Expected a changed login to be rejected")
        } catch {
            XCTAssertEqual((error as? ClaudeUsage.Failure)?.message, ClaudeUsage.Failure.changed.message)
        }
    }
}
