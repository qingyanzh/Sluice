import SluiceMenuKit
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
        let saved = DisplayFormat.locale
        DisplayFormat.locale = Locale(identifier: "zh-Hans")
        defer { DisplayFormat.locale = saved }
        let timing = SwitchTiming(start: "准备")
        timing.mark("启动 Sluice")
        timing.mark("启动 Sluice")          // repeated progress does not start a new step
        timing.mark("正在开启系统代理…")
        let summary = timing.summary(slowerThan: 0, now: .now + .seconds(3))
        XCTAssertNotNil(summary)
        // Durations as DisplayFormat.elapsed writes them in the interface language.
        XCTAssertTrue(summary!.hasPrefix("3.0秒（正在开启系统代理 3.0秒"), summary!)
        XCTAssertFalse(summary!.contains("…"))
    }

    func testStepsUnderASecondReadInMilliseconds() {
        let saved = DisplayFormat.locale
        DisplayFormat.locale = Locale(identifier: "zh-Hans")
        defer { DisplayFormat.locale = saved }
        XCTAssertEqual(SwitchTiming.format(0.4), "400 ms")
        XCTAssertEqual(SwitchTiming.format(3.6), "3.6秒")
    }
}
