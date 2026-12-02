import XCTest
@testable import SluiceApp

final class CoreNetworkEpochTests: XCTestCase {
    func testChangesBelongToOneControlGeneration() {
        let control = UUID()
        let initial = CoreNetworkEpoch(control: control, generation: 3)
        XCTAssertFalse(initial.changed(from: nil))
        XCTAssertFalse(CoreNetworkEpoch(control: control, generation: 2).accepts(after: initial))
        XCTAssertFalse(CoreNetworkEpoch(control: control, generation: 2).changed(from: initial))
        XCTAssertTrue(CoreNetworkEpoch(control: UUID(), generation: 1).accepts(after: initial))
        XCTAssertFalse(initial.changed(from: initial))
        XCTAssertTrue(CoreNetworkEpoch(control: control, generation: 4).changed(from: initial))
        XCTAssertTrue(CoreNetworkEpoch(control: control, generation: 5).changed(from: initial))
        XCTAssertFalse(CoreNetworkEpoch(control: UUID(), generation: 4).changed(from: initial))
    }

    func testStatusSupportsOldCoreAndPrimaryService() throws {
        let base = #"{"pid":1,"uid":501,"enhanced_mode":false,"config":"x"}"#
        XCTAssertNil(try JSONDecoder().decode(CoreStatus.self, from: Data(base.utf8)).primaryService)
        let modern = #"{"pid":1,"uid":501,"enhanced_mode":false,"config":"x","primary_service":false}"#
        XCTAssertEqual(try JSONDecoder().decode(CoreStatus.self, from: Data(modern.utf8)).primaryService, false)
    }
}
