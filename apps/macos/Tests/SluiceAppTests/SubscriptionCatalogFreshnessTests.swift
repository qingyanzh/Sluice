import XCTest
@testable import SluiceApp

/// The catalog is read again when the running core fetched a subscription itself
/// (`Core.catalogOutdated`; VM 12-17: the nodes page kept the first failure and the old nodes).
final class SubscriptionCatalogFreshnessTests: XCTestCase {
    private func status(_ group: String, fetch: UInt64? = nil, error: String? = nil, nodes: Int = 0) -> SubscriptionStatus {
        var s = SubscriptionStatus(group: group, url: "http://127.0.0.1:8099/\(group).txt")
        s.lastFetch = fetch; s.lastError = error; s.nodeCount = nodes
        return s
    }

    func testAnotherFailureOrAFetchMakesTheCatalogOld() {
        let refused = [status("A", error: "connect to 127.0.0.1:8099: Connection refused")]
        XCTAssertTrue(Core.catalogOutdated(by: [status("A", error: "HTTP 404")], was: refused), "the failure changed")
        XCTAssertTrue(Core.catalogOutdated(by: [status("A", fetch: 100, nodes: 4)], was: refused), "it recovered")
        XCTAssertTrue(Core.catalogOutdated(by: [status("A", fetch: 200, nodes: 4)], was: [status("A", fetch: 100, nodes: 4)]), "fetched again")
        XCTAssertTrue(Core.catalogOutdated(by: refused + [status("B")], was: refused), "a new source")
    }

    func testTheSameStatusOrARemovedSourceDoesNot() {
        let one = [status("A", fetch: 100, nodes: 4)]
        XCTAssertFalse(Core.catalogOutdated(by: one, was: one))
        var usage = status("A", fetch: 100, nodes: 4); usage.download = 1_000
        XCTAssertFalse(Core.catalogOutdated(by: [usage], was: one), "traffic figures alone leave the nodes as they were")
        XCTAssertFalse(Core.catalogOutdated(by: one, was: one + [status("B")]), "a source that left")
    }
}
