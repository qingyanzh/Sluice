import XCTest
@testable import SluiceApp

private final class GuardMemoryDefaults: UserDefaults, @unchecked Sendable {
    override func stringArray(forKey key: String) -> [String]? { [] }
}

@MainActor final class GuardAuditTests: XCTestCase {
    private func status(_ name: String) throws -> GuardStatus {
        try JSONDecoder().decode(GuardStatus.self, from: Data("{\"strict\":false,\"recheck\":60,\"real\":[\"\(name)\"],\"guards\":[]}".utf8))
    }
    func testOlderStatusAndErrorsCannotReplaceTheLatestContext() async throws {
        let model = EgressGuardState(defaults: GuardMemoryDefaults())
        let started = expectation(description: "old request started")
        var pending: CheckedContinuation<GuardStatus, Error>?
        let old = Task { @MainActor in
            await model.refresh(fetch: {
                try await withCheckedThrowingContinuation { pending = $0; started.fulfill() }
            }, isCurrent: { true })
        }
        await fulfillment(of: [started], timeout: 2)
        let fresh = try status("fresh")
        await model.refresh(fetch: { fresh }, isCurrent: { true })
        pending?.resume(returning: try status("old"))
        await old.value
        XCTAssertEqual(model.status, fresh)
        await model.refresh(fetch: { try self.status("wrong profile") }, isCurrent: { false })
        await model.refresh(fetch: { throw APIError(message: "old error") }, isCurrent: { false })
        XCTAssertEqual(model.status, fresh)
        XCTAssertNil(model.statusError)
    }
    func testAnnouncementStorageTracksOnlyTheCurrentSnapshot() throws {
        let model = EgressGuardState(defaults: GuardMemoryDefaults())
        for index in 0..<200 {
            let json = "{\"strict\":false,\"recheck\":60,\"real\":[],\"guards\":[{\"name\":\"test\",\"policy\":\"P\",\"expect\":[],\"blocked\":0,\"nodes\":[{\"node\":\"N\(index)\",\"state\":\"verified\",\"allowed\":true,\"ips\":[]}]}]}"
            model.receive(try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8)))
            XCTAssertEqual(model.announced.count, 1)
        }
        model.receive(try status("empty"))
        XCTAssertTrue(model.announced.isEmpty)
    }
    func testLargeCountersAndAncientRefusalsDoNotOverflow() throws {
        let guardJSON = #"{"name":"test","policy":"P","expect":[],"blocked":18446744073709551615,"nodes":[],"recent":[{"time_ms":-9223372036854775808,"target":"test:443","ips":[],"reason":"blocked"}]}"#
        let json = "{\"strict\":false,\"recheck\":60,\"real\":[],\"guards\":[\(guardJSON),\(guardJSON)]}"
        let status = try JSONDecoder().decode(GuardStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.totalRefusals, .max)
        XCTAssertEqual(EgressGuardPresentation.badge(status.guards[0], running: true).0, "暂无可检测节点")
    }
    func testInvalidRangesNeverMatchAnExit() {
        for suffix in ["/", "/0", "/-1", "/33", "/9223372036854775807", "/-9223372036854775808", "/24/1"] {
            let range = "203.0.113.1" + suffix
            XCTAssertFalse(EgressGuardSettings.isAddressOrRange(range), range)
            XCTAssertFalse(EgressGuardSettings.range(range, contains: "203.0.113.1"), range)
        }
        XCTAssertTrue(EgressGuardSettings.range("203.0.113.0/24", contains: "203.0.113.2"))
        XCTAssertFalse(EgressGuardSettings.range("203.0.113.0/24", contains: "203.0.114.2"))
    }

    func testGuardFieldsCannotInjectLinesOrQuotedParameters() {
        for bad in ["a\n[General]", "a\r[Rule]", "a\r\n[Rule]", "a\"", "a\u{2028}b"] {
            var entry = EgressGuardSettings.Entry(name: "test")
            entry.domains = [bad]
            XCTAssertNotNil(entry.problem)
            entry.domains = []; entry.probe = bad
            XCTAssertNotNil(entry.problem)
        }
        var entry = EgressGuardSettings.Entry(name: "test")
        entry.domains = ["test.example"]; entry.expect = ["203.0.113.1"]
        entry.probe = "https://test.example/?a=1,b=2"
        XCTAssertNil(entry.problem)
        XCTAssertEqual(EgressGuardSettings("[Egress Guard]\n" + entry.line).entries, [entry])
    }
}
