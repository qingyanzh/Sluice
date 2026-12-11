import XCTest
@testable import SluiceApp

/// A group row's exceptions keep one colour per meaning (design-system.md 6.4): "超时" is an
/// error whether some or all members timed out; only a note on the group is for attention.
final class PolicyGroupCellTests: XCTestCase {
    func testTimeoutsAreAlwaysAnError() {
        for failed in [1, 3, 4] {
            let parts = PolicyGroupCell.exceptions(failed: failed, problem: nil, isNote: false)
            XCTAssertEqual(parts.map(\.verdict), [.problem], "\(failed) timed out")
        }
    }

    func testTheGroupsOwnProblemKeepsItsVerdict() {
        let note = PolicyGroupCell.exceptions(failed: 2, problem: (title: "缺少可用地区", detail: ""), isNote: true)
        XCTAssertEqual(note.map(\.verdict), [.problem, .attention])
        let empty = PolicyGroupCell.exceptions(failed: 0, problem: (title: "没有可用的成员", detail: ""), isNote: false)
        XCTAssertEqual(empty.map(\.verdict), [.problem])
        XCTAssertEqual(PolicyGroupCell.exceptions(failed: 0, problem: nil, isNote: false).count, 0)
    }
}
