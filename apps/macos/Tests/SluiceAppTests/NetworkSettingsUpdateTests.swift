import XCTest
import SluiceHelperShared

final class NetworkSettingsUpdateTests: XCTestCase {
    func testFailuresRetryTheSameTargetWithoutClaimingSuccess() throws {
        var state = NetworkSettingsUpdate<Bool>()
        let initial = try XCTUnwrap(state.begin(false))
        XCTAssertNil(state.begin(true), "do not overlap the platform's settings calls")
        state.complete(initial, succeeded: true)
        let acquire = try XCTUnwrap(state.begin(true))
        state.complete(acquire, succeeded: false)
        XCTAssertEqual(state.applied, false)
        let retry = try XCTUnwrap(state.begin(true))
        state.complete(retry, succeeded: true)
        XCTAssertEqual(state.applied, true)
        XCTAssertNil(state.begin(true))
        let release = try XCTUnwrap(state.begin(false))
        state.complete(release, succeeded: false)
        XCTAssertEqual(state.applied, true)
        XCTAssertNotNil(state.begin(false))
    }

    func testOldCallbacksCannotCommitAcrossStopOrRestartOrProfileChanges() throws {
        var state = NetworkSettingsUpdate<String>()
        let beforeSleep = try XCTUnwrap(state.begin("profile A / IPv6"))
        state.reset()
        let afterWake = try XCTUnwrap(state.begin("profile B / IPv4"))
        XCTAssertFalse(state.complete(beforeSleep, succeeded: true))
        XCTAssertNil(state.applied)
        state.complete(afterWake, succeeded: true)
        XCTAssertEqual(state.applied, "profile B / IPv4")
        XCTAssertNotNil(state.begin("profile B / changed routes"))
    }
}
