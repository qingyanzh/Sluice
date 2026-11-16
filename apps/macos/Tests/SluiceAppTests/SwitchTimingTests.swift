import XCTest
@testable import SluiceApp

@MainActor
final class SwitchTimingTests: XCTestCase {
    func testQuickSwitchesStayOutOfTheLog() {
        let timing = SwitchTiming(start: "准备")
        timing.mark("正在开启系统代理…")
        XCTAssertNil(timing.summary(slowerThan: 1.5))
    }

    func testSlowSwitchNamesTheSlowestStepFirst() {
        let timing = SwitchTiming(start: "准备")
        timing.mark("启动内核")
        timing.mark("启动内核")          // repeated progress does not start a new step
        timing.mark("正在开启系统代理…")
        let summary = timing.summary(slowerThan: 0, now: .now + .seconds(3))
        XCTAssertNotNil(summary)
        XCTAssertTrue(summary!.hasPrefix("3.0 秒（正在开启系统代理 3.0 秒"), summary!)
        XCTAssertFalse(summary!.contains("…"))
    }
}
