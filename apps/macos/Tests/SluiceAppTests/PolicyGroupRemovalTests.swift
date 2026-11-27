import XCTest
@testable import SluiceApp

/// Deleting a policy group from the 策略 page: allowed only when nothing in the profile would
/// be left pointing at it, and the list's "in use" set agrees with the per-group check.
final class PolicyGroupRemovalTests: XCTestCase {
    private let profile = """
    [Proxy Group]
    Proxy = select, HK, US
    Media = select, Proxy, DIRECT
    Spare = select, DIRECT
    Guarded = select, DIRECT
    Resolver = select, DIRECT
    Unused = select, DIRECT
    [Rule]
    DOMAIN-SUFFIX,video.example,Media
    FINAL,Spare
    [Egress Guard]
    AI = apps=com.example.ai, policy=Guarded
    [DNS Rule]
    {"match":"DOMAIN-SUFFIX,example.com","outbound":"Resolver","servers":["https://1.1.1.1/dns-query,backup"]}
    """

    func testOnlyAnUnusedGroupCanBeRemoved() throws {
        XCTAssertNotNil(PolicyChanges.removalBlocker("Media", in: profile), "a rule uses it")
        XCTAssertNotNil(PolicyChanges.removalBlocker("Spare", in: profile), "the FINAL rule uses it")
        XCTAssertNotNil(PolicyChanges.removalBlocker("Proxy", in: profile), "another group contains it")
        XCTAssertNotNil(PolicyChanges.removalBlocker("Guarded", in: profile), "an egress guard exits through it")
        XCTAssertNotNil(PolicyChanges.removalBlocker("Resolver", in: profile), "a DNS rule resolves through it")
        XCTAssertNil(PolicyChanges.removalBlocker("Unused", in: profile))

        let removed = try PolicyChanges.removing("Unused", in: profile)
        XCTAssertFalse(removed.contains("Unused ="))
        XCTAssertTrue(removed.contains("Spare = select, DIRECT"))
        XCTAssertThrowsError(try PolicyChanges.removing("Media", in: profile))
        XCTAssertThrowsError(try PolicyChanges.removing("Missing", in: profile))
    }

    func testTheListAndTheCheckAgree() {
        let inUse = PolicyChanges.namesInUse(in: profile)
        for name in ["Proxy", "Media", "Spare", "Guarded", "Resolver", "Unused"] {
            XCTAssertEqual(inUse.contains(name), PolicyChanges.removalBlocker(name, in: profile) != nil, name)
        }
    }
}
