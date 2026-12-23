import Foundation
import SluiceMenuKit
import XCTest

/// How numbers and times are written, in both languages, with a
/// fixed clock, time zone and locale so the result never depends on the machine running it.
final class DisplayFormatTests: XCTestCase {
    private var savedLocale = DisplayFormat.locale
    private var savedZone = DisplayFormat.timeZone
    private let zone = TimeZone(identifier: "Asia/Shanghai")!
    private lazy var now = at("2026-11-20T20:00:00")

    override func setUp() { savedLocale = DisplayFormat.locale; savedZone = DisplayFormat.timeZone; DisplayFormat.timeZone = zone }
    override func tearDown() { DisplayFormat.locale = savedLocale; DisplayFormat.timeZone = savedZone }

    private func at(_ local: String) -> Date {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
        parser.timeZone = zone
        return parser.date(from: local)!
    }
    private func chinese() { DisplayFormat.locale = Locale(identifier: "zh-Hans") }
    private func english() { DisplayFormat.locale = Locale(identifier: "en_US") }

    func testDatesFollowTheInterfaceLanguageNotTheSystemRegion() {
        chinese()
        XCTAssertEqual(DisplayFormat.date(at("2026-11-20T14:58:03"), now: now), "11月20日")
        XCTAssertEqual(DisplayFormat.date(at("2025-03-02T09:00:00"), now: now), "2025年3月2日")
        XCTAssertEqual(DisplayFormat.dateTime(at("2026-11-18T14:58:03"), now: now), "11月18日 14:58")
        english()
        XCTAssertEqual(DisplayFormat.date(at("2026-11-20T14:58:03"), now: now), "Nov 20")
        XCTAssertEqual(DisplayFormat.date(at("2025-03-02T09:00:00"), now: now), "Mar 2, 2025")
    }

    func testPastMomentsAreTimeTodayThenYesterdayThenTheDay() {
        chinese()
        XCTAssertEqual(DisplayFormat.moment(at("2026-11-20T14:58:03"), now: now), "14:58")
        XCTAssertEqual(DisplayFormat.moment(at("2026-11-19T14:58:03"), now: now), "昨天 14:58")
        XCTAssertEqual(DisplayFormat.moment(at("2026-11-18T14:58:03"), now: now), "11月18日 14:58")
        english()
        XCTAssertEqual(DisplayFormat.moment(at("2026-11-20T14:58:03"), now: now), "2:58\u{202F}PM")
        XCTAssertEqual(DisplayFormat.moment(at("2026-11-19T14:58:03"), now: now), "Yesterday 2:58\u{202F}PM")
    }

    func testTimestampsAreTwentyFourHourInBothLanguages() {
        for language in [chinese, english] {
            language()
            XCTAssertEqual(DisplayFormat.timestamp(at("2026-11-20T14:58:03")), "14:58:03")
            XCTAssertEqual(DisplayFormat.timestamp(at("2026-11-20T04:05:06")), "04:05:06")
        }
    }

    func testDurations() {
        chinese()
        XCTAssertEqual(DisplayFormat.remaining(5400), "1小时30分钟")
        XCTAssertEqual(DisplayFormat.remaining(3 * 86_400 + 12 * 3600), "3天12小时")
        XCTAssertEqual(DisplayFormat.remaining(30), "不足 1 分钟")
        XCTAssertEqual(DisplayFormat.remaining(nil), "—")
        XCTAssertEqual(DisplayFormat.elapsed(milliseconds: 850), "850 ms")
        XCTAssertEqual(DisplayFormat.elapsed(milliseconds: 12_400), "12.4秒")
        XCTAssertEqual(DisplayFormat.elapsed(milliseconds: 200_000), "3分钟20秒")
        XCTAssertEqual(DisplayFormat.elapsed(milliseconds: nil), "—")
        english()
        XCTAssertEqual(DisplayFormat.remaining(5400), "1 hr, 30 min")
        XCTAssertEqual(DisplayFormat.elapsed(milliseconds: 12_400), "12.4 sec")
        XCTAssertEqual(DisplayFormat.elapsed(milliseconds: 200_000), "3 min, 20 sec")
    }

    func testLatencyHasNoFigureWithoutAReading() {
        chinese()
        XCTAssertEqual(DisplayFormat.latency(milliseconds: 120), "120 ms")
        XCTAssertEqual(DisplayFormat.latency(milliseconds: nil), "—")
        XCTAssertEqual(DisplayFormat.latency(milliseconds: -1), "—")
    }

    func testIntegratedByteCountsValidateBeforeConvertingToAnInteger() {
        chinese()
        XCTAssertEqual(DisplayFormat.bytes(approximating: 0), "0")
        XCTAssertEqual(DisplayFormat.bytes(approximating: 1536, precision: .detail), "1.5 KB")
        for invalid in [Double.nan, .infinity, -.infinity, -1] {
            XCTAssertEqual(DisplayFormat.bytes(approximating: invalid), DisplayFormat.none)
        }
        XCTAssertEqual(DisplayFormat.bytes(approximating: Double.greatestFiniteMagnitude), DisplayFormat.bytes(unsigned: UInt64.max))
    }

