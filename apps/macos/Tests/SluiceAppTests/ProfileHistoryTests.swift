import XCTest
@testable import SluiceApp

final class ProfileHistoryTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("sluice-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    func testVersionsAreKeptNewestFirstOwnerOnlyAndNotRepeated() throws {
        let profile = folder.appendingPathComponent("Main.conf")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(ProfileHistory.record(previous: "", of: profile, now: start), "an empty profile is not a version")
        XCTAssertNotNil(ProfileHistory.record(previous: "one", of: profile, now: start))
        XCTAssertNil(ProfileHistory.record(previous: "one", of: profile, now: start.addingTimeInterval(1)), "the same text twice is one version")
        XCTAssertNotNil(ProfileHistory.record(previous: "two", of: profile, now: start.addingTimeInterval(2)))
        let entries = ProfileHistory.entries(for: profile)
        XCTAssertEqual(try entries.map { try String(contentsOf: $0.url, encoding: .utf8) }, ["two", "one"])
        let mode = try FileManager.default.attributesOfItem(atPath: entries[0].url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600, "profiles hold node passwords")
        XCTAssertTrue(ProfileHistory.entries(for: folder.appendingPathComponent("Other.conf")).isEmpty, "each profile has its own history")
    }

    func testOnlyTheNewestVersionsAreKept() {
        let profile = folder.appendingPathComponent("Main.conf")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<(ProfileHistory.limit + 5) {
            ProfileHistory.record(previous: "version \(i)", of: profile, now: start.addingTimeInterval(Double(i)))
        }
        let entries = ProfileHistory.entries(for: profile)
        XCTAssertEqual(entries.count, ProfileHistory.limit)
        XCTAssertEqual(try? String(contentsOf: entries[0].url, encoding: .utf8), "version \(ProfileHistory.limit + 4)")
        XCTAssertEqual(try? String(contentsOf: entries.last!.url, encoding: .utf8), "version 5")
    }

    func testDiffMarksChangedLinesAndKeepsTheRest() {
        let lines = ProfileHistory.diff("[Rule]\nDOMAIN,a.test,DIRECT\nDOMAIN,b.test,P\nFINAL,P", "[Rule]\nDOMAIN,a.test,DIRECT\nDOMAIN,c.test,P\nDOMAIN,d.test,P\nFINAL,P")
        XCTAssertEqual(lines.filter { $0.change == .removed }.map(\.text), ["DOMAIN,b.test,P"])
        XCTAssertEqual(lines.filter { $0.change == .added }.map(\.text), ["DOMAIN,c.test,P", "DOMAIN,d.test,P"])
        XCTAssertEqual(lines.first?.text, "[Rule]")
        XCTAssertEqual(lines.last?.text, "FINAL,P")
        XCTAssertTrue(ProfileHistory.diff("same", "same").allSatisfy { $0.change == .same })
        // Past the budget the middle is shown whole, still in order.
        let big = ProfileHistory.diff("a\nb\nc", "a\nx\nc", budget: 0)
        XCTAssertEqual(big.map(\.change), [.same, .removed, .added, .same])
    }

    func testTheSummaryAndTheLineMarksReadTheRestoreTheSameWay() {
        // The version had gateway-mode, the saved profile does not: restoring brings it back.
        let version = "[General]\nallow-lan = true\ngateway-mode = true\n"
        let current = "[General]\nallow-lan = true\n"
        let lines = ProfileHistory.restoring(version, over: current)
        XCTAssertEqual(lines.filter { $0.change == .added }.map(\.text), ["gateway-mode = true"])
        XCTAssertTrue(lines.filter { $0.change == .removed }.isEmpty)
        let (added, removed) = ProfileHistory.counts(lines)
        XCTAssertEqual(added, 1); XCTAssertEqual(removed, 0)
        XCTAssertEqual(ProfileHistory.restoreSummary(added: added, removed: removed), L("恢复后加回 %lld 行").replacingOccurrences(of: "%lld", with: "1"))
        XCTAssertEqual(ProfileHistory.restoreSummary(added: 0, removed: 0), L("与当前配置相同"))
    }

    func testVersionsAreGroupedByDayAndNamedByTimeWithinIt() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        let zh = Locale(identifier: "zh_CN")
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 10))!
        func entry(_ day: Int, _ hour: Int) -> ProfileHistory.Entry {
            ProfileHistory.Entry(url: URL(fileURLWithPath: "/v/\(day)-\(hour)"), date: calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour))!, size: 1)
        }
        let days = ProfileHistory.days([entry(27, 9), entry(27, 8), entry(26, 23), entry(20, 12)], calendar: calendar)
        XCTAssertEqual(days.map(\.entries.count), [2, 1, 1])
        XCTAssertEqual(ProfileHistory.dayTitle(days[0].day, now: now, calendar: calendar, locale: zh), L("今天"))
        XCTAssertEqual(ProfileHistory.dayTitle(days[1].day, now: now, calendar: calendar, locale: zh), L("昨天"))
        let older = ProfileHistory.dayTitle(days[2].day, now: now, calendar: calendar, locale: zh)
        XCTAssertTrue(older.contains("11月20日"), older); XCTAssertFalse(older.contains("2026"), older)
        let lastYear = calendar.date(byAdding: .year, value: 1, to: now)!
        XCTAssertTrue(ProfileHistory.dayTitle(days[2].day, now: lastYear, calendar: calendar, locale: zh).contains("2026"))
        let time = ProfileHistory.timeTitle(days[1].entries[0].date, calendar: calendar, locale: zh)
        XCTAssertFalse(time.contains("11月"), time); XCTAssertTrue(time.contains("23:00:00"), time)
    }
}
