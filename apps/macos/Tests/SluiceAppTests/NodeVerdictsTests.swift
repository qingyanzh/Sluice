import XCTest
@testable import SluiceApp

/// The nodes page's count line reads the one latency judgement every page uses.
final class NodeVerdictsTests: XCTestCase {
    func testCountsEachVerdictOnce() {
        let counts = NodeVerdicts([120, 299, 300, 499, 500, -1, nil, nil])
        XCTAssertEqual(counts.normal, 2)
        XCTAssertEqual(counts.slow, 3)
        XCTAssertEqual(counts.failed, 1)
        XCTAssertEqual(counts.untested, 2)
    }

    func testNothingTestedHasNoVerdicts() {
        let counts = NodeVerdicts([nil, nil])
        XCTAssertEqual(counts.normal + counts.slow + counts.failed, 0)
        XCTAssertEqual(counts.untested, 2)
    }
}