    func testBytesAreBinaryAndZeroIsZero() {
        chinese()
        XCTAssertEqual(DisplayFormat.bytes(0), "0")
        XCTAssertEqual(DisplayFormat.bytes(nil), "—")
        XCTAssertEqual(DisplayFormat.bytes(1_572_864), "2 MB", "a list writes whole numbers")
        XCTAssertEqual(DisplayFormat.bytes(1_572_864, precision: .detail), "1.5 MB", "detail keeps one decimal")
        XCTAssertEqual(DisplayFormat.bytes(119_808), "117 KB", "upper-case KB, as the rates and the menu bar")
        XCTAssertEqual(DisplayFormat.bytes(2_355, precision: .detail), "2.3 KB")
        XCTAssertEqual(DisplayFormat.bytes(2_355), "2 KB")
        XCTAssertEqual(DisplayFormat.bytes(100 * 1_073_741_824), "100 GB")
        XCTAssertEqual(DisplayFormat.bytes(300), "300 B")
        english()
        XCTAssertEqual(DisplayFormat.bytes(300), "300 B")
    }

    func testUnsignedByteCountersKeepTheirFullRangeInBothLanguages() {
        for language in [chinese, english] {
            language()
            XCTAssertEqual(DisplayFormat.bytes(unsigned: nil), DisplayFormat.none)
            XCTAssertEqual(DisplayFormat.bytes(unsigned: 0), "0")
            XCTAssertEqual(DisplayFormat.bytes(unsigned: UInt64.max), "16777216 TB")
            XCTAssertEqual(DisplayFormat.bytes(unsigned: UInt64.max, precision: .detail), "16777216.0 TB")
            XCTAssertEqual(DisplayFormat.bytes(approximating: Double(UInt64.max)), "16777216 TB")
            XCTAssertEqual(DisplayFormat.bytes(approximating: Double(UInt64.max).nextDown), "16777216 TB")
            XCTAssertEqual(DisplayFormat.bytes(unsigned: UInt64(Int64.max)), DisplayFormat.bytes(Int64.max))
            XCTAssertEqual(DisplayFormat.bytes(-1), DisplayFormat.none)
        }
    }

    func testPercentagesRoundTowardsWhatIsTrue() {
        chinese()
        XCTAssertEqual(DisplayFormat.percent(0.076, rounding: .down), "7%")
        XCTAssertEqual(DisplayFormat.percent(0.076, rounding: .up), "8%")
        XCTAssertEqual(DisplayFormat.percent(1 - 0.92, rounding: .down), "8%", "92 of 100 GB used leaves 8%, not 7% (float error)")
        XCTAssertEqual(DisplayFormat.percent(0.92, rounding: .up), "92%")
        XCTAssertEqual(DisplayFormat.percent(0.004, rounding: .down), "<1%")
        XCTAssertEqual(DisplayFormat.percent(0.996, rounding: .up), "99%")
        XCTAssertEqual(DisplayFormat.percent(1, rounding: .up), "100%")
        XCTAssertEqual(DisplayFormat.percent(0, rounding: .down), "0%")
        XCTAssertEqual(DisplayFormat.percent(nil, rounding: .down), "—")
    }

    func testCountsAndLargeNumbers() {
        chinese()
        XCTAssertEqual(DisplayFormat.count(12_345), "12,345")
        XCTAssertEqual(DisplayFormat.large(0), "0")
        XCTAssertEqual(DisplayFormat.large(nil), "—")
        XCTAssertEqual(DisplayFormat.large(950), "950")
        XCTAssertEqual(DisplayFormat.large(12_345), "12.3K")
        XCTAssertEqual(DisplayFormat.large(9_200_000), "9.20M")
        XCTAssertEqual(DisplayFormat.large(227_000_000), "227M")
        XCTAssertEqual(DisplayFormat.large(999_960), "1.00M")
        XCTAssertEqual(DisplayFormat.large(1_234_567_890), "1.23B")
        english()
        XCTAssertEqual(DisplayFormat.large(9_200_000), "9.20M")
    }

    /// The parts of one whole add up to it as written; none is 100% before it is all of it.
    func testSharesAddUp() {
        XCTAssertEqual(DisplayFormat.shares([337, 259], of: 596), ["57%", "43%"])
        XCTAssertEqual(DisplayFormat.shares([1, 1, 1], of: 3), ["34%", "33%", "33%"])
        XCTAssertEqual(DisplayFormat.shares([999, 1], of: 1000), ["99%", "<1%"])
        XCTAssertEqual(DisplayFormat.shares([5], of: 5), ["100%"])
        XCTAssertEqual(DisplayFormat.shares([0, 5], of: 5), ["0%", "100%"])
    }
}
