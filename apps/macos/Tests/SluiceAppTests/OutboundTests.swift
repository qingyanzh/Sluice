import XCTest
@testable import SluiceApp

final class OutboundTests: XCTestCase {
    /// The activity page listed "LOCAL-ANSWER" among the exits, with a globe and a share of nothing.
    func testWhatWasRefusedOrAnsweredHereIsNoExit() {
        for name in ["DIRECT", "香港 01"] { XCTAssertTrue(Outbound.leaves(name), name) }
        for name in ["REJECT", "reject", Outbound.localAnswer] { XCTAssertFalse(Outbound.leaves(name), name) }
    }
}
